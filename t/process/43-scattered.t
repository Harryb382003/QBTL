use v5.40;
use common::sense;
use feature qw(signatures);
use Test2::V0;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Bencode qw(bencode);
use lib 'lib';
use QBTL::App;
use QBTL::DB::Direct;

my $home=tempdir(CLEANUP=>1);
my $root="$home/QBTL";
my $src="$home/disks";
my $a="$src/A/archive";
my $b="$src/B/downloads/mixed";
my $c="$src/C/watch";
make_path($root,$a,$b,$c,"$root/queued_for_deletion");
sub file ($path,$data) {
  open my $fh,'>:raw',$path or die $!;
  print $fh $data;
  close $fh or die $!;
}
file("$root/.qbtlrc","[installation]\nroot = $root\n[local]\nsearch_tool = find\n");
my $info={name=>'sample',length=>42,'piece length'=>1024,pieces=>'x' x 20};
my $bytes=bencode({info=>$info});
file($_,$bytes) for ("$a/example.torrent","$b/example-copy.torrent","$c/example-copy.torrent");
file("$c/variant.torrent",bencode({info=>$info,comment=>'distinct'}));
my $cfg=QBTL::Config->new(home=>$home,minimum_free_bytes=>10**18);
my $app=QBTL::App->new(config=>$cfg);
my $scan=$app->local->scan(path=>$src,options=>{duplicates=>1});
is $scan->{plan}{counts}{duplicates},2,'scattered exact copies only';
my $q=QBTL::DB::Execution->new($root);
my $rows=$q->rows($q->batch_key('duplicates',1));
my $space=QBTL::Process::Preflight->summarize(
  [map { +{%$_,device=>'remote'} } @$rows],{bytes=>0,percent=>2},
  sub { +{capacity=>100000,free=>3000} });
my ($volume)=values %{$space->{volumes}};
is $volume->{state},'insufficient','simulated cross-volume copy exceeds usable space';
is $volume->{required},8192,'round each remote transfer separately';
is(QBTL::DB::Execution->duplicate_relocation($cfg,'batch',1)->{ready},0,'reserve blocks ordinary relocation');
my $dir=QBTL::DB::Direct->review($cfg);
is(QBTL::DB::Direct->batch($cfg,$dir,1),0,'direct review works despite reserve');
rename "$src/A","$home/offline" or die $!;
ok dies {QBTL::DB::Direct->batch($cfg,$dir,1)},'offline keeper invalidates prior review';
my $blocked=QBTL::DB::Direct->review($cfg);
my $db=QBTL::DB::Direct::_open("$blocked/review.db");
is $db->selectrow_array('SELECT count(*) FROM candidates WHERE blocked IS NOT NULL'),2,'both copies blocked';
ok -f "$b/example-copy.torrent" && -f "$c/example-copy.torrent",'all remaining copies preserved';
done_testing;
