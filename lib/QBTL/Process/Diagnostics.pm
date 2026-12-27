package QBTL::Process::Diagnostics;
use v5.40;
use common::sense;
use feature qw( signatures );
use QBTL ();
use POSIX ();
use Cwd qw( abs_path );
use File::Basename qw( dirname );
use Fcntl qw( :DEFAULT :flock O_NOFOLLOW );
use JSON::PP ();
use Time::HiRes ();

my $repo = abs_path( dirname( __FILE__ ) . '/../../..' );
my $sequence = 0;
my $revision;

sub event_id () {
  my ( $sec, $us ) = Time::HiRes::gettimeofday();
  return sprintf '%d-%06d-%d-%d', $sec, $us, $$, ++$sequence;
}

# Never serialize request objects, exception objects, environment or call arguments.
# Remove entire URLs because tracker secrets can also be path components.
sub clean ( $text ) {
  return undef unless defined $text;
  return '[omitted]' if ref $text;
  $text =~ s{(?:https?|udp|ftp|wss?|magnet):[^\s"'<>]+}{[URL redacted]}gi;
  $text =~ s{\b(?:basic|bearer)\s+\S+}{[redacted]}gi;
  $text =~ s{\b(?:authorization|proxy-authorization|set-cookie|cookie|username|(?:api|access|refresh)[_-]?(?:token|key)|token|pass(?:word|wd|key)?|secret|sid|credentials?|request[_ ]body|response[_ ]body)\b["']?\s*(?:[:=]|\s)\s*[^\r\n]*}{[redacted]}gi;
  $text =~ s{\b[0-9a-f]{32}\b(?=/announce\b)}{[redacted]}gi;
  $text =~ s/[[:cntrl:]]+/ /g;
  return substr( $text, 0, 4096 );
}

# Log command names only. Arbitrary positional arguments can contain secrets.
sub command ( @args ) {
  my @name = ( 'qbtl' );
  for my $part ( @args[0,1] ) {
    last unless defined $part && $part =~ /\A(?:local|queue|audit|metadata|scan|refresh|setup|init|qbt|search|db|add|plan|duplicates|problems|consolidate|restoration|volume_offline|list|check|show|version|status|preferences|info|trackers|files|properties|reset|help)\z/;
    push @name, $part;
  }
  return join ' ', @name;
}

sub context ( %fields ) {
  my %safe;
  for my $key ( qw(command operation operation_status category plan batch task volume
                   uuid hash size torrent_name keeper_path destination_path http_code
                   attempt errno child_status cause parent_event_id) ) {
    if ( defined $fields{$key} && !ref $fields{$key} ) {
      $safe{$key} = clean( $fields{$key} );
    }
  }
  return \%safe;
}

sub _git ( @args ) {
  local $?;
  local $!;
  local $ENV{GIT_OPTIONAL_LOCKS} = 0;
  my $pid = open my $fh, '-|';
  return undef unless defined $pid;
  if ( !$pid ) {
    open STDERR, '>', '/dev/null' or POSIX::_exit(1);
    exec '/usr/bin/git', '-C', $repo, '-c', 'core.fsmonitor=false', @args or POSIX::_exit(1);
  }
  local $/;
  my $output = <$fh> // '';
  return undef unless close $fh;
  return $output;
}

sub _revision () {
  if ( !defined $revision ) {
    $revision = {};
    if ( defined $repo && -e "$repo/.git" && -x '/usr/bin/git' ) {
      my $id = _git( 'rev-parse', '--verify', 'HEAD' );
      if ( defined $id && $id =~ /\A([0-9a-f]{40,64})\s*\z/ ) {
        $revision->{commit} = $1;
        my $status = _git( 'status', '--porcelain', '--untracked-files=normal' );
        if ( defined $status ) {
          $revision->{working_tree} = length $status ? 'modified' : 'clean';
        }
      }
    }
  }
  return $revision;
}

# Locks cover an entire record. Failure is reported by the dispatcher only.
sub append_record ( $file, $record, $pretty = 0 ) {
  my $dir = dirname( $file );
  if ( !-d $dir && !mkdir( $dir, 0700 ) && !-d $dir ) {
    die "could not create log directory $dir: $!\n";
  }
  if ( -l $dir || ( -e $file && !-f $file ) ) {
    die "unsafe log target $file\n";
  }
  my $json = JSON::PP->new->canonical->utf8;
  if ( $pretty ) {
    $json->pretty;
  }
  my $bytes = $json->encode( $record );
  sysopen my $fh, $file, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0600
    or die "could not open $file: $!\n";
  flock( $fh, LOCK_EX ) or die "could not lock $file: $!\n";
  print {$fh} $bytes, "\n" or die "could not write $file: $!\n";
  close $fh or die "could not close $file: $!\n";
  return 1;
}

sub diagnose ( $root, $event ) {
  my @stack;
  for my $frame ( 1 .. 24 ) {
    my ( $package, $file, $line, $sub ) = caller( $frame );
    last unless defined $package;
    next if $package =~ /^QBTL::Process::(?:Errors|Diagnostics)$/;
    push @stack, clean( "$sub called at $file line $line" );
  }
  my $report = {
    %$event, format => 'qbtl.diagnostic.v1',
    recorded_at => POSIX::strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime $event->{timestamp} ),
    todo => $event->{handler_error} ? 'Repair specific handler' : 'Investigate missing handler or fix origin',
    environment => { pid => $$, perl => "$^V", os => "$^O", qbtl => $QBTL::VERSION, %{ _revision() } },
    stack => \@stack,
  };
  return append_record( "$root/DEV/errors.log", $report, 1 );
}
1;
