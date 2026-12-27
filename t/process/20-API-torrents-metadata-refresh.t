use v5.40;
use common::sense;
use feature qw( signatures );

use Test2::V0;
use lib 'lib';

use QBTL::Process::QBT;

{

  package Local::QBT;

  use parent 'QBTL::Process::QBT';

  sub new ( $class, %arg ) {
    $arg{calls} //= [];
    return bless \%arg, $class;
  }

  sub calls ( $self ) { return $self->{calls}; }

  sub info ( $self, %params ) {
    push $self->{calls}->@*, {method => 'info', params => {%params}};
    return $self->{responses}{info};
  }

  sub properties ( $self, $hash ) {
    push $self->{calls}->@*, {method => 'properties', hash => $hash};
    return $self->{responses}{properties}{$hash};
  }

  sub files ( $self, $hash ) {
    push $self->{calls}->@*, {method => 'files', hash => $hash};
    return $self->{responses}{files}{$hash};
  }

  sub trackers ( $self, $hash, $private ) {
    push $self->{calls}->@*,
        {
         method  => 'trackers',
         hash    => $hash,
         private => $private,};
    return $self->{responses}{trackers}{$hash};
  }
}

{

  package Local::DB;

  sub new ( $class, %arg ) {
    $arg{calls} //= [];
    return bless \%arg, $class;
  }

  sub calls ( $self ) { return $self->{calls}; }

  sub S_API_torrents_refresh ( $self, %arg ) {
    push $self->{calls}->@*, {%arg};

    my $method = $arg{method};
    my $hash   = $arg{hash};
    my $key    = defined $hash ? "$method:$hash" : $method;

    return $self->{responses}{$key}
        if exists $self->{responses}{$key};

    my $payload = $arg{payload};
    my $stored  = ref( $payload ) eq 'ARRAY' ? scalar $payload->@* : 1;

    return {
            ok     => 1,
            stored => $stored,};
  }
}

sub method_calls ( $calls, $method ) {
  return [ grep { $_->{method} eq $method } $calls->@* ];
}

subtest 'stores complete metadata and skips private tracker lists' => sub {
  my $private = '1111111111111111111111111111111111111111';
  my $public  = '2222222222222222222222222222222222222222';

  my $qbt = Local::QBT->new(
        responses => {
          info => {
                   ok   => 1,
                   rows => [
                             {
                              hash    => $private,
                              private => 1,
                              tracker => 'udp://one',
                             },
                             {
                              hash    => $public,
                              private => 0,
                             },
                   ],
          },
          properties => {
            $private => {ok => 1, properties => {comment => 'private comment'}},
            $public  => {ok => 1, properties => {comment => 'public comment'}},
          },
          files => {
                  $private => {ok => 1, rows => [ {index => 0}, {index => 1} ]},
                  $public  => {ok => 1, rows => [ {index => 0} ]},
          },
          trackers => {
                       $public => {
                          ok   => 1,
                          rows => [
                            {url => 'udp://one'},
                            {url => 'udp://two'},
                            {url => 'udp://one'},
                            {url => '** [DHT] **'},
                          ]
                       },
          },
        }, );

  my $db = Local::DB->new;

  my $result =
      $qbt->refresh_API_torrents_metadata(
                                           db         => $db,
                                           dbh        => 'dbh',
                                           fetched_on => 1784512046, );

  is(
    $result,
    hash {
      field ok                 => 1;
      field torrents           => 2;
      field info_stored        => 2;
      field properties_stored  => 2;
      field files_stored       => 3;
      field trackers_stored    => 4;
      field trackers_skipped   => 1;
      field trackers_unique    => 2;
      field trackers_public    => 1;
      field trackers_private   => 1;
      field torrents_public    => 1;
      field torrents_private   => 1;
      field preserved_existing => 0;
      field problems           => [];
      etc;
    },
    'complete metadata refresh summarized', );

  is(
      method_calls( $qbt->calls, 'trackers' ),
      [
        {
         method  => 'trackers',
         hash    => $public,
         private => 0,
        },
      ],
      'full tracker list requested only for public torrent', );

  is(
      [ map { $_->{method} } $db->calls->@* ],
      [qw( info properties files properties files trackers )],
      'DB receives info first followed by per-torrent metadata', );
};

subtest 'endpoint failures preserve old metadata and do not stop later work' =>
    sub {
  my $hash = '3333333333333333333333333333333333333333';

  my $qbt = Local::QBT->new(
      responses => {
        info       => {ok => 1, rows => [ {hash => $hash, private => 0} ]},
        properties =>
            {$hash => {ok => 1, properties => {comment => 'new comment'}},},
        files => {
                  $hash => {
                            ok       => 0,
                            problems => [ {error => 'files unavailable'} ],
                  },
        },
        trackers => {$hash => {ok => 1, rows => [ {url => 'udp://tracker'} ]},},
      }, );
  my $db = Local::DB->new(
                           responses => {
                             "properties:$hash" => {
                               ok       => 0,
                               problems => [ {error => 'properties rejected'} ],
                             },
                           }, );

  my $result =
      $qbt->refresh_API_torrents_metadata( db  => $db,
                                           dbh => 'dbh', );

  is(
    $result,
    hash {
      field ok                 => 0;
      field preserved_existing => 2;
      field files_stored       => 0;
      field properties_stored  => 0;
      field trackers_stored    => 1;
      field problems           => bag {
        item hash {
          field hash   => $hash;
          field method => 'files';
          field error  => 'qBittorrent torrents/files request failed';
        };
        item hash { field error => 'properties rejected'; };
      };
      etc;
    },
    'failed endpoints preserve prior rows while successful endpoint continues',
  );

  is( [ map { $_->{method} } $db->calls->@* ],
      [qw( info properties trackers )],
      'failed files fetch is not stored and tracker work still runs', );
    };

subtest 'hash-limited refresh passes selection to torrents info' => sub {
  my $hash = '4444444444444444444444444444444444444444';

  my $qbt = Local::QBT->new(
                         responses => {
                           info => {
                                    ok   => 1,
                                    rows => [
                                              {
                                               hash    => $hash,
                                               private => 1}
                                    ]
                           },
                           properties => {$hash => {ok => 1, properties => {}}},
                           files      => {$hash => {ok => 1, rows       => []}},
                           trackers   => {},
                         }, );

  my $result =
      $qbt->refresh_API_torrents_metadata(
                                           db          => Local::DB->new,
                                           dbh         => 'dbh',
                                           info_params => {hashes => $hash}, );

  is $result->{ok}, 1, 'limited refresh succeeds';
  is $qbt->calls->[0],
      {method => 'info', params => {hashes => $hash}},
      'hash selection is passed unchanged to torrents info';
};

subtest 'failed torrents info does not touch the database' => sub {
  my $qbt = Local::QBT->new(
                             responses => {
                                info => {
                                  ok       => 0,
                                  problems => [ {error => 'info unavailable'} ],
                                },
                             }, );
  my $db = Local::DB->new;

  my $result =
      $qbt->refresh_API_torrents_metadata( db  => $db,
                                           dbh => 'dbh', );

  is(
    $result,
    hash {
      field ok                 => 0;
      field preserved_existing => 1;
      field problems           => [ {error => 'info unavailable'} ];
      etc;
    },
    'failed inventory fetch preserves existing database state', );
  is $db->calls, [], 'database is untouched';
};

subtest 'invalid client identity isolates one record' => sub {
  require File::Temp;
  local $QBTL::Process::Errors::ROOT = File::Temp::tempdir(CLEANUP=>1);
  my $id = 'a' x 40;
  my $qbt = Local::QBT->new(responses=>{
    info=>{ok=>1,rows=>[{hash=>uc $id},{hash=>$id,private=>1}]},
    files=>{$id=>{ok=>1,rows=>[]}},
    properties=>{$id=>{ok=>1,properties=>{}}},
  });
  my $db = Local::DB->new;
  my $result = $qbt->refresh_API_torrents_metadata(db=>$db,dbh=>'dbh');
  ok !$result->{ok}, 'partial failure visible';
  is $result->{info_stored},1,'valid sibling stored';
  is $db->calls->[0]{payload},[{hash=>$id,private=>1}],'only canonical row reaches SQL';
  is $qbt->live_inventory(hashes=>$id),undef,'invalid targeted response cannot authorize ADD';
};

done_testing;
