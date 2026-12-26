use v5.40;
use common::sense;
use feature qw( signatures );
use Test2::V0;
use File::Temp qw( tempdir );
use lib 'lib';
use QBTL::Search::Spotlight;

my $dir = tempdir( CLEANUP => 1 );
open my $mock, '>', "$dir/mdfind" or die $!;
print {$mock} <<'SH';
#!/bin/sh
[ "$#" = 3 ] && [ "$1" = -0 ] && [ "$2" = -name ] || exit 2
case "$3" in
  none) exit 0 ;;
  one) printf '/one.torrent\000' ;;
  'two [items]') printf '/z z.TORRENT\000/a\nb.torrent\000/foo.torrent.bak\000' ;;
  *) printf '/partial.torrent\000'; exit 1 ;;
esac
SH
close $mock or die $!;
chmod 0755, "$dir/mdfind" or die $!;
local $ENV{PATH} = $dir;

sub candidates ($name) {
  return [ QBTL::Search::Spotlight::torrent_candidates($name) ];
}

is candidates('none'), [], 'no results';
is candidates('one'), ['/one.torrent'], 'single path';
is candidates('two [items]'), ["/a\nb.torrent", '/z z.TORRENT'],
   'one name argument, NUL boundaries, suffix filter and sort';
like dies { candidates('failure') }, qr/mdfind failed/, 'reject partial output';
local $ENV{PATH} = "$dir/missing";
like dies { candidates('one') }, qr/not available/, 'missing Spotlight';
done_testing;
