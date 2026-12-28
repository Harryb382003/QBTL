package QBTL::DB::Queue;

use v5.40;
use common::sense;
use QBTL::DB::Inventory ();
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );
use DBI;
use Digest::MD5;
use Encode qw( decode FB_CROAK );
use File::Basename qw( basename dirname );
use Fcntl qw( :flock );
use File::Compare ();
use File::Copy qw( move );
use File::Spec;
use Time::HiRes qw( stat lstat );
use QBTL::Local::Parser;

my @queues = qw( queued_for_deletion queued_for_restoration );
my @columns = qw( queued_filename original_path torrent_name hash md5 size
                  queued_on reason keeper_path fingerprint );

sub dbh ($self) { return $self->{dbh}; }

sub new ( $class, $root ) {
  die "Missing installation root\n" unless defined $root && -d $root;
  my $path = File::Spec->catfile($root, 'audit.db');
  die "Refusing symlinked audit.db\n" if -l $path;
  if (!-e $path) {
    sysopen my $new, $path, Fcntl::O_CREAT() | Fcntl::O_EXCL() | Fcntl::O_WRONLY(), 0600
      or die "Cannot create $path: $!\n";
    close $new or die "Cannot close new audit database: $!\n";
  }
  my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
    RaiseError => 1, PrintError => 0, sqlite_unicode => 1,
    sqlite_use_immediate_transaction => 1,
  });
  $dbh->sqlite_busy_timeout(3000);
  for my $queue (@queues) {
    $dbh->do(qq{
      CREATE TABLE IF NOT EXISTS $queue (
        queued_filename TEXT PRIMARY KEY NOT NULL,
        original_path TEXT,
        torrent_name TEXT,
        hash TEXT,
        md5 TEXT NOT NULL,
        size INTEGER NOT NULL,
        queued_on INTEGER,
        reason TEXT NOT NULL,
        keeper_path TEXT,
        fingerprint TEXT NOT NULL
      )
    });
  }
  return bless { root => $root, dbh => $dbh, parser => QBTL::Local::Parser->new }, $class;
}

# Serialize QBTL moves and scans without putting a lock file in the bin.
sub _lock ( $self, $queue ) {
  my $dir = File::Spec->catdir($self->{root}, $queue);
  die "Queue unavailable: $dir\n" if -l $dir || !-d $dir;
  open my $lock, '<', $dir or die "Cannot open $dir: $!\n";
  flock($lock, LOCK_EX | LOCK_NB) or die "Queue busy: $dir ($!)\n";
  return $lock;
}

sub _text ($value) {
  return $value if !defined $value || utf8::is_utf8($value);
  return decode('UTF-8', $value, FB_CROAK);
}

# Device, inode and change time distinguish replacements even with preserved mtime.
sub _fingerprint ($path) {
  my @s = lstat $path;
  die "Cannot inspect $path: $!\n" unless @s;
  die "Not a regular queue file: $path\n" unless -f _;
  return join ':', @s[0,1,7], map { sprintf '%.9f', $_ } @s[9,10];
}

sub _inspect ( $self, $path ) {
  my $before = _fingerprint($path);
  open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
  my $md5 = Digest::MD5->new->addfile($fh)->hexdigest;
  close $fh or die "Cannot close $path: $!\n";
  my $parsed = $self->{parser}->parse_file($path);
  if ($parsed->{condition}) { die "$parsed->{problem} for $path\n"; }
  my $size = -s $path;
  die "Queue file changed during inspection\n" if _fingerprint($path) ne $before;
  return {
    md5 => $md5, size => $size, fingerprint => $before,
    hash => $parsed->{hash}, torrent_name => _text($parsed->{torrent_name}),
    reason => $parsed->{ok} ? 'discovered' : 'unparsed',
  };
}

sub _store ( $self, $queue, $row ) {
  my $names = join ', ', @columns;
  my $bind = join ', ', ('?') x @columns;
  $self->{dbh}->do("INSERT OR REPLACE INTO $queue ($names) VALUES ($bind)",
                   undef, @{$row}{@columns});
}

# Link exclusively before dropping the source name. If interrupted, retain
# both names for manual review. Never overwrite a competing destination.
sub _move_duplicate ($source,$target,$op) {
  my $keeper = $op->{keeper_path};
  die "Duplicate changed before relocation\n"
    unless _fingerprint($source) eq $op->{fingerprint}
      && _fingerprint($keeper) eq $op->{keeper_fingerprint}
      && File::Compare::compare($source,$keeper) == 0;
  link($source,$target) or return 0;
  # Linking changes ctime. Verify the original device and inode instead.
  my ($dev,$ino) = split /:/,$op->{fingerprint};
  for my $path ($source,$target) {
    my @st = lstat $path;
    die "File identity changed, review both paths\n"
      unless @st && -f _ && $st[0] == $dev && $st[1] == $ino;
  }
  die "Keeper changed, review both paths\n"
    unless File::Compare::compare($target,$keeper) == 0
      && _fingerprint($keeper) eq $op->{keeper_fingerprint};
  unlink($source) or die "Both paths retained: $!\n";
  return 1;
}

# Commit provenance before the move. After interruption, the next scan
# verifies the destination digest or clears the unfulfilled reservation.
sub move_into ( $self, $queue, $source, $target, %arg ) {
  die "Unknown queue\n" unless grep { $_ eq $queue } @queues;
  my $dir = File::Spec->catdir($self->{root}, $queue);
  die "Invalid queue destination\n" if dirname($target) ne $dir || -l $dir;
  my $lock = $self->_lock($queue);
  die "Queue destination already exists\n" if -e $target || -l $target;
  my $row = $self->_inspect($source);
  die "Source infohash changed\n" if $arg{hash} && ($row->{hash} // '') ne $arg{hash};
  if (my $op = $arg{duplicate}) {
    die "Duplicate identity mismatch\n" unless $queue eq 'queued_for_deletion'
      && $row->{md5} eq $op->{md5} && $row->{fingerprint} eq $op->{fingerprint};
  }
  my $source_fp = $row->{fingerprint};
  $row->{queued_filename} = _text(basename($target));
  $row->{original_path} = _text($source);
  $row->{keeper_path} = _text($arg{keeper_path});
  $row->{reason} = $arg{reason} // $queue;
  $row->{queued_on} = time;
  $row->{fingerprint} = 'pending';
  $self->_store($queue, $row);
  my $moved = $arg{duplicate} ? _move_duplicate($source,$target,$arg{duplicate})
                              : move($source,$target);
  if (!$moved) {
    my $error = $!;
    $self->{dbh}->do("DELETE FROM $queue WHERE queued_filename=? AND fingerprint='pending'",
                     undef, $row->{queued_filename});
    die "Queue move failed: $error\n";
  }
  # Once moved, report success even if finalization must wait for a rescan.
  eval {
    $row->{fingerprint} = _fingerprint($target);
    $self->_store($queue, $row);
    1;
  } or do {
    my $failure = $@;
    report_error( root => $self->{root}, condition => 'audit_deferred',
                  operation => 'finalize queue audit', operation_status => 'moved',
                  path => $source, destination_path => $target, message => "$failure" );
    warn "Audit finalization deferred: $failure";
    return 1;
  };
  # Never let inventory failure change the outcome of a completed move.
  my $file = $arg{inventory_db} // "$self->{root}/qbtl.db";
  if (defined $arg{inventory_db} || -e $file) {
    QBTL::DB::Inventory::reconcile($self->{root},$file,source=>$row->{original_path},
      fingerprint=>$source_fp,hash=>$row->{hash},md5=>$row->{md5});
  }
  return 1;
}

sub _scan ( $self, $queue ) {
  my $dir = File::Spec->catdir($self->{root}, $queue);
  die "Queue unavailable: $dir\n" if -l $dir || !-d $dir;
  my @before = stat $dir;
  opendir my $dh, $dir or die "Cannot open $dir: $!\n";
  my $dbh = $self->{dbh};
  my $old = $dbh->selectall_hashref("SELECT * FROM $queue", 'queued_filename');
  my %counts = ( added => 0, updated => 0, removed => 0, unchanged => 0 );
  while (1) {
    $! = 0;
    my $name = readdir $dh;
    if (!defined $name) {
      die "Cannot enumerate $dir: $!\n" if $!;
      last;
    }
    next unless $name =~ /\.torrent\z/i;
    $name = _text($name);
    my $path = File::Spec->catfile($dir, $name);
    my $prior = delete $old->{$name};
    if ($prior && $prior->{fingerprint} eq _fingerprint($path)) {
      $counts{unchanged}++;
      next;
    }
    my $row = $self->_inspect($path);
    if ($prior && $prior->{md5} eq $row->{md5}) {
      for my $key (qw(original_path queued_on reason keeper_path)) {
        $row->{$key} = $prior->{$key};
      }
    }
    $row->{queued_filename} = $name;
    $self->_store($queue, $row);
    $counts{$prior ? 'updated' : 'added'}++;
  }
  closedir $dh or die "Cannot close $dir: $!\n";
  my @after = stat $dir;
  die "Queue changed during scan: $dir\n"
    if !@before || !@after || grep { $before[$_] != $after[$_] } (0,1,9,10);
  for my $name (keys %$old) {
    $dbh->do("DELETE FROM $queue WHERE queued_filename=?", undef, $name);
    $counts{removed}++;
  }
  return \%counts;
}

sub reconcile ($self,%options) {
  my $dbh = $self->{dbh};
  my %report;
  for my $queue (@queues) {
    eval {
      # A regular scan starts a fresh bin after the user removes one.
      # Only create the leaf. Never recreate a missing installation root.
      if ($options{create_missing}) {
        my $dir = File::Spec->catdir($self->{root},$queue);
        if (!-e $dir && !-l $dir) {
          mkdir($dir,0700) || -d $dir or die "Cannot create $dir: $!\n";
        }
      }
      my $lock = $self->_lock($queue);
      $dbh->begin_work;
      $report{$queue} = $self->_scan($queue);
      $dbh->commit;
      1;
    } or do {
      my $error = $@;
      if ( !$dbh->{AutoCommit} && !QBTL::Process::Errors::rollback( $dbh, $error ) ) {
        die $error;
      }
      $report{$queue} = { error => $error };
    };
  }
  return \%report;
}

1;
