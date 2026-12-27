use v5.40;
use common::sense;
use feature qw(signatures);
use Test2::V0;
use File::Temp qw(tempdir);
use lib 'lib';
use QBTL::App;
my $root=tempdir(CLEANUP=>1);
my $map={'/System/Volumes/Data'=>{name=>'Local',uuid=>'LOCAL'},
  '/Volumes/A'=>{name=>'Disk A',uuid=>'A'},'/Volumes/B'=>{name=>'Disk B',uuid=>'B'}};
no warnings 'redefine';
local *QBTL::DB::Volumes::snapshot=sub {return $map};
my $q=QBTL::DB::Execution->new($root,2);
my $db=$q->{dbh};
my $pid=$q->_plan_id(time,'test');
$db->do('UPDATE execution_plans SET batch_size=4');
$db->do("INSERT INTO execution_batches(created_on,description,status,plan_id,category,batch_number) VALUES (1,'test','pending',?,'duplicates',1)",undef,$pid);
for my $id (1..4) {
  my $row=$db->do(q{INSERT INTO execution_queue(batch_id,action,source_path,destination_path,
    keeper_path,md5,size,mtime,device,fingerprint,reason,status,task_number)
    VALUES(1,'duplicates',?,?,?,'abc',1,1,'disk','fp','test','pending',?)},
    undef,"$root/$id.torrent","$root/queued_for_deletion/$id.torrent",
    $id==4 ? "$root/keeper" : "/Volumes/A/$id.torrent",$id);
}
$db->do(q{INSERT INTO add_queue(hash,source_path,fingerprint,purpose,created_on,checked_on,status,save_path)
VALUES ('fake','/local','fp','repair',0,0,'pending','/Volumes/B/path')});
$q->create_add_batch(1);
QBTL::DB::Volumes::sync($q,$map);
$db->do("UPDATE volume_dependencies SET mount='/Volumes/B',uuid='B' WHERE kind='move' AND task=1 AND role='destination_path'");
delete $map->{'/Volumes/A'};
# Simulate an outage after one committed move in a legacy mixed batch.
$db->do("UPDATE execution_queue SET status='completed' WHERE id=3");
local $ENV{QBTL_LOG_DIR}="$root/elsewhere";
$db->do(q{CREATE TEMP TRIGGER reject_hold BEFORE INSERT ON volume_outages
  BEGIN SELECT RAISE(ABORT,'simulated outage failure'); END});
$db->begin_work;
ok dies { QBTL::DB::Volumes::sync($q,$map) },'reject nested pass';
$db->rollback;
like dies { QBTL::DB::Volumes::sync($q,$map) },qr/simulated outage failure/,'failure propagated';
is $db->selectrow_array('SELECT count(*) FROM volume_outages'),0,'rollback';
sub read_log () {
  open my $in,'<:raw',"$root/logs/errors.log" or die $!;
  local $/;
  return <$in>;
}
like read_log(),qr/VOLUME_OFFLINE phase=sync volume=Disk A uuid=A.*simulated outage failure/,'persistent context';
{
  my @warnings;
  local $SIG{__WARN__}=sub {push @warnings,@_};
  local $q->{root}="$root/unavailable/missing";
  like dies { QBTL::DB::Volumes::sync($q,$map) },qr/simulated outage failure/,'preserve error';
  like join('',@warnings),qr/Unable to record volume error/,'warn if logging fails';
}
$db->do('DROP TRIGGER reject_hold');
QBTL::DB::Volumes::sync($q,$map);
is $db->selectrow_array("SELECT type FROM sqlite_master WHERE name='volume_offline'"),'view','logical queue';
is $db->selectcol_arrayref('SELECT number FROM volume_offline ORDER BY number'),[1,2],'unfinished tasks only';
is $db->selectrow_array('SELECT count(*) FROM volume_holds'),0,'no physical transfers';
is $q->plans(1)->[0]{pending},1,'online member still available';
is $q->plans(1)->[0]{completed},1,'progress preserved';
is $q->plans(1)->[0]{held},2,'held in original plan';
is scalar @{$q->rows(1)},4,'original batch intact';
delete $map->{'/Volumes/B'};
QBTL::DB::Volumes::sync($q,$map);
is $db->selectrow_array('SELECT count(*) FROM volume_offline'),4,'one row per blocker';
is $q->plans(1)->[0]{held},2,'no double count';
is $q->add_batches->[0]{held},1,'ADD held';
is $q->add_batches->[0]{pending},0,'ADD unavailable';
is $q->add_tasks(1)->[0]{status},'pending','ADD address intact';
my $cfg=QBTL::Config->new(home=>$root,installation_root=>$root);
my $app=QBTL::App->new(config=>$cfg);
is $app->run_cli(qw(queue volume_offline list)),0,'list';
is $app->run_cli('queue','volume_offline','Disk A','batch',1),0,'by name';
ok dies {$app->run_cli('queue','volume_offline','Disk A','execute',1)},'execution rejected';
$map->{'/Volumes/A'}={uuid=>'A',name=>'Disk A'};
QBTL::DB::Volumes::sync($q,$map);
ok QBTL::DB::Volumes::blocked($q,'move',$q->rows(1)->[1]),'return does not release';
$map->{'/Volumes/A'}={uuid=>'NEW',name=>'Disk A'};
$map->{'/Volumes/renamed'}={uuid=>'A',name=>'Renamed'};
QBTL::DB::Volumes::sync($q,$map);
is $db->selectrow_array("select name from volume_registry where uuid='A'"),'Renamed','name follows UUID';
is $db->selectrow_array("select count(*) from volume_dependencies where uuid='NEW'"),0,'replacement cannot inherit';
my $file="$root/.qbtlrc";
open my $out,'>:raw',$file or die $!;
print $out "[execution]\nmax_batch_size = 19\n# my note\n";
close $out;
sub contents () {open my $in,'<:raw',$file or die $!; local $/; return <$in>}
QBTL::DB::Volumes::sync($q,$map);
my $first=contents();
like $first,qr/Volume: Renamed\n# UUID: A\n# Last known mount point: \/Volumes\/renamed/,'renamed mount';
like $first,qr/Volume: Disk B\n# UUID: B\n# Last known mount point: \/Volumes\/B/,'offline volume retained';
QBTL::DB::Volumes::sync($q,$map);
is contents(),$first,'idempotent block';
$map->{'/Volumes/renamed'}{name}="New\n[injected]";
QBTL::DB::Volumes::sync($q,$map);
like contents(),qr/^# Volume: New \[injected\]/m,'comment injection prevented';
like contents(),qr/^# my note$/m,'preserve user notes';
is scalar(()=contents()=~/BEGIN QBTL/g),1,'replace only managed block';
$db->do("INSERT INTO retired_numbers VALUES ('duplicates',11) ON CONFLICT(category) DO UPDATE SET last=11");
$db->do("INSERT INTO execution_batches(created_on,description,status) VALUES(2,'followup','pending')");
$db->do("INSERT INTO execution_queue(batch_id,action,source_path,destination_path,md5,size,mtime,device,fingerprint,reason,status) VALUES(2,'duplicates','/other','/else','x',1,1,1,'f','test','pending')");
$q->_split(2);
is $q->rows(2)->[0]{task_number},12,'number allocation skips retired IDs';
is $q->rows(2)->[0]{batch_number},2,'batch sequence preserved';
$db->do("INSERT INTO execution_batches(created_on,description,status) VALUES(3,'mixed','pending')");
for my $i (1..6) {
  my $path=$i%2 ? '/Volumes/renamed' : '/local';
  $db->do(q{INSERT INTO execution_queue(batch_id,action,source_path,destination_path,keeper_path,md5,size,mtime,device,fingerprint,reason,status)
    VALUES(3,'duplicates',?,?,?,'x',1,1,1,'f','test','pending')},undef,"/src/$i","/dst/$i","$path/$i");
  $db->do(q{INSERT INTO add_queue(hash,source_path,fingerprint,purpose,created_on,checked_on,status,save_path)
    VALUES (?,?,'fp','repair',0,0,'pending',?)},undef,"h$i","/local/$i","$path/$i");
}
$q->_split(3);
is $db->selectcol_arrayref("SELECT count(*) FROM execution_queue WHERE batch_id>=3 GROUP BY batch_id"),[2,1,2,1],'cap per keeper set';
is $db->selectrow_array("SELECT count(*) FROM (SELECT batch_id FROM execution_queue WHERE batch_id>=3 GROUP BY batch_id HAVING count(distinct keeper_path LIKE '/local/%')>1)"),0,'no mixed keeper volumes';
is scalar @{$q->create_add_batches(2..7)},4,'ADD splits by save volume';
QBTL::DB::Volumes::sync($q,$map);
is $db->selectrow_array('SELECT count(*) FROM held_tasks'),3,'fresh work independent';
delete $map->{'/Volumes/renamed'};
QBTL::DB::Volumes::sync($q,$map);
is $db->selectrow_array('SELECT count(*) FROM held_tasks'),9,'all affected batches held';
done_testing;
