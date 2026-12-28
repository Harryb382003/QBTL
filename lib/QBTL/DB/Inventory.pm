package QBTL::DB::Inventory;
use v5.40;
use common::sense;
use feature qw(signatures);
use DBI;
use File::Basename qw(dirname);
use File::Spec;
use QBTL::Process::Errors qw(report_error);

# A completed filesystem operation is never retried because SQL failed.
# The unchanged inventory row itself is the retry record for the next sweep.
sub reconcile ($root,$file,%arg) {
  my $result = eval { _run($root,$file,\%arg) };
  if (!$result) {
    my $failure = $@ || 'Inventory check failed';
    eval {
      report_error(root=>$root, condition=>'inventory_reconciliation_deferred',
        operation=>'inventory reconciliation', operation_status=>'deferred',
        path=>$arg{source} // $file, message=>"$failure");
    };
    warn "Inventory reconciliation deferred: $failure\n";
    return {error=>"$failure"};
  }
  return $result;
}

sub _open ($file,$dry) {
  if (-l $file || !-f $file) { die "Inventory unavailable: $file\n"; }
  my $db = DBI->connect("dbi:SQLite:dbname=$file",'','',{
    sqlite_open_flags=>$dry ? 1 : 2, sqlite_unicode=>1, RaiseError=>1,
    PrintError=>0, sqlite_use_immediate_transaction=>1});
  $db->sqlite_busy_timeout(1500);
  $db->do('PRAGMA foreign_keys=ON');
  if ($dry) { $db->do('PRAGMA query_only=ON'); }
  return $db;
}

# External paths need a recorded UUID for this exact source and fingerprint.
# A replacement disk mounted under the same name cannot prove absence.
sub _external ($ctx,$row,$dev) {
  require QBTL::DB::Volumes;
  local $QBTL::Process::Errors::ROOT = $ctx->{root};
  $ctx->{mounts} //= QBTL::DB::Volumes::snapshot() // {};
  my $mount = QBTL::DB::Volumes::_mount($row->{path},$ctx->{mounts});
  my $v = $ctx->{mounts}{$mount};
  if (!$v || !$v->{uuid} || ($v->{devno} // '') ne $dev) { return 0; }
  $ctx->{audit} //= _open("$ctx->{root}/audit.db",1);
  my $ids = $ctx->{audit}->selectcol_arrayref(q{
    SELECT DISTINCT d.uuid FROM execution_queue e JOIN volume_dependencies d
      ON d.kind='move' AND d.task=e.id AND d.role='source_path'
    WHERE e.source_path=? AND e.fingerprint=? AND d.mount=?},
    undef,$row->{path},$row->{fingerprint},$mount);
  return @$ids == 1 && $ids->[0] eq $v->{uuid};
}

sub _state ($ctx,$row) {
  my $path = $row->{path};
  if (lstat $path) { return 'present'; } # includes dangling links and replacements
  if (!$!{ENOENT}) { return 'unverified'; }
  my $dir = dirname($path);
  my @parent = stat $dir;
  if (!@parent || !-d _ || -l $dir || !-r $dir || !-x $dir) { return 'unverified'; }
  my $dev = $parent[0];
  my $root = $ctx->{root};
  my $queue = $dir eq "$root/queued_for_restoration" || $dir eq "$root/queued_for_deletion";
  my ($expected) = ($row->{fingerprint} // '') =~ /\A(\d+):/;
  if (defined $expected && $expected ne $dev) { return 'unverified'; }
  if ($path =~ m{\A/Volumes/}) {
    if (!defined $expected || !_external($ctx,$row,$dev)) { return 'unverified'; }
  } elsif ($dev != $ctx->{local_device} || (!defined $expected && !$queue)) {
    return 'unverified';
  }
  # Never infer absence from Spotlight omissions or a vanished parent.
  if (lstat $path) { return 'present'; }
  if (!$!{ENOENT}) { return 'unverified'; }
  my @after = stat $dir;
  if (!@after || $dev != $after[0] || $parent[1] != $after[1]) { return 'unverified'; }
  return $queue ? 'queue' : 'missing';
}

sub _run ($root,$file,$arg) {
  my $dry = $arg->{dry_run};
  my $db = _open($file,$dry);
  my $ctx = {root=>$root,local_device=>(stat $ENV{HOME})[0]};
  my $scope = defined $arg->{scope} ? File::Spec->rel2abs($arg->{scope}) : undef;
  my $sql = q{SELECT l.path,l.hash,l.md5,l.fingerprint,i.path AS indexed
    FROM LOC_torrents l LEFT JOIN LOC_torrents_info_index i ON i.path=l.path};
  my @bind;
  if (defined $arg->{source}) {
    $sql .= ' WHERE l.path=?';
    push @bind,$arg->{source};
  }
  my $rows = $db->selectall_arrayref($sql,{Slice=>{}},@bind);
  my $r = {checked=>0,unverified=>0,missing=>0,queue=>0,indexed=>0,removed=>0,paths=>[]};
  my @absent;
  for my $row (@$rows) {
    my $path = $row->{path};
    if (defined $scope && $scope ne '/' && index("$path/","$scope/") != 0) { next; }
    $r->{checked}++;
    if ($arg->{source}) {
      for my $key (qw(fingerprint md5 hash)) {
        if (defined $row->{$key} && ($arg->{$key} // '') ne $row->{$key}) {
          die "Inventory identity changed for $path\n";
        }
      }
    }
    my $state = _state($ctx,$row);
    if ($state eq 'present') { next; }
    if ($state eq 'unverified') {
      if ($arg->{source}) { die "Cannot verify source absence: $path\n"; }
      $r->{unverified}++;
      next;
    }
    $r->{$state}++;
    if ($row->{indexed}) { $r->{indexed}++; }
    push @{$r->{paths}},$path;
    push @absent,$row;
  }
  if ($dry || !@absent) { return $r; }

  # Recheck after acquiring the write lock. CASCADE removes only the
  # path-specific parse index. Hash evidence, queues and history survive.
  my $ok = eval {
    $db->begin_work;
    my $del = $db->prepare(q{DELETE FROM LOC_torrents
      WHERE path=? AND fingerprint IS ? AND md5 IS ? AND hash IS ?});
    for my $row (@absent) {
      my $state = _state($ctx,$row);
      if ($state ne 'queue' && $state ne 'missing') { next; }
      $r->{removed} += $del->execute(@$row{qw(path fingerprint md5 hash)});
    }
    $db->commit;
    1;
  };
  if (!$ok) {
    my $error = $@;
    if (!$db->{AutoCommit}) { QBTL::Process::Errors::rollback($db,$error); }
    die $error;
  }
  return $r;
}

1;
