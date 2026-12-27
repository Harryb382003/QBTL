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
  sub post ($self,$url,@args) {
    require HTTP::Request::Common;
    my $req = HTTP::Request::Common::POST($url,@args);
    push @{$self->{posts}},$req;
    $self->{rows} = $self->{after};
    return HTTP::Response->new(200,'OK',[],'Fails.');
  }
}

my $tmp = tempdir(CLEANUP=>1);
my $root = "$tmp/QBTL";
my $src = "$tmp/source";
make_path($root,$src);
local $ENV{QBTL_LOG_DIR} = "$root/logs";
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
$ua->{after}=[{%$missing,total_size=>42,name=>'Sample'}];

$ua->{rows}=[];
is $app->run_cli(qw(queue add task 1)),1,'unloaded repair blocked';
$ua->{rows}=[$missing];
is $app->run_cli(qw(queue add task 1)),0,'one repair';
is $q->add_tasks(1)->[0]{status},'completed','recorded';
is $q->add_batches->[0]{completed},1,'batch reflects completion';
is $db->qbt_info_by_hash($dbh,$hash)->{total_size},42,'fresh SQL';
is $app->run_cli(qw(queue add task 1)),1,'repeat blocked';
is scalar @{$ua->{posts}},1,'one POST';
like $ua->{posts}[0]->content,qr/Example|Sample/,'torrent bytes sent';
like $ua->{posts}[0]->content,qr{/existing},'preserve path';
like $ua->{posts}[0]->uri->path,qr{/torrents/add$},'ADD endpoint';
$ua->{rows}=[];
$ua->{after}=[];
is $app->run_cli('qbt','add',$path),0,'new ADD';
is $app->run_cli(qw(queue add batch 1)),0,'completed batch skipped';
is scalar @{$ua->{posts}},1,'no repeats or out-of-batch uploads';
is $q->create_add_batch(2),2,'second batch';
is $app->run_cli(qw(queue add batch 2)),1,'unconfirmed';
is $app->run_cli(qw(queue add batch 2)),1,'unconfirmed skipped and reported';
is $q->add_tasks(2)->[0]{status},'unconfirmed','held for review';
is $app->run_cli(qw(queue add task 2)),1,'repeat unconfirmed blocked';
is scalar @{$ua->{posts}},2,'read retries never resubmit';
open my $events, '<:raw', "$root/logs/errors.log" or die $!;
my @submission = grep { ( $_->{context}{operation} // '' ) eq 'ADD submission' }
                 map { JSON::PP::decode_json($_) } <$events>;
is scalar @submission, 2, 'one outcome per actual submission';
is $submission[0]{context}{operation_status}, 'completed', 'confirmed despite rejection';
is $submission[0]{dispatch}, 'specific', 'verified recovery handled';
is $submission[1]{context}{operation_status}, 'unconfirmed', 'unconfirmed visible';
is $submission[1]{dispatch}, 'generic', 'unconfirmed diagnostic';
is $submission[1]{context}{batch}, 2, 'batch context';
is $submission[1]{context}{task}, 2, 'task context';
done_testing;
