package QBTL::DEV::Errors;
use v5.40;
use common::sense;
use feature qw( signatures );
use JSON::PP ();
use File::Temp ();
use Fcntl qw( :flock );

# Rebuild from a consistent log snapshot. Repeated scans cannot double-count.
# Treat all diagnostic fields as data, never as Perl source.
sub scan ( $class, $log, $dir ) {
  open my $in, '<:raw', $log or die "Cannot read $log: $!\n";
  flock( $in, LOCK_SH ) or die "Cannot lock $log: $!\n";
  my $json = JSON::PP->new->utf8->canonical;
  my %todos;
  my $invalid = 0;
  while ( my $line = <$in> ) {
    next unless $line =~ /^\{/;
    my $event = eval { $json->decode( $line ) };
    if ( ref $event ne 'HASH' ) {
      ++$invalid;
      next;
    }
    next unless ( $event->{format} // '' ) eq 'qbtl.error.v1';
    next unless ( $event->{classification} // '' ) eq 'unclassified';
    my $key = $event->{signature};
    my $time = $event->{timestamp};
    if ( ref $key || !length( $key // '' ) || ( $time // '' ) !~ /\A\d+\z/ ) {
      ++$invalid;
      next;
    }
    my $row = $todos{$key} //= {
      signature => $key, count => 0, first_seen => $time, last_seen => $time,
    };
    ++$row->{count};
    if ( $time < $row->{first_seen} ) {
      $row->{first_seen} = $time;
    }
    if ( $time >= $row->{last_seen} ) {
      $row->{last_seen} = $time;
      @$row{qw(message source line path)} = @$event{qw(detail source line path)};
    }
  }
  if ( !eof $in ) {
    die "Failed reading $log: $!\n";
  }
  close $in or die "Cannot close $log: $!\n";
  if ( $invalid ) {
    warn "Skipped $invalid malformed records\n";
  }
  my @rows = sort { $b->{count} <=> $a->{count} || $a->{signature} cmp $b->{signature} } values %todos;
  if ( !-d $dir ) {
    mkdir $dir, 0700 or die "Cannot create $dir: $!\n";
  }
  my $temp = File::Temp->new( DIR => $dir, TEMPLATE => 'report-XXXXXXXX' );
  binmode $temp, ':raw';
  print {$temp} $json->pretty->encode( \@rows ) or die "Cannot write report: $!\n";
  close $temp or die "Cannot close report: $!\n";
  rename $temp->filename, "$dir/unhandled_errors.json" or die "Cannot replace report: $!\n";
  return \@rows;
}

sub load ( $class, $dir ) {
  open my $in, '<:raw', "$dir/unhandled_errors.json" or die "Run scan first: $!\n";
  local $/;
  return JSON::PP->new->utf8->decode( scalar <$in> );
}
1;
