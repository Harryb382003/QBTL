use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use Errno qw(EIO);
use Digest::MD5 qw(md5_hex);
use QBTL::App;
use QBTL::Process::FileIO;
use QBTL::Process::Probe;

my $root = tempdir(CLEANUP=>1);
local $ENV{HOME} = $root;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
local $QBTL::Process::Errors::ROOT = $root;
my $src = "$root/source";
mkdir $src or die $!;
sub write_bytes ($path,$bytes) {
  open my $fh,'>:raw',$path or die $!;
  print {$fh} $bytes or die $!;
  close $fh or die $!;
}
my $name = "$src/space and\nnewline.torrent";
my $bytes = "abc\0" x 40000;
write_bytes($name,$bytes);
my $read = QBTL::Process::FileIO::read_file($name);
ok $read->{bytes} eq $bytes,'binary data across multiple reads';
is QBTL::Process::FileIO::read_file($name,1)->{md5},md5_hex($bytes),'streaming digest';
is QBTL::Process::FileIO::read_file($src)->{condition},'filesystem_failed','directory rejected';
ok QBTL::Process::FileIO::read_file("$src/missing")->{errno},'missing file retains errno';
my $scanner = QBTL::Local::Scanner->new(search_tool=>'find');
my $scan = $scanner->scan_torrents(path=>$src);
ok $scan->{ok},'real find succeeds';
is_deeply $scan->{paths},[$name],'NUL framed filename';
my $local = QBTL::Process::Local->new(db_path=>"$root/qbtl.db",scanner=>$scanner);
my $result = $local->scan(path=>"$src/absent");
ok !$result->{ok},'missing scope rejected';
{
  no warnings 'redefine';
  my $read_chunk = \&QBTL::Process::FileIO::_read_chunk;
  my $calls = 0;
  local *QBTL::Process::FileIO::_read_chunk = sub ($fh,$buffer) {
    if (++$calls == 2) { $! = EIO; return undef; }
    return $read_chunk->($fh,$buffer);
  };
  my $plan = $local->scan(path=>$name,dry_run=>1,options=>{problems=>1})->{plan};
  is $calls,2,'real first chunk then simulated read error';
  is scalar @{$plan->{items}},0,'partial bytes never treated as invalid bencoding';
  like join('',@{$plan->{errors}}),qr/read failed/,'I/O reason survives preview';
}
{
  my $failure = eval { QBTL::Process::Probe::paths("\0",1,"$root/no-such-command") };
  my $error = $@;
  ok !$failure,'exec failure produces no paths';
  like $error,qr/exit 127/,'exec failure status retained';
}
my $copy = "$src/copy";
write_bytes($copy,$bytes);
is QBTL::Process::FileIO::compare_files($name,$copy,'test'),0,'matching files';
write_bytes($copy,'different');
is QBTL::Process::FileIO::compare_files($name,$copy,'test'),1,'different bytes';
is QBTL::Process::FileIO::compare_files($name,"$src/missing",'test'),-1,'unavailable comparison';
write_bytes("$root/mdfind",<<'SH');
#!/bin/sh
case "$MODE" in
 empty) exit 0 ;;
 ok) printf '%s\000' "$PAYLOAD" ;;
 bad) printf '%s\000' "$PAYLOAD"; exit 7 ;;
 signal) kill -TERM $$ ;;
 truncated) printf '/incomplete' ;;
 invalid) printf '\377\000' ;;
esac
SH
chmod 0700,"$root/mdfind" or die $!;
local $ENV{PATH} = $root;
local $ENV{PAYLOAD} = $copy;
local $ENV{MODE} = 'empty';
$scanner->{search_tool}='mdfind';
my $empty = $scanner->scan_torrents;
ok $empty->{ok} && !$empty->{count},'zero matches valid';
for my $case (['bad',qr/exit 7/],['signal',qr/signal 15/],['truncated',qr/Incomplete path/],['invalid',qr/Invalid UTF-8/]) {
  local $ENV{MODE}=$case->[0];
  my $failed=$scanner->scan_torrents;
  ok !$failed->{ok} && !$failed->{count},"$case->[0] has no usable results";
  like $failed->{problems}[0],$case->[1],'specific cause';
}
$ENV{MODE}='bad';
ok !$local->scan(path=>$src)->{ok},'failed scan returns failure';
ok !-e "$root/qbtl.db" && !-e "$root/audit.db",'no inventory or planning for partial discovery';
write_bytes("$root/locate",qq{#!/bin/sh\nprintf '%s\\n' "\$PAYLOAD"\n});
chmod 0700,"$root/locate" or die $!;
my $locate = QBTL::Local::Scanner->new(search_tool=>'locate')->scan_torrents(path=>$src);
is_deeply $locate->{paths},[$copy],'newline-framed locate paths';
my $client = QBTL::Process::QBT->new(api=>{});
my $torrent = {torrent_name=>'sample',payload_probe_name=>'copy'};
my $search = $client->_search_payload_root(torrent=>$torrent);
ok !$search->{ok} && !defined $search->{suggested_savepath},'failed search discards partial suggestion';
{
  no warnings 'redefine';
  local *QBTL::Process::QBT::_resolve_add_target = sub { +{ok=>1,hash=>'a' x 40,torrent=>$torrent} };
  local *QBTL::Process::QBT::live_inventory = sub { +{} };
  is $client->add(search_tool=>'mdfind')->{status},'payload_search_failed','failed lookup stops new ADD before queue insertion';
}
$ENV{MODE}='ok';
is $client->_search_payload_root(torrent=>$torrent)->{found_path},$copy,'successful payload search';
open my $log,'<',"$root/logs/errors.log" or die $!;
my @events = grep { $_->{format} eq 'qbtl.error.v1' } map {decode_json($_)} <$log>;
is_deeply [map {$_->{code}} @events],[2001,2001,2002,2002,2002],'exact logged failures, no duplicate or preview events';
like $events[-1]{message},qr/exit 7/,'child result reaches central log';
{
  no warnings 'redefine';
  local $QBTL::Process::Errors::PREVIEW = 1;
  local *File::Compare::compare = sub { $! = EIO; return -1; };
  my $row = {source_path=>$name, keeper_path=>$copy, destination_path=>"$root/queued.torrent",
    action=>'duplicates', status=>'pending', device=>(stat $name)[0], size=>length($bytes),
    fingerprint=>QBTL::Process::Plan::fingerprint($name),
    keeper_fingerprint=>QBTL::Process::Plan::fingerprint($copy)};
  my $queue = bless {root=>$root},'QBTL::DB::Execution';
  $queue->_assess([$row],0,undef);
  is $row->{status},'deferred','I/O failure cannot establish a mismatch';
  is $row->{last_error},'byte comparison unavailable','specific deferral reason';
}
done_testing;
