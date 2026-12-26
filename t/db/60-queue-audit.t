use v5.40;
use common::sense;
use feature qw( signatures );
use FindBin;
use lib "$FindBin::Bin/../../lib";
use Test2::V0;
use File::Temp qw( tempdir );
use Bencode qw( bencode );
use Digest::MD5 qw( md5_hex );
use QBTL::DB::Queue;
use QBTL::App;

my $root = tempdir(CLEANUP => 1);
my ($del, $res) = qw(queued_for_deletion queued_for_restoration);
mkdir "$root/$_" or die $! for ($del, $res);
my $audit = QBTL::DB::Queue->new($root);
my $dbh = $audit->{dbh};
sub torrent ($path, $name) {
  my $bytes = bencode({info => { name => $name, length => 5,
                              'piece length' => 16, pieces => 'a' x 20 }});
  open my $fh, '>:raw', $path or die $!;
  print $fh $bytes;
  close $fh or die $!;
  return md5_hex($bytes);
}
sub row ($q) {
  return $dbh->selectrow_hashref("SELECT * FROM $q");
}

my $source = "$root/initial.torrent";
my $file = "$root/$del/changed.torrent";
my $existing = "$root/$res/existing.TORRENT";
my $md5 = torrent($source, 'Inside');
torrent($existing, 'Other');
ok $audit->move_into($del, $source, $file, reason => 'duplicate'), 'managed move';
is row($del)->{original_path}, $source, 'origin recorded';
is row($del)->{torrent_name}, 'Inside', 'internal name';
is row($del)->{md5}, $md5, 'physical digest';
like row($del)->{hash}, qr/^[a-f0-9]{40}$/, 'infohash';
is $audit->reconcile->{$res}{added}, 1, 'existing restoration file';
is row($res)->{original_path}, undef, 'no fabricated provenance';
is $audit->reconcile->{$del}{unchanged}, 1, 'cached scan';
torrent($source, 'New');
ok dies { $audit->move_into($del, $source, $file) }, 'collision refused';
is row($del)->{original_path}, $source, 'collision preserves history';
$dbh->do("UPDATE $del SET fingerprint='pending'");
is $audit->reconcile->{$del}{updated}, 1, 'recover interrupted bookkeeping';
is row($del)->{original_path}, $source, 'recovered provenance';
rename "$root/$del", "$root/away" or die $!;
unlink $existing or die $!;
my $pass = $audit->reconcile;
ok $pass->{$del}{error}, 'missing directory deferred';
is row($del)->{md5}, $md5, 'unavailable queue preserved';
is $pass->{$res}{removed}, 1, 'other queue reconciled independently';
rename "$root/away", "$root/$del" or die $!;
torrent($file, 'Change');
is $audit->reconcile->{$del}{updated}, 1, 'same name replacement';
is row($del)->{original_path}, undef, 'replacement inherits no original path';
is row($del)->{torrent_name}, 'Change', 'replacement metadata refreshed';
ok $audit->move_into($res, $source, $existing), 'restoration move';
ok -f $existing && -f $file, 'both files remain in their queues';
unlink $file or die $!;
my $cfg = QBTL::Config->new(home=>$root, db_path=>"$root/qbtl.db", installation_root=>$root);
my $app = QBTL::App->new(config=>$cfg);
is $app->_reconcile_queues($root), 0, 'startup pass';
is row($del), undef, 'manual disposal removes row';
is row($res)->{original_path}, $source, 'other queue preserved';
ok !-e "$root/qbtl.db", 'independent of main database';
my $fresh = tempdir(CLEANUP => 1);
my $setup = QBTL::Install::Setup->new(config => $cfg);
$setup->ensure_queue_dirs($fresh);
ok -d "$fresh/$del" && -d "$fresh/$res", 'setup honors specified root';
my $unicode = "$root/$del/caf\x{e9}.torrent";
utf8::upgrade($unicode);
torrent($unicode, "caf\xc3\xa9");
is $audit->reconcile->{$del}{added}, 1, 'Unicode path imported';
is row($del)->{torrent_name}, "caf\x{e9}", 'UTF-8 internal name';
is $audit->reconcile->{$del}{unchanged}, 1, 'Unicode path stable';
done_testing;
