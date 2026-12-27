package QBTL::Process::Errors;

use v5.40;
use common::sense;
use feature qw( signatures );

use Exporter qw( import );
use Fcntl    qw( :flock );
use File::Basename qw(dirname);
use JSON::PP ();
use Encode qw(encode_utf8);

# 1000–1099  local torrent parsing
# 1100–1199  local fastresume parsing
# 2000–2099  filesystem operations
# 3000–3099  database/storage
# 4000–4099  qBittorrent API
# 5000–5099  metadata conflicts

our @EXPORT_OK = qw(
    ERR_TORRENT_BDECODE_FAILED
    ERR_TORRENT_INFO_MISSING

    begin_error_run
    has_error
    error_run_summary
);

use constant {
              ERR_TORRENT_BDECODE_FAILED => 1001,
              ERR_TORRENT_INFO_MISSING   => 1002,};

my @ERRORS = (
               {
                code    => ERR_TORRENT_BDECODE_FAILED,
                match   => qr/\Abdecode failed\b/,
                handler => \&_handler_problem_torrent,
               },
               {
                code    => ERR_TORRENT_INFO_MISSING,
                match   => qr/\Amissing info dictionary\b/,
                handler => \&_handler_problem_torrent,
               }, );

my %SEEN_THIS_RUN;
my $reported_failure;

# A queue exception can be rethrown after the detailed operational entry.
# Keep the outer CLI boundary from reclassifying that failure as unknown.
sub report_fatal ( $failure ) {
  if ( defined $reported_failure && _one_line( $failure ) eq $reported_failure ) {
    return;
  }
  if ( $failure =~ /\A(?:Usage:|Unknown (?:command|option|plan|batch|ADD task|holding batch)\b|Expected (?:direct review|duplicate task)|Unexpected (?:arguments|preview arguments))/ ) {
    return;
  }
  return has_error( message => "$failure", source => 'qbtl', quiet => 1 );
}

# Operational errors are already understood. Keep their human-readable log.
sub log_volume_error (%arg) {
  $reported_failure = _one_line( $arg{exception} );
  my $dir = "$arg{root}/logs";
  if ( !-d $dir && !mkdir( $dir, 0700 ) && !-d $dir ) {
    die "Cannot create $dir: $!\n";
  }
  for my $key (qw(message path)) {
    $arg{$key} =~ s/\R+/ /g;
    if ( utf8::is_utf8( $arg{$key} ) ) {
      $arg{$key} = encode_utf8( $arg{$key} );
    }
  }
  _append_error_log(%arg,file=>"$dir/errors.log");
}

sub _append_error_log ( %arg ) {
  my $message = $arg{message};

  return if !defined $message || $message eq '';

  my $file = $arg{file} // _error_log_file();
  return if !defined $file || $file eq '';

  my $dir = dirname( $file );
  if ( !-d $dir && !mkdir( $dir, 0700 ) && !-d $dir ) {
    warn "could not create log directory $dir: $!\n";
    return;
  }
  my $fh;
  if ( !sysopen( $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_APPEND() | Fcntl::O_CREAT(), 0600 ) ) {
    warn "could not append error log $file: $!\n";
    return;
  }

  flock( $fh, LOCK_EX ) or do {
    warn "could not lock error log $file: $!\n";
    close $fh;
    return;
  };

  my $entry;
  if ( $arg{event} ) {
    $entry = JSON::PP->new->utf8->canonical->encode( $arg{event} ) . "\n";
  } else {
    my $path = $arg{path} // '<no path>';
    $entry = "\n" . localtime() . "\n$message\npath: $path\n";
  }
  print {$fh} $entry or warn "could not write error log $file: $!\n";
  close $fh or warn "could not close error log $file: $!\n";

  return;
}

sub begin_error_run () {
  %SEEN_THIS_RUN = ();
  $reported_failure = undef;

  return;
}

sub _classify ( $message ) {
  for my $error ( @ERRORS ) {
    return $error if $message =~ $error->{match};
  }

  return;
}

sub _error_log_file () {
  my $log_dir = $ENV{QBTL_LOG_DIR};

  if ( !defined $log_dir || $log_dir eq '' ) {
    my $home = $ENV{HOME} // '';
    return if $home eq '';

    $log_dir = "$home/QBTL/logs";
  }

  return "$log_dir/errors.log";
}

sub error_run_summary () {
  my @summary;

  for my $signature ( sort keys %SEEN_THIS_RUN ) {
    my $seen = $SEEN_THIS_RUN{$signature};

    next if $seen->{count} < 2;

    push @summary,
        {
         signature => $signature,
         message   => $seen->{message},
         count     => $seen->{count},
         source    => $seen->{source},
         line      => $seen->{line},
         path      => $seen->{path},};
  }

  return \@summary;
}

sub _exception_origin ( $message, $fallback_source, $fallback_line ) {
  if ( $message =~ /\sat\s+(.+?)\s+line\s+(\d+)\.?\z/ ) {
    return ( $1, 0 + $2 );
  }

  return ( $fallback_source, $fallback_line );
}

sub _handler_problem_torrent ( %arg ) {
  return {
          action        => 'problem_torrent',
          quarantinable => 1,
          squelchable   => 1,};
}

sub has_error ( %arg ) {
  my $message = _one_line( $arg{message} );
  if ( $message eq '' ) {
    return { has_error => 0, known => 0, handled => 0 };
  }

  my ( $source, $line ) = _exception_origin( $message, $arg{source}, $arg{line} );
  my $known = _classify( $message );
  my ( $signature, $detail ) = _unhandled_identity( $message, $arg{path}, $source, $line );

  # Record each occurrence, even when subsequent console warnings are suppressed.
  # A logging failure must never replace the exception being reported.
  my $event = {
    format => 'qbtl.error.v1', timestamp => time, message => $message,
    source => $source, line => $line, path => $arg{path},
    signature => $signature, detail => $detail,
    classification => $known ? 'known' : 'unclassified',
    code => $known ? $known->{code} : undef,
  };
  eval { _append_error_log( %arg, message => $message, event => $event ); 1 }
    or warn "Could not record error: $@";

  if ( $known ) {
    my $handled = $known->{handler}->( %arg, message => $message );

    return {
            has_error => 1,
            known     => 1,
            handled   => 1,
            code      => $known->{code},
            message   => $message,
            %{$handled // {}},};
  }

  my $seen = $SEEN_THIS_RUN{$signature} //= {
                                             count   => 0,
                                             message => $detail,
                                             source  => $source,
                                             line    => $line,
                                             path    => $arg{path},};

  $seen->{count}++;

  if ( $seen->{count} == 1 && !$arg{quiet} ) {
    my $subject =
        defined $arg{path} && $arg{path} ne ''
        ? $arg{path}
        : ( $arg{source} // 'QBTL' );

    warn "$subject failed: $message\n";
  }

  return {
          has_error => 1,
          known     => 0,
          handled   => 0,
          code      => undef,
          message   => $message,
          signature => $signature,
          first     => $seen->{count} == 1 ? 1 : 0,
          count     => $seen->{count},};
}

sub _one_line ( $value ) {
  return '' if !defined $value;

  $value =~ s/\R+/ /g;
  $value =~ s/\s+\z//;
  $value =~ s/\A\s+//;

  return $value;
}

sub _signature ( $message ) {
  return _one_line( $message );
}

sub _unhandled_identity ( $message, $path, $source, $line ) {
  my $detail = $message;

  if ( defined $source && $source ne '' && defined $line ) {
    $detail =~ s/\s+at\s+\Q$source\E\s+line\s+\Q$line\E\.?\z//;
  }

  if (    defined $path
       && $path ne ''
       && $detail =~ /\A(.+?)\s+for\s+\Q$path\E:\s*(.+)\z/ )
  {
    return ( _one_line( $1 ), _one_line( $2 ) );
  }

  return ( _signature( $detail ), _one_line( $detail ) );
}

1;
