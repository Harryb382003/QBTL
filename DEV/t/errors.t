use v5.40;
use common::sense;
use Test::More;
use File::Temp qw( tempdir );
use lib 'lib', 'DEV/lib';
use QBTL::Process::Errors qw( has_error );
use QBTL::DEV::Errors;
my $root = tempdir( CLEANUP => 1 );
my $dir = "$root/generated";
local $ENV{QBTL_LOG_DIR} = $root;
my $file = "$root/errors.log";
open my $out, '>', $file or die $!;
say {$out} "old unstructured diagnostic\npath: /tmp/test";
close $out;
has_error( message => 'missing info dictionary' );
for my $n ( 1, 2 ) {
  has_error( path => "/example/$n", message => "open failed for /example/$n: denied at lib/test.pm line 33.", quiet => 1 );
}
has_error( message => "less common 'error'\nmore", quiet => 1 );
for ( 1, 2 ) {
  my $rows = QBTL::DEV::Errors->scan( $file, $dir );
  is scalar @$rows, 2, 'only unclassified events';
  is $rows->[0]{count}, 2, 'repeat scan idempotent';
  is $rows->[0]{signature}, 'open failed', 'grouped by signature';
  is $rows->[0]{path}, '/example/2', 'last example';
  is $rows->[0]{line}, 33, 'origin';
  is_deeply( QBTL::DEV::Errors->load( $dir ), $rows, "round trip" );
}
my $diagnostics = "$root/DEV/errors.log";
my $rows = QBTL::DEV::Errors->scan( $diagnostics, $dir );
is scalar @$rows, 2, 'pretty diagnostic stream';
is $rows->[0]{count}, 2, 'grouped diagnostic occurrences';
ok $rows->[0]{environment}{perl}, 'runtime details included';
ok $rows->[0]{event_id}, 'primary log lookup';
{
  no warnings 'redefine';
  local *QBTL::Process::Errors::_handler_problem_torrent = sub { die "handler broke\n" };
  has_error( message => 'missing info dictionary', quiet => 1 );
}
$rows = QBTL::DEV::Errors->scan( $diagnostics, $dir );
is scalar @$rows, 3, 'known errors with broken handlers included';
ok scalar( grep { $_->{handler_error} } @$rows ), 'specific handler failure visible';
done_testing;
