package QBTL::Process::Errors;

use v5.40;
use common::sense;
use feature qw( signatures );

use Exporter                   qw( import );
use QBTL::Process::Diagnostics ();
use File::Basename             qw(dirname);

# 1000–1099  local torrent parsing
# 1100–1199  local fastresume parsing
# 2000–2099  filesystem operations
# 3000–3099  database/storage
# 4000–4099  qBittorrent API
# 4200–4299  ADD outcomes
# 5000–5099  metadata conflicts
# 6200–6299  audit and queue failures

our @EXPORT_OK = qw(
    ERR_TORRENT_BDECODE_FAILED
    ERR_TORRENT_INFO_MISSING

    begin_error_run
    has_error
    report_error
    error_run_summary
);

use constant {
              ERR_TORRENT_BDECODE_FAILED => 1001,
              ERR_TORRENT_INFO_MISSING   => 1002,};

my @ERRORS = (
               {
                code         => ERR_TORRENT_BDECODE_FAILED,
                match        => qr/\Abdecode failed\b/,
                handler      => '_handler_problem_torrent',
                preview_safe => 1,
               },
               {
                code         => ERR_TORRENT_INFO_MISSING,
                match        => qr/\Amissing info dictionary\b/,
                handler      => '_handler_problem_torrent',
                preview_safe => 1,
               }, );

my %SEEN_THIS_RUN;
my $reported_failure;

# A queue exception can be rethrown after the detailed operational entry.
# Keep the outer CLI boundary from reclassifying that failure as unknown.
sub report_fatal ( $failure, %arg ) {
  if ( defined $reported_failure && _one_line( $failure ) eq $reported_failure )
  {
    return;
  }

  # A mistyped command or an unknown identifier is user feedback.
  if (
    $failure =~ m{\A(?:
      Usage: | --dry-run\ requires\  | Holding\ queues\ are\ inspection\ only
    | Unknown\ (?:command|option|plan|batch|ADD\ task|ADD\ batch|holding\ batch
        |(?:duplicates|problems|restoration|consolidate)\ (?:task|batch))\b
    | Expected\ (?:direct\ review|duplicate\ task)
    | Unexpected\ (?:arguments|preview\ arguments)
  )}x )
  {
    return;
  }

  my $condition = $arg{condition};

  # Keep unexpected SQL and programming errors on the DEV route.
  if (
       $arg{queue}
    && $failure =~ m{\A(?:
      DBD::SQLite.*(?:database\ is\ locked|readonly\ database|disk\ I/O|database\ or\ disk\ is\ full)
    | DBI\ connect | No\ active\ ADD\ task | ADD\ task\ \d+\ is\ missing
    | Invalid\ duplicate\ batch | Missing\ installation\ root | Refusing\ symlinked\ audit
    | Queue\ (?:busy|unavailable) | Volume\ inventory\ unavailable
    | database\ (?:parent\ directory|path) | migration\ failed
    | Duplicate\ task\ \d+\ outcome\ not\ recorded
  )}x )
  {
    $condition = 'queue_failed';
  }
  if ( $failure =~
/\A(?:HOME is not set|Invalid (?:relocation option|minimum_free_space)|max_batch_size must|minimum_free_percent must)/
      )
  {
    $condition = 'configuration';
  } elsif ( $failure =~ /\ACancelled\s*\z/ ) {
    $condition = 'cancelled';
  }
  return
      report_error(
                    %arg,
                    message   => "$failure",
                    source    => 'qbtl',
                    condition => $condition );
}

# Capture context before the CLI unwinds. A transaction owner has already
# rolled back its changes. Never retry a command that might have sent a POST.
sub queue_operation ( $code, %context ) {
  local %QBTL::Process::Errors::CONTEXT =
      ( %QBTL::Process::Errors::CONTEXT, %context );
  my $result  = eval { $code->() };
  my $failure = $@;
  if ( $failure ) {
    report_fatal(
                  $failure,
                  queue            => 1,
                  rethrow          => 1,
                  operation_status => 'failed' );
    die $failure;
  }
  return $result;
}

our ( $ROOT, $PREVIEW, $BUSY, %CONTEXT );
my %operational = (
                    filesystem_failed                 => 2001,
                    subprocess_failed                 => 2002,
                    volume_probe_failed               => 2101,
                    capacity_probe_failed             => 2102,
                    volume                            => 2100,
                    qbt_unavailable                   => 4000,
                    audit_deferred                    => 6200,
                    inventory_reconciliation_deferred => 6201,
                    confirmed_add                     => 4200,
                    add_rejected                      => 4201,
                    queue_failed                      => 6202,
                    configuration                     => 7000,
                    initialization_failed             => 7001,
                    installation_failed               => 7002,
                    cancelled                         => 6000, );

sub log_volume_error ( %arg ) {
  $reported_failure = _one_line( $arg{exception} );
  my $result = report_error(
                             %arg,
                             condition => 'volume',
                             operation => 'volume synchronization' );
  if ( !$result->{logged} && !$PREVIEW ) {
    die "volume logging failed\n";
  }
}

# A failed rollback is a separate fault. Preserve the original exception
# and let the transaction owner decide whether to abort or continue.
sub rollback ( $dbh, $primary ) {
  my $ok = eval { $dbh->rollback or die "Rollback returned false"; 1 };
  if ( !$ok ) {
    my $secondary = "$@";
    report_error(
                  operation        => 'rollback',
                  message          => $secondary,
                  cause            => "$primary",
                  signature        => 'Database rollback failed',
                  operation_status => 'failed' );
  }
  return $ok;
}

# Retain the row as retry evidence. Never resubmit a completed move.
sub _handler_inventory_reconciliation_deferred ( %arg ) {
  return {action => 'retry_inventory_on_scan'};
}

sub _handler_operational ( %arg ) {

# The caller owns recovery. Acknowledging an expected condition authorizes nothing.
  return {action => 'record_only'};
}

sub report_error ( %arg ) {
  if ( $arg{rethrow} ) {
    $reported_failure = _one_line( $arg{message} );
  }
  my ( $pkg, $file, $line ) = caller;
  return has_error( quiet => 1, source => $file, line => $line, %arg );
}

sub begin_error_run () {
  %SEEN_THIS_RUN    = ();
  $reported_failure = undef;

  return;
}

sub _classify ( $message ) {
  for my $error ( @ERRORS ) {
    return $error if $message =~ $error->{match};
  }

  return;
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

sub _log ( $file, $event ) {
  my $ok = eval { QBTL::Process::Diagnostics::append_record( $file, $event ) };
  if ( !$ok ) {
    _fallback( $event->{event_id}, $@ || 'log write failed' );
  }
  return $ok ? 1 : 0;
}

sub _fallback ( $id, $reason ) {
  my $safe = QBTL::Process::Diagnostics::clean( $reason );
  eval { warn "QBTL event $id: $safe\n"; 1 }
      or print STDERR "QBTL event $id: $safe\n";
}

sub has_error ( %arg ) {
  local ( $@, $!, $? );
  if ( $BUSY ) {
    die "Recursive error handler invocation\n";
  }
  local $BUSY = 1;
  $arg{path} //= $CONTEXT{path};
  my $message = _one_line( $arg{message} );
  if ( !length $message ) {
    return {has_error => 0, known => 0, handled => 0};
  }
  my ( $pkg, $file, $where ) = caller;
  my $fallback_line =
      exists $arg{line} || defined $arg{source} ? $arg{line} : $where;
  my ( $source, $line ) =
      _exception_origin( $message, $arg{source} // $file, $fallback_line );
  my $known = _classify( $message );
  if ( defined $arg{condition} && exists $operational{$arg{condition}} ) {
    $known = {
              code    => $operational{$arg{condition}},
              handler => $arg{condition} eq 'inventory_reconciliation_deferred'
              ? '_handler_inventory_reconciliation_deferred'
              : '_handler_operational'};
  }
  my ( $signature, $detail ) =
      _unhandled_identity( $message, $arg{path}, $source, $line );
  $signature = $arg{signature} // $signature;
  for ( $message, $source, $signature, $detail ) {
    $_ = QBTL::Process::Diagnostics::clean( $_ );
  }
  if ( defined $arg{path} && length $arg{path} ) {
    my $path = QBTL::Process::Diagnostics::clean( $arg{path} );
    $signature =~ s/\Q$path\E/<path>/g;
  }
  my $logdir = $ENV{QBTL_LOG_DIR};
  my $root   = $arg{root} // $ROOT;
  if ( !defined $root ) {
    $root =
        $logdir
        ? ( $logdir =~ m{/logs/?$} ? dirname( $logdir ) : $logdir )
        : "$ENV{HOME}/QBTL";
  }
  my $primary = $arg{file} // ( $arg{root}
                 || !$logdir ? "$root/logs/errors.log" : "$logdir/errors.log" );
  my $id = QBTL::Process::Diagnostics::event_id();
  if ( !defined $arg{operation_status} && !defined $CONTEXT{operation_status} )
  {
    $arg{operation_status} = 'unspecified';
  }
  my $event = {
               format    => 'qbtl.error.v1',
               timestamp => time,
               event_id  => $id,
               condition => $arg{condition},
               message   => $message,
               source    => $source,
               line      => $line,
               path      => QBTL::Process::Diagnostics::clean( $arg{path} ),
               signature => $signature,
               detail    => $detail,
               context => QBTL::Process::Diagnostics::context( %CONTEXT, %arg ),
               classification => $known ? 'known'        : 'unclassified',
               code           => $known ? $known->{code} : undef,
               handler        => $known
               ? __PACKAGE__ . '::' . $known->{handler}
               : 'QBTL::Process::Diagnostics::diagnose',
               dispatch => $known ? 'specific' : 'generic',};
  if ( $PREVIEW ) {

    # Only pure disposition handlers may run without the normal log and
    # dispatch cycle. Unknown or failed previews never authorize a proposal.
    my $decision = {};
    if ( $known && $known->{preview_safe} ) {
      my $result = eval {
        my $handler = __PACKAGE__->can( $known->{handler} );
        $handler->( %arg, message => $message );
      };
      if ( ref( $result ) eq 'HASH' ) { $decision = $result; }
    }
    return {
            %$event, %$decision,
            has_error => 1,
            handled   => 0,
            logged    => 0,
            known     => $known ? 1 : 0};
  }

  # Persist before dispatch. A missing result means execution was interrupted.
  my $logged = _log( $primary, $event );
  my $result;
  if ( $known ) {
    my $ok = eval {
      my $handler = __PACKAGE__->can( $known->{handler} );
      $result = $handler->( %arg, message => $message );
      die "Invalid handler result\n" unless ref $result eq 'HASH';
      1;
    };
    if ( !$ok ) {
      $event->{handler_error}  = QBTL::Process::Diagnostics::clean( "$@" );
      $event->{failed_handler} = $event->{handler};
      $event->{handler}        = 'QBTL::Process::Diagnostics::diagnose';
      $event->{dispatch}       = 'generic';
      $result                  = undef;
    }
  }
  my $handled = 1;
  if ( !$result ) {
    my $seen = $SEEN_THIS_RUN{$signature} //= {
                                               count   => 0,
                                               message => $detail,
                                               source  => $source,
                                               line    => $line,
                                               path    => $event->{path},};
    ++$seen->{count};
    $result = {first => $seen->{count} == 1 ? 1 : 0, count => $seen->{count}};
    $handled =
        eval { QBTL::Process::Diagnostics::diagnose( $root, $event ) } ? 1 : 0;
    if ( !$handled ) {
      _fallback( $id, "diagnostics failed for $message: $@" );
    }
    if ( $handled && $result->{first} && !$arg{quiet} ) {
      my $subject = $event->{path} // $source;
      eval { warn "$subject failed: $message\n"; 1 }
          or _fallback( $id, "warning failed: $message" );
    }
  }
  $event->{handler_status} = $handled ? 'completed' : 'failed';
  my $finished = _log(
                       $primary,
                       {
                        format    => 'qbtl.handler.v1',
                        timestamp => time,
                        map { $_ => $event->{$_} }
                            qw(event_id handler dispatch handler_status failed_handler handler_error)
                       } );
  return {
          %$event, %$result,
          has_error => 1,
          known     => $known ? 1 : 0,
          handled   => $handled,
          logged    => $logged && $finished ? 1 : 0};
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
