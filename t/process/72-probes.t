use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use QBTL::DB::Execution;
use QBTL::DB::Volumes;
use QBTL::Process::Preflight;

my $root = tempdir(CLEANUP=>1);
local $QBTL::Process::Errors::ROOT = $root;
local $ENV{QBTL_LOG_DIR} = "$root/logs";
my $log = "$root/logs/errors.log";
my $data = '/System/Volumes/Data';
my $external = '/Volumes/Test Disk';
my $uuid = 'A2345678-1234-1234-1234-123456789012';
my $mount = "/dev/disk1 on / (apfs)\n/dev/disk2 on $data (apfs)\n";
my $extra = "/dev/disk3 on $external (apfs, local)\n";
my $xml = qq{<plist><dict>
<key>DeviceNode</key><string>/dev/disk2</string>
<key>MountPoint</key><string>$data</string>
<key>VolumeName</key><string>Data &amp; Files</string>
<key>VolumeUUID</key><string>$uuid</string></dict></plist>};
my $df = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk2 10000 5000 5000 50% $data\n";
my $real = \&QBTL::Process::Probe::capture;
my $fail = sub { $real->($^X,'-e','print "partial output"; exit 9') };
sub events () {
  if (!-f $log) { return (); }
  open my $fh,'<:raw',$log or die $!;
  return grep { $_->{format} eq 'qbtl.error.v1' } map {decode_json($_)} <$fh>;
}
my $calls = 0;
my %responses = ('/sbin/mount'=>$mount,'/dev/disk2'=>$xml,'/dev/disk3'=>$fail,'/bin/df'=>$df);
no warnings 'redefine';
local *QBTL::Process::Probe::capture = sub ($cmd,@args) {
  if ($cmd eq '/bin/df') { ++$calls; }
  my $result = $responses{$cmd eq '/usr/sbin/diskutil' ? $args[-1] : $cmd};
  return ref $result ? $result->() : $result;
};
my $good = QBTL::DB::Volumes::snapshot();
is $good->{$data}{uuid},$uuid,'valid UUID';
is $good->{$data}{name},'Data & Files','escaped name';
my $queue = QBTL::DB::Execution->new($root);
my $db = $queue->{dbh};
$db->do("INSERT INTO volume_registry VALUES ('REMOTE','Test Disk',?)",undef,$external);
$db->do("INSERT INTO volume_dependencies VALUES ('move',1,'source_path','REMOTE',?)",undef,$external);
sub outages () { return scalar $db->selectrow_array('SELECT count(*) FROM volume_outages'); }
sub capacity () {
  my @items = map { +{status=>'pending',action=>'duplicates',size=>1,
    device=>'elsewhere',destination_path=>"$root/$_.torrent"} } (1,2);
  my $r = QBTL::Process::Preflight->summarize(\@items,0);
  return (values %{$r->{volumes}})[0];
}
my $space = capacity();
is $space->{capacity},10240000,'KiB converted to bytes';
is $space->{free},5120000,'free bytes';
is $space->{state},'sufficient','sufficient space';
is $calls,1,'one df per device';
{
  local $responses{'/bin/df'} = $df =~ s/5000 5000 50%/10000 0 100%/r;
  is capacity()->{state},'insufficient','zero free is a valid result';
}
ok !-e $log,'no error on success or insufficient space';
for my $bad ($fail, '', 'garbage', $extra) {
  local $responses{'/sbin/mount'} = $bad;
  my $m = QBTL::DB::Volumes::snapshot();
  is $m,undef,'incomplete mount inventory rejected';
  QBTL::DB::Volumes::sync($queue,$m);
  is outages(),0,'mount failure cannot create an outage';
}
{
  local $responses{'/sbin/mount'} = $mount.$extra;
  my $m = QBTL::DB::Volumes::snapshot();
  is $m->{$data}{uuid},$uuid,'unaffected device remains usable';
  ok exists $m->{$external} && !$m->{$external}{uuid},'failed identity remains unverified';
  QBTL::DB::Volumes::sync($queue,$m);
  is outages(),0,'diskutil failure cannot create an outage';
  $queue->{mounts}=$m;
  like QBTL::DB::Volumes::blocked($queue,'move',{id=>1,source_path=>"$external/a"}),qr/Unverified/,'affected operation blocked';
}
{
  local $responses{'/sbin/mount'} = $mount."network on $external (smbfs, nodev)\n";
  my $m = QBTL::DB::Volumes::snapshot();
  QBTL::DB::Volumes::sync($queue,$m);
  is outages(),0,'unverified network mount is not a confirmed outage';
}
for my $bad ('<plist>', $xml =~ s/$uuid/bad/r, $xml =~ s/disk2/disk4/r, $xml =~ s/VolumeName/Other/r) {
  local $responses{'/dev/disk2'} = $bad;
  ok !QBTL::DB::Volumes::snapshot()->{$data}{uuid},'reject malformed or mismatched identity';
}
for my $bad ($fail, '', 'garbage', $df =~ s/5000 5000/5000 10001/r) {
  local $responses{'/bin/df'} = $bad;
  is capacity()->{state},'unavailable','failed capacity check defers';
}
{
  local $responses{'/bin/df'} = $fail;
  local $QBTL::Process::Errors::PREVIEW = 1;
  my $path = "$root/source.torrent";
  open my $fh,'>', $path or die $!;
  close $fh;
  my $item = {status=>'pending',action=>'consolidate',device=>(stat $root)[0],
    size=>1,source_path=>$path,destination_path=>"$root/destination.torrent",
    fingerprint=>QBTL::Process::Plan::fingerprint($path)};
  $queue->_assess([$item],0,undef);
  is $item->{status},'deferred','failed df blocks execution even on the same device';
  is $item->{last_error},'destination space unavailable','defer reason retained';
}
my @events = events();
is scalar @events,13,'one event per failed probe';
is scalar(grep {$_->{code}==2101} @events),9,'volume probe code';
is scalar(grep {$_->{code}==2102} @events),4,'capacity probe code';
is scalar(grep {$_->{message} =~ /exit 9/} @events),3,'child failures include exit status';
is scalar(grep {$_->{dispatch} eq 'specific'} @events),13,'central handler';
is $events[4]{path},$external,'failed volume identified';
{
  local $QBTL::Process::Errors::PREVIEW = 1;
  local $responses{'/bin/df'} = $fail;
  is capacity()->{state},'unavailable','preview preserves failure state';
  is scalar(events()),13,'preview writes no error records';
}
QBTL::DB::Volumes::sync($queue,$good);
is outages(),1,'verified absence still triggers the existing hold mechanism';
is scalar(events()),13,'absence itself is not a probe failure';
done_testing;
