package QBTL::InfoHash;

use v5.40;
use common::sense;
use feature qw( signatures );
use Exporter qw( import );
use JSON::PP ();
use QBTL::Process::Errors qw( report_error );

our @EXPORT_OK = qw( valid_hash text_hash );

# Whitespace belongs to the input framing only. Never apply this to a path.
sub text_hash ($input) {
  if ( defined $input && !ref $input && $input =~ /\A[\x09-\x0d ]*([0-9a-f]{40})[\x09-\x0d ]*\z/ ) {
    return $1;
  }
  return $input;
}

sub valid_hash ($hash, $operation, %context) {
  my $client = delete $context{client};
  if ( defined $hash && !ref $hash ) {
    if ( $hash =~ /\A[0-9a-f]{40}\z/ || ($client && $hash =~ /\A[0-9a-f]{64}\z/) ) {
      return 1;
    }
  }
  # Escape control characters so the original input fits one diagnostic line.
  my $raw = ref $hash ? ref $hash : JSON::PP->new->ascii->allow_nonref->encode($hash);
  report_error( %context, operation => $operation, operation_status => 'rejected',
                message => "Invalid infohash $raw" );
  return 0;
}

1;
