package QBTL::Config;

use v5.40;
use common::sense;
use feature qw( signatures );

use Config::Std {def_sep => '='};
use QBTL::Process::Errors qw(report_error);
use QBTL::Process::FileIO ();
use Cwd            qw(abs_path);
use File::Basename qw(dirname);
use File::Spec;

# Config::Std includes source text in parse exceptions. Never forward it
# to a log or terminal because that line may contain credentials.
sub read_settings ($path) {
  my $input = QBTL::Process::FileIO::read_file($path);
  if (!$input->{ok}) { die "Cannot read configuration $path: $input->{problem}\n"; }
  my %settings;
  if (!eval { read_config \$input->{bytes} => %settings; 1 }) {
    die "Malformed configuration in $path\n";
  }
  return \%settings;
}

sub new ( $class, %arg ) {

  my $home = $arg{home} // $ENV{HOME};
  if (!defined $home || !length $home) {
    die "HOME is not set\n";
  }
  my $default_root = File::Spec->catdir( $home, 'QBTL' );
  my $user_config  = File::Spec->catfile( $default_root, '.qbtlrc' );
  my $lib_qbtl_dir = dirname( __FILE__ );
  my $lib_dir      = dirname( $lib_qbtl_dir );
  my $repo_root    = abs_path( dirname( $lib_dir ) );
  my $repo_config  = File::Spec->catfile( $repo_root, '.qbtlrc' );
  my $config_path  = $user_config;

  if ( !lstat($config_path) && $!{ENOENT} && -e $repo_config ) {
    $config_path = $repo_config;
  }

  my %self = (

              home             => $home,
              config_path      => $config_path,
              user_config_path => $user_config,
              repo_config_path => $repo_config,
              db_path     => File::Spec->catfile( $home, 'QBTL', 'qbtl.db' ),
              qbt_url     => 'http://localhost:8080',
              time_format => 'full',
              local_search_tool           => 'mdfind',
              torrent_pool                => undef,
              relocation => {},
              minimum_free_bytes => 10 * 1024 ** 3,
              minimum_free_percent => 2,
              metadata_promoter_threshold => 20, );

  my $self = bless \%self, $class;

  if (!eval { $self->_load_config_file; 1 }) {
    my $failure = $@;
    report_error(condition=>'configuration', operation=>'load configuration',
      root=>($ENV{QBTL_LOG_DIR} ? undef : $default_root), path=>$config_path, message=>$failure, rethrow=>1);
    die $failure;
  }

  for my $key ( keys %arg ) {
    next if $key eq 'home';

    $self->{$key} = $arg{$key};
  }

  if ( exists $arg{db_path} && !exists $arg{installation_root} ) {
    $self->{installation_root} = dirname( $self->{db_path} );

    if ( !exists $arg{installation_config_path} ) {
      $self->{installation_config_path} =
          File::Spec->catfile( $self->{installation_root}, '.qbtlrc' );
    }
  }

  $self->{torrent_pool} //=
      File::Spec->catdir( $self->installation_root, 'torrents' );

  return $self;
}

sub config_path ( $self ) { return $self->{config_path}; }

sub db_path ( $self ) { return $self->{db_path}; }

sub home ( $self ) { return $self->{home}; }

sub installation_root ( $self ) {
  return $self->{installation_root} if defined $self->{installation_root};

  my $root = $self->{db_path};
  $root =~ s{/[^/]+\z}{};

  return $root;
}

sub installation_config_path ( $self ) {
  return $self->{installation_config_path}
      if defined $self->{installation_config_path};

  return File::Spec->catfile( $self->installation_root, '.qbtlrc' );
}

sub _load_config_file ( $self ) {
  my $path = $self->{config_path};

  if (!lstat($path) && $!{ENOENT}) { return; }
  my %config = %{ read_settings($path) };
  $self->{installation_root} = $self->installation_root;
  my $size = $config{execution}{max_batch_size} // 100;
  die "max_batch_size must be an integer from 1 to 1000\n"
    unless $size =~ /^[1-9][0-9]*$/ && $size <= 1000;
  $self->{max_batch_size} = 0+$size;

  for my $key (qw(duplicates restoration problems consolidate)) {
    my $value = $config{relocation}{$key} // 'no';
    die "Invalid relocation option $key\n" unless $value =~ /^(yes|no|on|off|1|0)$/i;
    $self->{relocation}{$key} = $value =~ /^(yes|on|1)$/i ? 1 : 0;
  }
  if (defined(my $percent = $config{storage}{minimum_free_percent})) {
    die "minimum_free_percent must be between 1 and 100\n"
      unless $percent =~ /\A\d+(?:\.\d+)?\z/ && $percent >= 1 && $percent <= 100;
    $self->{minimum_free_percent} = 0 + $percent;
  }
  if (defined(my $space = $config{storage}{minimum_free_space})) {
    my %power = ('' => 0, K => 1, M => 2, G => 3, T => 4);
    die "Invalid minimum_free_space\n" unless $space =~ /^(\d+)\s*([KMGT]?)B?$/i;
    $self->{minimum_free_bytes} = $1 * 1024 ** $power{uc $2};
  }

  if ( exists $config{metadata}
       && defined $config{metadata}{promoter_threshold} )
  {
    $self->{metadata_promoter_threshold} =
        $config{metadata}{promoter_threshold};
  }

  if ( exists $config{time_format} ) {
    my $format = $config{time_format}{time};

    if ( $format eq 'full' || $format eq 'ymd' || $format eq 'time' ) {
      $self->{time_format} = $format;
    }
  }

  if ( exists $config{qbt}{url} ) {
    $self->{qbt_url} = $config{qbt}{url};
  }

  if ( exists $config{installation}{root} ) {
    if (ref $config{installation}{root} || !length $config{installation}{root}) {
      die "Invalid installation root\n";
    }
    $self->{installation_root} =
        $self->_expand_user_path( $config{installation}{root} );
  }

  if ( exists $config{installation}{config} ) {
    $self->{installation_config_path} =
        $self->_expand_user_path( $config{installation}{config} );
  } else {
    $self->{installation_config_path} =
        File::Spec->catfile( $self->{installation_root}, '.qbtlrc' );
  }

  $self->{db_path} =
      File::Spec->catfile( $self->{installation_root}, 'qbtl.db' );

  if ( exists $config{local}{search_tool} ) {
    my $search_tool = $config{local}{search_tool};

    if ( $search_tool =~ /\A(?:mdfind|plocate|mlocate|locate|slocate|find)\z/ )
    {
      $self->{local_search_tool} = $search_tool;
    }
  }

  if ( exists $config{local}{torrent_pool} ) {
    $self->{torrent_pool} =
        $self->_expand_user_path( $config{local}{torrent_pool} );
  }

  if ( exists $config{database}{path} ) {
    if (ref $config{database}{path} || !length $config{database}{path}) {
      die "Invalid database path\n";
    }
    $self->{db_path} = $self->_expand_user_path( $config{database}{path} );
  }

  return;
}

sub local_search_tool ( $self ) { return $self->{local_search_tool}; }

sub metadata_promoter_threshold ( $self ) {
  return $self->{metadata_promoter_threshold};
}

sub qbt_url ( $self ) { return $self->{qbt_url}; }

sub repo_config_path ( $self ) {
  return $self->{repo_config_path};
}

sub _repo_root ( $self ) {
  my $lib_qbtl_dir = dirname( __FILE__ );         # .../lib/QBTL
  my $lib_dir      = dirname( $lib_qbtl_dir );    # .../lib
  my $repo_root    = dirname( $lib_dir );         # repo root

  return abs_path( $repo_root );
}

sub time_format ( $self ) { return $self->{time_format}; }

sub max_batch_size ($self) { return $self->{max_batch_size} // 100 }
sub relocation ($self) { return $self->{relocation}; }
sub storage_reserve ($self) {
  return { bytes => $self->{minimum_free_bytes}, percent => $self->{minimum_free_percent} };
}
sub minimum_free_bytes ($self) { return $self->{minimum_free_bytes}; }
sub torrent_pool ( $self ) { return $self->{torrent_pool}; }

sub _expand_user_path ( $self, $path ) {
  return if !defined $path;

  $path =~ s{\A~(?=/|$)}{$self->{home}};
  $path =~ s{\A\$HOME(?=/|$)}{$self->{home}};
  $path =~ s{\A\$home(?=/|$)}{$self->{home}};

  return $path;
}

1;
