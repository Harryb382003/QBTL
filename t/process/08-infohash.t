use v5.40;
use common::sense;
use Test2::V0;
use File::Temp qw(tempdir);
use QBTL::InfoHash qw(valid_hash text_hash);
use QBTL::Process::QBT::Dedupe;
use QBTL::Local::Parser;
use QBTL::QBT::API;
use Bencode qw(bencode);

my $root = tempdir(CLEANUP=>1);
local $QBTL::Process::Errors::ROOT = $root;
my $id = 'ab' x 20;
is text_hash(" \t$id\r\n"),$id,'CLI token framing';
ok valid_hash($id,'test'),'canonical v1';
for my $bad (uc($id), "A".substr($id,1), "$id\n", " $id", "0$id", 'x' x 40, 'a' x 39, 'a' x 64, undef) {
  ok !valid_hash($bad,'test'),'reject noncanonical v1';
}
ok valid_hash('a' x 64,'test',client=>1),'client 64-character support';
ok !QBTL::Process::QBT::Dedupe::_same_hash($id,uc $id),'no case folding';
ok !QBTL::Process::QBT::Dedupe::_same_hash(uc($id),uc($id)),'both invalid';
for my $stem ($id,"0$id",uc $id) {
  my $path = "$root/$stem.fastresume";
  open my $fh,'>:raw',$path or die $!;
  print $fh bencode({name=>'test'});
  close $fh;
  my $row = QBTL::Local::Parser->new->parse_file($path);
  is !!$row->{ok},!!($stem eq $id),'validate entire filename stem';
}
for my $dir (qw(logs DEV)) {
  open my $log,'<',"$root/$dir/errors.log" or die $!;
  my $original = uc $id;
  like join('',<$log>),qr/$original/,'original spelling logged';
}
my $api = QBTL::QBT::API->new;
is $api->execute_request($api->torrents_files(uc $id))->{status},
  'invalid_infohash','reject direct request before transport';
is $api->execute_request($api->torrents_info(hashes=>$id.'|'.uc($id)))->{status},
  'invalid_infohash','reject malformed filter before transport';
done_testing;
