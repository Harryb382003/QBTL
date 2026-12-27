use v5.40;
use common::sense;
use feature qw(signatures);
use Test2::V0;
use File::Temp qw(tempdir);
use lib 'lib';
use QBTL::App;
my $root=tempdir(CLEANUP=>1);
local *QBTL::DB::Volumes::snapshot=sub { +{} };
my $q=QBTL::DB::Execution->new($root);
my $db=$q->{dbh};
$db->do("INSERT INTO volume_registry VALUES ('A','Disk A','/Volumes/A')");
$db->do('CREATE TABLE old_holds(kind,task,uuid,batch,number,created)');
for my $n (1..3) {
  $db->do(q{INSERT INTO add_queue(id,hash,source_path,fingerprint,purpose,created_on,checked_on,status)
    VALUES(?,?,?,'fp','repair',0,0,'transferred')},undef,$n,"hash$n","/src/$n");
  $db->do("INSERT INTO old_holds VALUES ('add',?,'A',1,?,1)",undef,$n,$n);
}
$db->do(q{CREATE TEMP TRIGGER reject_second BEFORE DELETE ON add_queue WHEN OLD.id=2
  BEGIN SELECT RAISE(ABORT,'migration fault'); END});
ok dies {QBTL::DB::Volumes::schema($db,$root)},'migration error reported';
is $db->selectcol_arrayref('SELECT number FROM volume_holds ORDER BY number'),[1,3],'independent upgrades';
is $db->selectcol_arrayref('SELECT task FROM old_holds'),[2],'failed original retained';
$db->do('DROP TRIGGER reject_second');
QBTL::DB::Volumes::schema($db,$root);
is $db->selectcol_arrayref('SELECT number FROM volume_holds ORDER BY number'),[1,2,3],'resumed without duplicates';
is $db->selectrow_array('SELECT count(*) FROM add_queue'),0,'no remaining original rows';
done_testing;
