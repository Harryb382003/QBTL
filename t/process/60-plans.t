use v5.40;
use common::sense;
use feature qw(signatures);
use Test2::V0;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use lib 'lib';
use QBTL::App;
my $tmp=tempdir(CLEANUP=>1);
my $root="$tmp/QBTL";
my $src="$tmp/src";
make_path($src,$root,"$root/queued_for_deletion","$root/queued_for_restoration");
sub write_file ($path,$data) {
  open my $fh,'>',$path or die $!;
  print $fh $data;
  close $fh or die $!;
}
sub config ($n) {
  write_file("$root/.qbtlrc","[installation]\nroot = $root\n[execution]\nmax_batch_size = $n\n[local]\nsearch_tool = find\n");
  return QBTL::Config->new(home=>$tmp);
}
ok dies {config(1001)},'ceiling';
ok dies {config(0)},'no zero';
my $app=QBTL::App->new(config=>config(2));
my $q=QBTL::DB::Execution->new($root,2);
write_file("$src/$_.torrent","bad$_") for 1..5;
sub scan () { $app->local->scan(path=>$src,options=>{problems=>1})->{plan} }
my $plan=scan();
is $plan->{plan_id},1,'first plan';
is [map {$_->{n}} @{$q->batches}],[2,2,1],'partial last batch';
is $q->rows($q->batch_key('problems',3))->[0]{task_number},5,'category task';
write_file("$src/6.torrent",'bad6');
is scan()->{plan_id},2,'second plan';
is $q->rows($q->batch_key('problems',4))->[0]{task_number},6,'sequence continues';
is scalar @{$q->plans},2,'no duplicate work';
is $app->run_cli(qw(queue problems task 6)),0,'lookup scoped task';
is $app->run_cli(qw(queue plan show 2)),0,'plan summary';
ok dies {$app->run_cli(qw(queue cancel 1))},'reject ambiguous cancel';
for (1..5) {
  $q->{dbh}->do(q{INSERT INTO add_queue(hash,source_path,fingerprint,purpose,created_on,checked_on,status)
    VALUES (?,?,?,'repair',1,1,'pending')},undef,"hash$_","path$_",'old');
}
is $q->create_add_batches(1..5),[1,2,3],'ADD chunks';
is $q->plans(3)->[0]{tasks},5,'one global ADD plan';
is $q->plans(3)->[0]{batches},3,'ADD batch count';
is scalar @{QBTL::DB::Execution->new($root,1)->rows(1)},2,'existing batch untouched';
done_testing;
