use v5.40;
use common::sense;
use feature qw( signatures );
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'lib';
use QBTL::Process::Errors qw(has_error report_error);
use QBTL::DB;
my $root = tempdir( CLEANUP => 1 );
local $QBTL::Process::Errors::ROOT = $root;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
my $primary = "$root/logs/errors.log";
my $dev = "$root/DEV/errors.log";
sub contents ( $path ) {
  open my $fh, '<:raw', $path or die $!;
  local $/;
  return scalar <$fh>;
}
my $specific = report_error( message => 'missing info dictionary' );
is $specific->{dispatch}, 'specific', 'specific dispatch';
is $specific->{action}, 'problem_torrent', 'preserve handler action';
ok !-e $dev, 'no diagnostics for specific success';
my $generic = report_error( message => 'fault at test.pm line 27.', path => '/example',
    operation => 'ADD', batch => 3, task => 87, operation_status => 'unconfirmed' );
is $generic->{dispatch}, 'generic', 'unclassified dispatch';
is $generic->{handler_status}, 'completed', 'fallback completed';
isnt $specific->{event_id}, $generic->{event_id}, 'distinct ids';
my $first = JSON::PP->new->utf8->decode( contents($dev) );
is $first->{event_id}, $generic->{event_id}, 'shared id';
is $first->{context}{task}, 87, 'queue identity';
is $first->{context}{operation_status}, 'unconfirmed', 'operation status independent';
ok @{ $first->{stack} }, 'call stack';
is $first->{line}, 27, 'source line';
is ( (stat $dev)[2] & 0777, 0600, 'private diagnostic log' );
{
  no warnings 'redefine';
  local *QBTL::Process::Errors::_handler_problem_torrent = sub {
    like contents($primary), qr/bdecode failed/, 'occurrence persisted before dispatch';
    die "broken handler password=dontLogThis\n";
  };
  my $fallback = report_error( message => 'bdecode failed: sample' );
  is $fallback->{dispatch}, 'generic', 'specific failure falls back';
  like $fallback->{failed_handler}, qr/problem_torrent/, 'failed handler named';
  like contents($dev), qr/\Q$fallback->{event_id}\E/, 'same id on fallback';
}
for my $msg ( 'Authorization: Bearer dontLogThis', 'Cookie: SID=dontLogThis',
              'https://user:dontLogThis@tracker/dontLogThis/announce',
              'udp://tracker/dontLogThis', 'passkey=dontLogThis', 'token: dontLogThis' ) {
  report_error( message => $msg, password => 'dontLogThis', body => 'dontLogThis' );
}
for my $file ( $primary, $dev ) {
  unlike contents($file), qr/dontLogThis/, 'credentials filtered';
}
{
  no warnings 'redefine';
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  local *QBTL::Process::Diagnostics::diagnose = sub { report_error( message => 'recursion' ) };
  my $e = report_error( message => 'original failure' );
  is $e->{handler_status}, 'failed', 'failed diagnostic recorded';
  is scalar @warnings, 1, 'one fallback warning';
  like $warnings[0], qr/original failure/, 'original failure preserved';
}
{
  package BrokenRollback;
  sub begin_work { 1 }
  sub rollback { die "secondary failure\n" }
}
my $dbh = bless { AutoCommit => 1 }, 'BrokenRollback';
eval { QBTL::DB->_in_transaction( $dbh, sub { die "primary failure\n" } ) };
is $@, "primary failure\n", 'preserve primary after rollback failure';
like contents($dev), qr/secondary failure/, 'rollback failure recorded';
like contents($dev), qr/primary failure/, 'rollback context';
my %ids;
for my $line ( split /\n/, contents($primary) ) {
  my $e = JSON::PP->new->decode( $line );
  push @{ $ids{$e->{event_id}} }, $e->{format};
}
for my $id ( keys %ids ) {
  is_deeply $ids{$id}, [qw(qbtl.error.v1 qbtl.handler.v1)], 'one result per occurrence';
}
done_testing;
