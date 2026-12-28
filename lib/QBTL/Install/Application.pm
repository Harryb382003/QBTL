package QBTL::Install::Application;

# lib/QBTL/Install/Application.pm
use v5.40;
use common::sense;
use feature qw( signatures );

use QBTL::Config ();
use QBTL::Process::Probe ();
use File::Spec;

sub new ( $class, %arg ) {
  return bless \%arg, $class;
}

sub _bt_backup_probe_paths ( $self ) {
  my $home = $self->{user_home} // $ENV{HOME} // $self->home;

  if ( $^O eq 'darwin' ) {
    return (
      File::Spec->catdir(
                          $home,
                          'Library',
                          'Application Support',
                          'qBittorrent',
                          'BT_backup',
      ),
    );
  } else {

    say __LINE__ . "Currently, no support has been written for " . $^O;

  }

  return;
}

sub discover_bt_backup ( $self, %arg ) {
  my $local_search = $arg{local_search} // {};
  my $out          = $self->{out} // \*STDOUT;

  for my $path ( $self->_bt_backup_probe_paths ) {
    say {$out} "Checking for the default installation for BT_backup.";
    say {$out} "$path";

    if ( -d $path ) {
      return {
              ok     => 1,
              source => 'probe',
              path   => $path,};
    }
  }

  if ( ( $local_search->{search_tool} // '' ) eq 'mdfind' ) {
    say {$out} 'BT_backup was not found in the default directory';
    say {$out} 'Now searching for BT_backup with mdfind.';

    my @paths = $self->_discover_bt_backup_mdfind;

    if ( @paths ) {
      return {
              ok     => 1,
              source => 'mdfind',
              path   => $paths[0],};
    }
  }

    if ( ( $local_search->{search_tool} // '' ) eq 'find' ) {
    say {$out} 'BT_backup was not found in the default directory';
    say {$out} 'searching for BT_backup with find.';
  }
  else {
    say {$out} 'BT_backup was not found with configured/default discovery.';
    say {$out} 'Falling back to searching for BT_backup with find.';
  }

  my @paths = $self->_discover_bt_backup_find;

  if ( @paths ) {
    return {
            ok     => 1,
            source => 'find',
            path   => $paths[0],};
  }

  return {
          ok       => 0,
          status   => 'bt_backup_not_found',
          problems => [
            'no BT_backup directory found, check your qBittorrent installation',
          ],};
}

sub _discover_bt_backup_find ( $self ) {
  my $home = $self->{user_home} // $ENV{HOME} // $self->home;
  return @{ QBTL::Process::Probe::paths("\0",1,'find',$home,'-name','BT_backup','-type','d','-print0') };
}

sub _discover_bt_backup_mdfind ( $self ) {
  my $paths = QBTL::Process::Probe::paths("\0",1,'mdfind','-0','kMDItemFSName == "BT_backup"');
  return grep { -d $_ && ( File::Spec->splitdir($_) )[-1] eq 'BT_backup' } @$paths;
}

sub discover_user_configs ( $self, %arg ) {
    my $local_search = $arg{local_search} // {};
    my $repo_root    = $self->{repo_root};
    my @paths;

    @paths = $self->_discover_user_configs_find;

    @paths = grep { defined $_ && -f $_ } @paths;

    if ( defined $repo_root && length $repo_root ) {
        @paths = grep {
            $_ ne $repo_root
                && index( $_, "$repo_root/" ) != 0
        } @paths;
    }
    my $trash = File::Spec->catdir(
        $self->{user_home} // $ENV{HOME} // $self->home,'.Trash'
        );

@paths = grep {
    $_ ne $trash
        && index( $_, "$trash/" ) != 0
} @paths;

    my %seen;
    @paths = grep { !$seen{$_}++ } sort @paths;

    my @configs = map { $self->installation_config($_) } @paths;

    return {
        ok      => 1,
        paths   => \@paths,
        configs => \@configs,
        count   => scalar @paths,
    };
}

sub _discover_user_configs_find ($self) {
    my $home = $self->{user_home} // $ENV{HOME} // $self->home;

    # Spotlight may omit hidden files. A failed search cannot establish
    # that this is a new installation.
    return @{ QBTL::Process::Probe::paths("\0",1,'find',$home,'-name','.qbtlrc','-type','f','-print0') };
}

sub _discover_user_configs_mdfind ($self) {
    return @{ QBTL::Process::Probe::paths("\0",1,'mdfind','-0','kMDItemFSName == ".qbtlrc"') };
}

sub home ( $self ) {
  return $self->{home};
}

sub installation_config ( $self, $path ) {
    my %config = %{ QBTL::Config::read_settings($path) };

    return {
        path             => $path,
        has_installation => exists $config{installation} ? 1 : 0,
        root             => $config{installation}{root},
        config           => $config{installation}{config},
    };
}


1;
