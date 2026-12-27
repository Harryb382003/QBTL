use v5.40;
use common::sense;
use feature qw( signatures );

use File::Temp qw( tempdir );
use Test::More;

use lib 'lib';
use QBTL::Process::Errors qw( begin_error_run has_error error_run_summary );
use JSON::PP ();

my $full = 'open failed for /tmp/example.torrent: Permission denied at lib/QBTL/Process/Local.pm line 527.';

my ( $source, $line ) = QBTL::Process::Errors::_exception_origin(
  $full,
  'lib/QBTL/Process/Local.pm',
  572,
);

is( $source, 'lib/QBTL/Process/Local.pm', 'exception source overrides reporting source' );
is( $line, 527, 'exception line overrides reporting line' );

my ( $signature, $message ) = QBTL::Process::Errors::_unhandled_identity(
  $full,
  '/tmp/example.torrent',
  $source,
  $line,
);

is( $signature, 'open failed', 'signature retains the failed operation' );
is( $message, 'Permission denied', 'message retains the failure reason' );

my $root = tempdir( CLEANUP => 1 );
local $ENV{QBTL_LOG_DIR} = "$root/logs";
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };
begin_error_run();
for my $n ( 1, 2 ) {
  my $e = has_error( message => $full, path => '/tmp/example.torrent' );
  is $e->{count}, $n, 'occurrences counted';
}
is scalar @warnings, 1, 'one warning per signature';
is error_run_summary()->[0]{count}, 2, 'repeats summarized';
is has_error( message => 'bdecode failed: bad' )->{code}, 1001, 'known decode';
is has_error( message => 'missing info dictionary' )->{code}, 1002, 'missing info';
begin_error_run();
is_deeply error_run_summary(), [], 'per-run reset';
QBTL::Process::Errors::report_fatal( "Usage: qbtl queue\n" );
QBTL::Process::Errors::report_fatal( "unexpected fault at example.pm line 3.\n" );
open my $in, '<:raw', "$root/logs/errors.log" or die $!;
my @rows = grep { $_->{format} eq "qbtl.error.v1" } map { JSON::PP->new->utf8->decode( $_ ) } <$in>;
is scalar @rows, 5, 'all occurrences including fatal, excluding usage';
is $rows[0]{source}, $source, 'source preserved';
is $rows[1]{line}, 527, 'line preserved';
is $rows[2]{classification}, 'known', 'classification retained';
is $rows[4]{signature}, 'unexpected fault', 'fatal origin stripped';
is scalar @warnings, 1, 'no duplicate fatal warning';
QBTL::Process::Errors::log_volume_error(
  root => $root, message => 'Volume failure', path => '/mount', exception => 'offline failure' );
my $size = -s "$root/logs/errors.log";
QBTL::Process::Errors::report_fatal( "offline failure\n" );
is -s "$root/logs/errors.log", $size, 'no duplicate volume fatal';
local $ENV{QBTL_LOG_DIR} = "$root/nonexistent/logs";
is has_error( message => 'missing info dictionary' )->{code}, 1002, 'classification survives log failure';
like $warnings[-1], qr/could not create/, 'logging failure visible';
done_testing;
