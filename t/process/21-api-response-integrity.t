use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../../lib";
use QBTL::DB;
use QBTL::Process::QBT;

{
  package Fixture::API;
  use parent 'QBTL::QBT::API';
  sub execute_request ($self,$request) {
    my $endpoint = $request->{endpoint};
    die "Unexpected request $endpoint" unless exists $self->{bodies}{$endpoint};
    return {ok=>1,code=>200,body=>$self->{bodies}{$endpoint}};
  }
}

my $root = tempdir(CLEANUP=>1);
local $QBTL::Process::Errors::ROOT = $root;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
my $db = QBTL::DB->new(db_path=>"$root/qbtl.db",migration_dir=>"$FindBin::Bin/../../share/migrations");
my $dbh = $db->connect->{dbh};
$db->migrate($dbh);
my $id = 'a' x 40;
my $api = bless {bodies=>{
  torrents_info=>qq([{"hash":"$id","private":0,"name":"fixture"}]),
  torrents_files=>'[{"index":0,"name":"payload","size":42}]',
  torrents_properties=>'{"comment":"retained"}',
  torrents_trackers=>'[{"url":"udp://example.invalid"}]',
  app_preferences=>'{}',log_main=>'[]',
}},'Fixture::API';
my $client = QBTL::Process::QBT->new(api=>$api);
my $time = 100;
sub refresh (%more) {
  return $client->refresh_API_torrents_metadata(db=>$db,dbh=>$dbh,fetched_on=>++$time,%more);
}
sub snapshot ($method) {
  return [map { $dbh->selectall_arrayref("SELECT * FROM API_torrents_$method$_") } ('','_index')];
}
ok refresh()->{ok},'seed all four endpoints';
for my $method (qw(info files properties trackers)) {
  my $key = "torrents_$method";
  my $before = snapshot($method);
  is scalar @{$before->[1]},1,"$method seeded index";
  for my $bad ('{"secret":"NEVER_LOG_THIS"', '', 'null', 'false', $method eq 'properties' ? '[]' : '{}') {
    local $api->{bodies}{$key} = $bad;
    my $r = refresh();
    ok !$r->{ok} && $r->{preserved_existing},"$method rejects malformed or wrong type";
    like $r->{problems}[0]{error},qr/invalid response/,'decode failure distinct from transport failure';
    is_deeply snapshot($method),$before,"$method retains raw payload, index and timestamps";
    if ($method eq 'files') {
      is $dbh->selectrow_array('SELECT fetched_on FROM API_torrents_properties'),$time,'valid sibling refresh continues';
    }
  }
}
{
  local $api->{bodies}{torrents_info} = 'not JSON';
  is $client->live_inventory,undef,'invalid inventory never proves absence';
}
{
  local $api->{bodies}{torrents_info} = '[]';
  my $before = snapshot('info');
  is_deeply $client->live_inventory,{},'valid empty live inventory';
  my $r = refresh();
  ok $r->{ok} && !$r->{info_stored},'empty full refresh succeeds';
  is_deeply snapshot('info'),$before,'empty inventory does not erase history';
  local $SIG{__WARN__} = sub {};
  ok !refresh(info_params=>{hashes=>$id})->{ok},'empty targeted refresh cannot confirm ADD';
}
for my $method (qw(files trackers properties)) {
  my $empty = $method eq 'properties' ? '{}' : '[]';
  local $api->{bodies}{"torrents_$method"} = $empty;
  ok refresh()->{ok},"$method allows valid empty payload";
  is $dbh->selectrow_array("SELECT payload_json FROM API_torrents_$method"),$empty,'stored exact empty shape';
  if ($method eq 'properties') {
    is $dbh->selectrow_array('SELECT comment FROM API_torrents_properties_index'),undef,'old comment cleared';
  } else {
    is $dbh->selectrow_array("SELECT count(*) FROM API_torrents_${method}_index"),0,'stale index rows cleared';
  }
}
ok $client->preferences->{ok},'empty preferences valid';
ok $client->log_main->{ok},'empty log valid';
$api->{bodies}{app_preferences} = '[';
$api->{bodies}{log_main} = '{}';
ok !$client->preferences->{ok},'broken preferences fail';
ok !$client->log_main->{ok},'wrong log type fails';
for my $dir (qw(logs DEV)) {
  open my $fh,'<',"$root/$dir/errors.log" or die $!;
  my $text = join '',<$fh>;
  like $text,qr/Invalid qBittorrent response/,"$dir records validation failure";
  unlike $text,qr/NEVER_LOG_THIS/,"$dir excludes response body";
}
done_testing;
