package QBTL::Search::Spotlight;

use v5.40;
use common::sense;
use feature qw( signatures );
use File::Spec;
use QBTL::Process::Probe ();

sub command_path () {
  for my $dir ( File::Spec->path ) {
    next unless defined $dir && length $dir;
    my $path = File::Spec->catfile( $dir, 'mdfind' );
    return $path if -x $path && !-d $path;
  }
  return;
}

sub name_search ($cmd,$name) {
  if (!defined $name || !length $name) { die "Missing Spotlight search name\n"; }
  return QBTL::Process::Probe::paths("\0",0,$cmd,'-0','-name',$name);
}

sub torrent_candidates ( $name ) {
  my $cmd = command_path() or die "mdfind not available\n";
  my @paths = grep { /\.torrent\z/i } @{name_search($cmd,$name)};
  return sort @paths;
}

1;
