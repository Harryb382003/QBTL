package QBTL::Search::Spotlight;

use v5.40;
use common::sense;
use feature qw( signatures );
use File::Spec;

sub command_path () {
  for my $dir ( File::Spec->path ) {
    next unless defined $dir && length $dir;
    my $path = File::Spec->catfile( $dir, 'mdfind' );
    return $path if -x $path && !-d $path;
  }
  return;
}

# Stream NUL-delimited paths. The caller owns the handle and checks close.
sub open_name_search ( $cmd, $name ) {
  die "Missing Spotlight search name\n" unless defined $name && length $name;
  open my $fh, '-|', $cmd, '-0', '-name', $name or return;
  return $fh;
}

sub torrent_candidates ( $name ) {
  my $cmd = command_path() or die "mdfind not available\n";
  my $fh = open_name_search( $cmd, $name ) or die "Cannot start mdfind: $!\n";
  my @paths;
  local $/ = "\0";
  while ( my $path = <$fh> ) {
    chomp $path;
    push @paths, $path if $path =~ /\.torrent\z/i;
  }
  close $fh or die "mdfind failed (status $?)\n";
  return sort @paths;
}

1;
