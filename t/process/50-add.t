use v5.40;
use common::sense;
use feature qw( signatures );
use Test2::V0;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use HTTP::Response;
use JSON::PP;
use Bencode qw(bencode);
use lib 'lib';
use QBTL::App;

{
  package Local::ReadOnly;
  sub get ($self,$uri) {
    push @{$self->{calls}},"$uri";
    my $body = $uri->path =~ m{/info$} ? $self->{rows}
             : $uri->path =~ m{/properties$} ? {} : [];
    return HTTP::Response->new(200,'OK',['Content-Type'=>'application/json'],JSON::PP::encode_json($body));
  }
  sub post ($self,@args) { die "unexpected POST" }
}

my $tmp = tempdir(CLEANUP=>1);
my $root = "$tmp/QBTL";
my $src = "$tmp/source";
local $QBTL::Process::Errors::ROOT = $root;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
make_path($root,$src);
my $path = "$src/Example.torrent";
sub write_file ($file,$body) {
  open my $fh,'>:raw',$file or die $!;
  print $fh $body;
  close $fh or die $!;
}
write_file("$root/.qbtlrc","[installation]\nroot = $root\n[local]\nsearch_tool = find\n");
write_file($path,bencode({info=>{ name=>'Sample',length=>42,'piece length'=>1024,pieces=>'x' x 20 }}));
my $hash = QBTL::Local::Parser->new->parse_file($path)->{hash};
my $missing = {hash=>$hash,save_path=>'/existing',total_size=>-1,name=>$hash,private=>1};
my $ua = bless {rows=>[$missing]},'Local::ReadOnly';
my $app = QBTL::App->new(config=>QBTL::Config->new(home=>$tmp),qbt_ua=>$ua);
my $scan = $app->local->scan(path=>$src,options=>{restoration=>1});
my $batch = $scan->{plan}{batch_id};
ok $batch,'persistent restoration batch';
my $q = QBTL::DB::Execution->new($root);
my $db = QBTL::DB->new(db_path=>"$root/qbtl.db");
my $dbh = $db->connect->{dbh};
my $api = QBTL::QBT::API->new(ua=>$ua);
my $process = QBTL::Process::QBT->new(api=>$api,search_tool=>'find');
$dbh->do('UPDATE LOC_torrents SET fingerprint=NULL');
ok $db->best_local_torrent_file_for_hash($dbh,$hash),'legacy scan without fingerprint revalidated';
is $api->execute_request($api->torrents_add_file($path))->{status},'submission_disabled','upload blocked';
is $api->execute_request($api->torrents_add)->{status},'submission_disabled','URL add blocked';
my $requests = scalar @{$ua->{calls}};
isnt $app->run_cli('qbt','add',uc $hash),0,'reject uppercase';
is scalar @{$ua->{calls}},$requests,'no client request after rejection';
is $app->run_cli('qbt','add'," \t$hash\r\n"),0,'queue padded CLI hash';
like $ua->{calls}[-1],qr/info\?hashes=$hash$/,'single hash request';
is $app->run_cli('qbt','add',$path),0,'queue by path';
is $app->run_cli('queue','add','from-batch',$batch),0,'import restoration batch';
is scalar @{$q->add_tasks},1,'one task per hash';
is $q->add_tasks->[0]{purpose},'repair','live -1';
is $q->add_tasks->[0]{save_path},'/existing','repair preserves save path';
my $before = $q->add_tasks;
is $app->run_cli(qw(queue add task 1 --dry-run)),0,'preview ready repair';
is $app->run_cli(qw(queue add batch 1 --dry-run)),0,'preview batch';

ok dies { $app->run_cli(qw(queue add batch 999)) },'unknown batch rejected';
is $q->add_tasks,$before,'preview preserves records';
my $offline = QBTL::DB::Execution->preview_add($root,'task',1,sub {undef});
is $offline->[0]{preview},'deferred','offline preview';
is $q->check_add(1,undef)->{status},'deferred','offline';
is $app->run_cli('queue','add','check',1),0,'live check';
is $q->add_tasks->[0]{status},'pending','eligible';
is $q->check_add(1,{})->{status},'stale','never turn repair into new download';
$ua->{rows}=[];
is $app->run_cli('qbt','add',$path),0,'new torrent';
is $q->add_tasks->[1]{purpose},'new','new purpose recorded';
is $app->run_cli('queue','add','cancel',2),0,'cancel task';
is $q->check_add(2,{})->{status},'cancelled','cannot reactivate cancelled work';
my $other = 'f' x 40;
$db->S_API_torrents_info($dbh,[$missing,{hash=>$other,name=>'Other'}]);
my %args = (db=>$db,dbh=>$dbh,hash=>$hash,context=>{
  action_result=>{ok=>0,result=>{body=>'Fails.'}},log_entries=>[{message=>'duplicate torrent'}]});
$ua->{rows}=[$missing];
ok !$process->reconcile_add(%args)->{confirmed},'duplicate log alone insufficient';
$ua->{rows}=[{%$missing,name=>'Sample',total_size=>42}];
my $result=$process->reconcile_add(%args);
ok $result->{ok},'confirmed despite merge failure' or diag $result;
is $db->qbt_info_by_hash($dbh,$hash)->{total_size},42,'repaired size saved';
is $db->qbt_info_by_hash($dbh,$hash)->{qbt_last},'ADD','operation recorded';
is $app->run_cli('qbt','add',$hash),0,'healthy torrent skipped';
is scalar @{$q->add_tasks},2,'no extra task';
$ua->{rows}=[{hash=>$other,name=>'Wrong'}];
ok !$process->reconcile_add(%args)->{confirmed},'ignore mismatched response';
is $db->qbt_info_by_hash($dbh,$other)->{name},'Other','unrelated record untouched';
$ua->{rows}=[];
ok !$process->reconcile_add(%args)->{confirmed},'empty response cannot confirm cached success';
my $import = $q->queue_repairs($batch,undef);
is $import->[0]{status},'deferred','offline batch retained';
is $q->check_add(3,{$hash=>{total_size=>42}})->{status},'stale','recovered before ADD';
write_file($path,'bad');
ok !$process->add(db=>$db,dbh=>$dbh,queue=>$q,input=>$path)->{ok},'changed source rejected';
is $q->add_tasks(1)->[0]{add_batch_id},1,'import grouped existing ADD';
is $q->add_tasks(3)->[0]{add_batch_id},2,'second import in separate ADD batch';
is $q->add_tasks(3)->[0]{batch_id},$batch,'relocation origin retained';
for my $n (4..6) {
  $q->{dbh}->do(q{INSERT INTO add_queue(hash,source_path,fingerprint,purpose,created_on,checked_on,status)
    VALUES (?,?,?,'repair',1,1,'pending')},undef,"hash$n",$path,'old');
}
ok dies { $q->create_add_batch(4,1) },'reject regrouping';
is $q->add_tasks(4)->[0]{add_batch_id},undef,'failed group rolled back';
is $app->run_cli(qw(queue add batch create 4 5)),0,'group tasks';
is $app->run_cli(qw(queue add batch list)),0,'list groups';
is $app->run_cli(qw(queue add batch show 3)),0,'show group';
is $q->add_batches->[2]{pending},2,'pending count';
$q->cancel_add(4);
is $q->cancel_add_batch(3),1,'cancel only active members';
is $q->add_batches->[2]{cancelled},2,'aggregate cancellations';
is $q->add_tasks(6)->[0]{status},'pending','unrelated task unchanged';
is $q->check_add_batch(3,{})->[0]{status},'cancelled','batch check respects cancellation';
is $app->run_cli(qw(queue add batch 3 --dry-run)),1,'cancelled tasks skipped';
done_testing;
