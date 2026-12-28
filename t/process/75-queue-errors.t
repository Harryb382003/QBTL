use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use Bencode qw(bencode);
use QBTL::App;

my $home = tempdir(CLEANUP=>1);
my $root = "$home/QBTL";
local $ENV{HOME} = $home;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
local $QBTL::Process::Errors::ROOT = $root;
local *QBTL::DB::Volumes::snapshot = sub { +{'/System/Volumes/Data'=>{uuid=>'LOCAL',name=>'Fixture'}} };
mkdir $root or die $!;
my $app = QBTL::App->new;
my $q = QBTL::DB::Execution->new($root);
my $audit = $q->{dbh};
my $log = "$root/logs/errors.log";
my $count = 0;
sub failure ($condition) {
  open my $fh,'<',$log or die $!;
  my @rows = grep { $_->{format} eq 'qbtl.error.v1' } map { decode_json($_) } <$fh>;
  is scalar @rows, ++$count, 'one new error';
  my $row = $rows[-1];
  is $row->{condition}, $condition, 'classification';
  is $row->{dispatch}, defined $condition ? 'specific' : 'generic', 'handler route';
  return $row;
}
sub attempt (@args) {
  eval { $app->run_cli(@args) };
  my $error = $@;
  if ($error) { QBTL::Process::Errors::report_fatal($error); }
  return $error;
}
my $posts = 0;
my $client = bless {},'Fixture::Client';
local *QBTL::App::_inventory_client = sub { $client };
sub Fixture::Client::live_inventory { return {}; }
sub Fixture::Client::api { return $client; }
sub Fixture::Client::submit_one_file { ++$posts; return {ok=>1,code=>200}; }
sub Fixture::Client::reconcile_add { return {ok=>1,confirmed=>1}; }
for my $id (1..4) {
  my $path = "$root/$id.torrent";
  open my $fh,'>',$path or die $!;
  print {$fh} bencode({info=>{name=>"Sample$id",length=>42,'piece length'=>1024,pieces=>'x' x 20}});
  close $fh or die $!;
  my $hash = QBTL::Local::Parser->new->parse_file($path)->{hash};
  my $row = {hash=>$hash,path=>$path,fingerprint=>QBTL::Process::Plan::fingerprint($path)};
  is $q->enqueue_add($row,{},'new')->{id},$id,"queued $id";
}
is $app->run_cli(qw(queue add batch create 1)),0,'group task';
is $app->run_cli(qw(queue add batch 1)),0,'execute batch';
is $q->add_tasks(1)->[0]{status},'completed','completion durable';
is $posts,1,'single submission';
is $app->run_cli(qw(queue add cancel 2)),0,'cancel';
like attempt(qw(queue add show 999)),qr/Unknown ADD task/,'unknown ID is usage';
like attempt(qw(queue add task 999 --dry-run)),qr/Unknown ADD task/,'preview rejected';
ok !-s $log,'success, preview and usage are quiet';
like attempt(qw(queue add cancel 2)),qr/No active ADD/,'second cancel rejected';
failure('queue_failed');
my $plans = $audit->selectrow_array('SELECT count(*) FROM execution_plans');
like attempt(qw(queue add batch create 3 1)),qr/inactive or already grouped/,'failed batch creation';
is $audit->selectrow_array('SELECT count(*) FROM execution_plans'),$plans,'plan rolled back';
ok !defined $q->add_tasks(3)->[0]{add_batch_id},'no partial grouping';
failure('queue_failed');
is $app->run_cli('qbt','add',"$root/missing.torrent"),1,'unreadable target';
is failure('add_rejected')->{path},"$root/missing.torrent",'failed path retained';
{
  local *Fixture::Client::live_inventory = sub { +{('c' x 40)=>{total_size=>1}} };
  is $app->run_cli(qw(queue add task 3)),1,'mismatched response';
  is failure('add_rejected')->{context}{task},3,'task context';
}
$audit->do(q{CREATE TRIGGER block_claim BEFORE UPDATE OF status ON add_queue
  WHEN NEW.status='running' BEGIN SELECT RAISE(ABORT,'claim denied'); END});
like attempt(qw(queue add task 3)),qr/claim denied/,'database failure before POST';
is $posts,1,'failed claim prevents submission';
is $q->add_tasks(3)->[0]{status},'pending','claim rolled back';
failure(undef);
$audit->do('DROP TRIGGER block_claim');
$audit->do(q{CREATE TRIGGER lost_update BEFORE UPDATE OF status ON add_queue
  WHEN NEW.status='completed' BEGIN SELECT RAISE(IGNORE); END});
like attempt(qw(queue add task 3)),qr/outcome not recorded/,'zero affected rows after POST';
is $q->add_tasks(3)->[0]{status},'running','durable claim retained';
is failure('queue_failed')->{context}{operation_status},'review','requires review';
is $app->run_cli(qw(queue add task 3)),1,'cannot repeat';
is $posts,2,'no second POST';
my $prior = $q->add_tasks(3)->[0];
my $retry = $q->enqueue_add({%$prior,path=>$prior->{source_path}}, {}, 'new');
ok !$retry->{ok},'requeue refused while outcome unknown';
is failure('add_rejected')->{context}{task},3,'review points at original task';
$audit->do('DROP TRIGGER lost_update');
$audit->do(q{CREATE TRIGGER failed_write BEFORE UPDATE OF status ON add_queue
  WHEN NEW.status='completed' BEGIN SELECT RAISE(ABORT,'simulated write error'); END});
like attempt(qw(queue add task 4)),qr/simulated write error/,'final write exception retains cause';
is failure('queue_failed')->{context}{task},4,'failed result linked to task';
is $app->run_cli(qw(queue add task 4)),1,'failed write prevents repeat';
is $posts,3,'failed write never retries POST';
$audit->do('DROP TRIGGER failed_write');
is $app->run_cli(qw(queue duplicates list)),0,'list relocation batches';
{
  local *QBTL::DB::Execution::batches = sub { die "Queue busy: fixture\n" };
  like attempt(qw(queue duplicates list)),qr/Queue busy/,'non-ADD queue failure';
  is failure('queue_failed')->{context}{category},'duplicates','relocation category retained';
}
{
  local *QBTL::DB::Execution::add_batches = sub { die "unexpected queue fault\n" };
  like attempt(qw(queue add batch list)),qr/unexpected queue fault/,'unclassified exception preserved';
  my $event = failure(undef);
  open my $fh,'<',"$root/DEV/errors.log" or die $!;
  like join('',<$fh>),qr/\Q$event->{event_id}\E/,'diagnostic linked to main log';
}
done_testing;
