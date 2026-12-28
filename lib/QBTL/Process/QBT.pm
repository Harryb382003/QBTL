package QBTL::Process::QBT;

use v5.40;
use common::sense;
use QBTL::InfoHash qw( valid_hash text_hash );
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );

use JSON::PP       qw( encode_json );
use File::Basename qw( dirname basename );
use File::Spec;

use QBTL::QBT::API;
use QBTL::Search::Spotlight;
use QBTL::Process::Plan;

sub new ( $class, %arg ) {
  $arg{api} //= QBTL::QBT::API->new;
  return bless \%arg, $class;
}

sub api ( $self ) {
  return $self->{api};
}

# HTTP success alone cannot authorize replacing retained evidence. Only
# a decoded container of the expected type (including [] or {}) can do so.
sub _decode_payload ($result,$endpoint,$type,$hash=undef) {
  if (!$result->{ok}) { return undef; }
  my $body = $result->{body} // '';
  my $value = eval { JSON::PP->new->utf8(!utf8::is_utf8($body))->decode($body) };
  if ($@ || ref($value) ne $type) {
    # JSON exceptions can include excerpts containing credentials.
    my $reason = $@ ? 'malformed JSON' : 'unexpected JSON type';
    report_error(operation=>$endpoint,hash=>$hash,http_code=>$result->{code},
      operation_status=>'rejected',message=>"Invalid qBittorrent response ($reason, expected $type)");
    return undef;
  }
  return $value;
}

# Wait until any authentication retry is resolved. Only retain the
# endpoint name and HTTP code. The body and request may contain secrets.
sub _report_request ( $result, $operation, $hash = undef ) {
  return if $result->{ok};
  my $offline = ( $result->{status} // '' ) eq 'qbt_unavailable';
  report_error( operation => $operation, hash => $hash, http_code => $result->{code},
                message => $offline ? 'qBittorrent unavailable' : 'qBittorrent request failed',
                condition => $offline ? 'qbt_unavailable' : undef );
}

sub _API_torrents_fetch ( $self, $method, %arg ) {
  return {
          ok       => 0,
          action   => 'qbt_API_torrents_fetch_rejected',
          method   => $method,
          problems => [ {error => 'unsupported API torrents method'}, ],}
      unless defined $method
      && $method =~ /\A(?:info|files|properties|trackers)\z/;

  my $hash = $arg{hash};

  return {
          ok       => 0,
          action   => "qbt_torrents_$method",
          method   => $method,
          problems => [ {error => 'hash is required'}, ],}
      if $method ne 'info' && !valid_hash($hash, 'client request', client=>1);

  if ( $method eq 'trackers' && $arg{private} ) {
    return {
            ok         => 1,
            action     => 'qbt_torrents_trackers',
            method     => 'trackers',
            hash       => $hash,
            private     => 1,
            skipped    => 1,
            reason     => 'private torrent uses torrents_info tracker',
            rows       => [],
            count      => 0,};
  }

  my $api_method = "torrents_$method";
  my $request = $method eq 'info'
      ? $self->{api}->$api_method( %{ $arg{params} // {} } )
      : $self->{api}->$api_method( $hash );

  my $result = $self->{api}->execute_request( $request );
  my $login;
  my $retried = 0;

  if ( !$result->{ok} && ( $result->{code} // 0 ) =~ /\A(?:401|403)\z/ ) {
    $login = $self->login;

    if ( !$login->{ok} ) {
      return {
              ok      => 0,
              action  => "qbt_torrents_$method",
              method  => $method,
              hash    => $hash,
              request => $request,
              result  => $result,
              login   => $login,
              problems => [ {error => 'qBittorrent login failed'}, ],};
    }

    $result  = $self->{api}->execute_request( $request );
    $retried = 1;
  }

  _report_request( $result, "torrents/$method", $hash );
  my $type = $method eq 'properties' ? 'HASH' : 'ARRAY';
  my $payload = _decode_payload($result,"torrents/$method",$type,$hash);
  my $response = {
    ok      => defined($payload) ? 1 : 0,
    action  => "qbt_torrents_$method",
    method  => $method,
    request => $request,
    result  => $result,
  };
  if (defined $payload) {
    $response->{count} = $type eq 'HASH' ? scalar keys %$payload : scalar @$payload;
  }

  $response->{hash} = $hash if defined $hash;
  $response->{properties} = $payload if $method eq 'properties';
  $response->{rows}       = $payload if $method ne 'properties';
  $response->{login}      = $login   if $login;
  $response->{retried}    = 1        if $retried;
  if (!$response->{ok}) {
    if ($result->{ok}) { $response->{status} = 'invalid_response'; }
    my $failure = $result->{ok} ? 'invalid response' : 'request failed';
    $response->{problems} = [{error=>"qBittorrent torrents/$method $failure"}];
  }

  return $response;
}

sub info ( $self, %params ) {
  if ( defined $params{hashes} ) {
    my @ids = split /[|]/, $params{hashes}, -1;
    if ( !@ids ) { @ids = (''); }
    if ( grep { !valid_hash($_,'client filter',client=>1) } @ids ) {
      return {ok=>0,problems=>[{error=>'Invalid infohash filter'}]};
    }
  }
  return $self->_API_torrents_fetch( 'info', params => \%params );
}

sub live_inventory ($self,%params) {
  my $response = $self->info(%params);
  return undef unless $response->{ok};
  my $rows = $response->{rows};
  if (ref($rows) ne 'ARRAY') { return undef; }
  my %live;
  for my $row (@$rows) {
    my $hash = ref($row) eq 'HASH' ? $row->{hash} : undef;
    if ( !valid_hash($hash,'live inventory',client=>1) ) {
      # A bad response to an ADD lookup must never imply a new download.
      if ( defined $params{hashes} ) { return undef; }
      next;
    }
    $live{$hash} = {total_size=>$row->{total_size},save_path=>$row->{save_path}};
  }
  return \%live;
}

sub files ( $self, $hash ) {
  return $self->_API_torrents_fetch( 'files', hash => $hash );
}

sub properties ( $self, $hash ) {
  return $self->_API_torrents_fetch( 'properties', hash => $hash );
}

sub trackers ( $self, $hash, $private ) {
  die 'private is required' if !defined $private;

  my $response = $self->_API_torrents_fetch(
    'trackers',
    hash       => $hash,
    private => $private,
  );

  delete $response->{method};
  $response->{private} = $private ? 1 : 0;

  return $response;
}

sub refresh_API_torrents_metadata ( $self, %arg ) {
  my $db  = $arg{db};
  my $dbh = $arg{dbh};

  my $reject = sub ( $error ) {
    report_error( operation => 'refresh qBittorrent metadata', operation_status => 'rejected',
                  message => $error, hash => $arg{info_params}{hashes} );
    warn "$error\n";
    return {
            ok                 => 0,
            action             => 'qbt_API_torrents_metadata_refresh_rejected',
            rejected           => 1,
            preserved_existing => 1,
            problems           => [ {error => $error}, ],};
  };

  return $reject->( 'db is required' )  if !defined $db;
  return $reject->( 'dbh is required' ) if !defined $dbh;

  my $fetched_on = $arg{fetched_on} // time;
  my $info = $self->info( %{ $arg{info_params} // {} } );

  return {
          ok                 => 0,
          action             => 'qbt_API_torrents_metadata_refresh',
          preserved_existing => 1,
          info               => $info,
          problems           => $info->{problems} // [
            {error => 'qBittorrent torrents/info request failed'},
          ],}
      if !$info->{ok};

  my $invalid = 0;
  if ( ref($info->{rows}) eq 'ARRAY' ) {
    my @valid;
    for my $row (@{$info->{rows}}) {
      my $id = ref($row) eq 'HASH' ? $row->{hash} : undef;
      if ( !valid_hash($id,'client refresh',client=>1) ) {
        $invalid++;
        next;
      }
      push @valid,$row;
    }
    if ( $invalid && !@valid ) { return $reject->('No valid infohashes in refresh'); }
    $info = {%$info, rows=>\@valid};
  }
  # A targeted refresh must never overwrite unrelated rows if the API
  # ignores the filter, returns an empty array or sends malformed data.
  my $only = $arg{info_params}{hashes};
  if (defined $only && $only !~ /[|]/) {
    my $rows = $info->{rows};
    return $reject->('Expected exactly the requested infohash')
      unless !$invalid && ref($rows) eq 'ARRAY' && @$rows == 1 && ref($rows->[0]) eq 'HASH'
        && ($rows->[0]{hash} // '') eq $only;
  }

  my $info_store = $db->S_API_torrents_refresh(
    db         => $db,
    dbh        => $dbh,
    method     => 'info',
    payload    => $info->{rows},
    fetched_on => $fetched_on,
  );

  return {
          ok                 => 0,
          action             => 'qbt_API_torrents_metadata_refresh',
          preserved_existing => 1,
          info               => $info,
          info_store         => $info_store,
          problems           => $info_store->{problems},}
      if !$info_store->{ok};

  my $summary = {
    ok                 => 1,
    action             => 'qbt_API_torrents_metadata_refresh',
    fetched_on         => 0 + $fetched_on,
    torrents           => scalar $info->{rows}->@*,
    info_stored        => $info_store->{stored} // 0,
    files_stored       => 0,
    properties_stored  => 0,
    trackers_stored    => 0,
    trackers_skipped   => 0,
    trackers_unique    => 0,
    trackers_public    => 0,
    trackers_private   => 0,
    torrents_public    => 0,
    torrents_private   => 0,
    preserved_existing => 0,
    problems           => [],
  };

  my %tracker;
  if ( $invalid ) {
    $summary->{ok} = 0;
    $summary->{preserved_existing} = $invalid;
    push @{$summary->{problems}}, {error=>"$invalid invalid client infohashes"};
  }
  my %public_tracker;
  my %private_tracker;

  for my $row ( $info->{rows}->@* ) {
    my $hash = ref( $row ) eq 'HASH' ? $row->{hash} : undef;

    if ( ref( $row ) eq 'HASH' && $row->{private} ) {
      $summary->{torrents_private}++;

      my $url = $row->{tracker};

      if ( defined $url && $url =~ /\A[a-z][a-z0-9+.-]*:\/\//i ) {
        $tracker{$url}         = 1;
        $private_tracker{$url} = 1;
      }
    } else {
      $summary->{torrents_public}++;
    }

    if ( !defined $hash || $hash eq '' ) {
      $summary->{ok} = 0;
      $summary->{preserved_existing}++;
      push $summary->{problems}->@*, {error => 'torrents/info row requires hash'};
      next;
    }

    for my $method ( qw( properties files ) ) {
      my $fetch = $self->$method( $hash );

      if ( !$fetch->{ok} ) {
        $summary->{ok} = 0;
        $summary->{preserved_existing}++;
        push $summary->{problems}->@*, {
          hash   => $hash,
          method => $method,
          error  => ($fetch->{status} // '') eq 'invalid_response' ? $fetch->{problems}[0]{error} : "qBittorrent torrents/$method request failed",
        };
        next;
      }

      my $payload = $method eq 'properties'
          ? $fetch->{properties}
          : $fetch->{rows};

      my $store = $db->S_API_torrents_refresh(
        db         => $db,
        dbh        => $dbh,
        method     => $method,
        hash       => $hash,
        payload    => $payload,
        fetched_on => $fetched_on,
      );

      if ( !$store->{ok} ) {
        $summary->{ok} = 0;
        $summary->{preserved_existing}++;
        push $summary->{problems}->@*, $store->{problems}->@*;
        next;
      }

      $summary->{"${method}_stored"} += $store->{stored} // 1;
    }

    if ( $row->{private} ) {
      $summary->{trackers_skipped}++;
      next;
    }

    my $fetch = $self->trackers( $hash, 0 );

    if ( !$fetch->{ok} ) {
      $summary->{ok} = 0;
      $summary->{preserved_existing}++;
      push $summary->{problems}->@*, {
        hash   => $hash,
        method => 'trackers',
        error  => ($fetch->{status} // '') eq 'invalid_response' ? $fetch->{problems}[0]{error} : 'qBittorrent torrents/trackers request failed',
      };
      next;
    }

    my $store = $db->S_API_torrents_refresh(
      db         => $db,
      dbh        => $dbh,
      method     => 'trackers',
      hash       => $hash,
      payload    => $fetch->{rows},
      fetched_on => $fetched_on,
    );

    if ( !$store->{ok} ) {
      $summary->{ok} = 0;
      $summary->{preserved_existing}++;
      push $summary->{problems}->@*, $store->{problems}->@*;
      next;
    }

    $summary->{trackers_stored} += $store->{stored} // 0;

    for my $tracker_row ( $fetch->{rows}->@* ) {
      next if ref( $tracker_row ) ne 'HASH';

      my $url = $tracker_row->{url};

      next
          if !defined $url
          || $url !~ /\A[a-z][a-z0-9+.-]*:\/\//i;

      $tracker{$url}        = 1;
      $public_tracker{$url} = 1;
    }
  }

  # The same exact announce URL can appear on both public and private
  # torrents. Classify that URL as private so these report categories are
  # mutually exclusive and Public + Private equals Unique.
  delete @public_tracker{ keys %private_tracker };

  $summary->{trackers_unique}  = scalar keys %tracker;
  $summary->{trackers_public}  = scalar keys %public_tracker;
  $summary->{trackers_private} = scalar keys %private_tracker;

  return $summary;
}

sub log_main ( $self, %params ) {
  my $request = $self->{api}->log_main( %params );
  my $result  = $self->{api}->execute_request( $request );

  my $login;
  if ( !$result->{ok} && ( $result->{code} // 0 ) =~ /\A(?:401|403)\z/ ) {
    $login = $self->login;

    if ( !$login->{ok} ) {
      return {
              ok      => 0,
              action  => 'qbt_log_main',
              request => $request,
              result  => $result,
              login   => $login,};
    }

    $result = $self->{api}->execute_request( $request );
  }

  _report_request($result,'qbt_log_main');
  my $entries = _decode_payload($result,'log/main','ARRAY');
  return {
    ok => defined($entries) ? 1 : 0,
    action => 'qbt_log_main', request=>$request, result=>$result,
    entries=>$entries, ($login ? (login=>$login,retried=>1) : ()),
  };
}

sub login ( $self, %arg ) {
  my $username = $arg{username} // 'admin';
  my $password = $arg{password} // 'adminadmin';

  my $request = $self->{api}->login( $username, $password );
  my $result  = $self->{api}->execute_request( $request );

  _report_request( $result, 'qbt_login' );
  return {
          ok      => $result->{ok} ? 1 : 0,
          action  => 'qbt_login',
          request => $request,
          result  => $result,};
}

sub preferences ( $self ) {
  my $request = $self->{api}->app_preferences;
  my $result  = $self->{api}->execute_request( $request );
  my $login;
  my $retried = 0;

  if ( !$result->{ok} && ( $result->{code} // 0 ) =~ /\A(?:401|403)\z/ ) {
    $login = $self->login;

    if ( !$login->{ok} ) {
      return {
              ok      => 0,
              action  => 'qbt_preferences',
              request => $request,
              result  => $result,
              login   => $login,};
    }

    $result  = $self->{api}->execute_request( $request );
    $retried = 1;
  }

  _report_request( $result, 'preferences' );
  my $preferences = _decode_payload($result,'app/preferences','HASH');

  my $response = {
                  ok          => defined($preferences) ? 1 : 0,
                  action      => 'qbt_preferences',
                  request     => $request,
                  result      => $result,
                  preferences => $preferences,
                  count       => defined($preferences) ? scalar keys %{$preferences} : undef,};

  if ( $login ) {
    $response->{login} = $login;
  }

  if ( $retried ) {
    $response->{retried} = 1;
  }

  return $response;
}

sub with_qbt_log_context ( $self, %arg ) {
  my $caller = $arg{caller} // die 'caller is required';
  my $code   = $arg{code}   // die 'code is required';

  die 'code must be a coderef' if ref $code ne 'CODE';

  my $snapshot_params = $arg{snapshot_params} // {};
  my $fetch_params    = $arg{fetch_params}    // {};

  my $snapshot = $self->log_main( %{$snapshot_params} );
  my $last_id  = $self->_last_log_id( $snapshot );

  my $action_result = eval { $code->() };
  my $action_error  = $@;
  if ( $action_error ) {
    report_error( operation => 'qBittorrent action', message => "$action_error" );
  }

  my %log_params = (
                     normal   => 1,
                     info     => 1,
                     warning  => 1,
                     critical => 1,
                     %{$fetch_params}, );

  $log_params{last_known_id} = $last_id if defined $last_id;

  my $log_response = $self->log_main( %log_params );
  my $log_entries = $log_response->{entries};

  my $action_ok =
         !$action_error
      && ref( $action_result ) eq 'HASH'
      && ( $action_result->{ok} // 0 ) ? 1 : 0;

  return {
          ok            => $action_ok,
          action        => 'qbt_log_context',
          caller        => $caller,
          snapshot      => $snapshot,
          last_known_id => $last_id,
          action_result => $action_result,
          action_error  => $action_error || undef,
          log_response  => $log_response,
          log_entries   => $log_entries,
          log_count     => defined($log_entries) ? scalar @{$log_entries} : undef,};
}

# This entry point only plans work. A repair must never silently turn
# into a fresh download if the user removes the torrent in qBittorrent.
sub add ($self,%arg) {
  my $target = $self->_resolve_add_target(%arg);
  if (!$target->{ok}) {
    # Invalid hashes have already been reported by QBTL::InfoHash.
    if ($target->{status}) {
      report_error(operation=>'ADD target',condition=>'add_rejected',operation_status=>$target->{status},
        hash=>$target->{hash},path=>$target->{problems}[0]{path},message=>$target->{problems}[0]{error});
    }
    return $target;
  }
  my $hash = $target->{hash};
  if ( !valid_hash($hash,'ADD discovery') ) {
    return {ok=>0,problems=>[{error=>'Invalid infohash'}]};
  }
  my $live = eval { $self->live_inventory(hashes=>$hash) };
  if ( $@ ) {
    report_error( operation => 'ADD discovery', message => "$@", hash => $hash );
  }
  if (!defined $live) {
    return {ok=>0,problems=>[{error=>'Cannot determine ADD purpose while offline'}]};
  }
  if (ref($live) ne 'HASH' || grep { $_ ne $hash || ref($live->{$_}) ne 'HASH' } keys %$live) {
    my $error = 'Unexpected inventory for requested ADD hash';
    report_error(operation=>'ADD discovery',hash=>$hash,message=>$error,operation_status=>'rejected');
    return {ok=>0,problems=>[{error=>$error}]};
  }
  my $current = $live->{$hash};
  if ($current && !QBTL::Process::Plan::needs_metadata($current)) {
    if (($current->{total_size} // '') !~ /\A[0-9]+\z/) {
      report_error(operation=>'ADD discovery',hash=>$hash,message=>'Missing or invalid total_size',
        operation_status=>'rejected');
      return {ok=>0,problems=>[{error=>'Missing or invalid total_size'}]};
    }
    return {ok=>1,status=>'already_loaded_running',message=>'Already loaded with metadata. No ADD queued.'};
  }
  # Repairs retain qBt's location. A payload search is only a suggestion
  # for new work and does not authorize creating or moving anything.
  if (!$current) {
    my $search = $self->_search_payload_root(torrent=>$target->{torrent},
      search_tool=>$arg{search_tool} // $self->{search_tool} // 'mdfind');
    # This search is advisory. A failed lookup must not supply a partial
    # save path or be mistaken for a successful search with zero matches.
    if (!$search->{ok} && $search->{search_tool} eq 'mdfind') {
      for my $failure (@{$search->{problems}}) {
        report_error(operation=>'ADD payload search',condition=>'subprocess_failed',
          operation_status=>'failed',hash=>$hash,message=>$failure);
      }
      return {ok=>0,status=>'payload_search_failed',
              problems=>[map { +{error=>$_} } @{$search->{problems}}]};
    }
    $target->{torrent}{suggested_savepath} = $search->{suggested_savepath};
  }
  return $arg{queue}->enqueue_add($target->{torrent},$live,$current ? 'repair' : 'new');
}

# Individual ADD reconciliation. A private merge warning may accompany actual
# recovery. Always request fresh evidence for this exact hash, even after
# an apparent failure. Never use a cached row as proof of success.
sub reconcile_add ($self,%arg) {
  my $hash = $arg{hash};
  if ( !valid_hash($hash,'ADD reconciliation',client=>1) ) {
    return {ok=>0,confirmed=>0,error=>'Invalid infohash'};
  }
  my $interpret = $self->_interpret_add_context($arg{context} // {});
  my $refresh = $self->refresh_API_torrents_metadata(
    db=>$arg{db},dbh=>$arg{dbh},info_params=>{hashes=>$hash});
  my $row = $refresh->{info_stored}
    ? $arg{db}->qbt_info_by_hash($arg{dbh},$hash) : undef;
  my $confirmed = $row && ($row->{total_size} // '') =~ /\A[0-9]+\z/ ? 1 : 0;
  $arg{db}->update_qbt_last($arg{dbh},hash=>$hash,caller=>'ADD',
    error=>!$confirmed ? 'metadata unconfirmed' : !$refresh->{ok} ? 'partial refresh' : undef);
  return {ok=>$confirmed && $refresh->{ok} ? 1 : 0, confirmed=>$confirmed,
          hash=>$hash,add_result=>$interpret,refresh=>$refresh};
}

sub _resolve_add_target ( $self, %arg ) {
  my $db    = $arg{db}    // die 'db is required';
  my $dbh   = $arg{dbh}   // die 'dbh is required';
  my $input = $arg{input} // '';

  if ( $input !~ m{[/]} && $input !~ /[.]torrent\z/i && ($input =~ /[\r\n]/ || !-f $input) ) {
    my $hash = text_hash($input);
    if ( !valid_hash($hash,'ADD input') ) {
      return {ok=>0,problems=>[{error=>'Invalid infohash'}]};
    }
    my $row  = $db->best_local_torrent_file_for_hash( $dbh, $hash );

    return {
            ok       => 0,
            action   => 'qbt_add',
            status   => 'no_torrent_file_for_hash',
            hash     => $hash,
            problems => [
                        {
                         hash  => $hash,
                         error => 'No parsed local .torrent file found for hash'
                        }
            ],}
        if !$row;

    return {
            ok         => 1,
            action     => 'qbt_add_resolve',
            input_type => 'hash',
            hash       => $hash,
            torrent    => $row,};
  }

  my $path = File::Spec->rel2abs( $input );

  return {
          ok       => 0,
          action   => 'qbt_add',
          status   => 'torrent_file_not_readable',
          problems => [ {path=>$path,error => "Torrent file is not readable: $input"} ],}
      if !-f $path || !-r $path;

  my $row = $db->local_torrent_file_by_path( $dbh, $path );

  return {
    ok       => 0,
    action   => 'qbt_add',
    status   => 'torrent_file_not_scanned',
    problems => [
      {
       path => $path,
       error =>
           'Torrent file is not in the local scan DB; run qbtl local scan first'
      }
    ],}
      if !$row;

  return {
       ok       => 0,
       action   => 'qbt_add',
       status   => 'torrent_file_not_parsed',
       problems => [
         {
          path  => $path,
          error => $row->{parse_problem} // 'Torrent file did not parse cleanly'
         }
       ],}
      if !( $row->{parse_ok} // 0 )
      || !defined $row->{hash}
      || $row->{hash} eq '';

  return {
          ok         => 1,
          action     => 'qbt_add_resolve',
          input_type => 'path',
          hash       => $row->{hash},
          torrent    => $row,};
}

sub _search_payload_root ( $self, %arg ) {
  my $torrent = $arg{torrent}     // {};
  my $tool    = $arg{search_tool} // 'mdfind';
  my @target  = _payload_search_targets( $torrent );

  return {
          ok                 => 1,
          searched           => 0,
          search_tool        => $tool,
          query              => undef,
          found_path         => undef,
          suggested_savepath => undef,
          problems           => [],}
      if !@target;

  if ( $tool eq 'mdfind' ) {
    my $mdfind = QBTL::Search::Spotlight::command_path();

    return {
            ok                 => 0,
            searched           => 0,
            search_tool        => $tool,
            query              => join( ', ', map { $_->{name} } @target ),
            found_path         => undef,
            suggested_savepath => undef,
            problems           => ['mdfind not available'],}
        if !$mdfind;

    my @candidate;
    my @problem;

    for my $target ( @target ) {
      my $name = $target->{name};
      next if !defined $name || $name eq '';

      my $paths = eval { QBTL::Search::Spotlight::name_search($mdfind,$name) };
      if (!$paths) {
        push @problem,"$@";
        last;
      }
      for my $found (@$paths) {
        next if !_usable_payload_candidate( $found );

        my $absolute = File::Spec->rel2abs( $found );
        push @candidate,
            {
             path               => $absolute,
             matched_name       => $name,
             match_kind         => $target->{kind},
             suggested_savepath =>
                 _suggested_savepath_for_payload_match(
                                                   $absolute, $target, $torrent,
                 ),};
      }
    }

    if (@problem) { @candidate = (); }
    @candidate = sort {
      ( _payload_match_rank( $a->{match_kind} )
        <=> _payload_match_rank( $b->{match_kind} ) )
          || ( $a->{path} cmp $b->{path} )
    } @candidate;

    my $best = $candidate[0];

    return {
            ok                 => @problem ? 0 : 1,
            searched           => 1,
            search_tool        => $tool,
            query              => join( ', ', map { $_->{name} } @target ),
            found_path         => $best ? $best->{path}               : undef,
            suggested_savepath => $best ? $best->{suggested_savepath} : undef,
            match_kind         => $best ? $best->{match_kind}         : undef,
            candidates         => [ map { $_->{path} } @candidate ],
            problems           => \@problem,};
  }

  return {
          ok                 => 0,
          searched           => 0,
          search_tool        => $tool,
          query              => join( ', ', map { $_->{name} } @target ),
          found_path         => undef,
          suggested_savepath => undef,
          problems           => ["unsupported payload search tool: $tool"],};
}

sub _payload_search_targets ( $torrent ) {
  my @target;
  my %seen;

  for my $pair (
                 [ payload_root_name => $torrent->{payload_root_name} ],
                 [ probe             => $torrent->{payload_probe_name} ],
                 [ payload_root_name => $torrent->{torrent_name} ], )
  {
    my ( $kind, $name ) = @{$pair};
    next if !defined $name || $name eq '';
    next if _is_metadata_evidence_path( $name );
    next if $seen{"$kind\0$name"}++;

    push @target,
        {
         kind => $kind,
         name => $name,};
  }

  return @target;
}

sub _payload_match_rank ( $kind ) {
  return 0 if defined $kind && $kind eq 'root';
  return 1 if defined $kind && $kind eq 'probe';
  return 9;
}

sub _usable_payload_candidate ( $path ) {
  return 0 if !defined $path || $path eq '';
  return 0 if !-e $path;
  return 0 if _is_metadata_evidence_path( $path );
  return 1;
}

sub _is_metadata_evidence_path ( $path ) {
  return 0 if !defined $path;
  return $path =~ /\.(?:torrent|fastresume)\z/i ? 1 : 0;
}

sub _suggested_savepath_for_payload_match ( $found_path, $target, $torrent ) {
  return undef if !defined $found_path || $found_path eq '';

  if ( ( $target->{kind} // '' ) eq 'root' ) {
    return dirname( $found_path );
  }

  my $root =
      _infer_payload_root_from_probe( $found_path,
                                      $torrent->{payload_probe_path} );
  return dirname( $root ) if defined $root && $root ne '';

  return dirname( $found_path );
}

sub _infer_payload_root_from_probe ( $found_path, $probe_path ) {
  return undef if !defined $found_path || $found_path eq '';
  return undef if !defined $probe_path || $probe_path eq '';

  my @part =
      grep { defined $_ && $_ ne '' } File::Spec->splitdir( $probe_path );
  return undef if !@part;

  my $root = $found_path;
  for ( 1 .. scalar @part ) {
    $root = dirname( $root );
  }

  return $root;
}

sub _interpret_add_context ( $self, $context ) {
  my $action = $context->{action_result} // {};
  my $result = $action->{result}         // {};
  my $body   = $result->{body}           // '';

  for my $entry ( @{$context->{log_entries} // []} ) {
    my $message = $entry->{message} // '';

    # In observed private-torrent recovery, qBt can report a duplicate
    # or reject a tracker merge while still using the supplied metadata.
    # Treat the duplicate log message as a pass for ADD, even with "Fails.".
    # This log window can include unrelated torrents. Only refreshed state
    # for the requested hash can establish that metadata was recovered.
    if ( $message =~ /duplicate torrent/i ) {
      return {
              ok     => 1,
              status => 'ok',
              detail => 'duplicate torrent parsed as ok'};
    }
  }

  return {ok => 1, status => 'ok'}
      if ( $action->{ok} // 0 ) && $body !~ /fail/i;

  my @message = grep { defined $_ && $_ ne '' }
      map { $_->{message} } @{$context->{log_entries} // []};

  push @message, $body                    if $body ne '';
  push @message, $result->{status}        if defined $result->{status};
  push @message, $context->{action_error} if defined $context->{action_error};

  return {
          ok     => 0,
          status => 'error',
          error  => join( '; ', @message ) || 'qBT add failed',};
}

# sub status ( $self, %arg ) {
#   my $db  = $arg{db}  // die 'db is required';
#   my $dbh = $arg{dbh} // die 'dbh is required';
#
#   my $status = $db->qbt_status( $dbh );
#
#   return {
#           ok         => $status->{ok},
#           action     => 'qbt_status',
#           summary    => $status->{summary},
#           states     => $status->{states},
#           categories => $status->{categories},};
# }

sub version ( $self ) {
  my $request = $self->{api}->app_version;
  my $result  = $self->{api}->execute_request( $request );
  my $login;
  my $retried = 0;

  if ( !$result->{ok} && ( $result->{code} // 0 ) =~ /\A(?:401|403)\z/ ) {
    $login = $self->login;

    if ( !$login->{ok} ) {
      return {
              ok      => 0,
              action  => 'qbt_version',
              request => $request,
              result  => $result,
              login   => $login,};
    }

    $result  = $self->{api}->execute_request( $request );
    $retried = 1;
  }

  _report_request( $result, 'qbt_version' );
  my $response = {
                  ok      => $result->{ok} ? 1 : 0,
                  action  => 'qbt_version',
                  request => $request,
                  result  => $result,};

  if ( $login ) {
    $response->{login} = $login;
  }

  if ( $retried ) {
    $response->{retried} = 1;
  }

  return $response;
}

sub _preference_value ( $self, $value ) {
  if ( !defined $value ) {
    return ( undef, 'null' );
  }

  if ( JSON::PP::is_bool( $value ) ) {
    return ( $value ? 1 : 0, 'bool' );
  }

  if ( ref( $value ) ) {
    return ( encode_json( $value ), 'json' );
  }

  if ( $value =~ /\A-?[0-9]+\z/ ) {
    return ( $value, 'integer' );
  }

  if ( $value =~ /\A-?(?:[0-9]+\.[0-9]*|[0-9]*\.[0-9]+)\z/ ) {
    return ( $value, 'number' );
  }

  return ( $value, 'string' );
}

sub _last_log_id ( $self, $log_response ) {
  my $entries = $log_response->{entries} // [];
  my $last_id;

  for my $entry ( @{$entries} ) {
    next if ref( $entry ) ne 'HASH';
    next if !defined $entry->{id};

    $last_id = $entry->{id}
        if !defined $last_id || $entry->{id} > $last_id;
  }

  return $last_id;
}

1;
