package QBTL::Process::Backup;

use v5.40;
use common::sense;
use feature qw( signatures );
use File::Compare qw( compare );
use QBTL::InfoHash qw( valid_hash );
use QBTL::Process::Errors qw( report_error );
use QBTL::Process::Plan ();

# This report deliberately has no queue or database handle. qBittorrent owns
# every entry here, including misplaced files and unpaired client state.
sub inspect ($dir, $parser, $files) {
  my $report = { pairs=>0, torrents=>0, fastresume=>0, ignored=>0,
    torrent_only=>[], fastresume_only=>[], unusual=>[], invalid_resume=>[], unknown=>[] };
  my %stem;
  my $ok = eval {
    opendir my $dh, $dir or die "Cannot open BT_backup: $!";
    while (1) {
      $! = 0;
      my $name = readdir $dh;
      if (!defined $name) {
        if ($!) { die "Cannot read BT_backup: $!"; }
        last;
      }
      if ($name eq '.' || $name eq '..') { next; }
      my $path = "$dir/$name";
      if (-l $path || !-f $path) {
        push @{$report->{unknown}}, $name;
        next;
      }
      if ($name eq 'queue' || $name eq '.DS_Store') {
        $report->{ignored}++;
        next;
      }
      if ($name =~ /\A([0-9a-f]{40})[.](torrent|fastresume)\z/) {
        $stem{$1}{$2} = 1;
      } elsif ($name =~ /[.]torrent\z/i) {
        push @{$report->{unusual}}, _evaluate($path,$name,$parser,$files);
      } elsif ($name =~ /[.]fastresume\z/i) {
        push @{$report->{invalid_resume}}, $name;
        report_error(operation=>'BT_backup housekeeping',path=>$path,
          message=>'Noncanonical fastresume filename');
      } else {
        push @{$report->{unknown}}, $name;
      }
    }
    closedir $dh or die "Cannot close BT_backup: $!";
    1;
  };
  if (!$ok) {
    my $error = "$@";
    report_error(operation=>'BT_backup housekeeping',path=>$dir,message=>$error);
    return {error=>$error};
  }
  for my $hash (sort keys %stem) {
    my $entry = $stem{$hash};
    if ($entry->{torrent} && $entry->{fastresume}) {
      $report->{pairs}++;
    } elsif ($entry->{torrent}) {
      push @{$report->{torrent_only}}, $hash;
    } else {
      push @{$report->{fastresume_only}}, $hash;
    }
  }
  $report->{torrents} = $report->{pairs} + @{$report->{torrent_only}} + @{$report->{unusual}};
  $report->{fastresume} = $report->{pairs} + @{$report->{fastresume_only}} + @{$report->{invalid_resume}};
  return $report;
}

sub _evaluate ($path,$name,$parser,$files) {
  my $result = {name=>$name, matches=>[], variants=>0, status=>'investigate'};
  my $before = QBTL::Process::Plan::fingerprint($path);
  my $parsed = eval { $parser->parse_file($path) };
  if (!$before || !$parsed || !$parsed->{ok}) {
    $result->{status} = 'unreadable or invalid torrent';
    report_error(operation=>'BT_backup housekeeping',path=>$path,
      message=>$@ || $parsed->{problem} || $result->{status});
    return $result;
  }
  my $hash = $parsed->{hash};
  if (!valid_hash($hash,'BT_backup housekeeping',path=>$path)) { return $result; }
  $result->{hash} = $hash;
  my @src = stat $path;
  # Use only actually discovered, classified files. Stale database rows
  # and other client backups cannot establish an independent keeper.
  for my $row (@$files) {
    if (($row->{hash} // '') ne $hash) { next; }
    my $other = $row->{path};
    my @dst = stat $other;
    if (!@src || !@dst || -l $other || ($src[0] == $dst[0] && $src[1] == $dst[1])) { next; }
    my $cmp = compare($path,$other);
    if ($cmp < 0 || (QBTL::Process::Plan::fingerprint($other) // '') ne $row->{fingerprint}) { next; }
    if ($cmp == 0) {
      push @{$result->{matches}},$other;
    } else {
      $result->{variants}++;
    }
  }
  if ((QBTL::Process::Plan::fingerprint($path) // '') ne $before) {
    return {name=>$name,status=>'changed during inspection',matches=>[],variants=>0};
  }
  if (@{$result->{matches}}) {
    $result->{status} = 'duplicate candidate';
  } elsif ($result->{variants}) {
    $result->{status} = 'review metadata variants';
  }
  return $result;
}

1;
