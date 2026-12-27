use v5.40;
use common::sense;
use feature qw( signatures );
use Test2::V0;
use File::Temp qw( tempdir );
use File::Path qw( make_path );
use Bencode qw( bencode );
use FindBin;
use lib "$FindBin::Bin/../../lib";
use QBTL::App;
use QBTL::DB::Execution;

my $tmp = tempdir(CLEANUP=>1);
my $root = "$tmp/QBTL";
my $src = "$tmp/source";
my $del = "$root/queued_for_deletion";
my $res = "$root/queued_for_restoration";
make_path($src, $del, $res, "$root/torrents", "$src/BT_backup","$src/problem_torrents");

sub write_file ($path,$bytes) {
  open my $fh, '>:raw', $path or die $!;
  print $fh $bytes;
  close $fh or die $!;
}

sub torrent ($comment) {
  return bencode({comment=>$comment, info=>{ name=>'Sample',length=>42,
                        'piece length'=>1024,pieces=>'x' x 20 }});
}

my $dir = "$src/BT_backup";
local $ENV{HOME} = $tmp;
my ($a,$b,$c) = map { $_ x 40 } qw(a b c);
write_file("$root/.qbtlrc","[installation]\nroot = $root\n[local]\nsearch_tool = find\n");
for my $name ("$a.torrent","$a.fastresume","$b.torrent","$c.fastresume",
              'queue','.DS_Store','unknown','broken.fastresume') {
  write_file("$dir/$name",'opaque');
}
write_file("$dir/manual.torrent",torrent('same'));
write_file("$src/copy.torrent",torrent('same'));
write_file("$src/variant.torrent",torrent('different'));
symlink "$src/copy.torrent","$dir/link.torrent" or die $!;
my $local = QBTL::App->new(config=>QBTL::Config->new(home=>$tmp))->local;
$local->{backup_dir} = $dir;
$local->{live_inventory} = sub { {} };
for my $dry (1,0) {
  my $result = $local->scan(path=>$src,dry_run=>$dry,options=>{duplicates=>1});
  my $plan = $result->{plan};
  my $r = $plan->{backup};
  is $r->{pairs},1,'exact pairs only';
  is $r->{torrent_only},[$b],'unmatched torrent despite equal totals';
  is $r->{fastresume_only},[$c],'unmatched resume despite equal totals';
  is $r->{ignored},2,'ancillary files ignored';
  is $r->{invalid_resume},['broken.fastresume'],'investigate invalid resume';
  is [sort @{$r->{unknown}}],['link.torrent','unknown'],'report only, no symlink traversal';
  is $r->{unusual}[0]{matches},["$src/copy.torrent"],'byte match';
  is $r->{unusual}[0]{variants},1,'same hash with other metadata';
  is $plan->{items},[],'no executable backup tasks';
  ok -f "$dir/manual.torrent",'original preserved';
  if ($dry) { ok !-e "$root/audit.db",'preview creates no audit DB'; }
}
write_file("$dir/bad.torrent",'bad');
my $report = $local->_backup_report({files=>[]});
is [sort map { $_->{status} } @{$report->{unusual}}],
  ['investigate','unreadable or invalid torrent'],'no keeper and malformed file stay protected';
my $real = "$tmp/Library/Application Support/qBittorrent/BT_backup";
make_path($real);
my $name = 'manual.torrent';
my $keep = "$src/copy.torrent";
write_file("$real/$name",torrent('same'));
my $id = $local->parser->parse_file($keep)->{hash};
write_file("$real/$id.torrent",torrent('different'));
sub move_one ($file,$other,$dry=0) {
  return QBTL::Process::Backup::relocate($root,$file,$other,$dry);
}
ok dies { move_one($name,$keep) },'pair required';
write_file("$real/$id.fastresume",'opaque');
ok dies { move_one("$id.torrent",$keep) },'canonical protected';
ok dies { move_one("../$name",$keep) },'traversal rejected';
ok dies { move_one($name,"$src/variant.torrent") },'variant rejected';
ok dies { move_one($name,"$dir/manual.torrent") },'protected keeper rejected';
is move_one($name,$keep,1),"$del/$name",'preview destination';
ok -f "$real/$name" && !-e "$del/$name",'preview leaves source alone';
is move_one($name,$keep),"$del/$name",'explicit move';
ok -f "$del/$name" && !-e "$real/$name" && -f $keep && -f "$real/$id.torrent" && -f "$real/$id.fastresume",'only requested entry moved';
my $q = QBTL::DB::Queue->new($root);
is $q->dbh->selectrow_array('SELECT original_path FROM queued_for_deletion WHERE queued_filename=?',undef,$name),"$real/$name",'audit trail';
write_file("$real/$name",torrent('same'));
ok dies { move_one($name,$keep) },'collision blocked';
done_testing;
