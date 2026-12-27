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
my $id = $first->{plan}{batch_id};
ok $id, 'persistent batch';
my $q = QBTL::DB::Execution->new($root);
my @ids = @{$first->{plan}{batch_ids}};
is scalar @ids,3,'separate category batches';
my $rows = [map { @{$q->rows($_)} } @ids];
is scalar @$rows, 4, 'consolidate includes all eligible actions';
my %by_path = map { $_->{source_path} => $_ } @$rows;
is $by_path{$duplicate}{keeper_path}, $keeper, 'prefers clean name';
is $by_path{$duplicate}{destination_path}, "$del/Example-2-2.torrent", 'no overwrite';
is $by_path{$duplicate}{torrent_name}, 'Sample', 'metadata inherited';
is $by_path{$duplicate}{hash}, $by_path{$variant}{hash}, 'different variants retain identity';
is $by_path{$bad}{action}, 'problems', 'bdecode failure';
sub preview_duplicates () {
  return QBTL::DB::Execution->duplicate_relocation($cfg,'batch',1);
}
my $original = $q->rows($by_path{$duplicate}{batch_id});
is preview_duplicates()->{ready},1,'ready duplicate';
is $app->run_cli(qw(queue duplicates task 1 --dry-run)),0,'task dry run';
is $app->run_cli(qw(queue duplicates batch 1 --dry-run --verbose)),0,'batch dry run';
my $target = $by_path{$duplicate}{destination_path};
ok -f $duplicate && -f $keeper && !-e $target,'files untouched';
write_file($target,'occupied');
is preview_duplicates()->{ready},0,'collision blocks move';
unlink $target or die $!;
is $q->rows($by_path{$duplicate}{batch_id}),$original,'no persisted status changes';
ok -e $duplicate && -e $keeper && -e $bad && -e $variant, 'no relocation';
is scalar glob("$root/torrents/*.torrent"), undef, 'pool unchanged';
is $app->run_cli(qw(queue duplicates show 1)),0,'batch inspection';
ok -f $duplicate && !-e $target,'batch does not move';
write_file($target,'occupied');
is $app->run_cli(qw(queue duplicates task 1)),1,'collision blocked';
ok -f $duplicate && -s $target == 8,'collision preserved';
unlink $target or die $!;
is $app->run_cli(qw(queue duplicates task 1)),0,'individual duplicate moved';
ok !-e $duplicate && -f $target && -f $keeper,'source relocated and keeper retained';
my $db = DBI->connect("dbi:SQLite:dbname=$root/qbtl.db",'','',{RaiseError=>1});
sub count_path ($path) {
  return scalar $db->selectrow_array('SELECT count(*) FROM LOC_torrents WHERE path=?',undef,$path);
}
is count_path($duplicate),0,'successful relocation retires inventory immediately';
is count_path($keeper),1,'keeper stays indexed';
is File::Compare::compare($target,$keeper),0,'identical bytes';
is $q->rows($by_path{$duplicate}{batch_id})->[0]{status},'completed','task completed';
is $q->{dbh}->selectrow_array('SELECT keeper_path FROM queued_for_deletion WHERE original_path=?',undef,$duplicate),$keeper,'provenance';
is $app->run_cli(qw(queue duplicates task 1)),1,'repeat blocked';
is $app->run_cli(qw(queue duplicates batch 1)),0,'completed batch skips previously moved task';
for my $n (1..3) {
  write_file("$src/Test-$n.torrent",torrent('original'));
}
my $extra = $local->scan(path=>$src,options=>{duplicates=>1});
my $next = $q->rows($q->batch_key('duplicates',2));
is scalar @$next,3,'new batch';
my $occupied = $next->[1]{destination_path};
write_file($occupied,'busy');
is $app->run_cli(qw(queue duplicates batch 2)),1,'blocked member reported';
ok -f $next->[1]{source_path} && -s $occupied == 4,'no overwrite';
is scalar(grep { $_->{status} eq 'completed' } @{$q->rows($q->batch_key('duplicates',2))}),2,'other members moved';
unlink $occupied or die $!;
$db->do(q{CREATE TRIGGER fail_inventory BEFORE DELETE ON LOC_torrents
  BEGIN SELECT RAISE(ABORT,'forced inventory failure'); END});
is $app->run_cli(qw(queue duplicates batch 2)),0,'successful move despite inventory failure';
is count_path($next->[1]{source_path}),1,'inventory remains retryable';
ok -f $occupied,'audited destination retained';
open my $log,'<',"$root/logs/errors.log" or die $!;
my $events = join '',<$log>;
like $events,qr/inventory_reconciliation_deferred/,'persistent handler';
like $events,qr/_handler_inventory_reconciliation_deferred/,'specific dispatch';
$db->do('DROP TRIGGER fail_inventory');
is $app->run_cli(qw(local reconcile --dry-run)),0,'inventory preview';
is count_path($next->[1]{source_path}),1,'preview preserves stale row';
is $app->run_cli('audit'),0,'startup reconciliation';
is count_path($next->[1]{source_path}),0,'retry retires stale row';
is $app->run_cli(qw(queue duplicates batch 2)),0,'repeat safe';
is scalar(grep { $_->{status} eq 'completed' && $_->{attempts} == 1 } @{$q->rows($q->batch_key('duplicates',2))}),3,'one attempt per move';
ok -f $keeper && -f $variant && -f $bad,'other categories preserved';
done_testing;
