use v5.40;
use common::sense;
use feature qw(signatures);
use Test2::V0;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use QBTL::DB;
use QBTL::DB::Inventory;
use QBTL::Process::Plan;

my $root = tempdir(CLEANUP=>1);
my $file = "$root/qbtl.db";
my $db = QBTL::DB->new(db_path=>$file);
my $dbh = $db->connect->{dbh};
$db->migrate($dbh);
my $queue = "$root/queued_for_restoration";
make_path($queue,"$root/in");
my $dev = (stat $root)[0];
my $fp = "$dev:12:1:1:1";
my $hash = 'a' x 40;
sub add ($path,$fingerprint) {
  $dbh->do('INSERT INTO LOC_torrents(path,hash,fingerprint,seen) VALUES (?,?,?,1)',undef,$path,$hash,$fingerprint);
  $dbh->do("INSERT INTO LOC_torrents_info_index(path,hash,parsed_on,parse_ok) VALUES (?,?,'now',1)",undef,$path,$hash);
}
sub run (%options) {
  return QBTL::DB::Inventory::reconcile($root,$file,%options);
}
add("$queue/legacy.torrent",undef);
add("$root/offline/no.torrent",$fp);
add("$root/wrong.torrent",'999999999:1:1:1:1');
add("$root/in/gone.torrent",$fp);
add("$root/in/new.torrent",$fp);
add("$root/in/link.torrent",$fp);
open my $fh,'>',"$root/in/new.torrent" or die $!;
close $fh;
symlink "$root/missing","$root/in/link.torrent" or die $!;
my $r = run(dry_run=>1);
is $r->{missing},1,'one ordinary absent path';
is $r->{queue},1,'legacy queue row confirmed';
is $r->{indexed},2,'dependent rows counted';
is $r->{unverified},2,'offline and different devices deferred';
is run(scope=>"$root/in")->{removed},1,'scope respected';
is run()->{removed},1,'old queue path retired';
is run()->{removed},0,'idempotent';
is $dbh->selectrow_array('SELECT count(*) FROM LOC_torrents_info_index'),4,'only absent indexes cascaded';
is $dbh->selectrow_array('SELECT count(*) FROM LOC_torrents'),4,'replacements and unknowns retained';
done_testing;
