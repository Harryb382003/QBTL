package QBTL::Process::Preflight;

use v5.40;
use common::sense;
use feature qw( signatures );
use POSIX qw( ceil );
use File::Basename qw( dirname );

use QBTL::Process::Probe ();

sub _available ($dir) {
  local $ENV{LC_ALL} = 'C';
  my $raw = QBTL::Process::Probe::capture('/bin/df','-Pk',$dir);
  my @lines = split /\n/,$raw;
  if (@lines != 2 || $lines[0] !~ /^Filesystem\s+1024-blocks\b/ ||
      $lines[1] !~ /^.+?\s+(\d+)\s+\d+\s+(\d+)\s+\d+%\s+\/.*$/) {
    die "Malformed df -Pk response\n";
  }
  return {capacity=>$1 * 1024,free=>$2 * 1024};
}

sub _capacity ($path,$probe) {
  return QBTL::Process::Probe::checked('df',$path,sub {
    my $data = $probe->($path);
    if (ref($data) ne 'HASH' || ($data->{capacity} // '') !~ /\A[1-9][0-9]*\z/ ||
        ($data->{free} // '') !~ /\A[0-9]+\z/ || $data->{free} > $data->{capacity}) {
      die "Invalid or unavailable storage capacity\n";
    }
    return {capacity=>$data->{capacity},free=>$data->{free}};
  });
}

sub summarize ($class, $items, $reserve, $probe = \&_available) {
  my ($floor,$percent) = ref $reserve ? @{$reserve}{qw(bytes percent)} : ($reserve,2);
  my (%dirs,%volumes,%actions);
  my ($count,$total,$largest,$cross) = (0) x 4;
  for my $row (@$items) {
    next if $row->{status} =~ /^(cancelled|completed|stale|transferred)$/;
    my $dir = dirname($row->{destination_path});
    my $size = $row->{size};
    $count++;
    $total += $size;
    $largest = $size if $size > $largest;
    $actions{$row->{action}}{count}++;
    $actions{$row->{action}}{bytes} += $size;
    if (!exists $dirs{$dir}) {
      my $parent = -d $dir ? $dir : dirname($dir);
      my @s = stat $parent;
      my $ok = @s && !-l $dir && (!-e $dir || -d $dir) && -w $parent && -x $parent;
      my $device = $ok ? "$s[0]" : "unavailable:$dir";
      $dirs{$dir} = $device;
      $volumes{$device} //= {
        %{ $ok ? (_capacity($parent,$probe) // {}) : {} }, required=>0,
        directories=>[], bytes=>0,
      };
      push @{$volumes{$device}{directories}}, $dir;
    }
    my $vol = $volumes{$dirs{$dir}};
    $vol->{bytes} += $size;
    if ($row->{device} ne $dirs{$dir}) {
      $vol->{required} += 4096 * int(($size+4095)/4096);
      $cross += $size;
    }
  }
  for my $v (values %volumes) {
    if (!$v->{capacity} || !defined $v->{free}) {
      $v->{state} = 'unavailable';
      next;
    }
    my $relative = ceil($v->{capacity} * $percent / 100);
    $v->{reserve} = $relative >= $floor ? $relative : $floor;
    $v->{basis} = $relative >= $floor ? "$percent% of capacity" : 'fixed minimum';
    $v->{usable} = $v->{free} > $v->{reserve} ? $v->{free} - $v->{reserve} : 0;
    $v->{state} = $v->{free} < $v->{required} + $v->{reserve}
      ? 'insufficient' : 'sufficient';
  }
  return { count=>$count, bytes=>$total, largest=>$largest, cross=>$cross,
           actions=>\%actions, volumes=>\%volumes };
}

1;
