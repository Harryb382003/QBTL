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
my $second = $local->refresh(path=>$src);
is $second->{plan}{counts}{hashed}, 0, 'cached identities reused';
is $second->{plan}{reused}, 4, 'repeat refresh reuses batch';
is $second->{plan}{batch_id}, undef, 'no empty batch';
my $main = DBI->connect("dbi:SQLite:dbname=$root/qbtl.db",'','',{RaiseError=>1});
is $main->selectrow_array('SELECT COUNT(hash) FROM LOC_torrents'), 3, 'all successful paths linked';
is $main->selectrow_array('SELECT COUNT(*) FROM LOC_torrents_info_index'), 3, 'only representatives parsed';
my $hash = $by_path{$keeper}{hash};
$main->do("INSERT OR IGNORE INTO torrents VALUES (?,datetime('now'),'test')",undef,$hash);
$main->do("INSERT INTO API_torrents_info_index(hash,fetched_on) VALUES (?,1)",undef,$hash);
sub review () { $local->scan(path=>$src,dry_run=>1,options=>{restoration=>1})->{plan} }
$main->do("UPDATE API_torrents_info_index SET total_size=-1");
is scalar @{review()->{items}}, 0, 'snapshot alone cannot authorize restoration';
for my $size (undef,0,42,-2) {
  $live = {$hash=>{total_size=>$size}};
  is scalar @{review()->{items}}, 0, 'only explicit -1 qualifies';
}
$live = {$hash=>{total_size=>-1}};
my $review = review();
is scalar @{$review->{items}}, 1, 'one repair across file and metadata variants';
is $review->{items}[0]{source_path}, $keeper, 'prefer unsuffixed source with deterministic tie break';
is $review->{items}[0]{status}, 'pending', 'eligible for planning only';
my $cached = $local->scan(path=>$src,cached=>1,dry_run=>1,options=>{restoration=>1});
is scalar @{$cached->{plan}{items}}, 0, 'offline plans do not guess restoration eligibility';
$live = undef;
is scalar @{review()->{items}}, 0, 'unavailable client cannot authorize restoration';
$live = {};
$main->disconnect;
rename $keeper, "$keeper.offline" or die $!;
is preview_duplicates()->{ready},0,"missing keeper blocks move";
my %missing = map { $_->{source_path}=>$_ } map { @{$q->check($_)} } @ids;
is $missing{$duplicate}{status}, 'deferred', 'missing keeper defers operation';
is $missing{$keeper}{status}, 'deferred', 'missing source deferred';
rename "$keeper.offline",$keeper or die $!;
write_file($duplicate,torrent('modified'));
my %changed = map { $_->{source_path}=>$_ } map { @{$q->check($_)} } @ids;
is $changed{$duplicate}{status}, 'stale', 'changed source invalidates work';
$q->cancel($_) for @ids;
is scalar(grep { $_->{status} ne 'cancelled' } @{$q->rows($id)}), 0, 'cancel metadata only';
ok -f $duplicate, 'cancel preserved source';
my $offline = $local->scan(path=>$src, cached=>1, options=>{duplicates=>1});
my $offline_id = $offline->{plan}{batch_id};
ok $offline_id, 'cached plan persists separately';
is $q->rows($offline_id)->[0]{status}, 'deferred', 'offline plan needs verification';
is $q->check($offline_id)->[0]{status}, 'stale', 'cached work detected replaced file';
my $new = $local->scan(path=>$src);
is $new->{plan}{counts}{hashed}, 2, 'changed file and renamed keeper invalidate their fingerprints';
my $rechecked = $q->check($new->{plan}{batch_id}, 10**18);
is scalar(grep { $_->{status} eq 'pending' } @$rechecked), 0, 'insufficient space defers active work';
ok -f $bad, 'preflight preserves malformed files';
my $totals = QBTL::Process::Preflight->summarize(
  [map { +{%$_,device=>'elsewhere'} } @$rows],1024,sub { +{capacity=>10000, free=>100} });
is $totals->{cross}, $totals->{bytes}, 'cross-volume sum';
is scalar(keys %{$totals->{volumes}}), 1, 'one space budget for shared filesystem';
is((values %{$totals->{volumes}})[0]{state}, 'insufficient', 'reserve checked');
my $exit;
{
  local $SIG{__WARN__} = sub {};
  $exit = $app->run_cli('queue','execute',$id);
  is $app->run_cli('qbt','export-dedupe'), 2, 'legacy moves disabled';
}
is $exit, 2, 'execute disabled';
my $report = '';
open my $output, '>', \$report or die $!;
QBTL::Render::CLI->new(out=>$output)->plan(
  {items=>[{status=>'pending',action=>'duplicates',size=>1536,
            device=>'other',destination_path=>"$del/example.torrent"}]},
  1024**3, 1, 0);
close $output;
like $report, qr/duplicates +1 files +1[.]50 KiB/, 'category size formatted';
like $report, qr/1[.]50 KiB, largest 1[.]50 KiB, cross-volume 1[.]50 KiB/, 'plan sizes formatted';
like $report, qr/transfer estimate 4[.]00 KiB, reserve \d+(?:[.]\d+)? [KMGT]iB/, 'volume sizes formatted';
is $cfg->storage_reserve->{percent}, 2, '2 percent default';
sub budget ($capacity,$free,$percent=2) {
  my $summary = QBTL::Process::Preflight->summarize(
    [{status=>'pending',action=>'duplicates',size=>1,device=>''.(stat $del)[0],
      destination_path=>"$del/a.torrent"}], {bytes=>100,percent=>$percent},
    sub { +{capacity=>$capacity,free=>$free} });
  return (values %{$summary->{volumes}})[0];
}
is budget(10000,199)->{state}, 'insufficient', 'reserve even on same device';
is budget(10000,200)->{state}, 'sufficient', 'exact reserve allowed';
is budget(10001,300)->{reserve}, 201, 'fractional bytes round up';
is budget(1000,300)->{usable}, 200, 'larger fixed floor wins';
is budget(20000,500,1)->{usable}, 300, 'one percent of total capacity';
is budget(undef,500)->{state}, 'unavailable', 'unknown capacity defers';
$live = {$hash=>{total_size=>-1}};
my $repair = $local->scan(path=>$src, options=>{restoration=>1})->{plan};
my $rid = $repair->{batch_id};
is scalar @{$q->rows($rid)}, 1, 'one persisted repair';
is $q->check($rid,0,sub { undef })->[0]{status}, 'deferred', 'offline recheck';
is $q->check($rid,0,sub { $live })->[0]{status}, 'pending', 'validated live recheck';
$live->{$hash}{total_size} = 42;
is $q->check($rid,0,sub { $live })->[0]{status}, 'stale', 'recovered entry no longer eligible';
my $incomplete = "$src/incomplete.torrent";
write_file($incomplete,bencode({info=>{name=>'Invalid',length=>42}}));
my $bad_hash = $local->parser->parse_file($incomplete)->{hash};
$live = {$bad_hash=>{total_size=>-1}};
is scalar @{review()->{items}}, 0, 'matching hash without piece metadata cannot restore';
done_testing;
