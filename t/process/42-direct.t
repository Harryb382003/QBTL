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

write_file("$root/.qbtlrc", "[installation]\nroot = $root\n[local]\nsearch_tool = find\n[storage]\nminimum_free_space = 1G\n");
my $cfg = QBTL::Config->new(home=>$tmp);
is $cfg->minimum_free_bytes, 1024**3, 'configured reserve';
my $app = QBTL::App->new(config=>$cfg);
my $local = $app->local;
my $live = {};
$local->{live_inventory} = sub { $live };
my $keeper = "$src/Example.torrent";
my $duplicate = "$src/Example-2.torrent";
my $variant = "$src/Variant.torrent";
my $bad = "$src/bad.torrent";
write_file($_,torrent('original')) for ($keeper,$duplicate,"$src/BT_backup/test.torrent",
    "$src/problem_torrents/protected.torrent","$del/Example-2.torrent","$res/safe.torrent");
write_file($variant,torrent('different'));
write_file($bad,'not bencode');
my $dry = $local->scan(path=>$src,dry_run=>1);
ok $dry->{ok}, 'dry run succeeds';
ok !-e "$root/audit.db" && !-e "$root/qbtl.db", 'dry run creates neither database';
is $dry->{plan}{counts}{protected}, 2, 'protected trees excluded';
is $dry->{plan}{counts}{duplicates}, 1, 'same infohash alone insufficient';
is $dry->{plan}{counts}{parsed}, 3, 'decode once per unique content';
is scalar @{$dry->{plan}{items}}, 4, 'disabled settings still preview everything';
my $filter = $local->scan(path=>$src,dry_run=>1,options=>{duplicates=>1});
is scalar @{$filter->{plan}{items}}, 1, 'duplicate-only filter';
my $first = $local->scan(path=>$src, options=>{consolidate=>1});
ok $first->{ok}, 'persistent scan succeeds';
use QBTL::DB::Direct;
rename $del,"$del-away" or die $!;
my $dir=QBTL::DB::Direct->review($cfg);
ok -f "$dir/review.txt",'readable report without physical queue';
my $review=DBI->connect("dbi:SQLite:dbname=$dir/review.db",'','',{RaiseError=>1});
is $review->selectrow_array('SELECT copies FROM consolidated'),1,'only byte duplicates';
is $app->run_cli(qw(queue duplicates direct batch 1),$dir,'--dry-run'),0,'preview without space reserve';
ok -f $duplicate && -f $keeper && !-d $del,'no movement';
$review->do("UPDATE candidates SET duplicate='other'");
ok dies {QBTL::DB::Direct->batch($cfg,$dir,1)},'altered path refused';
$review->do("UPDATE candidates SET duplicate=?",undef,$duplicate);
write_file($keeper,torrent('new'));
ok dies {QBTL::DB::Direct->batch($cfg,$dir,1)},'changed keeper refused';
ok -f $duplicate,'duplicate preserved';
done_testing;
