package QBTL::Process::FileIO;
use v5.40;
use common::sense;
use feature qw(signatures);
use QBTL::Process::Errors qw(report_error);
use File::Compare ();
use Digest::MD5 ();

# A short read is an I/O failure, never evidence of malformed bencoding.
# Return the failure to the caller so its operation logs it exactly once.
sub _failure ($path,$operation,$errno,$reason) {
  return {ok=>0,path=>$path,condition=>'filesystem_failed',errno=>$errno,
          problem=>"$operation failed: $reason"};
}

sub _read_chunk ($fh,$chunk) {
  return read $fh,$$chunk,65536;
}

sub read_file ($path,$digest_only=0) {
  my @before = stat $path;
  if (!@before) { return _failure($path,'stat',0+$!,"$!"); }
  if (!-f _) { return _failure($path,'stat',0,'not a regular file'); }
  open my $fh,'<:raw',$path or return _failure($path,'open',0+$!,"$!");
  my $bytes = '';
  my $length = 0;
  my $digest = $digest_only ? Digest::MD5->new : undef;
  while (1) {
    my $chunk;
    my $n = _read_chunk($fh,\$chunk);
    if (!defined $n) { return _failure($path,'read',0+$!,"$!"); }
    if (!$n) { last; }
    $length += $n;
    if ($digest_only) { $digest->add($chunk); }
    else { $bytes .= $chunk; }
  }
  if (!close $fh) { return _failure($path,'close',0+$!,"$!"); }
  my @after = stat $path;
  if (!@after) { return _failure($path,'stat',0+$!,"$!"); }
  if ($length != $before[7] || grep { $before[$_] != $after[$_] } (0,1,7,9,10)) {
    return _failure($path,'read',0,'file changed during read');
  }
  if ($digest_only) { return {ok=>1,md5=>$digest->hexdigest}; }
  return {ok=>1,bytes=>$bytes};
}

# File::Compare distinguishes different bytes from inability to compare.
sub compare_files ($left,$right,$operation) {
  my $cmp = File::Compare::compare($left,$right);
  if ($cmp < 0) {
    report_error(operation=>$operation,condition=>'filesystem_failed',path=>$left,
      keeper_path=>$right,operation_status=>'unverified',errno=>0+$!,message=>"Comparison failed: $!");
  }
  return $cmp;
}

1;
