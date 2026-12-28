use v5.40;
use common::sense;
use feature qw( signatures );
use Test::More;
use File::Temp qw( tempdir );
use File::Path qw( make_path );
use lib 'lib';
use QBTL::App;

my $tmp = tempdir( CLEANUP => 1 );
my $root = "$tmp/QBTL";
my $src = "$tmp/src";
make_path( $src, $root, "$root/queued_for_deletion", "$root/queued_for_restoration" );
local $ENV{QBTL_LOG_DIR} = "$root/logs";
open my $config, '>', "$root/.qbtlrc" or die $!;
print {$config} "[installation]\nroot = $root\n[local]\nsearch_tool = find\n";
close $config;
my $app = QBTL::App->new( config => QBTL::Config->new( home => $tmp ) );
for my $n ( 1, 2 ) {
  open my $file, '>', "$src/$n.torrent" or die $!;
  print {$file} "unique$n";
  close $file;
}
# This scan fixture has no qBittorrent server. Exercise parser reporting
# without issuing network requests or generating transport events.
$app->local->{live_inventory} = sub { return {} };
# This test counts parser events only. Host disk permissions and the
# number of mounted drives must not change that count.
local *QBTL::DB::Volumes::snapshot = sub {
  return {'/System/Volumes/Data'=>{uuid=>'LOCAL',name=>'Fixture'}};
};
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };
{
  no warnings 'redefine';
  local *QBTL::Local::Parser::parse_file = sub {
    return { ok => 0, problem => 'unexpected fixture failure' };
  };
  $app->local->scan( path => $src, dry_run => 1 );
  ok !-e "$root/logs/errors.log", 'no dry run log';
  for my $run ( 1, 2 ) {
    my $result = $app->local->scan( path => $src );
    is $result->{error_summary}[0]{count}, 2, 'repeat count resets each scan';
  }
}
is scalar( grep { /unexpected fixture failure/ } @warnings ), 2, 'warn once per run';
my $result = $app->local->scan( path => $src );
is $result->{parse_problem_summary}[0]{error_code}, 1001, 'parser code reaches scan summary';
open my $in, '<', "$root/logs/errors.log" or die $!;
my @events = grep { /"format":"qbtl.error.v1"/ } <$in>;
is scalar @events, 6, 'both known and unclassified occurrences recorded';
done_testing;
