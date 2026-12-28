package QBTL::Process::Backup;

use v5.40;
use common::sense;
use QBTL::Process::FileIO ();
use feature qw( signatures );
use Cwd qw( abs_path );
use Digest::MD5;
use QBTL::DB::Queue;
use File::Compare qw( compare );
use QBTL::InfoHash qw( valid_hash );
use QBTL::Process::Errors qw( report_error );
use QBTL::Process::Plan ();

# This report deliberately has no queue or database handle. qBittorrent owns
# every entry here. Only the explicit single-file command below can move one.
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
      condition=>$parsed->{condition},errno=>$parsed->{errno},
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
    if (!@src || !@dst) {
      report_error(operation=>'BT_backup comparison',path=>$path,keeper_path=>$other,
        message=>'Comparison path unavailable',condition=>'filesystem_failed');
      next;
    }
    if (-l $other || ($src[0] == $dst[0] && $src[1] == $dst[1])) { next; }
    my $cmp = QBTL::Process::FileIO::compare_files($path,$other,'BT_backup comparison');
    if ($cmp < 0) { next; }
    if ((QBTL::Process::Plan::fingerprint($other) // '') ne $row->{fingerprint}) {
      report_error(operation=>'BT_backup comparison',path=>$other,
        message=>'Keeper changed during inspection',condition=>'filesystem_failed');
      next;
    }
    if ($cmp == 0) {
      push @{$result->{matches}},$other;
    } else {
      $result->{variants}++;
    }
  }
  if ((QBTL::Process::Plan::fingerprint($path) // '') ne $before) {
    report_error(operation=>'BT_backup comparison',path=>$path,
      message=>'Source changed during inspection',condition=>'filesystem_failed');
    return {name=>$name,status=>'changed during inspection',matches=>[],variants=>0};
  }
  if (@{$result->{matches}}) {
    $result->{status} = 'duplicate candidate';
  } elsif ($result->{variants}) {
    $result->{status} = 'review metadata variants';
  }
  return $result;
}

# Never relax the batch engine's blanket BT_backup exclusion. Require a
# named external keeper AND a separate canonical pair in the client directory.
sub relocate ($root,$name,$copy,$dry,$db_path=undef) {
  my $dir = "$ENV{HOME}/Library/Application Support/qBittorrent/BT_backup";
  my $bin = "$root/queued_for_deletion";
  if ($name !~ m{\A[^/[:cntrl:]]+[.]torrent\z}i ||
      $name =~ /\A[0-9a-f]{40,}[.]torrent\z/i || -l $dir || -l $bin || !-d $bin) {
    die "Protected backup name or unavailable directory\n";
  }
  my $src = "$dir/$name";
  my $target = "$bin/$name";
  if (-e $target || -l $target) { die "Queue destination already exists\n"; }
  my $keeper = abs_path($copy);
  if (!$keeper || -l $copy || $keeper !~ /[.]torrent\z/i ||
      $keeper =~ m{/(?:BT_backup|queued_for_deletion|queued_for_restoration|problem_torrents)/}i) {
    die "Expected an independent keeper outside protected directories\n";
  }
  my $fp = QBTL::Process::Plan::fingerprint($src);
  my $kp = QBTL::Process::Plan::fingerprint($keeper);
  if (!$fp || !$kp || (stat $src)[0] != (stat $bin)[0] ||
      ((stat $src)[0] == (stat $keeper)[0] && (stat $src)[1] == (stat $keeper)[1])) {
    die "Need independent regular files and a same-volume queue\n";
  }
  my $parser = QBTL::Local::Parser->new;
  my $parsed = $parser->parse_file($src);
  my $hash = $parsed->{hash};
  if (!$parsed->{ok} || !valid_hash($hash,'backup relocation',path=>$src)) {
    die "Invalid backup torrent\n";
  }
  my $canonical = "$dir/$hash.torrent";
  my $resume = "$dir/$hash.fastresume";
  if (-l $canonical || !-f $canonical || -l $resume || !-f $resume ||
      (stat $canonical)[1] == (stat $src)[1] ||
      ($parser->parse_file($canonical)->{hash} // '') ne $hash) {
    die "Missing or inconsistent canonical backup pair\n";
  }
  open my $fh,'<:raw',$src or die "Cannot read $src: $!";
  my $md5 = Digest::MD5->new->addfile($fh)->hexdigest;
  close $fh or die "Cannot close $src: $!";
  if (compare($src,$keeper) != 0 ||
      (QBTL::Process::Plan::fingerprint($src) // '') ne $fp ||
      (QBTL::Process::Plan::fingerprint($keeper) // '') ne $kp) {
    die "Keeper differs or file changed during verification\n";
  }
  if (!$dry) {
    QBTL::DB::Queue->new($root)->move_into('queued_for_deletion',$src,$target,
      inventory_db=>$db_path,hash=>$hash,keeper_path=>$keeper,reason=>'verified BT_backup duplicate',
      duplicate=>{md5=>$md5,fingerprint=>$fp,keeper_path=>$keeper,keeper_fingerprint=>$kp});
  }
  return $target;
}

1;
