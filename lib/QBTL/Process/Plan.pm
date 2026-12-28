package QBTL::Process::Plan;

use v5.40;
use common::sense;
use QBTL::InfoHash qw( valid_hash );
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );
use Cwd qw( abs_path );
use Digest::MD5;
use Encode qw( decode FB_CROAK );
use File::Basename qw( basename dirname );
use File::Compare qw( compare );
use File::Spec;
use Time::HiRes qw( lstat );
use Unicode::Normalize qw( NFC );

my %dest = (
  duplicates  => 'queued_for_deletion',
  problems    => 'problem_torrents',
  restoration => 'queued_for_restoration',
  consolidate => 'torrents',
);

sub new ( $class, %arg ) {
  my $root = $arg{root} // die "Installation root required\n";
  my %enabled = %{$arg{options} // {}};
  %enabled = map { $_ => 1 } keys %dest if $enabled{consolidate};
  my $all = !grep { $enabled{$_} } keys %dest;
  return bless {
    %arg, root => File::Spec->rel2abs($root), enabled => \%enabled, all => $all,
    real_pool => _text(abs_path("$root/torrents")),
    items => [], errors => [], seen => {}, groups => {}, files => [],
    counts => {map { $_ => 0 } qw(protected cached hashed parsed duplicates skipped)},
  }, $class;
}

sub _text ($value) {
  return $value if !defined $value || utf8::is_utf8($value);
  return decode('UTF-8', $value, FB_CROAK);
}

sub _stat ($path) {
  my @s = lstat $path;
  return unless @s && -f _;
  return {
    size => $s[7], mtime => $s[9], device => "$s[0]",
    fingerprint => join(':', @s[0,1,7], map { sprintf '%.9f', $_ } @s[9,10]),
  };
}

sub fingerprint ($path) {
  my $st = _stat($path);
  return $st ? $st->{fingerprint} : undef;
}

sub _under ($path, $dir) {
  return defined $dir && length $dir && index("$path/", "$dir/") == 0;
}

sub _identify ($self, $path, $cache) {
  $path = _text($path);
  return if $self->{seen}{$path}++;
  if ($path =~ m{(?:^|/)(?:BT_backup|queued_for_deletion|queued_for_restoration|problem_torrents)(?:/|$)}i
      || -l $path || $path !~ /\.torrent\z/i) {
    $self->{counts}{protected}++;
    return;
  }
  my $st = _stat($path) or die "Unavailable or nonregular file: $path\n";
  my $real = _text(abs_path($path));
  die "Cannot resolve $path\n" unless defined $real;
  if ($real =~ m{(?:^|/)(?:BT_backup|queued_for_deletion|queued_for_restoration|problem_torrents)(?:/|$)}i
      || $self->{resolved}{$real}++) {
    $self->{counts}{protected}++;
    return;
  }
  my $pool = _under($real, $self->{real_pool}) || _under($path, "$self->{root}/torrents") || _under($path, $self->{pool});
  my $old = $cache->{$path};
  my $md5;
  if ($old && ($old->{fingerprint} // '') eq $st->{fingerprint} && $old->{md5}) {
    $md5 = $old->{md5};
    $self->{counts}{cached}++;
  } else {
    open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
    $md5 = Digest::MD5->new->addfile($fh)->hexdigest;
    close $fh or die "Cannot close $path: $!\n";
    die "Changed while hashing: $path\n" if (fingerprint($path) // '') ne $st->{fingerprint};
    $self->{counts}{hashed}++;
    $old = undef;
  }
  my $row = { %$st, path => $path, md5 => $md5, pool => $pool, old => $old };
  push @{$self->{files}}, $row;
  push @{$self->{groups}{"$md5:$st->{size}"}}, $row;
}

sub discover ($self, $paths, $cache) {
  for my $path (@$paths) {
    eval { $self->_identify($path, $cache); 1 } or do {
      my $failure = "$@";
      report_error( root => $self->{root}, operation => 'identify torrent',
                    path => $path, message => $failure );
      push @{$self->{errors}}, $failure;
    };
  }
}

# Only use identities from a successful post-migration scan. Never infer
# whole-file equality from a torrent name or infohash alone.
sub cached ($self, $cache, $qbt, $scope) {
  $scope = File::Spec->rel2abs($scope) if defined $scope;
  my (%metadata,%failures);
  for my $row (values %$cache) {
    if ($row->{md5} && defined $row->{parse_problem} && !$row->{parse_ok}) {
      # Only the pre-cull keeper has a parse record. Include copies with
      # the same digest and length in the deferred, cached plan.
      $failures{$row->{md5}}{$row->{size} // ''} = $row->{parse_problem};
    }
    next unless $row->{md5} && $row->{parse_ok};
    $metadata{$row->{md5}} = $row;
  }
  for my $path (sort keys %$cache) {
    next if defined $scope && !_under($path,$scope);
    next if $path =~ m{(?:^|/)(?:BT_backup|queued_for_deletion|queued_for_restoration|problem_torrents)(?:/|$)}i;
    my $row = $cache->{$path};
    next unless $row->{fingerprint} && $row->{md5};
    $row->{device} = (split /:/, $row->{fingerprint})[0];
    $row->{pool} = _under($path,"$self->{root}/torrents") || _under($path,$self->{pool});
    $self->{counts}{cached}++;
    my $problem = $row->{parse_problem};
    if (!defined $row->{parse_ok} && !$row->{hash} && exists $failures{$row->{md5}}) {
      $problem = $failures{$row->{md5}}{$row->{size} // ''};
    }
    if (defined $problem && !$row->{parse_ok}) {
      # Replay the decision without reporting a historical error again.
      local $QBTL::Process::Errors::PREVIEW = 1;
      my $decision = report_error(message=>$problem,path=>$path,operation=>'cached parse');
      $self->_plan_failure($decision,$problem,$row);
      next;
    }
    if ( !valid_hash($row->{hash},'cached inventory',path=>$path,root=>$self->{root}) ) { next; }
    my $meta = $metadata{$row->{md5}};
    next unless $meta && $row->{hash} && $row->{hash} eq $meta->{hash};
    $row->{torrent_name} = $meta->{torrent_name};
    push @{$self->{groups}{$row->{md5}}}, $row;
  }
  for my $key (sort keys %{$self->{groups}}) {
    my @group = sort { _rank($a) <=> _rank($b) || $a->{path} cmp $b->{path} }
                     @{$self->{groups}{$key}};
    my $keeper = shift @group;
    for my $other (@group) {
      $self->{counts}{duplicates}++;
      $self->_propose('duplicates',$other,'cached digest match',$keeper);
    }
    $self->_propose('consolidate', $keeper, 'cached inventory') unless $qbt->{$keeper->{hash}};
  }
  $self->{restoration_note} = 'Cached only: live membership required, restoration skipped'
    if $self->{all} || $self->{enabled}{restoration};
  for my $op (@{$self->{items}}) {
    $op->{status} = 'deferred';
    $op->{last_error} = 'Cached only, recheck source and keeper';
  }
}

sub _rank ($row) {
  my $base = basename($row->{path});
  return 0 if $row->{pool};
  return 2 if $base =~ /(?:[-_. ](?:copy(?:[- ]?\d+)?|\d+)| ?\(\d+\))\.torrent\z/i;
  return 1;
}

sub _propose ($self, $action, $row, $reason, $keeper = undef) {
  return if $row->{pool};
  return unless $self->{all} || $self->{enabled}{$action};
  push @{$self->{items}}, {
    action => $action, reason => $reason, source_path => $row->{path},
    directory => "$self->{root}/$dest{$action}",
    keeper_path => $keeper ? $keeper->{path} : undef,
    keeper_fingerprint => $keeper ? $keeper->{fingerprint} : undef,
    status => 'pending', last_error => undef,
    map { $_ => $row->{$_} } qw(md5 size mtime hash torrent_name fingerprint device)
  };
}

# The handler determines eligibility. _propose still enforces category
# selection and pool protection. No disposition here executes a move.
sub _plan_failure ($self,$decision,$problem,@rows) {
  if ($decision && ($decision->{action} // '') eq 'problem_torrent'
      && $decision->{quarantinable}) {
    for my $row (@rows) {
      $self->_propose('problems',$row,"parse error $decision->{code}");
    }
    return;
  }
  if (!$decision || !$decision->{action}) {
    push @{$self->{errors}}, "Unclassified $rows[0]{path}: " . ($problem // 'unknown');
  }
}

# Pre-cull only identical bytes. Different outer metadata stays independent.
sub classify ($self, $parser, $store) {
  for my $key (sort keys %{$self->{groups}}) {
    my @group = sort { _rank($a) <=> _rank($b) || $a->{path} cmp $b->{path} }
                     @{$self->{groups}{$key}};
    my $keeper = shift @group;
    my $path = $keeper->{path};
    my $cached = $keeper->{old};
    my $parse;
    if ($cached && $cached->{parse_ok}) {
      $self->{counts}{skipped}++;
      $parse = { ok => 1, hash => $cached->{hash}, torrent_name => $cached->{torrent_name} };
    } else {
      $parse = eval { $parser->parse_file($path) };
      if (!$parse) {
        my $failure = $@ || 'Parser returned no result';
        if ( $self->{on_parse_exception} ) {
          $self->{on_parse_exception}->( $path, $failure );
        }
        push @{$self->{errors}}, "Cannot parse $path: $failure";
        next;
      }
      # A transient filesystem failure says nothing about the file format.
      # Do not persist a parse verdict or propose moving any of its copies.
      if (($parse->{condition} // '') eq 'filesystem_failed') {
        report_error(root=>$self->{root},operation=>'read torrent',path=>$path,
          condition=>$parse->{condition},errno=>$parse->{errno},message=>$parse->{problem});
        push @{$self->{errors}}, "Cannot read $path: $parse->{problem}";
        next;
      }
      $self->{counts}{parsed}++;
      for my $field (qw(torrent_name payload_root_name payload_probe_name payload_probe_path)) {
        next unless defined $parse->{$field};
        my $text = eval { _text($parse->{$field}) };
        if ( $@ ) {
          report_error( root => $self->{root}, path => $path, operation => 'decode torrent metadata',
                        message => "Invalid text encoding in $field" );
        }
        $parse->{$field} = $text if defined $text;
      }
    }
    if ((fingerprint($path) // '') ne $keeper->{fingerprint}) {
      report_error( root => $self->{root}, message => "Keeper changed", path => $path,
                    operation => 'classify duplicates' );
      push @{$self->{errors}}, "Keeper changed: $path";
      next;
    }
    if ( $parse->{ok} && !valid_hash($parse->{hash},'classify torrent',path=>$path,root=>$self->{root}) ) {
      push @{$self->{errors}}, "Invalid infohash for $path";
      next;
    }
    my $decision;
    if (!$cached || !$cached->{parse_ok}) {
      $decision = $store->($keeper,$parse);
    }
    if (!$parse->{ok}) {
      $self->_plan_failure($decision,$parse->{problem},$keeper,@group);
      next;
    }
    @{$keeper}{qw(hash torrent_name)} = @{$parse}{qw(hash torrent_name)};
    for my $other (@group) {
      my $cmp = compare($path,$other->{path});
      if ($cmp < 0) {
        report_error(root=>$self->{root},path=>$other->{path},keeper_path=>$path,
          condition=>'filesystem_failed',operation=>'compare duplicate',errno=>0+$!,
          message=>"Comparison failed: $!");
        push @{$self->{errors}}, "Comparison unavailable: $other->{path}";
        next;
      }
      if ($cmp != 0 ||
          (fingerprint($path) // '') ne $keeper->{fingerprint} ||
          (fingerprint($other->{path}) // '') ne $other->{fingerprint}) {
        report_error( root => $self->{root}, message => "Cannot verify duplicate", path => $other->{path},
                    operation => 'classify duplicates' );
        push @{$self->{errors}}, "Cannot verify duplicate: $other->{path}";
        next;
      }
      @{$other}{qw(hash torrent_name)} = @{$keeper}{qw(hash torrent_name)};
      $self->{counts}{duplicates}++;
      $self->_propose('duplicates', $other, 'byte-identical duplicate', $keeper);
    }
    push @{$self->{keepers}{$parse->{hash}}}, $keeper;
  }
}

# Restoration supplies missing metadata to an existing qBt entry. Export
# folder repair and display names are independent of this decision.
sub needs_metadata ($row) {
  return $row && defined $row->{total_size} && "$row->{total_size}" eq '-1';
}

sub valid_source ($parser, $row) {
  my $path = $row->{path} // $row->{source_path};
  my $parsed = eval { $parser->parse_file($path) };
  if ( $@ ) {
    report_error( message => "$@", path => $path, operation => 'validate repair source' );
  }
  if ($parsed && $parsed->{condition}) {
    report_error(operation=>'validate repair source',path=>$path,condition=>$parsed->{condition},
      message=>$parsed->{problem},errno=>$parsed->{errno});
  }
  return $parsed && $parsed->{ok} && $parsed->{recovery_metadata_ok}
    && valid_hash($row->{hash},'source inventory',path=>$path)
    && valid_hash($parsed->{hash},'source parser',path=>$path)
    && $parsed->{hash} eq $row->{hash}
    && (fingerprint($path) // '') eq $row->{fingerprint};
}

# Get one snapshot after discovery, outside inventory write transactions.
# Group by infohash across MD5 variants and reparse the selected source
# even on cache hits. Never submit a torrent during planning.
sub finish ($self, $parser, $snapshot, $fetch) {
  return unless $self->{all} || $self->{enabled}{restoration};
  my $live = $fetch ? eval { $fetch->() } : undef;
  if ( $fetch && $@ ) {
    report_error( root => $self->{root}, message => "$@", operation => 'restoration inventory' );
  }
  if (!defined $live) {
    $self->{restoration_note} = 'Live qBittorrent inventory unavailable, restoration skipped';
    push @{$self->{errors}}, $self->{restoration_note} if $self->{enabled}{restoration};
  } else {
    $self->{live} = $live;
  }
  my $membership = $live // $snapshot;
  my $selected = 0;
  for my $hash (sort keys %{$self->{keepers}}) {
    my $keepers = $self->{keepers}{$hash};
    if (!exists $membership->{$hash}) {
      $self->_propose('consolidate', $_, 'eligible for optional consolidation') for @$keepers;
      next;
    }
    next unless $live && needs_metadata($live->{$hash});
    for my $row (sort { _rank($a) <=> _rank($b) || $a->{path} cmp $b->{path} } @$keepers) {
      next if $row->{pool} || !valid_source($parser, $row);
      $self->_propose('restoration', $row, 'Loaded in qBittorrent with total_size = -1');
      $selected++;
      last;
    }
  }
  if ($live) {
    my $loaded = scalar keys %$live;
    my $broken = grep { needs_metadata($_) } values %$live;
    my $missing = $broken - $selected;
    $self->{restoration_note} = "Live qBittorrent: $loaded loaded, $broken with total_size=-1, "
      . "$selected unique restoration candidates, $missing without an eligible file in scope";
  }
}

# A plan never creates a directory. Reserve names against existing and pending files.
sub destinations ($self, $reserved) {
  my %used = map { NFC(fc($_)) => 1 } @$reserved;
  my %next;
  for my $op (sort { $a->{source_path} cmp $b->{source_path} } @{$self->{items}}) {
    my $base = basename($op->{source_path});
    my $existing = -d $op->{directory} ? $op->{directory} : $self->{root};
    $op->{destination_device} = (stat $existing)[0];
    $base =~ s/\.torrent\z//i;
    my $stem = "$op->{directory}/$base";
    if (!-w $existing || !-x $existing || -l $op->{directory} || (-e $op->{directory} && !-d $op->{directory})) {
      $op->{status} = 'deferred';
      $op->{last_error} = 'unsafe destination directory';
    }
    while (1) {
      my $n = ++$next{$stem};
      my $target = $stem . ($n > 1 ? "-$n" : '') . '.torrent';
      next if $used{NFC(fc($target))} || -e $target || -l $target;
      $used{NFC(fc($target))} = 1;
      $op->{destination_path} = $target;
      last;
    }
  }
}

1;
