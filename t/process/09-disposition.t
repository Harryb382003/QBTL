use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use QBTL::App;

my $tmp = tempdir(CLEANUP=>1);
local $ENV{HOME} = $tmp;
my $root = "$tmp/QBTL";
my $src = "$tmp/src";
make_path($src,"$root/torrents");
local $ENV{QBTL_LOG_DIR} = "$root/logs";
open my $cfg,'>',"$root/.qbtlrc" or die $!;
print $cfg "[installation]\nroot = $root\n[local]\nsearch_tool = find\n";
close $cfg;
my $local = QBTL::App->new(config=>QBTL::Config->new(home=>$tmp))->local;
$local->{live_inventory} = sub { die 'unexpected client access' };
for my $name (qw(bad missing missing-2)) {
  open my $fh,'>',"$src/$name.torrent" or die $!;
  print $fh $name eq 'bad' ? 'broken' : 'd4:name3:fooe';
  close $fh;
}
sub plan (%args) {
  return $local->scan(path=>$src,options=>{problems=>1},%args)->{plan};
}
sub check_plan ($p) {
  is_deeply $p->{errors},[],'known failures classified';
  is_deeply [sort map { $_->{reason} } @{$p->{items}}],
    ['parse error 1001','parse error 1002','parse error 1002'],'both handlers and pre-culled copy';
  is scalar(grep {$_->{action} eq 'problems'} @{$p->{items}}),3,'only problem proposals';
}
check_plan(plan(dry_run=>1));
ok !-e "$root/logs/errors.log" && !-e "$root/audit.db",'no preview writes';
{
  no warnings 'redefine';
  local *QBTL::Process::Errors::_handler_problem_torrent = sub {
    return {action=>'problem_torrent',quarantinable=>0};
  };
  is scalar @{plan(dry_run=>1)->{items}},0,'handler veto overrides message';
}
is scalar @{plan(dry_run=>1,options=>{duplicates=>1})->{items}},0,'category filter';
check_plan(plan());
my $size = -s "$root/logs/errors.log";
ok $size,'real scan logs failures';
my $cached = plan(cached=>1,dry_run=>1);
check_plan($cached);
is scalar(grep {$_->{status} eq 'deferred'} @{$cached->{items}}),3,'cached proposals deferred';
is -s "$root/logs/errors.log",$size,'no repeat logging';
is scalar(@{[glob "$src/*.torrent"]}),3,'files remain in place';
done_testing;
