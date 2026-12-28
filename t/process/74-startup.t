use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(decode_json);
use QBTL::App;

my $home = tempdir(CLEANUP=>1);
local $ENV{HOME} = $home;
my $root = "$home/QBTL";
my $path = "$root/.qbtlrc";
my $log = "$root/logs/errors.log";
local $ENV{QBTL_LOG_DIR} = "$root/logs";
sub contents ($file) {
  open my $fh,'<',$file or die $!;
  local $/;
  return scalar <$fh>;
}
sub put ($file,$bytes) {
  open my $fh,'>',$file or die $!;
  print {$fh} $bytes or die $!;
  close $fh or die $!;
}
my $count = 0;
sub event ($condition) {
  my @lines = grep { decode_json($_)->{format} eq "qbtl.error.v1" } split /\n/, contents($log);
  is scalar @lines, ++$count, 'one event per failure';
  my $row = decode_json($lines[-1]);
  is $row->{condition},$condition,'condition';
  is $row->{dispatch},'specific','operational handler';
}

my $app = QBTL::App->new(setup_interactive=>0);
is $app->{config}->installation_root,$root,'isolated installation';
my $installer = $app->_installer;
open my $out,'>',\my $text or die $!;
$installer->{out} = $out;
$app->{renderer}{out} = $out;
local *QBTL::Install::Setup::_detect_local_search_tool = sub { +{ok=>1,search_tool=>'find'} };
local *QBTL::DB::Volumes::snapshot = sub { +{'/System/Volumes/Data'=>{uuid=>'LOCAL',name=>'Fixture'}} };
my $backup = "$home/test folder/BT_backup";
make_path($backup);
ok $app->setup->{ok},'fresh setup with real discovery and migrations';
ok -s "$root/qbtl.db" && -d "$root/queued_for_deletion" && -d "$root/queued_for_restoration",'installed database and queues';
like contents($path),qr/bt_backup\s*=\s*\$home\/test folder\/BT_backup/,'persisted backup location';
ok $app->setup->{ok},'repeat setup';
my $calls = 0;
local *QBTL::App::qbt = sub { bless {},'Fixture' };
local *QBTL::App::local = sub { bless {},'Fixture' };
sub Fixture::preferences { ++$calls; return {ok=>1}; }
sub Fixture::refresh_API_torrents_metadata { return {ok=>1}; }
sub Fixture::scan { return {ok=>1}; }
ok $app->init->{ok},'initialize SQLite with isolated client and scan';
is $calls,1,'only one preferences request';
ok !-s $log,'no errors on success';

my $db = "$root/qbtl.db";
mkdir "$db-shm" or die $!;
is $app->init->{status},'db_reset_failed','invalid reset target';
ok -s $db,'main database preserved on invalid sidecar';
event('initialization_failed');
rmdir "$db-shm" or die $!;
{
  local *QBTL::DB::migrate = sub { die "migration unavailable\n" };
  like $app->init->{failure},qr/migration unavailable/,'migration exception';
  event('initialization_failed');
}
{
  local *QBTL::Install::Setup::ensure_queue_dirs = sub { die "queue inaccessible\n" };
  is $app->run_cli('setup'),1,'setup failure exits nonzero';
  like $text,qr/queue inaccessible/,'CLI provides reason';
  event('installation_failed');
}
{
  local $ENV{PATH} = $home;
  ok !$app->install->{ok},'failed discovery stops installation';
  event('installation_failed');
}
{
  local *QBTL::Install::Setup::_detect_local_search_tool = sub {
    return {ok=>0,status=>'no_local_search_tool',problems=>['No local search tool found']};
  };
  is $app->install->{status},'no_local_search_tool','missing tools stop installation';
  event('installation_failed');
}
my $before = contents($path);
{
  local *QBTL::Install::Setup::write_installation_config = sub {
    return {ok=>0,status=>'config_write_failed',problems=>['write failed']};
  };
  local *QBTL::DB::connect = sub { die "unexpected database access\n" };
  is $app->install->{status},'config_write_failed','failed writer stops before database creation';
  event('installation_failed');
}
{
  local *QBTL::Install::Setup::write_config = sub { die "secret-text\n" };
  ok !$app->install->{ok},'serialization failure';
  is contents($path),$before,'old configuration survives';
  event('configuration');
}
rmdir $backup or die $!;
is $app->install->{status},'bt_backup_not_found','clean discovery with no match';
event('installation_failed');
put($path,"[execution]\nmax_batch_size = 48\n");
my $cfg = QBTL::Config->new;
is $cfg->max_batch_size,48,'loaded valid setting';
is $cfg->db_path,$db,'partial configuration retains default root';
for my $bad ("[execution]\nmax_batch_size = 0\n","[bad secret-text\n") {
  put($path,$bad);
  eval { QBTL::Config->new };
  my $error = $@;
  ok $error,'rejected invalid configuration';
  QBTL::Process::Errors::report_fatal($error);
  event('configuration');
}
rename $path,"$root/bad" or die $!;
mkdir $path or die $!;
eval { QBTL::Config->new };
like $@, qr/Cannot read configuration/,'non-file rejected';
event('configuration');
unlike contents($log),qr/secret-text/,'no raw settings in logs';
done_testing;
