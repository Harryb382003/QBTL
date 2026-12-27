package QBTL::DB;

use v5.40;
use common::sense;
use QBTL::InfoHash qw( valid_hash );
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );

use DBI;
use JSON::PP       ();
use File::Basename qw( dirname );
use File::Spec;

# An indexed row is a snapshot. Only the live client can establish membership.
sub qbt_info_by_hash ($self, $dbh, $hash) {
  if ( !valid_hash($hash,'qbt_info_by_hash',client=>1) ) { return undef; }
  return $dbh->selectrow_hashref(
    'SELECT * FROM API_torrents_info_index WHERE hash=?', undef, $hash);
}

sub update_qbt_last ($self, $dbh, %arg) {
  my $hash = $arg{hash};
  if ( !valid_hash($hash,'client state',client=>1) ) { return 0; }
  my $value = $arg{caller} // die 'caller required';
  $value .= ": $arg{error}" if length($arg{error} // '');
  return 0 + $dbh->do('UPDATE API_torrents_info_index SET qbt_last=? WHERE hash=?',
                       undef, $value, $hash);
}

my $local_select = q{
  SELECT i.*, l.fingerprint, l.md5, l.size, l.mtime
  FROM LOC_torrents l JOIN LOC_torrents_info_index i
    ON i.path=l.path AND i.hash IS l.hash
};

sub local_torrent_file_by_path ($self, $dbh, $path) {
  my $row = $dbh->selectrow_hashref("$local_select WHERE l.path=?", undef, $path);
  _legacy_identity($row) if $row;
  return $row;
}

# Before migration 017 the scan stored no filesystem fingerprint. Capture
# it in memory only. The ADD check still reparses and matches the infohash.
sub _legacy_identity ($row) {
  require QBTL::Process::Plan;
  $row->{fingerprint} //= QBTL::Process::Plan::fingerprint($row->{path});
}

sub best_local_torrent_file_for_hash ($self, $dbh, $hash) {
  if ( !valid_hash($hash,'best_local_torrent_file_for_hash',client=>1) ) { return undef; }
  require QBTL::Process::Plan;
  require QBTL::Local::Parser;
  my $parser = QBTL::Local::Parser->new;
  my $rows = $dbh->selectall_arrayref("$local_select WHERE l.hash=? AND i.parse_ok=1",
                                     {Slice=>{}}, $hash);
  for my $row (sort { QBTL::Process::Plan::_rank($a) <=> QBTL::Process::Plan::_rank($b)
                       || $a->{path} cmp $b->{path} } @$rows) {
    next if $row->{path} =~ m{/(?:BT_backup|queued_for_deletion|problem_torrents)/}i;
    _legacy_identity($row);
    return $row if QBTL::Process::Plan::valid_source($parser,$row);
  }
  return undef;
}


#--------------------------------------------------------------------------
# Construction / connection
#--------------------------------------------------------------------------

sub new ( $class, %arg ) {
  die 'db_path is required'
      if !defined $arg{db_path} || $arg{db_path} eq '';

  return
      bless {
             db_path       => $arg{db_path},
             migration_dir => $arg{migration_dir},
      }, $class;
}

sub connect ( $self ) {
  $self->verify_path;

  my $dbh = DBI->connect(
                          'dbi:SQLite:dbname=' . $self->db_path,
                          q{}, q{},
                          {
                           RaiseError     => 1,
                           PrintError     => 0,
                           AutoCommit     => 1,
                           sqlite_unicode => 1,
                          }, );

  $dbh->do( 'PRAGMA foreign_keys = ON' );

  return {
          ok  => 1,
          dbh => $dbh,};

}

sub db_path ( $self ) {
  return $self->{db_path};
}

#--------------------------------------------------------------------------
# Migration support
#--------------------------------------------------------------------------

sub migrate ( $self, $dbh ) {
  my @files = $self->migration_files;

  $dbh->do(
    q{
    CREATE TABLE IF NOT EXISTS schema_migrations (
      version    INTEGER PRIMARY KEY,
      applied_at TEXT NOT NULL
    )
  }
  );

  my $applied = 0;

  for my $file ( @files ) {
    my ( $version ) = $file =~ m{/(\d+)_};

    die "cannot determine migration version from $file"
        if !defined $version;

    my ( $already_applied ) = $dbh->selectrow_array(
      q{
        SELECT 1
          FROM schema_migrations
         WHERE version = ?
      },
      undef,
      0 + $version, );

    next if $already_applied;

    open my $fh, '<', $file
        or die "cannot read migration $file: $!";

    local $/;
    my $sql = <$fh>;
    close $fh;

    $dbh->begin_work;

    eval {
      # Older migrations contain obsolete trailing statements.
      local $dbh->{sqlite_allow_multiple_statements} =
          $sql =~ /\A-- multi-statement migration/ ? 1 : 0;
      $dbh->do( $sql );

      $dbh->do(
        q{
          INSERT INTO schema_migrations (
            version,
            applied_at
          )
          VALUES (?, datetime('now'))
        },
        undef,
        0 + $version, );

      $dbh->commit;
      $applied++;

      1;
    } or do {
      my $error = $@ || 'unknown migration error';

      QBTL::Process::Errors::rollback( $dbh, $error );

      die "migration failed for $file: $error";
    };
  }

  return $applied;
}

sub migration_dir ( $self ) {
  return $self->{migration_dir} if defined $self->{migration_dir};

  return
      File::Spec->catdir( dirname( __FILE__ ),
                          '..', '..', 'share', 'migrations', );
}

sub migration_files ( $self ) {
  my $dir = $self->migration_dir;

  opendir my $dh, $dir or die "cannot open migration directory $dir: $!";

  my @files = sort grep {
    /\A\d+_[A-Za-z0-9_-]+\.sql\z/
        && -f File::Spec->catfile( $dir, $_ )
  } readdir $dh;

  closedir $dh;

  return map { File::Spec->catfile( $dir, $_ ) } @files;
}

sub verify_path ( $self ) {
  my $path   = $self->db_path;
  my $parent = dirname( $path );

  die "database parent directory does not exist: $parent" if !-d $parent;
  die "database path is a directory: $path"               if -d $path;

  return 1;
}

#--------------------------------------------------------------------------
# Consume
#--------------------------------------------------------------------------

sub C_LOC_torrents_count ( $self, $dbh ) {
  my ( $count ) = $dbh->selectrow_array( 'SELECT COUNT(*) FROM LOC_torrents' );

  return $count // 0;
}

sub C_LOC_torrent_parse_state ( $self, $dbh, $paths ) {
  return {} if !$paths || !@$paths;

  my %state;
  my @remaining = @$paths;
  my $chunk_size = 500;

  while ( @remaining ) {
    my @chunk = splice @remaining, 0, $chunk_size;
    my $placeholders = join q{,}, ( q{?} ) x @chunk;
    my $rows = $dbh->selectall_arrayref(
      qq{
        SELECT path, parse_ok, parse_problem
          FROM LOC_torrents_info_index
         WHERE path IN ($placeholders)
      },
      { Slice => {} },
      @chunk,
    );

    $state{ $_->{path} } = {
      parse_ok      => $_->{parse_ok} ? 1 : 0,
      parse_problem => $_->{parse_problem},
    } for @$rows;
  }

  return \%state;
}

sub C_LOC_torrent_metadata_count ( $self, $dbh ) {
  my ( $count ) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM LOC_torrents_info_index WHERE parse_ok = 1'
  );

  return $count // 0;
}

sub C_LOC_fastresume_file_count ( $self, $dbh ) {
  my ( $count ) =
      $dbh->selectrow_array( 'SELECT COUNT(*) FROM LOC_torrents_fastresume' );

  return $count // 0;
}

#--------------------------------------------------------------------------
# Produce
#--------------------------------------------------------------------------

sub _canonical_json ( $self, $value ) {
  return JSON::PP->new->canonical->encode( $value );
}

sub ensure_torrent ( $self, $dbh, $hash, $discovered_on, $discovered_by, ) {
  if ( !valid_hash($hash,'register torrent',client=>1) ) { return undef; }

  die 'discovered_on is required'
      if !defined $discovered_on
      || $discovered_on eq '';

  die 'discovered_by is required'
      if !defined $discovered_by
      || $discovered_by eq '';

  $dbh->do(
    q{
      INSERT INTO torrents (
        hash,
        discovered_on,
        discovered_by
      )
      VALUES (?, ?, ?)
      ON CONFLICT(hash) DO UPDATE SET
        discovered_on = excluded.discovered_on,
        discovered_by = excluded.discovered_by
      WHERE excluded.discovered_on < torrents.discovered_on
    },
    undef,
    $hash,
    $discovered_on,
    $discovered_by, );

  return $dbh->selectrow_hashref(
    q{
      SELECT
        hash,
        discovered_on,
        discovered_by
      FROM torrents
      WHERE hash = ?
    },
    undef,
    $hash, );
}

sub _in_transaction ( $self, $dbh, $code ) {
  die 'transaction callback must be a code reference'
      if ref( $code ) ne 'CODE';

  my $started = $dbh->{AutoCommit} ? 1 : 0;
  $dbh->begin_work if $started;

  my $result = eval { $code->() };

  if ( $@ ) {
    my $error = $@;
    if ( $started ) {
      QBTL::Process::Errors::rollback( $dbh, $error );
    }
    die $error;
  }

  $dbh->commit if $started;
  return $result;
}

sub _replace_retained_payload ( $self, $dbh, %arg ) {
  for my $required ( qw( table hash fetched_on payload ) ) {
    die "$required is required"
        if !defined $arg{$required} || $arg{$required} eq '';
  }

  my $table = $arg{table};
  die "invalid retained payload table: $table"
      if $table !~ /\AAPI_[A-Za-z0-9_]+\z/;

  $dbh->do(
    qq{
      INSERT INTO $table (hash, fetched_on, payload_json)
      VALUES (?, ?, ?)
      ON CONFLICT(hash) DO UPDATE SET
        fetched_on = excluded.fetched_on,
        payload_json = excluded.payload_json
    },
    undef,
    $arg{hash},
    $arg{fetched_on},
    $self->_canonical_json( $arg{payload} ), );

  return 1;
}

sub P_API_torrents_trackers ( $class ) {
  return {
    producer      => 'API_torrents_trackers',
    payload_table => 'API_torrents_trackers',
    index_table   => 'API_torrents_trackers_index',
    index_columns => [
      qw(
          tracker_index url status tier num_peers num_seeds
          num_leeches num_downloaded msg
      )
    ],
    validate => sub ( $rows ) {
      if ( ref( $rows ) ne 'ARRAY' ) {
        die 'trackers must be an array reference';
      }
      for my $tracker_index ( 0 .. $#{$rows} ) {
        my $row = $rows->[$tracker_index];
        if ( ref( $row ) ne 'HASH' ) {
          die "tracker row $tracker_index must be a hash reference";
        }
        if ( !defined $row->{url} || $row->{url} eq '' ) {
          die "tracker row $tracker_index requires url";
        }
      }
      return $rows;
    },
    index_rows => sub ( $rows ) {
      return [
        map {
          my $tracker_index = $_;
          my $row           = $rows->[$tracker_index];
          +{
            tracker_index  => $tracker_index,
            url            => $row->{url},
            status         => $row->{status},
            tier           => $row->{tier},
            num_peers      => $row->{num_peers},
            num_seeds      => $row->{num_seeds},
            num_leeches    => $row->{num_leeches},
            num_downloaded => $row->{num_downloaded},
            msg            => $row->{msg},};
        } 0 .. $#{$rows} ];
    },};
}

sub P_API_torrents_info ( $class ) {
  return {
    producer      => 'API_torrents_info',
    payload_table => 'API_torrents_info',
    index_table   => 'API_torrents_info_index',
    index_columns => [
      qw(
          name state progress save_path content_path category tags tracker
          amount_left size total_size added_on completion_on last_activity
          ratio private
      )
    ],
    validate => sub ( $rows ) {
      die 'rows must be an array reference'
          if ref( $rows ) ne 'ARRAY';

      my @prepared;

      for my $row ( $rows->@* ) {
        die 'API::torrents_info row must be a hash reference'
            if ref( $row ) ne 'HASH';

        my $hash = $row->{hash};

        if ( !valid_hash($hash,'client inventory storage',client=>1) ) {
          die 'API::torrents_info row requires hash in canonical form';
        }

        push @prepared, {hash => $hash, row => $row};
      }

      return \@prepared;
    },
    index_row => sub ( $row ) {
      return {
        map { $_ => $row->{$_} }
            qw(
            name state progress save_path content_path category tags tracker
            amount_left size total_size added_on completion_on last_activity
            ratio private
            )};
    },};
}

sub P_API_torrents_files ( $class ) {
  return {
    producer      => 'API_torrents_files',
    payload_table => 'API_torrents_files',
    index_table   => 'API_torrents_files_index',
    index_columns => [
      qw(
          file_index name size progress priority is_seed
          piece_start piece_end availability
      )
    ],
    validate => sub ( $rows ) {
      die 'rows must be an array reference'
          if ref( $rows ) ne 'ARRAY';

      my %seen_index;

      for my $row ( $rows->@* ) {
        die 'API::torrents_files row must be a hash reference'
            if ref( $row ) ne 'HASH';

        die 'API::torrents_files row requires index'
            if !defined $row->{index};

        die "duplicate API::torrents_files index: $row->{index}"
            if $seen_index{$row->{index}}++;
      }

      return $rows;
    },
    index_rows => sub ( $rows ) {
      return [
        map {
          my $row = $_;
          my ( $piece_start, $piece_end );

          if ( ref( $row->{piece_range} ) eq 'ARRAY' ) {
            ( $piece_start, $piece_end ) = $row->{piece_range}->@*;
          }

          +{
            file_index   => 0 + $row->{index},
            name         => $row->{name},
            size         => $row->{size},
            progress     => $row->{progress},
            priority     => $row->{priority},
            is_seed      => $row->{is_seed},
            piece_start  => $piece_start,
            piece_end    => $piece_end,
            availability => $row->{availability},};
        } $rows->@* ];
    },};
}

sub P_API_torrents_properties ( $class ) {
  return {
    producer      => 'API_torrents_properties',
    payload_table => 'API_torrents_properties',
    index_table   => 'API_torrents_properties_index',
    index_columns => [qw( comment )],
    validate      => sub ( $properties ) {
      die 'properties must be a hash reference'
          if ref( $properties ) ne 'HASH';

      return $properties;
    },
    index_rows => sub ( $properties ) {
      return [ {comment => $properties->{comment}}, ];
    },};
}

#--------------------------------------------------------------------------
# Store
#--------------------------------------------------------------------------

sub _S_producer ( $self, $dbh, %arg ) {
  my $descriptor = $arg{descriptor};
  my $hash       = $arg{hash};
  my $payload    = $arg{payload};
  my $fetched_on = $arg{fetched_on};

  die 'producer descriptor is required'
      if ref( $descriptor ) ne 'HASH';

  if ( !valid_hash($hash,'metadata storage',client=>1) ) { die 'Invalid infohash'; }

  die 'fetched_on is required'
      if !defined $fetched_on || $fetched_on eq '';

  my $prepared = $descriptor->{validate}->( $payload );
  my $rows     = $descriptor->{index_rows}->( $prepared );
  my @columns  = $descriptor->{index_columns}->@*;

  my $column_sql = join ', ', qw( hash fetched_on ), @columns;
  my $value_sql  = join ', ', ( '?' ) x ( 2 + @columns );
  my $insert_sql = sprintf 'INSERT INTO %s (%s) VALUES (%s)',
      $descriptor->{index_table}, $column_sql, $value_sql;

  $self->_in_transaction(
    $dbh,
    sub {
      $self->ensure_torrent( $dbh, $hash, $fetched_on, $descriptor->{producer},
      );

      $self->_replace_retained_payload(
                                        $dbh,
                                        table => $descriptor->{payload_table},
                                        hash  => $hash,
                                        fetched_on => $fetched_on,
                                        payload    => $prepared, );

      $dbh->do( 'DELETE FROM ' . $descriptor->{index_table} . ' WHERE hash = ?',
                undef, $hash, );

      for my $row ( $rows->@* ) {
        $dbh->do( $insert_sql, undef, $hash, $fetched_on, @{$row}{@columns}, );
      }

      return 1;
    }, );

  return {
          ok   => 1,
          hash => $hash,
          seen => scalar(
                          ref( $prepared ) eq 'ARRAY'
                          ? $prepared->@*
                          : 1
          ),
          stored     => scalar $rows->@*,
          fetched_on => 0 + $fetched_on,};
}

sub S_API_torrents_refresh ( $self, %arg ) {
  my $method = $arg{method};

  my $reject = sub ( $error, %extra ) {
    report_error( message => $error, operation => 'store API refresh', hash => $extra{hash},
                  operation_status => 'rejected' );
    warn "$error\n";

    return {
            ok                 => 0,
            rejected           => 1,
            preserved_existing => 1,
            action             => 'qbt_API_refresh_rejected',
            method             => $method,
            %extra,
            problems => [ {error => $error,} ],};
  };

  return $reject->( 'API torrents refresh method is required' )
      if !defined $method || $method eq '';

  return $reject->( "unsupported API torrents method: $method" )
      unless $method =~ /\A(?:info|files|properties|trackers)\z/;

  my $db = $arg{db};
  return $reject->( 'db is required' ) if !defined $db;

  my $dbh = $arg{dbh};
  return $reject->( 'dbh is required' ) if !defined $dbh;

  my $payload = exists $arg{payload} ? $arg{payload} : $arg{rows};
  return $reject->( "API_torrents_${method} payload is required" )
      if !defined $payload;

  my $hash = $arg{hash};
  return $reject->( "hash is required for API_torrents_$method" )
      if $method ne 'info' && ( !defined $hash || $hash eq '' );

  my $fetched_on   = $arg{fetched_on} // time;
  my $store_method = "S_API_torrents_$method";

  my $store = eval {
    return $method eq 'info'
        ? $db->$store_method( $dbh, $payload, fetched_on => $fetched_on, )
        : $db->$store_method( $dbh, $hash, $payload, fetched_on => $fetched_on,
        );
  };

  if ( !$store || !$store->{ok} ) {
    my $error = $@ || "API_torrents_${method} store failed";
    return $reject->( $error, hash => $hash, );
  }

  my $action =
      $method eq 'info'
      ? 'qbt_refresh'
      : "qbt_torrents_${method}_refresh";

  return {
          %{$store},
          action => $action,
          $method eq 'info' ? ( removed => $store->{removed} // 0 ) : (),
          problems => [],};
}

sub S_API_torrents_info ( $self, $dbh, $rows, %arg ) {
  my $descriptor = $self->P_API_torrents_info;
  my $prepared   = $descriptor->{validate}->( $rows );
  my @columns    = $descriptor->{index_columns}->@*;
  my $fetched_on = $arg{fetched_on} // time;

  die 'fetched_on is required'
      if !defined $fetched_on || $fetched_on eq '';

  my %existing;
  if ( $prepared->@* ) {
    my $placeholders = join q{,}, ( '?' ) x $prepared->@*;
    my $known = $dbh->selectcol_arrayref(
                                         'SELECT hash FROM '
                                             . $descriptor->{payload_table}
                                             . " WHERE hash IN ($placeholders)",
                                         undef,
                                         map { $_->{hash} } $prepared->@*, );
    %existing = map { $_ => 1 } $known->@*;
  }

  my $column_sql = join ', ', qw( hash fetched_on ), @columns;
  my $value_sql  = join ', ', ( '?' ) x ( 2 + @columns );
  my $update_sql = join ', ', map {"$_ = excluded.$_"} qw( fetched_on ),
      @columns;
  my $insert_sql = sprintf(
                            'INSERT INTO %s (%s) VALUES (%s) '
                                . 'ON CONFLICT(hash) DO UPDATE SET %s',
                            $descriptor->{index_table},
                            $column_sql, $value_sql, $update_sql, );

  $self->_in_transaction(
    $dbh,
    sub {
      for my $item ( $prepared->@* ) {
        my $row       = $item->{row};
        my $hash      = $item->{hash};
        my $index_row = $descriptor->{index_row}->( $row );

        $self->ensure_torrent( $dbh, $hash, $fetched_on,
                               $descriptor->{producer}, );

        $self->_replace_retained_payload(
                                          $dbh,
                                          table => $descriptor->{payload_table},
                                          hash  => $hash,
                                          fetched_on => $fetched_on,
                                          payload    => $row, );

        $dbh->do( $insert_sql, undef, $hash, $fetched_on,
                  @{$index_row}{@columns}, );
      }

      return 1;
    }, );

  my $stored         = scalar $prepared->@*;
  my $existing_count = scalar grep { $existing{$_->{hash}} } $prepared->@*;

  return {
          ok         => 1,
          seen       => scalar $rows->@*,
          stored     => $stored,
          new        => $stored - $existing_count,
          existing   => $existing_count,
          fetched_on => 0 + $fetched_on,};
}

sub S_API_torrents_files ( $self, $dbh, $hash, $rows, %arg ) {
  my $fetched_on = $arg{fetched_on} // time;
  return
      $self->_S_producer(
                          $dbh,
                          descriptor => $self->P_API_torrents_files,
                          hash       => $hash,
                          payload    => $rows,
                          fetched_on => $fetched_on, );
}

sub S_API_torrents_properties ( $self, $dbh, $hash, $properties, %arg ) {
  my $fetched_on = $arg{fetched_on} // time;
  my $stored = $self->_S_producer(
                                 $dbh,
                                 descriptor => $self->P_API_torrents_properties,
                                 hash       => $hash,
                                 payload    => $properties,
                                 fetched_on => $fetched_on, );

  return {
          ok         => $stored->{ok},
          hash       => $stored->{hash},
          fetched_on => $stored->{fetched_on},};
}

sub S_API_torrents_trackers ( $self, $dbh, $hash, $rows, %arg ) {
  my $fetched_on = $arg{fetched_on} // time;
  return
      $self->_S_producer(
                          $dbh,
                          descriptor => $self->P_API_torrents_trackers,
                          hash       => $hash,
                          payload    => $rows,
                          fetched_on => $fetched_on, );
}

sub S_LOC_torrents_upsert ( $self, $dbh, $row ) {
  die 'dbh is required'
      if !$dbh;

  die 'local torrent path is required'
      if !defined $row->{path} || $row->{path} eq q{};

  my $sth = $dbh->prepare(
    <<'SQL'
INSERT INTO LOC_torrents (
    path,
    seen,
    backend
)
VALUES (
    ?,
    1,
    ?
)
ON CONFLICT(path) DO UPDATE SET
    seen    = 1,
    backend = excluded.backend
SQL
  );

  $sth->execute( $row->{path}, $row->{backend}, );

  return {
          ok   => 1,
          path => $row->{path},};
}

sub S_LOC_torrent_parse_update ( $self, $dbh, $row ) {
  die 'dbh is required'
      if !$dbh;

  die 'local torrent path is required'
      if !defined $row->{path} || $row->{path} eq q{};

  my $owns_transaction = $dbh->{AutoCommit} ? 1 : 0;

  my $result = eval {
    $dbh->begin_work
        if $owns_transaction;

    my $hash_sth = $dbh->prepare(
      <<'SQL'
UPDATE LOC_torrents
SET hash = ?
WHERE path = ?
SQL
    );

    if ( defined $row->{hash} && !valid_hash($row->{hash},'local metadata',path=>$row->{path}) ) {
      die 'Invalid local infohash';
    }
    $hash_sth->execute( $row->{hash}, $row->{path}, );

    die "local torrent path is not stored: $row->{path}"
        if $hash_sth->rows < 1;

    my $info_sth = $dbh->prepare(
      <<'SQL'
INSERT INTO LOC_torrents_info_index (
    path,
    hash,
    torrent_name,
    comment,
    announce,
    created_by,
    creation_date,
    parsed_on,
    parse_ok,
    parse_problem,
    payload_kind,
    payload_root_name,
    payload_file_count,
    payload_total_size,
    payload_probe_path,
    payload_probe_name
)
VALUES (
    ?,
    ?,
    ?,
    ?,
    ?,
    ?,
    ?,
    CURRENT_TIMESTAMP,
    ?,
    ?,
    ?,
    ?,
    ?,
    ?,
    ?,
    ?
)
ON CONFLICT(path) DO UPDATE SET
    hash                = excluded.hash,
    torrent_name        = excluded.torrent_name,
    comment             = excluded.comment,
    announce            = excluded.announce,
    created_by          = excluded.created_by,
    creation_date       = excluded.creation_date,
    parsed_on           = CURRENT_TIMESTAMP,
    parse_ok            = excluded.parse_ok,
    parse_problem       = excluded.parse_problem,
    payload_kind        = excluded.payload_kind,
    payload_root_name   = excluded.payload_root_name,
    payload_file_count  = excluded.payload_file_count,
    payload_total_size  = excluded.payload_total_size,
    payload_probe_path  = excluded.payload_probe_path,
    payload_probe_name  = excluded.payload_probe_name
SQL
    );

    $info_sth->execute(
                        $row->{path},
                        $row->{hash},
                        $row->{torrent_name},
                        $row->{comment},
                        $row->{announce},
                        $row->{created_by},
                        $row->{creation_date},
                        $row->{parse_ok},
                        $row->{parse_problem},
                        $row->{payload_kind},
                        $row->{payload_root_name},
                        $row->{payload_file_count},
                        $row->{payload_total_size},
                        $row->{payload_probe_path},
                        $row->{payload_probe_name}, );

    $dbh->commit
        if $owns_transaction;

    {
     ok      => 1,
     path    => $row->{path},
     changed => $info_sth->rows,};
  };

  my $error = $@;

  if ( $error ) {
    if ( $owns_transaction && !$dbh->{AutoCommit} ) {
      QBTL::Process::Errors::rollback( $dbh, $error );
    }
    die $error;
  }

  return $result;
}

sub S_LOC_hash_values ( $self, $dbh, %arg ) {
  my $hash   = $arg{hash};
  my $values = $arg{values} // [];

  if ( !valid_hash($hash,'local observations') ) { die 'Invalid infohash'; }

  die 'values must be an array reference'
      if ref $values ne 'ARRAY';

  return 0 if !@$values;

  my $chunk_size = 100;
  my $stored     = 0;

  while ( @$values ) {
    my @chunk = splice @$values, 0, $chunk_size;

    for my $item ( @chunk ) {
      die 'LOC hash value must be a hash reference'
          if ref $item ne 'HASH';
    }

    my $placeholders = join ', ', ( '(?, ?, ?, ?)' ) x @chunk;

    my $sql = <<"SQL";
INSERT INTO LOC_hash_values (
    hash,
    key,
    value,
    value_type
)
VALUES $placeholders
ON CONFLICT (
    hash,
    key,
    value,
    value_type
)
DO NOTHING
SQL

    my @bind;

    for my $item ( @chunk ) {
      push @bind, $hash, $item->{key}, $item->{value}, $item->{value_type};
    }

    $dbh->do( $sql, undef, @bind );
    $stored += @chunk;
  }

  return $stored;
}

sub update_local_fastresume_parse ($self, $dbh, $row) {
  $dbh->do('UPDATE LOC_torrents_fastresume SET hash=?,parse_ok=?,parse_problem=? WHERE path=?',
           undef, @{$row}{qw(hash parse_ok parse_problem path)});
  return {ok=>1};
}

sub S_LOC_torrents_fastresume ( $self, $dbh, %arg ) {
  my $path    = $arg{path};
  my $size    = $arg{size};
  my $mtime   = $arg{mtime};
  my $backend = $arg{backend};

  die 'path is required'
      if !defined $path || $path eq '';

  die 'backend is required'
      if !defined $backend || $backend eq '';

  my $sth = $dbh->prepare_cached( <<'SQL');
INSERT INTO LOC_torrents_fastresume (
    path,
    size,
    mtime,
    backend,
    seen
)
VALUES (?, ?, ?, ?, 1)
ON CONFLICT (path)
DO UPDATE SET
    size    = excluded.size,
    mtime   = excluded.mtime,
    backend = excluded.backend,
    seen    = 1
SQL

  $sth->execute( $path, $size, $mtime, $backend, );

  return {ok => 1,};
}


#--------------------------------------------------------------------------
# Installation registry
#--------------------------------------------------------------------------

sub installation_get ( $self, $dbh, $key ) {
  die 'installation key is required'
      if !defined $key || $key eq '';

  return $dbh->selectrow_array(
    q{SELECT value FROM installation WHERE key = ?},
    undef,
    $key,
  );
}

sub installation_row ( $self, $dbh, $key ) {
  die 'installation key is required'
      if !defined $key || $key eq '';

  return $dbh->selectrow_hashref(
    q{SELECT key, value, source, updated_on FROM installation WHERE key = ?},
    undef,
    $key,
  );
}

sub installation_all ( $self, $dbh ) {
  return $dbh->selectall_arrayref(
    q{SELECT key, value, source, updated_on FROM installation ORDER BY key},
    { Slice => {} },
  );
}

sub installation_set ( $self, $dbh, %arg ) {
  my $key    = $arg{key};
  my $value  = $arg{value};
  my $source = $arg{source} // 'runtime';
  my $now    = $arg{updated_on} // time;

  die 'installation key is required'
      if !defined $key || $key eq '';
  die "installation value is required for $key"
      if !defined $value;
  die "installation source is required for $key"
      if !defined $source || $source eq '';

  $dbh->do(
    q{
      INSERT INTO installation (key, value, source, updated_on)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET
          value      = excluded.value,
          source     = excluded.source,
          updated_on = excluded.updated_on
    },
    undef,
    $key,
    "$value",
    $source,
    $now,
  );

  return $self->installation_row( $dbh, $key );
}

sub installation_prime ( $self, $dbh, %arg ) {
  my $configured = $arg{configured} // {};
  my $derived    = $arg{derived}    // {};

  die 'configured installation values must be a hash reference'
      if ref($configured) ne 'HASH';
  die 'derived installation values must be a hash reference'
      if ref($derived) ne 'HASH';

  my $owns_transaction = $dbh->{AutoCommit} ? 1 : 0;
  my $result = eval {
    $dbh->begin_work if $owns_transaction;

    for my $key ( sort keys %{$configured} ) {
      next if !defined $configured->{$key};
      $self->installation_set(
        $dbh,
        key    => $key,
        value  => $configured->{$key},
        source => 'config',
      );
    }

    for my $key ( sort keys %{$derived} ) {
      next if !defined $derived->{$key};
      $self->installation_set(
        $dbh,
        key    => $key,
        value  => $derived->{$key},
        source => 'derived',
      );
    }

    $dbh->commit if $owns_transaction;
    1;
  };

  if ( !$result ) {
    my $error = $@ || 'installation prime failed';
    if ( $owns_transaction && !$dbh->{AutoCommit} ) {
      QBTL::Process::Errors::rollback( $dbh, $error );
    }
    die $error;
  }

  return $self->installation_all($dbh);
}

sub installation_sync_status ( $self, $dbh, $configured ) {
  die 'configured installation values must be a hash reference'
      if ref($configured) ne 'HASH';

  my @difference;

  for my $key ( sort keys %{$configured} ) {
    my $config_value = $configured->{$key};
    my $row = $self->installation_row( $dbh, $key );
    my $db_value = $row ? $row->{value} : undef;

    next if !defined($config_value) && !defined($db_value);
    next if defined($config_value)
         && defined($db_value)
         && "$config_value" eq "$db_value";

    push @difference, {
      key          => $key,
      config_value => $config_value,
      db_value     => $db_value,
      db_source    => $row ? $row->{source} : undef,
    };
  }

  return {
    ok          => @difference ? 0 : 1,
    differences => \@difference,
  };
}

1;
