package QBTL::Process::Local;

use v5.40;
use common::sense;
use QBTL::DB::Inventory ();
use feature qw( signatures );

use Time::HiRes    qw( time );
use File::Basename qw( basename );
use File::Spec;
use QBTL::Process::Plan;
use QBTL::Process::Backup ();
use QBTL::DB::Execution;
use DBI;

use QBTL::DB;
use QBTL::Local::Parser;
use QBTL::Local::Scanner;
use QBTL::Process::WithDB;
use QBTL::Process::Errors qw(
    ERR_TORRENT_BDECODE_FAILED
    begin_error_run
    has_error
    report_error
    error_run_summary
);

sub new ( $class, %arg ) {
  $arg{db_process} //= QBTL::Process::WithDB->new( db_path => $arg{db_path}, );
  $arg{parser}     //= QBTL::Local::Parser->new;
  $arg{scanner} //=
      QBTL::Local::Scanner->new( search_tool => $arg{search_tool}, );

  return bless \%arg, $class;
}

sub db_process ( $self ) { return $self->{db_process}; }

sub _elapsed ( $started ) { return sprintf( '%.2f', time - $started ); }

sub reset ( $self, %arg ) {
  my $db      = QBTL::DB->new( db_path => $self->{db_path} );
  my $connect = $db->connect;

  return {
          ok       => 0,
          status   => 'db_connect_failed',
          problems => $connect->{problems} // [],}
      if !$connect->{ok};

  my $reset = $db->local_flush_evidence( $connect->{dbh} );

  $connect->{dbh}->disconnect;

  return {
          ok    => 0,
          reset => $reset,
          scan  => undef,}
      if !$reset->{ok};

  my $scan = $self->scan( threshold => $arg{threshold}, );

  return {
          ok    => $scan->{ok} ? 1 : 0,
          reset => $reset,
          scan  => $scan,};
}

sub parser ( $self ) { return $self->{parser}; }

sub scanner ( $self ) { return $self->{scanner}; }

sub refresh ( $self, %arg ) {
  return $self->_scan_common( %arg, refresh_only => 1, );
}

sub scan ( $self, %arg ) {
  return $self->_scan_common( %arg, refresh_only => 0, );
}

sub _backup_report ($self,$plan) {
  my $dir = $self->{backup_dir} // ($ENV{HOME} // '') . '/Library/Application Support/qBittorrent/BT_backup';
  if (!-e $dir && $!{ENOENT}) { return undef; }
  return QBTL::Process::Backup::inspect($dir,$self->parser,$plan->{files} // []);
}

sub _scan_common ( $self, %arg ) {
  begin_error_run();
  my $root = $self->{install_root} // File::Basename::dirname( $self->{db_path} );
  local $QBTL::Process::Errors::ROOT = $root;
  local $QBTL::Process::Errors::PREVIEW = $arg{dry_run} || $QBTL::Process::Errors::PREVIEW;
  local $ENV{QBTL_LOG_DIR} = $ENV{QBTL_LOG_DIR} || "$root/logs";
  my $started      = time;
  my $threshold    = $arg{threshold} // 20;
  my $refresh_only = $arg{refresh_only} ? 1 : 0;
  my $scan = $arg{cached} ? {ok=>1} : $self->scanner->scan_torrents(path=>$arg{path});

  if ( !$scan->{ok} ) {
    for my $problem ( @{ $scan->{problems} // [] } ) {
      my $condition = $scan->{backend} eq 'path' ? 'filesystem_failed' : 'subprocess_failed';
      report_error(operation=>'discovery',path=>$arg{path},message=>$problem,
                   condition=>$condition,errno=>$scan->{errno},operation_status=>'failed');
    }
    return {
            ok               => 0,
            action           => $refresh_only ? 'local_refresh' : 'local_scan',
            backend          => $scan->{backend},
            target           => $scan->{path},
            search_tool      => $scan->{search_tool},
            seen             => $scan->{count} // 0,
            stored           => 0,
            parsed           => 0,
            parse_problems   => 0,
            skipped_known    => 0,
            skipped_excluded => 0,
            total            => 0,
            elapsed          => _elapsed( $started ),
            problems         => $scan->{problems} // [],};
  }

  my $plan = QBTL::Process::Plan->new(
    root => $self->{install_root} // File::Basename::dirname($self->{db_path}),
    on_parse_exception => sub ( $path, $exception ) {
      has_error( path => $path, message => $exception, source => __FILE__, line => __LINE__ );
    },
    pool => $self->{pool}, options => $arg{options} // $self->{options},
  );
  if ($arg{dry_run} || $arg{cached}) {
    delete $plan->{on_parse_exception};
    my $dbh = -f $self->{db_path} ? DBI->connect(
      "dbi:SQLite:dbname=$self->{db_path}", '', '',
      {sqlite_open_flags=>1, sqlite_unicode=>1, RaiseError=>1, PrintError=>0}) : undef;
    my ($cache, $qbt) = _planning_cache($dbh);
    if ($arg{cached}) {
      $plan->cached($cache,$qbt,$arg{path});
      die "No cached identities in scope. Run a connected local scan first.\n"
        unless $plan->{counts}{cached};
      if ($arg{dry_run}) {
        QBTL::DB::Execution->preview($plan);
      } else {
        $plan->{batch_id} = QBTL::DB::Execution->new($plan->{root},$self->{max_batch_size})->save(
          $plan, 'Cached: ' . ($arg{path} // 'all'));
      }
      return {ok=>1, plan=>$plan, cached=>1};
    }
    $plan->discover($scan->{types}{torrent}{paths}, $cache);
    $plan->classify($self->parser, sub ($keeper,$parse) {
      if (!$parse->{ok}) { return _report_parse_error($parse,$keeper->{path}); }
      return;
    });
    $plan->finish($self->parser, $qbt, $self->{live_inventory});
    QBTL::DB::Execution->preview($plan);
    if (-f $self->{db_path}) {
      $plan->{inventory} = QBTL::DB::Inventory::reconcile($root,$self->{db_path},
        scope=>$arg{path},dry_run=>1);
    }
    $plan->{backup} = $self->_backup_report($plan);
    return {ok => !@{$plan->{errors}}, plan => $plan, dry_run => 1,
            problems => $plan->{errors}, elapsed => _elapsed($started)};
  }

  return $self->db_process->with_db(
    sub ( $db, $dbh ) {
      my ($cache,$qbt) = _planning_cache($dbh);
      $plan->discover($scan->{types}{torrent}{paths}, $cache);
      my @problem;
      my @parse_problem_detail;
      my ($parsed, $parse_problem, $fastresume_stored, $fastresume_parsed,
          $fastresume_parse_problem, $fastresume_skipped_excluded,
          $fastresume_skipped_known) = (0) x 7;
      my %fastresume_decode_skipped;
      my $counts = $plan->{counts};
      my $stored = scalar @{$plan->{files}};
      my $torrent_classified = $scan->{types}{torrent}{count};
      my $skipped_known = $counts->{cached};
      my $skipped_excluded = $counts->{protected};
      my %torrent_culled;
      my $backend = $scan->{backend};
      $db->_in_transaction($dbh, sub {
        my $upsert = $dbh->prepare(q{
          INSERT INTO LOC_torrents (path,seen,backend,md5,size,mtime,fingerprint)
          VALUES (?,1,?,?,?,?,?)
          ON CONFLICT(path) DO UPDATE SET seen=1,backend=excluded.backend,
            md5=excluded.md5,size=excluded.size,mtime=excluded.mtime,
            fingerprint=excluded.fingerprint,hash=NULL
        });
        my $invalidate = $dbh->prepare('DELETE FROM LOC_torrents_info_index WHERE path=?');
        for my $row (@{$plan->{files}}) {
          next if $row->{old};
          $invalidate->execute($row->{path}) if exists $cache->{$row->{path}};
          $upsert->execute($row->{path},$backend,@{$row}{qw(md5 size mtime fingerprint)});
        }
        $plan->classify($self->parser, sub ($keeper, $parse) {
          my $result = $self->_store_torrent_contents(
            db=>$db, dbh=>$dbh, path=>$keeper->{path}, parse=>$parse, problems=>\@problem);
          $parsed++ if $result->{parsed};
          if ($result->{parse_problem}) {
            $parse_problem++;
            push @parse_problem_detail, $result->{parse_problem_detail};
          }
          die "Could not save torrent metadata\n" unless $result->{parse_problem} || $result->{parsed};
          return $result->{disposition};
        });
        delete $plan->{on_parse_exception};
        my $link = $dbh->prepare('UPDATE LOC_torrents SET hash=? WHERE path=?');
        for my $row (@{$plan->{files}}) {
          next unless $row->{hash};
          next if $row->{old} && ($row->{old}{hash} // '') eq $row->{hash};
          $link->execute($row->{hash},$row->{path});
        }
        for my $path (@{$scan->{types}{fastresume}{paths} // []}) {
          my $excluded = _broad_excluded_reason($path);
          if ($refresh_only && $dbh->selectrow_array(
              'SELECT 1 FROM LOC_torrents_fastresume WHERE path=?',undef,$path)) {
            $fastresume_skipped_known++;
            next;
          }
          my $result = $self->_store_fastresume_path(
            db=>$db, dbh=>$dbh, path=>$path, backend=>$backend,
            problems=>\@problem, parse=>!$excluded);
          $fastresume_stored++ if $result->{stored};
          if ($excluded) {
            $fastresume_skipped_excluded++;
            $fastresume_decode_skipped{$excluded}++;
          }
          $fastresume_parsed++ if $result->{parsed};
          $fastresume_parse_problem++ if $result->{parse_problem};
        }
      });
      $plan->{inventory} = QBTL::DB::Inventory::reconcile($root,$self->{db_path},scope=>$arg{path});
      $plan->finish($self->parser, $qbt, $self->{live_inventory});
      $plan->{batch_id} = QBTL::DB::Execution->new($plan->{root},$self->{max_batch_size})->save(
        $plan, $arg{path} // 'Full local scan');
      $torrent_culled{presumed_duplicate} = $counts->{duplicates};
      $torrent_culled{previously_catalogued} = $counts->{skipped};
      for my $path (@{$scan->{types}{torrent}{paths}}) {
        my $reason = _broad_excluded_reason($path);
        $torrent_culled{$reason}++ if $reason;
      }
      my $torrent_content_attempted = $counts->{parsed};

      my $metadata_candidates = {
                                 ok         => 1,
                                 threshold  => $threshold,
                                 candidates => [],};

      my $backup = $plan->{backup} = $self->_backup_report($plan);

      my $torrent_metadata_total =
          $db->C_LOC_torrent_metadata_count( $dbh );

      return {
        ok              => @problem      ? 0               : 1,
        action          => $refresh_only ? 'local_refresh' : 'local_scan',
        backend         => $scan->{backend},
        scanner_backend => $scan->{backend},
        target          => $scan->{path},
        search_tool     => $scan->{search_tool},
        seen            => $scan->{count},

        torrent_seen       => $scan->{types}{torrent}{count} // 0,
        torrent_classified => $scan->{types}{torrent}{count} // 0,
        torrent_retained          => $stored - $counts->{duplicates},
        plan                       => $plan,
        torrent_content_attempted => $torrent_content_attempted,
        torrent_metadata_extracted => $parsed,
        torrent_metadata_total     => $torrent_metadata_total,
        torrent_culled     => \%torrent_culled,

        stored           => $stored,
        parsed           => $parsed,
        parse_problems       => $parse_problem,
        error_summary => error_run_summary(),
        parse_problem_summary => _parse_problem_summary( \@parse_problem_detail ),
        skipped_known    => $skipped_known,
        skipped_excluded => $skipped_excluded,
        fastresume_seen  => $scan->{types}{fastresume}{count} // 0,

        total => $db->C_LOC_torrents_count( $dbh ),

        fastresume_stored           => $fastresume_stored,
        fastresume_parsed           => $fastresume_parsed,
        fastresume_parse_problems   => $fastresume_parse_problem,
        fastresume_skipped_known    => $fastresume_skipped_known,
        fastresume_skipped_excluded => $fastresume_skipped_excluded,
        fastresume_decode_skipped   => \%fastresume_decode_skipped,

       #         fastresume_total => $db->C_local_fastresume_file_count( $dbh ),
        fastresume_total => $db->C_LOC_fastresume_file_count($dbh),

        bt_backup_exists => defined $backup ? 1 : 0,
        bt_backup => $backup,
        bt_backup_torrents => $backup ? $backup->{torrents} : undef,
        bt_backup_fastresume => $backup ? $backup->{fastresume} : undef,

        bt_backup_db_torrents   => undef,
        bt_backup_db_fastresume => undef,
        bt_backup_fs_torrents   => $backup ? $backup->{torrents} : undef,
        bt_backup_fs_fastresume => $backup ? $backup->{fastresume} : undef,

        elapsed             => _elapsed( $started ),
        problems            => \@problem,
        metadata_candidates => $metadata_candidates,};
    } );
}

sub _store_fastresume_path ( $self, %arg ) {
  my $db       = $arg{db};
  my $dbh      = $arg{dbh};
  my $path     = $arg{path};
  my $backend  = $arg{backend};
  my $problem  = $arg{problems};
  my $do_parse = exists $arg{parse} ? $arg{parse} : 1;
  my @stat     = stat( $path );

  if ( !@stat ) {
    my $failure = "stat failed for $path: $!";
    report_error(operation=>'fastresume stat',condition=>'filesystem_failed',
      message=>$failure,path=>$path,errno=>0+$!);
    push @$problem,$failure;
    return {stored => 0, parsed => 0, parse_problem => 0,};
  }

  my $store = eval {
    $db->S_LOC_torrents_fastresume(
                                    $dbh,
                                    path    => $path,
                                    size    => $stat[7],
                                    mtime   => $stat[9],
                                    backend => $backend, );
  };

  if ( $@ ) {
    my $error = has_error(
                           source  => __FILE__,
                           line    => __LINE__,
                           message => $@,
                           path    => $path, );
    push @$problem, $error->{message} if $error->{first};
    return {stored => 0, parsed => 0, parse_problem => 0,};
  }

  if ( !$store->{ok} ) {
    has_error( message => 'Fastresume store failed', source => __FILE__, line => __LINE__, path => $path );
    push @$problem, "Fastresume store failed for $path";
    return {
            stored        => 0,
            parsed        => 0,
            parse_problem => 0,};
  }

  if ( !$do_parse ) {
    return {
            stored        => 1,
            parsed        => 0,
            parse_problem => 0,};
  }

  my $parse = $self->parser->parse_file( $path );
  if (($parse->{condition} // '') eq 'filesystem_failed') {
    _report_parse_error($parse,$path);
    push @$problem,"Cannot read $path: $parse->{problem}";
    return {stored=>1,parsed=>0,parse_problem=>0};
  }

  if ( !$parse->{ok} ) {
    _report_parse_error( $parse, $path );
  }
  my $parse_store = eval {
    $db->update_local_fastresume_parse(
                                        $dbh,
                                        {
                                         path          => $path,
                                         hash          => $parse->{hash},
                                         parse_ok      => $parse->{ok} ? 1 : 0,
                                         parse_problem => $parse->{ok}
                                         ? undef
                                         : $parse->{problem},
                                        } );
  };

  if ( $@ ) {
    my $error = has_error(
                           source  => __FILE__,
                           line    => __LINE__,
                           message => $@,
                           path    => $path, );
    push @$problem, $error->{message} if $error->{first};
    return {stored => 1, parsed => 0, parse_problem => 0,};
  }

  if ( !$parse_store->{ok} ) {
    has_error( message => 'Fastresume parse store failed', source => __FILE__, line => __LINE__, path => $path );
    push @$problem, "fastresume parse store failed for $path";
    return {stored => 1, parsed => 0, parse_problem => 0,};
  }

  $self->_store_observed_keys(
                               db       => $db,
                               dbh      => $dbh,
                               path     => $path,
                               parse    => $parse,
                               label    => 'fastresume metadata',
                               problems => $problem, );

  return {
          stored        => 1,
          inserted      => 0,
          parsed        => $parse->{ok} ? 1 : 0,
          parse_problem => $parse->{ok} ? 0 : 1,};
}

sub _planning_cache ($dbh) {
  return ({},{}) unless $dbh;
  return ({},{}) unless $dbh->selectrow_array(
    "SELECT 1 FROM sqlite_master WHERE name='schema_migrations'");
  my ($version) = $dbh->selectrow_array('SELECT max(version) FROM schema_migrations');
  my $cache = $version >= 17 ? $dbh->selectall_hashref(q{
    SELECT l.path,l.hash,l.md5,l.fingerprint,l.size,l.mtime,i.parse_ok,i.parse_problem,i.torrent_name
    FROM LOC_torrents l LEFT JOIN LOC_torrents_info_index i ON l.path=i.path
  }, 'path') : {};
  my $qbt = $version >= 4 ? $dbh->selectall_hashref(
    'SELECT hash FROM API_torrents_info_index','hash') : {};
  return ($cache,$qbt);
}

sub _report_parse_error ( $parse, $path ) {
  return has_error(
    message => $parse->{problem} // 'unknown parse failure',
    condition => $parse->{condition}, errno => $parse->{errno}, operation=>'parse local file',
    path    => $path,
    source  => $parse->{problem_source} // 'QBTL::Local::Parser',
    line    => $parse->{problem_line},
  );
}

sub _store_torrent_contents ( $self, %arg ) {
  my ($db,$dbh,$path,$problem,$parse) = @arg{qw(db dbh path problems parse)};

  my $error;
  if ( !$parse->{ok} ) {
    $error = _report_parse_error( $parse, $path );
  }
  my $parse_result = eval {
    $db->S_LOC_torrent_parse_update(
                            $dbh,
                            {
                             path               => $path,
                             hash               => $parse->{hash},
                             torrent_name       => $parse->{torrent_name},
                             comment            => $parse->{comment},
                             announce           => $parse->{announce},
                             created_by         => $parse->{created_by},
                             creation_date      => $parse->{creation_date},
                             payload_kind       => $parse->{payload_kind},
                             payload_root_name  => $parse->{payload_root_name},
                             payload_file_count => $parse->{payload_file_count},
                             payload_total_size => $parse->{payload_total_size},
                             payload_probe_path => $parse->{payload_probe_path},
                             payload_probe_name => $parse->{payload_probe_name},
                             parse_ok           => $parse->{ok} ? 1 : 0,
                             parse_problem      => $parse->{ok}
                             ? undef
                             : $parse->{problem},
                            } );
  };

  my $parse_store_error = $@;

  if ( $parse_store_error ) {
    has_error( message => $parse_store_error, source => __FILE__, line => __LINE__, path => $path );

    push @$problem, "parse store failed for $path: $parse_store_error";

    return {
            parsed        => 0,
            parse_problem => 0,};
  }

  if ( !$parse_result->{ok} ) {
    has_error( message => 'Bad parse store result', source => __FILE__, line => __LINE__, path => $path );

    push @$problem, "parse store failed for $path";

    return {
            parsed        => 0,
            parse_problem => 0,};
  }

  $self->_store_observed_keys(
                               db       => $db,
                               dbh      => $dbh,
                               path     => $path,
                               parse    => $parse,
                               label    => 'metadata',
                               problems => $problem, );

  return {
    parsed        => $parse->{ok} ? 1 : 0,
    parse_problem => $parse->{ok} ? 0 : 1,

    disposition => $error,
    parse_problem_detail => $parse->{ok}
    ? undef
    : {
       path    => $path,
       error_code => $error->{code},
       problem => $parse->{problem} // 'unknown parse failure',
    },};
}

sub _parse_problem_summary ( $details ) {
  my %summary;

  for my $detail ( @{$details // []} ) {
    my $code    = $detail->{error_code};
    my $problem = $detail->{problem} // 'unknown parse failure';

    if ( defined $code && $code == ERR_TORRENT_BDECODE_FAILED ) {
      $problem =~ s/\s+at\s+\d+\z//;
    }

    my $key = join "\0", defined $code ? $code : '', $problem;
    my $row = $summary{$key} //= {
                                  error_code => $code,
                                  problem    => $problem,
                                  count      => 0,};

    $row->{count}++;
  }

  return [
    sort {
      ( $a->{error_code} // 0 ) <=> ( $b->{error_code} // 0 )
          || $a->{problem} cmp $b->{problem}
    } values %summary ];
}

sub _store_observed_keys ( $self, %arg ) {
  my $db      = $arg{db};
  my $dbh     = $arg{dbh};
  my $path    = $arg{path};
  my $parse   = $arg{parse};
  my $label   = $arg{label};
  my $problem = $arg{problems};

  return if !$parse->{ok} || !$parse->{hash};

  my %seen;
  my @observed;

  for my $key ( @{$parse->{observed_keys} // []} ) {
    my $name       = $key->{key};
    my $value      = defined $key->{value} ? $key->{value} : '';
    my $value_type = $key->{value_type} // 'text';

    my $dedupe_key = join "\0", $name, $value, $value_type;

    next if $seen{$dedupe_key}++;

    push @observed,
        {
         key        => $name,
         value      => $value,
         value_type => $value_type,};
  }

  eval {
    $db->S_LOC_hash_values(
                            $dbh,
                            hash   => $parse->{hash},
                            values => \@observed, );
    1;
  } or do {
    my $failure = $@;
    has_error( message => $failure, source => __FILE__, line => __LINE__, path => $path );
    push @$problem, "$label key store failed for $path: $failure";
  };

  return;
}

sub _broad_excluded_reason ( $path ) {
  return if !defined $path || $path eq '';

  return 'managed_queue' if $path =~ m{(?:^|/)(?:queued_for_restoration|problem_torrents)(?:/|$)}i;

  return 'qbt_bt_backup'
      if $path =~ m{(?:\A|/)BT_backup(?:/|\z)};

  return 'preclassified_for_deletion'
      if $path =~ m{(?:\A|/)queued_for_deletion(?:/|\z)};

  return;
}

sub _is_broad_excluded_path ( $path ) {
  return defined _broad_excluded_reason( $path ) ? 1 : 0;
}

sub summary ( $self ) {
  return $self->db_process->with_db(
    sub ( $db, $dbh ) {
      my $root                        = $self->{install_root};
      my $stored                      = 0;
      my $parsed                      = 0;
      my $parse_problem               = 0;
      my $skipped_known               = 0;
      my $skipped_excluded            = 0;
      my $fastresume_stored           = 0;
      my $fastresume_parsed           = 0;
      my $fastresume_parse_problem    = 0;
      my $fastresume_skipped_excluded = 0;
      my $fastresume_skipped_known    = 0;
      my @problem;
      my @stored_torrents;
      my @parse_problem_detail;

      my $deletion =
          defined $root && length $root
          ? $db->deletion_queue_totals( $dbh, root => $root )
          : undef;

      my $restoration =
          defined $root && length $root
          ? $db->restoration_queue_totals( $dbh, root => $root )
          : undef;

      return {
              ok           => 1,
              action       => 'local_summary',
              summary      => $db->local_torrent_summary( $dbh ),
              qbt_mismatch => $db->qbt_mismatch_count( $dbh ),
              deletion     => $deletion,
              restoration  => $restoration,};
    } );
}

1;
