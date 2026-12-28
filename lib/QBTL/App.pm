package QBTL::App;

use v5.40;
use common::sense;
use QBTL::DB::Inventory ();
use QBTL::InfoHash qw( valid_hash text_hash );
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );

use File::Path qw( make_path );
use Time::HiRes qw( time );

use QBTL;
use QBTL::QBT::API;
use QBTL::Config;
use QBTL::DB;
use QBTL::DB::Queue;
use QBTL::DB::Execution;
use Getopt::Long ();
use Encode qw( decode FB_CROAK );
use QBTL::Help;
use QBTL::Install::Setup;
use QBTL::Process::Local;
use QBTL::Process::Metadata;
use QBTL::Process::Browse;
use QBTL::Process::QBT;
use QBTL::Process::QBT::Dedupe;
use QBTL::Process::Search;
use QBTL::Render::CLI;
use QBTL::Util qw( epoch_time human_duration );

use QBTL::Installation;

sub new ( $class, %arg ) {
  $arg{config} //= QBTL::Config->new;
  $arg{renderer} //=
      QBTL::Render::CLI->new( time_format => $arg{config}->time_format, );
  return bless \%arg, $class;

}

sub browse ( $self ) {
  $self->{browse} //=
      QBTL::Process::Browse->new( db_path => $self->{config}->db_path, );

  return $self->{browse};
}

# Only the outer entry point reports a failed operation. In particular,
# setup may run installation, and both must return the same failure.
sub _startup ($self,$operation,$run) {
  my $result = eval { $run->() };
  my $failure = $@;
  if ($result && $result->{ok}) { return $result; }

  if ($result && $result->{reported}) { return $result; }
  my $condition = $operation eq 'init' ? 'initialization_failed' : 'installation_failed';
  if ($failure =~ /\A(?:Malformed configuration|Cannot .*?configuration|Refusing to replace configuration)/) {
    $condition = 'configuration';
  }
  # Preserve the DEV diagnostic route for programming errors.
  if ($failure =~ /(?:Can't locate object method|Undefined subroutine|Can't call method|Not a (?:HASH|ARRAY) reference)/) {
    die $failure;
  }
  if ($failure =~ /\ACancelled\s*\z/) { die $failure; }
  $result //= {ok=>0, status=>$condition, problems=>[{error=>$failure}]};
  my $db = $result->{db_result} // {};
  my $problem = ($result->{problems} // $db->{problems} // [])->[0];
  my $message = ref $problem eq 'HASH' ? $problem->{error} : $problem;
  if (!$message) {
    my @failed = grep { $result->{$_} && !$result->{$_}{ok} } qw(preferences qbt_refresh local_scan);
    $message = @failed ? 'Failed steps: ' . join(', ',@failed) : $result->{status} // $condition;
  }
  $result->{failure} = $message;
  report_error(condition=>$condition, operation=>$operation, message=>$message,
    root=>$self->{config}->installation_root, operation_status=>'failed',
    path=>ref $problem eq 'HASH' ? $problem->{path} : undef);
  return $result;
}

sub init ($self)    { return $self->_startup('init', sub { $self->_init }); }
sub install ($self) { return $self->_startup('install', sub { $self->_install }); }
sub setup ($self)   { return $self->_startup('setup', sub { $self->_setup }); }

sub _init ( $self ) {
  my $started = time;
  my $db_path = $self->{config}->db_path;

  # Check all reset targets before removing the first one.
  my @targets = ($db_path, "$db_path-wal", "$db_path-shm");
  for my $path (@targets) {
    if (!lstat($path) && $!{ENOENT}) { next; }
    if (-l $path || !-f $path) {
      return {ok=>0,status=>'db_reset_failed',problems=>[{path=>$path,
        error=>"Cannot reset non-regular database file $path"}]};
    }
  }
  for my $path (@targets) {
    next if !-e $path;

    if ( !unlink $path ) {
      return {
        ok       => 0,
        status   => 'db_reset_failed',
        problems => [
          {
            path  => $path,
            error => "Could not remove $path: $!",
          },
        ],
      };
    }
  }

  my $db      = QBTL::DB->new( db_path => $db_path );
  my $connect = $db->connect;

  if (!$connect->{ok}) {
    return {
          ok       => 0,
          status   => 'db_connect_failed',
          problems => $connect->{problems} // [],
          db_result => $connect,
        }
      };

  my $dbh = $connect->{dbh};
  my $migration = $db->migrate($dbh);
  my $qbt = $self->qbt;
  my $preferences = $qbt->preferences;
  my $refresh = $qbt->refresh_API_torrents_metadata(
    dbh => $dbh,
    db  => $db,
  );

  my $local_scan = $self->local->scan(
    threshold => $self->{config}->metadata_promoter_threshold,
  );

  $dbh->disconnect;

  my $elapsed = time - $started;

  return {
    ok => $preferences->{ok}
      && $refresh->{ok}
      && $local_scan->{ok}
      ? 1
      : 0,

    migration => {
      ok      => 1,
      applied => $migration,
    },

    preferences => $preferences,
    qbt_refresh => $refresh,
    local_scan  => $local_scan,

    elapsed => sprintf( '%.3f', $elapsed ),
  };
}

sub _install ( $self ) {
  my $installer    = $self->_installer;
  my $local_search = $installer->_detect_local_search_tool;
  if (!$local_search->{ok}) { return $local_search; }
  my $bt_backup = $installer->_application->discover_bt_backup(
                                               local_search => $local_search, );

  if ( !$bt_backup->{ok} ) {
    return {
            ok           => 0,
            status       => $bt_backup->{status},
            bt_backup    => $bt_backup,
            local_search => $local_search,
            problems     => $bt_backup->{problems},};
  }
  my $installation =
      $installer->query_installation_paths( local_search => $local_search, );
  my $home        = $installation->{root};
  my $config_path = $installation->{config_path};

  if (!length $home || !length $config_path) { die "Invalid installation paths\n"; }
  my @dirs = ( $home, "$home/logs", "$home/backups", "$home/tmp", );

  my @created;
  my @existing;

  for my $dir ( @dirs ) {
    if ( -d $dir ) {
      push @existing, $dir;
      next;
    }

    make_path( $dir );
    push @created, $dir;
  }

  $installation->{bt_backup} = $bt_backup;

  my $config_result = $installer->write_installation_config( $installation );
  if (!$config_result->{ok}) { return $config_result; }
  my $db_result;
  my $db = $self->{db}
      // QBTL::DB->new( db_path => File::Spec->catfile( $home, 'qbtl.db' ) );

  if ( defined $db ) {

    my $connect = $db->connect;

    if ( !$connect->{ok} ) {
      return {
              ok           => 0,
              home         => $home,
              created      => \@created,
              existing     => \@existing,
              db_result    => $connect,
              local_search => $local_search,};
    }

    my $migration = $db->migrate( $connect->{dbh} );

    $connect->{dbh}->disconnect;

    $db_result = {
                  ok            => 1,
                  migration     => $migration,
                  config_path   => $config_path,
                  config_result => $config_result,};
  }

  return {
          ok            => 1,
          config_path   => $config_path,
          config_result => $config_result,
          created       => \@created,
          db_result     => $db_result,
          existing      => \@existing,
          home          => $home,
          local_search  => $local_search,
          bt_backup     => $bt_backup,};
}

sub _installer ( $self ) {
  $self->{installer} //=
      QBTL::Install::Setup->new(
                          config       => $self->{config},
                          home         => $self->{config}->installation_root,
                          user_home    => $self->{config}->home,
                          default_root => $self->{config}->installation_root,
                          repo_root    => $self->{config}->_repo_root,
                          repo_config_path => $self->{config}->repo_config_path,
                          exists $self->{setup_interactive}
                          ? ( interactive => $self->{setup_interactive} )
                          : (), );

  return $self->{installer};
}

# Fetch current membership without refreshing the operational DB, including
# during dry runs. A missing client must not launch an interactive retry.
sub _inventory_client ($self) {
  my $api = QBTL::QBT::API->new(
    base_url => $self->{config}->qbt_url, timeout => 12,
    break_point => sub { return {ok=>0} },
    $self->{qbt_ua} ? (ua=>$self->{qbt_ua}) : (),
  );
  return QBTL::Process::QBT->new(api=>$api);
}

sub _live_inventory ($self) {
  return $self->_inventory_client->live_inventory;
}

sub _checked_inventory ( $self ) {
  my $live = eval { $self->_live_inventory };
  if ( $@ ) {
    report_error( message => "$@", operation => 'check live inventory' );
  }
  return $live;
}

sub local ( $self ) {
  $self->{local} //=
      QBTL::Process::Local->new(
                              db_path           => $self->{config}->db_path,
                              live_inventory => sub { $self->_live_inventory },
                              max_batch_size => $self->{config}->max_batch_size,
                              pool => $self->{config}->torrent_pool,
                              options => $self->{config}->relocation,
                              install_root      =>
$self->{config}->installation_root,
                              search_tool       =>
$self->{config}->local_search_tool,
      );

  return $self->{local};
}

sub metadata ( $self ) {
  $self->{metadata} //=
      QBTL::Process::Metadata->new( db_path => $self->{config}->db_path, );

  return $self->{metadata};
}

sub qbt ( $self ) {
  my $api = QBTL::QBT::API->new(
                               base_url => $self->{config}->qbt_url,
                               $self->{qbt_ua} ? ( ua => $self->{qbt_ua} ) : (),
  );

  return
      QBTL::Process::QBT->new( api     => $api,
                               db_path => $self->{config}->db_path, );
}

sub _qbtl_home ( $self ) {
  my $db_path = $self->{config}->db_path;

  $db_path =~ s{/[^/]+\z}{};

  return $db_path;
}

sub _reconcile_queues ( $self, $root, $verbose = 0, %options ) {
  my $report = eval { QBTL::DB::Queue->new($root)->reconcile(%options) };
  if (!$report) {
    my $failure = $@;
    report_error( root => $root, operation => 'queue reconciliation',
                  condition => 'audit_deferred', message => $failure );
    warn "Queue audit deferred: $failure";
    return 1;
  }
  my $failed = 0;
  for my $queue (sort keys %$report) {
    my $row = $report->{$queue};
    if ($row->{error}) {
      report_error( root => $root, operation => 'queue reconciliation', category => $queue,
                    condition => 'audit_deferred', message => $row->{error} );
      warn "$queue audit deferred: $row->{error}";
      $failed = 1;
      next;
    }
    say "$queue: ", join(', ', map { "$_=$row->{$_}" } qw(added updated unchanged removed))
      if $verbose;
  }
  # Startup audit. A scan owns its own scoped pass after discovery succeeds.
  my $file = $self->{config}->db_path;
  if (!$options{create_missing} && -f $file && !$QBTL::Process::Errors::PREVIEW) {
    my $inventory = QBTL::DB::Inventory::reconcile($root,$file);
    if ($verbose || $inventory->{removed}) {
      $self->{renderer}->inventory_report($inventory,0);
    }
    if ($inventory->{error}) { $failed = 1; }
  }
  return $failed;
}

sub _plan_scan ($self, $mode, @argv) {
  my %options;
  my ($dry,$verbose,$off,$cached);
  my $parser = Getopt::Long::Parser->new(config=>[qw(no_auto_abbrev no_ignore_case)]);
  my $ok = $parser->getoptionsfromarray(\@argv,
    'cached'=>\$cached, 'dry-run'=>\$dry, 'verbose'=>\$verbose, 'no-relocate'=>\$off,
    map { ($_ => \$options{$_}) } qw(duplicates problems restoration consolidate));
  die "Usage: qbtl local $mode [PATH] [--cached] [--dry-run] [--verbose] [--duplicates|--problems|--restoration|--consolidate]\n"
    unless $ok && @argv <= 1;
  %options = %{$self->{config}->relocation} unless grep { $_ } values %options;
  %options = () if $off;
  my $path = shift @argv;
  $path = decode('UTF-8',$path,FB_CROAK) if defined $path && !utf8::is_utf8($path);
  $self->_reconcile_queues($self->{config}->installation_root, 0, create_missing=>1) unless $dry || $cached;
  my $result = $self->local->$mode(
    path=>$path, options=>\%options, dry_run=>$dry, cached=>$cached,
    threshold=>$self->{config}->metadata_promoter_threshold);
  my $plan = $result->{plan};
  $self->{renderer}->local_scan($result) unless $result->{dry_run} || $result->{cached};
  return 1 unless $plan;
  $self->{renderer}->plan($plan, $self->{config}->storage_reserve, $dry, $verbose);
  return $result->{ok} && !@{$plan->{errors}} ? 0 : 1;
}

sub _execute_add ($self,$scope,$id) {
  my $queue = QBTL::DB::Execution->new($self->{config}->installation_root,$self->{config}->max_batch_size);
  my $db = QBTL::DB->new(db_path=>$self->{config}->db_path);
  my $dbh = $db->connect->{dbh};
  $db->migrate($dbh);
  my $client = $self->_inventory_client;
  if ($scope eq 'batch') {
    # Snapshot membership once. Each task still gets its own live check,
    # atomic claim and durable result before the next upload starts.
    my ($done,$skipped,$failed) = (0,0,0);
    for my $row (@{$queue->add_batch_rows($id)}) {
      if ($row->{status} !~ /^(pending|deferred)$/ || defined $row->{attempted_on}) {
        ++$skipped;
        ++$failed if $row->{status} =~ /^(running|unconfirmed)$/;
        next;
      }
      if (my $why=QBTL::DB::Volumes::blocked($queue,'add',$row)) {
        say "ADD task $row->{id}: $why";
        ++$skipped;
        next;
      }
      my $result = $queue->execute_add_task($row->{id},$client,$db,$dbh);
      say "ADD task $row->{id}: $result->{message}";
      $result->{ok} ? ++$done : ++$failed;
    }
    say "ADD batch $id: $done newly completed, $skipped skipped, $failed need review.";
    return $failed ? 1 : 0;
  }
  my $result = $queue->execute_add_task($id,$client,$db,$dbh);
  say "ADD task $id: $result->{message}";
  return $result->{ok} ? 0 : 1;
}

sub _add_queue_cli ($self,$cmd='list',@args) {
  if (($cmd eq 'task' || $cmd eq 'batch') && @args && $args[0] =~ /^\d+$/) {
    my $id = shift @args;
    return $self->_execute_add($cmd,$id) unless @args;
    die "Usage: qbtl queue add $cmd ID --dry-run\n"
      unless @args == 1 && $args[0] eq '--dry-run';
    my $rows = QBTL::DB::Execution->preview_add($self->{config}->installation_root,
      $cmd,$id,sub { $self->_live_inventory });
    say "ADD dry run (submission disabled)";
    my $ready = 0;
    for my $row (@$rows) {
      my $group = $row->{add_batch_id} // '-';
      say "Task $row->{id}  Batch $group  $row->{purpose}  $row->{preview}";
      say "  $row->{reason}" if defined $row->{reason};
      say "  Infohash: $row->{hash}";
      say "  Source: $row->{source_path}";
      say "  Live total_size: $row->{total_size}" if defined $row->{total_size};
      next unless $row->{preview} eq 'ready';
      ++$ready;
      say "  Save path: $row->{save_path}" if defined $row->{save_path};
    }
    say "$ready of ".scalar(@$rows)." ready. No submissions or queue changes.";
    return $ready == @$rows ? 0 : 1;
  }
  my $batch = $cmd eq 'batch';
  if ($batch) {
    $cmd = shift @args // 'list';
    die "Usage: qbtl queue add batch [list | create TASK_ID ... | show ID | check ID | cancel ID]\n"
      unless ($cmd eq 'list' && !@args)
        || ($cmd eq 'create' && @args && !grep { !/^\d+$/ } @args)
        || ($cmd =~ /^(show|check|cancel)$/ && @args == 1 && $args[0] =~ /^\d+$/);
  } else {
    die "Usage: qbtl queue add [list | show ID | check ID | cancel ID | from-batch ID]\n"
      unless ($cmd eq 'list' && !@args) ||
        ($cmd =~ /^(show|check|cancel|from-batch)$/ && @args == 1 && $args[0] =~ /^\d+$/);
  }
  my $q = QBTL::DB::Execution->new($self->{config}->installation_root,$self->{config}->max_batch_size);
  my $id = $args[0];
  if ($batch && $cmd eq 'create') {
    my $numbers = $q->create_add_batches(@args);
    say "ADD batches ".join(", ",@$numbers)." created with ".scalar(@args)." tasks.";
    return 0;
  }
  if ($batch && $cmd eq 'list') {
    say "Plan  ADD batch  Total  Pending  Deferred  Stale  Cancelled  Running  Completed  Unconfirmed  Held";
    for my $b (@{$q->add_batches}) {
      printf "%4d  %9d  %5d  %7d  %8d  %5d  %9d  %7d  %9d  %11d  %4d\n", @$b{qw(plan_id add_batch_id total pending deferred stale cancelled running completed unconfirmed held)};
    }
    return 0;
  }
  if ($batch && $cmd eq 'cancel') {
    my $n = $q->cancel_add_batch($id);
    say "Cancelled $n active tasks in ADD batch $id.";
    return 0;
  }
  if ($cmd eq 'cancel') {
    $q->cancel_add($id);
    say "ADD $id cancelled.";
    return 0;
  }
  if ($cmd eq 'from-batch') {
    my $results = $q->queue_repairs($q->batch_key("restoration",$id),$self->_checked_inventory);
    my $failed = 0;
    $failed += $self->{renderer}->qbt_add($_) for @$results;
    say scalar(@$results)." restoration tasks reviewed, $failed rejected.";
    return $failed ? 1 : 0;
  }
  my $rows = $batch
    ? ($cmd eq 'check' ? $q->check_add_batch($id,$self->_checked_inventory) : $q->add_batch_rows($id))
    : $cmd eq 'check' ? [$q->check_add($id,$self->_checked_inventory)]
                             : $q->add_tasks($id);
  if ($batch && !@$rows) {
    say "ADD batch $id: all tasks transferred.";
    return 0;
  }
  die "Unknown ADD task $id\n" if defined $id && !@$rows;
  say "ADD queue";
  for my $row (@$rows) {
    my $group = $row->{add_batch_id} // '-';
    say join '  ', "Task $row->{id}", "Batch $group", grep {defined && length} @$row{qw(status purpose hash source_path reason)};
    say "  Save path: $row->{save_path}" if $cmd eq 'show' && defined $row->{save_path};
  }
  return 0;
}

sub _queue_cli ($self, @args) {
  if (@args && $args[0] eq 'volume_offline') {
    shift @args;
    my $name = shift @args;
    $name = decode('UTF-8',$name,FB_CROAK) if defined $name && !utf8::is_utf8($name);
    $name = undef if defined $name && $name eq 'list' && !@args;
    die "Holding queues are inspection only. Use volume_offline NAME batch NUMBER\n"
      if @args && !(@args==2 && $args[0] eq 'batch' && $args[1]=~/^\d+$/);
    my $cfg=$self->{config};
    my $q=QBTL::DB::Execution->new($cfg->installation_root,$cfg->max_batch_size);
    die "Volume inventory unavailable\n" unless $q->{mounts};
    return QBTL::DB::Volumes::report($q,$q->{mounts},$name,$args[1]);
  }
  if (@args == 3 && $args[0] eq 'duplicates' && $args[1] =~ /^(task|batch)$/ && $args[2] =~ /^\d+$/) {
    my $cfg = $self->{config};
    my $queue = QBTL::DB::Execution->new($cfg->installation_root,$cfg->max_batch_size);
    if ($args[1] eq 'batch') {
      my $result = $queue->execute_duplicate_batch($cfg,$args[2]);
      say $_ for @{$result->{review}};
      my $review = scalar @{$result->{review}};
      say "$result->{held} skipped due to volume availability." if $result->{held};
      say "Duplicate batch $args[2]: $result->{moved} moved, $result->{skipped} skipped, $review need review.";
      return $review ? 1 : 0;
    }
    my ($exit,$message) = $queue->execute_duplicate($cfg,$args[2]);
    say "Duplicate task $args[2]: $message";
    return $exit;
  }
  if (@args && $args[0] eq 'add') {
    shift @args;
    return $self->_add_queue_cli(@args);
  }
  my $cmd = shift @args // 'list';
  if ($cmd eq 'execute' || $cmd eq 'resume') {
    warn "Execution disabled. No files moved.\n";
    return 2;
  }
  return $self->{renderer}->help(QBTL::Help->topic('queue')) if $cmd eq 'help';
  my $verbose = @args && $args[-1] eq '--verbose' ? pop @args : 0;
  my $usage = "Usage: qbtl queue list | plan list | plan show ID | CATEGORY list|batch ID|task ID|check ID|cancel ID\n";
  my $queue = QBTL::DB::Execution->new($self->{config}->installation_root,$self->{config}->max_batch_size);
  return $self->{renderer}->batches($queue->batches) if $cmd eq 'list' && !@args;
  my $op = shift @args // 'list';
  my $num = shift @args;
  die $usage if @args || ($op eq 'list' ? defined $num : !defined($num) || $num !~ /^\d+$/);
  if ($cmd eq 'plan') {
    die $usage unless $op eq 'list' || $op eq 'show';
    my $plans = $queue->plans($num);
    die "Unknown plan $num\n" if defined $num && !@$plans;
    for my $p (@$plans) {
      say "Plan $p->{plan_id}  $p->{category}  batches=$p->{batches}  tasks=$p->{tasks}  pending=$p->{pending}  completed=$p->{completed}  held=$p->{held}  limit=$p->{batch_size}  $p->{description}";
    }
    return 0;
  }
  die $usage unless $cmd =~ /^(duplicates|problems|restoration|consolidate)$/;
  return $self->{renderer}->batches([grep { $_->{category} eq $cmd } @{$queue->batches}]) if $op eq 'list';
  die $usage unless $op =~ /^(task|batch|show|check|cancel)$/;
  my $id = $op eq 'task' ? $queue->task_batch_key($cmd,$num) : $queue->batch_key($cmd,$num);
  if ($op eq 'cancel') {
    $queue->cancel($id);
    say "$cmd batch $num cancelled. No files moved.";
    return 0;
  }
  my $rows = $op eq 'check' ? $queue->check($id,$self->{config}->storage_reserve,
    sub { $self->_live_inventory }) : $queue->rows($id);
  if (!@$rows) {
    say "$cmd batch $num: all tasks transferred.";
    return 0;
  }
  $rows = [grep { $_->{task_number} == $num } @$rows] if $op eq 'task';
  return $self->{renderer}->plan({items=>$rows,label=>"Plan $rows->[0]{plan_id} $cmd $op $num"},
    $self->{config}->storage_reserve,0,$verbose || $op eq 'task');
}


sub run_cli ( $self, @argv ) {
  local $QBTL::Process::Errors::ROOT = $self->{config}->installation_root;
  local $QBTL::Process::Errors::PREVIEW = scalar grep { $_ eq '--dry-run' } @argv;
  local %QBTL::Process::Errors::CONTEXT = (
    command => QBTL::Process::Diagnostics::command( @argv ),
  );
  QBTL::Process::Errors::begin_error_run();
  my $cmd = shift @argv // 'help';
  if ($cmd eq 'queue' || ($cmd eq 'qbt' && ($argv[0] // '') eq 'add')) {
    my $category = $argv[0] // '';
    if ($category !~ /\A(?:add|duplicates|restoration|problems|consolidate|volume_offline|plan)\z/) {
      $category = 'queue';
    }
    my %context = (category=>$category, operation=>$cmd eq 'queue' ? 'queue command' : 'ADD discovery');
    if (($argv[1] // '') =~ /\A(?:task|batch)\z/ && ($argv[2] // '') =~ /\A[0-9]+\z/) {
      $context{$argv[1]} = $argv[2];
    }
    return QBTL::Process::Errors::queue_operation(sub { $self->_dispatch($cmd,@argv) },%context);
  }
  return $self->_dispatch($cmd,@argv);
}

sub _dispatch ($self,$cmd,@argv) {

  if ($cmd eq 'local' && @argv && $argv[0] eq 'reconcile') {
    if (@argv != 2 || $argv[1] !~ /\A--(?:dry-run|apply)\z/) {
      die "Usage: qbtl local reconcile --dry-run|--apply\n";
    }
    my $dry = $argv[1] eq '--dry-run';
    my $report = QBTL::DB::Inventory::reconcile($self->{config}->installation_root,
      $self->{config}->db_path,dry_run=>$dry);
    $self->{renderer}->inventory_report($report,$dry);
    return $report->{error} ? 1 : 0;
  }
  if ($cmd eq 'local' && @argv && $argv[0] eq 'backup-duplicate') {
    if (@argv != 4 || $argv[3] !~ /\A--(?:dry-run|move)\z/) {
      die "Usage: qbtl local backup-duplicate NAME.torrent KEEPER.torrent --dry-run|--move\n";
    }
    my $dry = $argv[3] eq '--dry-run';
    my $target = QBTL::Process::Backup::relocate(
      $self->{config}->installation_root, $argv[1], $argv[2], $dry, $self->{config}->db_path);
    say ($dry ? "Verified, would move to $target" : "Moved to $target");
    return 0;
  }
  if ($cmd eq 'queue' && @argv>=2 && $argv[0] eq 'duplicates' && $argv[1] eq 'direct') {
    require QBTL::DB::Direct;
    if (@argv==3 && $argv[2] eq 'review') {
      QBTL::DB::Direct->review($self->{config});
      return 0;
    }
    die "Expected direct review or direct batch ID REVIEW_DIR --dry-run|--permanently-delete\n"
      unless @argv==6 && $argv[2] eq 'batch' && $argv[5] =~ /^(--dry-run|--permanently-delete)$/;
    return QBTL::DB::Direct->batch($self->{config},$argv[4],$argv[3],$argv[5] eq '--permanently-delete');
  }
  if ($cmd eq 'queue' && @argv >= 4 && $argv[0] eq 'duplicates'
      && $argv[1] =~ /^(task|batch)$/ && $argv[2] =~ /^\d+$/ && $argv[3] eq '--dry-run') {
    die "Unexpected preview arguments\n" unless @argv == 4 || (@argv == 5 && $argv[4] eq '--verbose');
    my $plan = QBTL::DB::Execution->duplicate_relocation($self->{config},@argv[1,2]);
    $self->{renderer}->plan($plan,$self->{config}->storage_reserve,1,@argv == 5 || $argv[1] eq 'task');
    return $plan->{ready} == @{$plan->{items}} ? 0 : 1;
  }
  if (grep { $_ eq '--dry-run' } @argv) {
    return $self->_queue_cli(@argv) if $cmd eq 'queue' && @argv == 4
      && $argv[0] eq 'add' && $argv[1] =~ /^(task|batch)$/ && $argv[2] =~ /^\d+$/ && $argv[3] eq '--dry-run';
    die "--dry-run requires local scan, local refresh or queue add task/batch ID\n"
      unless $cmd eq 'local' && $argv[0] =~ /^(scan|refresh)$/;
  }
  if ( $cmd eq 'help' ) {
    my $topic = shift @argv;

    if ( defined $topic && $topic eq 'all' ) {
      return $self->{renderer}->help_all( QBTL::Help->all );
    }

    return $self->{renderer}->help( QBTL::Help->topic( $topic // 'main' ) );
  }

  my $root = $self->{config}->installation_root;
  return $self->_queue_cli(@argv) if $cmd eq 'queue';
  if ($cmd eq 'local' && @argv && $argv[0] =~ /^(scan|refresh)$/) {
    my $mode = shift @argv;
    return $self->_plan_scan($mode, @argv);
  }
  if ($cmd eq 'qbt' && @argv && $argv[0] eq 'export-dedupe') {
    warn "Relocation disabled. Use qbtl local scan --dry-run to review the plan.\n";
    return 2;
  }
  return $self->_reconcile_queues($root, 1) if $cmd eq 'audit';
  $self->_reconcile_queues($root) if $cmd ne 'setup' && -d $root
    && !($cmd eq 'qbt' && ($argv[0] // '') eq 'add');

  if ( $cmd eq 'db' ) {
    my $subcmd = shift @argv // 'help';

    if ( $subcmd eq 'keys' ) {
      return $self->{renderer}->metadata_keys( $self->metadata->keys );
    }

    if ( $subcmd eq 'key' ) {
      my $key = shift @argv;

      return
          $self->{renderer}->metadata_key(
                                           $self->metadata->key( key   => $key,
                                                                 limit => 25, )
          );
    }

    return $self->{renderer}->help( QBTL::Help->topic( 'meta' ) );
  }

  if ( $cmd eq 'init' ) {
    return $self->{renderer}->init( $self->init );
  }

  if ( $cmd eq 'local' ) {
    my $subcmd = shift @argv // 'help';

    if ( $subcmd eq 'reset' ) {
  return $self->{renderer}->local_reset(
    $self->local->reset(
      threshold => $self->{config}->metadata_promoter_threshold,
    )
  );
}

    if ( $subcmd eq 'summary' ) {
      return $self->{renderer}->local_summary( $self->local->summary );
    }

    return $self->{renderer}->help( QBTL::Help->topic( 'local' ) );
  }

  if ( $cmd eq 'meta' ) {
    my $subcmd = shift @argv // 'help';

    if ( $subcmd eq 'help' ) {
      return $self->{renderer}->help( QBTL::Help->topic( 'meta' ) );
    }

    if ( $subcmd eq 'keys' ) {
      my $scope = shift @argv;

      if ( defined $scope && $scope eq 'all' ) {
        return $self->{renderer}
            ->metadata_keys_all( $self->metadata->keys_all );
      }

      return $self->{renderer}->metadata_keys( $self->metadata->keys );
    }

    if ( $subcmd eq 'key' ) {
      my $key = shift @argv;

      return
          $self->{renderer}->metadata_key(
                                           $self->metadata->key( key   => $key,
                                                                 limit => 25, )
          );
    }

    if ( $subcmd eq 'candidates' ) {
      return
          $self->{renderer}->metadata_candidates(
                    $self->metadata->candidates(
                      threshold => $self->{config}->metadata_promoter_threshold,
                    ) );
    }

    if ( $subcmd eq 'promote' ) {
      my $key = shift @argv;

      return $self->{renderer}
          ->metadata_promote( $self->metadata->promote( key => $key, ) );
    }

    if ( $subcmd eq 'promoted' ) {
      return $self->{renderer}->metadata_promoted( $self->metadata->promoted );
    }

    if ( $subcmd eq 'set' ) {
      my $hash = text_hash(shift @argv);
      if ( !valid_hash($hash,'manual metadata') ) { warn "Invalid infohash\n"; return 1; }
      my $key   = shift @argv;
      my $value = join( ' ', @argv );

      return
          $self->{renderer}->manual_value_set(
                                               $self->metadata->set_manual(
                                                                hash  => $hash,
                                                                key   => $key,
                                                                value => $value,
                                               ) );
    }

    if ( $subcmd eq 'get' ) {
      my $hash = text_hash(shift @argv);
      if ( !valid_hash($hash,'manual metadata') ) { warn "Invalid infohash\n"; return 1; }

      return $self->{renderer}->manual_values_for_hash(
                                $self->metadata->get_manual( hash => $hash, ) );
    }

    if ( $subcmd eq 'unset' ) {
      my $hash = text_hash(shift @argv);
      if ( !valid_hash($hash,'manual metadata') ) { warn "Invalid infohash\n"; return 1; }
      my $key  = shift @argv;

      return
          $self->{renderer}->manual_value_unset(
                                                 $self->metadata->unset_manual(
                                                                  hash => $hash,
                                                                  key  => $key,
                                                 ) );
    }

    return $self->{renderer}->help( QBTL::Help->topic( 'meta' ) );
  }

  if ( $cmd eq 'search' ) {
    my $subcmd = shift @argv // 'help';

    if ( $subcmd eq 'help' ) {
      return $self->{renderer}->help( QBTL::Help->topic( 'search' ) );
    }

    if ( $subcmd eq 'list' ) {
      return $self->{renderer}->search_list( $self->search->search_list );
    }

    if ( $subcmd eq 'hat' ) {
      return $self->{renderer}->search_hat( $self->search->hat );
    }

    if ( @argv ) {
      return
          $self->{renderer}->search_result(
                                            $self->search->search(
                                                    field => $subcmd,
                                                    input => join( ' ', @argv ),
                                                    limit => 25, ) );
    }

    return $self->{renderer}->help( QBTL::Help->topic( 'search' ) );
  }

  if ( $cmd eq 'setup' ) {
    return $self->{renderer}->setup( $self->setup );
  }

  if ( $cmd eq 'status' ) {
    my $db = QBTL::DB->new( db_path => $self->{config}->db_path );

    my $result = {
                  ok       => 1,
                  db_path  => $self->{config}->db_path,
                  problems => [ $db->verify_path ],};

    $result->{ok} = 0 if @{$result->{problems}};

    return $self->{renderer}->status( $result );
  }

  if ( $cmd eq 'qbt' ) {
    my $subcmd = shift @argv // 'help';

    if ( $subcmd eq 'help' ) {
      return $self->{renderer}->help( QBTL::Help->topic( 'qbt' ) );
    }

    if ( $subcmd eq 'add' ) {
      my $input = shift @argv;

      if ( @argv || !defined $input || $input eq '' ) {
        return $self->{renderer}->help( QBTL::Help->topic( 'qbt' ) );
      }

      my $db      = QBTL::DB->new( db_path => $self->{config}->db_path );
      my $connect = $db->connect;

      if ( !$connect->{ok} ) {
        report_error(operation=>'ADD database connection',condition=>'queue_failed',
          operation_status=>'failed',message=>'Could not connect to inventory database');
        return $self->{renderer}->qbt_add(
          {
            ok       => 0,
            action   => 'qbt_add',
            problems => $connect->{problems} // [],
          }
        );
      }

      $db->migrate($connect->{dbh});

      my $api = QBTL::QBT::API->new(
                               base_url => $self->{config}->qbt_url, timeout=>12, break_point=>sub { return {ok=>0} },
                               $self->{qbt_ua} ? ( ua => $self->{qbt_ua} ) : (),
      );
      my $process = QBTL::Process::QBT->new(
                                             api         => $api,
                                             search_tool =>
$self->{config}->local_search_tool,
      );

      my $result = $process->add(
                                  dbh         => $connect->{dbh},
                                  db          => $db,
                                  input       => $input,
                                  queue       => QBTL::DB::Execution->new($root,$self->{config}->max_batch_size),
                                  search_tool => $self->{config}->local_search_tool,
      );

      $connect->{dbh}->disconnect;

      return $self->{renderer}->qbt_add($result);
    }

    if ( $subcmd eq 'info' ) {
      my $api = QBTL::QBT::API->new(
                               base_url => $self->{config}->qbt_url,
                               $self->{qbt_ua} ? ( ua => $self->{qbt_ua} ) : (),
      );

      my $process = QBTL::Process::QBT->new( api => $api );
      my $result  = $process->info;

      return $self->{renderer}->qbt_result( $result );
    }

    if ( $subcmd eq 'refresh' ) {
    my $db = QBTL::DB->new(
        db_path => $self->{config}->db_path,
    );

    my $connect = $db->connect;

    if ( !$connect->{ok} ) {
        return $self->{renderer}->qbt_refresh(
            {
                ok       => 0,
                action   => 'qbt_refresh',
                problems => $connect->{problems} // [
                    {
                        hash  => undef,
                        error => 'database connection failed without details',
                    },
                ],
            }
        );
    }

    my $dbh = $connect->{dbh};

    my $migration = $db->migrate($dbh);

    my $api = QBTL::QBT::API->new(
      base_url => $self->{config}->qbt_url,
      $self->{qbt_ua} ? ( ua => $self->{qbt_ua} ) : (),
    );

    my $process = QBTL::Process::QBT->new(
        api => $api,
    );

    my $result = $process->refresh_API_torrents_metadata(
        dbh => $dbh,
        db  => $db,
    );

    $dbh->disconnect;
#
#     if ( $result->{ok} ) {
#         my $export_dedupe = $self->_qbt_export_dedupe_result;
#
#         $result->{export_dedupe} = $export_dedupe;
#         $result->{ok} = $export_dedupe->{ok} ? 1 : 0;
#     }

    return $self->{renderer}->qbt_refresh($result);
}

    if ( $subcmd eq 'preferences' ) {
      my $prefcmd = shift @argv;

      my $db      = QBTL::DB->new( db_path => $self->{config}->db_path );
      my $connect = $db->connect;

      if ( !$connect->{ok} ) {
        return
            $self->{renderer}->status(
                                       {
                                        ok       => 0,
                                        db_path  => $self->{config}->db_path,
                                        problems => $connect->{problems},} );
      }

      my $migration = $db->migrate( $connect->{dbh} );

      if ( !$migration->{ok} ) {
        $connect->{dbh}->disconnect;

        return
            $self->{renderer}->qbt_preferences(
                      {
                       ok       => 0,
                       action   => 'qbt_preferences_refresh',
                       seen     => 0,
                       stored   => 0,
                       problems => [
                                     {
                                      key   => undef,
                                      error => 'database schema update failed',
                                     },
                       ],} );
      }
      if ( defined $prefcmd && $prefcmd eq 'keys' ) {
        my $result = $db->qbt_preference_keys( $connect->{dbh} );

        $connect->{dbh}->disconnect;

        return $self->{renderer}->qbt_preference_keys( $result );
      }

      if ( defined $prefcmd && $prefcmd ne 'refresh' ) {
        $connect->{dbh}->disconnect;

        return $self->{renderer}->help( QBTL::Help->topic( 'qbt' ) );
      }

      my $api = QBTL::QBT::API->new( base_url => $self->{config}->qbt_url, );
      my $process     = QBTL::Process::QBT->new( api => $api );
      my $preferences = $process->preferences;

      if ( !$preferences->{ok} ) {
        $connect->{dbh}->disconnect;

        return
            $self->{renderer}->qbt_preferences(
            {
             ok       => 0,
             action   => 'qbt_preferences_refresh',
             seen     => 0,
             stored   => 0,
             problems => [
                         {
                          key   => undef,
                          error => 'qBittorrent app/preferences request failed',
                         },
             ],} );
      }

      my $result =
          $process->refresh_preferences(
                               dbh         => $connect->{dbh},
                               db          => $db,
                               preferences => $preferences->{preferences} // {},
          );

      $connect->{dbh}->disconnect;

      return $self->{renderer}->qbt_preferences( $result );
    }

    if ( $subcmd eq 'mismatch' ) {
      my $db      = QBTL::DB->new( db_path => $self->{config}->db_path );
      my $connect = $db->connect;

      if ( !$connect->{ok} ) {
        return $self->{renderer}->qbt_mismatch(
          {
            ok       => 0,
            problems => $connect->{problems} // [],
          }
        );
      }

      my $result = $db->qbt_mismatch_rows( $connect->{dbh} );

      $connect->{dbh}->disconnect;

      return $self->{renderer}->qbt_mismatch( $result );
    }

    if ( $subcmd eq 'status' ) {
  my $db      = QBTL::DB->new( db_path => $self->{config}->db_path );
  my $connect = $db->connect;

  if ( !$connect->{ok} ) {
    return $self->{renderer}->qbt_status(
      {
        ok       => 0,
        problems => $connect->{problems} // [],
      }
    );
  }

  my $result = $self->qbt->status(
    dbh => $connect->{dbh},
    db  => $db,
  );

  $connect->{dbh}->disconnect;

  return $self->{renderer}->qbt_status($result);
}

    if ( $subcmd eq 'version' ) {
      my $api = QBTL::QBT::API->new( base_url => $self->{config}->qbt_url, );

      my $process = QBTL::Process::QBT->new( api => $api );
      my $result  = $process->version;

      return $self->{renderer}->qbt_result( $result );
    }

    return $self->{renderer}->help( QBTL::Help->topic( 'qbt' ) );
  }

  if ( $cmd eq 'version' ) {
    return $self->{renderer}->version( $QBTL::VERSION );
  }

  return $self->{renderer}->help( QBTL::Help->topic( 'main' ) );
}

sub _qbt_export_dedupe_result ( $self ) {
  my $process = QBTL::Process::QBT::Dedupe->new(
    db_path => $self->{config}->db_path,
  );

  return $process->run(
    installation_root => $self->{config}->installation_root,
    torrent_pool      => $self->{config}->torrent_pool,
  );
}

sub _run_timed_cli ( $self, $code ) {
  my $started = time;
  my $result = $code->();
  my $elapsed = time - $started;
  $self->{renderer}->elapsed( human_duration($elapsed) );
  return $result;
}

sub search ( $self ) {
  $self->{search} //=
      QBTL::Process::Search->new( db_path => $self->{config}->db_path, );

  return $self->{search};
}

sub _setup ( $self ) {
  my $root        = $self->{config}->installation_root;
  my $config_path = $self->{config}->installation_config_path;

  if ( !-d $root || !-f $config_path ) {
    say {$self->{renderer}->{out}} 'QBTL is not installed; starting
installation.';

    my $install = $self->_install;

    return $install if !$install->{ok};

    $root = $install->{home};
  }

  my $queue_dirs = $self->_installer->ensure_queue_dirs( $root );
  if (!$queue_dirs->{ok}) { return $queue_dirs; }
  if ($self->_reconcile_queues($root)) {
    # Reconciliation already recorded the specific failure.
    return {ok=>0, reported=>1, status=>'audit_deferred',
            failure=>'Queue or inventory reconciliation deferred'};
  }

  return {
          ok         => 1,
          home       => $root,
          created    => $queue_dirs->{created},
          existing   => $queue_dirs->{existing},
          queue_dirs => $queue_dirs,};
}


sub _installation_registry ( $self, $db, $dbh ) {
  return QBTL::Installation->new(
    db     => $db,
    dbh    => $dbh,
    config => $self->{config},
  );
}

sub _prime_installation_registry ( $self, $db, $dbh ) {
  my $installation = $self->_installation_registry( $db, $dbh );
  $ENV{QBTL_INSTALLATION_ROOT} = $self->{config}->installation_root;
  return $installation->prime;
}

sub _installation_exit_check ( $self, $db, $dbh ) {
  return $self->_installation_registry( $db, $dbh )->exit_check;
}

1;
