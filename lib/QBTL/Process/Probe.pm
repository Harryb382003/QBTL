package QBTL::Process::Probe;

use v5.40;
use common::sense;
use feature qw(signatures);
use POSIX ();
use QBTL::Process::Errors qw(report_error);

# Collect stdout only. Never parse partial output after a child failure.
# Keep the parent's child status intact for the caller's error handling.
sub capture (@cmd) {
  local $?;
  my $pid = open my $fh,'-|';
  if (!defined $pid) { die "Cannot start $cmd[0]: $!\n"; }
  if (!$pid) {
    open STDERR,'>','/dev/null' or POSIX::_exit(126);
    exec {$cmd[0]} @cmd or POSIX::_exit(127);
  }
  my $output = '';
  while (1) {
    my $n = read $fh,my $chunk,65536;
    if (!defined $n) { die "Cannot read $cmd[0]: $!\n"; }
    if (!$n) { last; }
    $output .= $chunk;
  }
  if (!close $fh) {
    my $status = $?;
    my $why = $status == -1 ? "wait failed: $!" :
      ($status & 127) ? 'signal ' . ($status & 127) : 'exit ' . ($status >> 8);
    die "$cmd[0] failed ($why)\n";
  }
  return $output;
}

# One event per failed probe. Expected absence and insufficient space are
# ordinary states and must never reach this boundary.
sub checked ($operation,$path,$code) {
  my $value = eval { $code->() };
  if (!defined $value) {
    my $failure = $@ || "No result from $operation";
    report_error(operation=>$operation,path=>$path,operation_status=>'unavailable',
      condition=>$operation eq 'df' ? 'capacity_probe_failed' : 'volume_probe_failed',
      message=>"$failure");
  }
  return $value;
}

1;
