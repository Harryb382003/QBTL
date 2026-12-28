package QBTL::DB::Execution;

use v5.40;
use common::sense;
use QBTL::Process::FileIO ();
use QBTL::InfoHash qw( valid_hash );
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );
use Cwd ();
use File::Basename qw( dirname );
use QBTL::Process::Plan;
use QBTL::Process::Preflight;
use QBTL::DB::Queue;
use QBTL::DB;
use QBTL::DB::Volumes;
use QBTL::Local::Parser;

# ADD uses no destination file or disk reservation. A restoration batch can
# nominate a source, but cancelling a move must never trigger an ADD.
sub add_tasks ($self, $id = undef) {
  my $sql = 'SELECT * FROM add_queue';
  return $self->{dbh}->selectall_arrayref("$sql ORDER BY id", {Slice=>{}}) unless defined $id;
  return $self->{dbh}->selectall_arrayref("$sql WHERE id=?", {Slice=>{}}, $id);
}

sub cancel_add ($self, $id) {
  my $changed = $self->{dbh}->do(
    "UPDATE add_queue SET status='cancelled' WHERE id=? AND status IN ('pending','deferred')",
    undef, $id);
  die "No active ADD task $id\n" unless $changed > 0;
}

sub _add_state ($row, $live) {
  my $path = $row->{path} // $row->{source_path};
  return ('stale','Protected or unavailable source')
    if !defined $row->{fingerprint} || $path =~ m{/(?:BT_backup|queued_for_deletion|problem_torrents)/}i
       || !defined QBTL::Process::Plan::fingerprint($path);
  return ('stale','Source changed or unusable')
    unless QBTL::Process::Plan::valid_source(QBTL::Local::Parser->new,$row);
  return ('deferred','Live inventory unavailable') unless defined $live;
  my $current = $live->{$row->{hash}};
  if (!$current) {
    return ('stale','Repair target unloaded') if $row->{purpose} eq 'repair';
    return ('pending',undef);
  }
  return ('deferred','Unknown total size') unless ($current->{total_size} // '') =~ /\A(?:-1|[0-9]+)\z/;
  return ('stale','Already loaded with metadata') unless QBTL::Process::Plan::needs_metadata($current);
  return ('stale','Now loaded, replan as repair') if $row->{purpose} eq 'new';
  return ('pending',undef);
}

# Use a read-only handle so previews cannot initialize or migrate audit.db.
sub preview_add ($class,$root,$scope,$id,$fetch) {
  local $QBTL::Process::Errors::PREVIEW = 1;
  my $path = "$root/audit.db";
  die "No readable ADD queue\n" unless -f $path && !-l $path;
  my $db = DBI->connect("dbi:SQLite:dbname=$path",'','',
    {sqlite_open_flags=>1,sqlite_unicode=>1,RaiseError=>1,PrintError=>0});
  my $q = bless {dbh=>$db,root=>$root},$class;
  my $rows = $scope eq 'batch' ? $q->add_batch_rows($id) : $q->add_tasks($id);
  die "Unknown ADD task $id\n" unless @$rows;
  my $live;
  $live = eval { $fetch->() } if grep { $_->{status} =~ /^(pending|deferred)$/ } @$rows;
  for my $row (@$rows) {
    if ($row->{status} !~ /^(pending|deferred)$/) {
      $row->{preview} = 'skipped';
      $row->{reason} = $row->{status};
      next;
    }
    if (QBTL::DB::Volumes::held($db,'add',$row->{id})) {
      $row->{preview}='held';
      $row->{reason}='Volume held pending revalidation';
      next;
    }
    my ($state,$reason) = _add_state($row,$live);
    $row->{preview} = $state eq 'pending' ? 'ready' : $state;
    $row->{reason} = $reason;
    if ($live && $live->{$row->{hash}}) {
      my $current = $live->{$row->{hash}};
      $row->{total_size} = $current->{total_size};
      $row->{save_path} = $current->{save_path} if $row->{purpose} eq 'repair';
    }
  }
  return $rows;
}

# Persist the claim before any network side effect. An interruption leaves
# a running task for manual review, never an automatic second submission.
sub execute_add_task ($self,$id,$client,$db,$dbh) {
  my ($row) = @{$self->add_tasks($id)};
  die "Unknown ADD task $id\n" unless $row;
  my $blocked = sub ($why) { return {ok=>0,message=>$why} };
  return $blocked->("Task is $row->{status}") unless $row->{status} =~ /^(pending|deferred)$/;
  my $why=QBTL::DB::Volumes::blocked($self,'add',$row);
  return $blocked->($why) if $why;
  my $hash = $row->{hash};
  if ( !valid_hash($hash,'execute ADD',root=>$self->{root}) ) { return $blocked->('Invalid infohash'); }
  my $plan;
  if ( defined $row->{add_batch_id} ) {
    ( $plan ) = $self->{dbh}->selectrow_array(
      'SELECT plan_id FROM add_batches WHERE add_batch_id=?', undef, $row->{add_batch_id} );
  }
  local $QBTL::Process::Errors::ROOT = $self->{root};
  local %QBTL::Process::Errors::CONTEXT = (
    %QBTL::Process::Errors::CONTEXT, category => 'add', plan => $plan, batch => $row->{add_batch_id},
    task => $id, hash => $hash, path => $row->{source_path},
  );
  return QBTL::Process::Errors::queue_operation(
    sub { $self->_submit_add($row,$client,$db,$dbh) }, operation=>'execute ADD');
}

sub _submit_add ($self,$row,$client,$db,$dbh) {
  my ($id,$hash) = @$row{qw(id hash)};
  my $blocked = sub ($why,$reported=0) {
    if (!$reported) {
      report_error(operation=>'ADD preflight',condition=>'add_rejected',
        operation_status=>'blocked',message=>$why,path=>$row->{source_path});
    }
    return {ok=>0,message=>$why};
  };
  my $live = eval { $client->live_inventory(hashes=>$hash) };
  if ( $@ ) {
    report_error( operation => 'ADD inventory', message => "$@" );
  }
  # The API logs transport and decoding failures. An unrelated response
  # must never be interpreted as an empty inventory.
  if (!defined $live) { return $blocked->('Live inventory unavailable or mismatched',1); }
  if (ref($live) ne 'HASH' || grep { $_ ne $hash || ref($live->{$_}) ne 'HASH' } keys %$live) {
    return $blocked->('Live inventory unavailable or mismatched');
  }
  my ($state,$error) = _add_state($row,$live);
  return $blocked->($error) unless $state eq 'pending';
  my $save = $row->{purpose} eq 'repair' ? $live->{$hash}{save_path} : $row->{save_path};
  return $blocked->('Repair save path changed, review volume dependencies')
    if ($save // '') ne ($row->{save_path} // '') && ($save // '') =~ m{^/Volumes/};
  return $blocked->('Repair save path missing') if $row->{purpose} eq 'repair' && !length($save // '');
  # Freeze the validated file for multipart upload. Do not reopen the path
  # after claiming the task or allow a missing file to become a URL add.
  my $read = QBTL::Process::FileIO::read_file($row->{source_path});
  if (!$read->{ok}) {
    report_error(operation=>'ADD preflight',condition=>$read->{condition},
      path=>$row->{source_path},message=>$read->{problem},errno=>$read->{errno});
    return $blocked->('Source unreadable',1);
  }
  my $bytes = $read->{bytes};
  return $blocked->('Source changed during preflight')
    unless length($bytes // '') == -s $row->{source_path}
      && (QBTL::Process::Plan::fingerprint($row->{source_path}) // '') eq $row->{fingerprint};
  my $audit = $self->{dbh};
  my $claimed = $audit->do(q{UPDATE add_queue SET status='running',attempted_on=?,checked_on=?,
    reason=NULL,save_path=? WHERE id=? AND status IN ('pending','deferred') AND attempted_on IS NULL
    AND NOT EXISTS (SELECT 1 FROM volume_dependencies d JOIN volume_outages o USING(uuid,mount)
      WHERE d.kind='add' AND d.task=add_queue.id AND d.task<=o.add_until)},
    undef,time,time,$save,$id);
  return $blocked->('Task no longer eligible') unless $claimed == 1;
  my $reply = eval { $client->api->submit_one_file($bytes,$save) };
  my $submission_error = "$@";
  if (ref($reply) ne 'HASH') { $reply = undef; }
  my @verification_errors;
  # A rejected tracker merge may still repair missing metadata. Retry only
  # reads, never the POST, even after a timeout or an unexpected response.
  my $result;
  for my $delay (0,1,2) {
    sleep $delay if $delay;
    $result = eval { $client->reconcile_add(db=>$db,dbh=>$dbh,hash=>$hash,
      context=>{action_result=>{ok=>$reply && $reply->{ok},result=>$reply}}) };
    if ( $@ ) {
      push @verification_errors, "$@";
    }
    if (ref($result) ne 'HASH') { $result = undef; }
    if ($result && $result->{confirmed}) { last; }
  }
  my $done = $result && $result->{confirmed};
  my $status = $done ? 'completed' : 'unconfirmed';
  my $reason = !$done ? 'Verify live metadata before any further action'
             : !$result->{ok} ? 'Metadata confirmed, secondary refresh incomplete' : undef;
  # A lost claim is as serious as a write error after submission.
  # Keep the original attempt durable and require manual reconciliation.
  my $saved = eval {
    $audit->do(q{UPDATE add_queue SET status=?,reason=?,finished_on=?,http_code=?
               WHERE id=? AND status='running'},undef,$status,$reason,time,$reply ? $reply->{code} : undef,$id);
  };
  my $cause = $@;
  if (!defined $saved || $saved != 1) {
    my $failure = "ADD task $id outcome not recorded after submission. Review before retrying.\n";
    if ($cause) { $failure .= $cause; }
    report_error(operation=>'record ADD outcome',condition=>'queue_failed',
      operation_status=>'review',message=>$failure,rethrow=>1);
    die $failure;
  }
  # Report only after persisting the verified outcome. Never resubmit here.
  if ( $submission_error || !$reply || !$reply->{ok} || ( $reply->{body} // '' ) =~ /^Fails\./ ) {
    report_error( operation => 'ADD submission', operation_status => $status,
                  condition => $done ? 'confirmed_add' : undef,
                  message => $submission_error || 'ADD response did not confirm acceptance',
                  http_code => $reply ? $reply->{code} : undef );
  }
  for my $failure ( @verification_errors ) {
    report_error( operation => 'ADD reconciliation', operation_status => $status, message => $failure );
  }
  if ( !$done || !$result->{ok} ) {
    report_error( operation => 'ADD verification', operation_status => $status, message => $reason );
  }
  return {ok=>$done,message=>join(' ',grep { defined } $status,$reason)};
}

sub check_add ($self,$id,$live) {
  my ($row) = @{$self->add_tasks($id)};
  die "Unknown ADD task $id\n" unless $row;
  return $row if $row->{status} eq 'transferred' || QBTL::DB::Volumes::blocked($self,'add',$row);
  my ($state,$error) = _add_state($row,$live);
  $self->{dbh}->do(q{UPDATE add_queue SET status=?, reason=?, checked_on=?
                      WHERE id=? AND status IN ('pending','deferred')},
                    undef,$state,$error,time,$id);
  return $self->add_tasks($id)->[0];
}

# Keep dependency registration atomic with insertion. Only the outermost
# writer may start a transfer pass after the new tasks are committed.
sub _queue_write ($self,$code) {
  my $db=$self->{dbh};
  my $outer=$db->{AutoCommit};
  my $result=QBTL::DB->_in_transaction($db,sub {
    my $value=$code->();
    QBTL::DB::Volumes::sync($self,$self->{mounts},1) if $outer;
    return $value;
  });
  QBTL::DB::Volumes::sync($self,$self->{mounts}) if $outer;
  return $result;
}

sub enqueue_add ($self,$row,$live,$purpose,$batch=undef) {
  my $db = $self->{dbh};
  my $hash = $row->{hash};
  if ( !valid_hash($hash,'queue ADD',root=>$self->{root}) ) {
    return {ok=>0,problems=>[{error=>'Invalid infohash'}]};
  }
  my $save = $purpose eq 'new' ? $row->{suggested_savepath}
           : $live && $live->{$hash} ? $live->{$hash}{save_path} : undef;
  my ($state,$error) = _add_state({%$row,hash=>$hash,purpose=>$purpose},$live);
  if ($state eq 'stale') {
    report_error(root=>$self->{root},operation=>'queue ADD',condition=>'add_rejected',
      operation_status=>$state,message=>$error,hash=>$hash,path=>$row->{path});
    return {ok=>0,status=>$state,problems=>[{error=>$error}]};
  }
  return $self->_queue_write(sub {
    return {ok=>0,problems=>[{error=>'ADD already held for offline volume'}]}
      if $db->selectrow_array("SELECT 1 FROM volume_holds WHERE action='add' AND hash=?",undef,$hash);
    my $old = $db->selectrow_hashref(q{SELECT * FROM add_queue WHERE hash=?
        AND status IN ('pending','deferred','running','unconfirmed','transferred')},undef,$hash);
    # Volume holds are routine. A previous submission instead requires
    # an explicit review, even if its final outcome is unknown.
    if ($old && ($old->{attempted_on} || $old->{status} eq 'transferred')) {
      my $why = "Review ADD $old->{id} before retrying";
      if ($old->{attempted_on}) {
        report_error(root=>$self->{root},operation=>'queue ADD',condition=>'add_rejected',
          operation_status=>'review',message=>$why,hash=>$hash,task=>$old->{id},batch=>$old->{add_batch_id});
      }
      return {ok=>0,problems=>[{error=>$why}]};
    }
    return {ok=>0,problems=>[{error=>'ADD held pending volume revalidation'}]}
      if $old && QBTL::DB::Volumes::held($db,'add',$old->{id});
    if ($old && $old->{purpose} eq $purpose && $old->{source_path} eq $row->{path}
        && $old->{fingerprint} eq $row->{fingerprint}) {
      $db->do('UPDATE add_queue SET checked_on=?,status=?,reason=? WHERE id=?',
              undef,time,$state,$error,$old->{id});
      return {ok=>1,reused=>1,%{$self->add_tasks($old->{id})->[0]}};
    }
    if ($old) {
      my $why = "Review or cancel active ADD $old->{id} first";
      report_error(root=>$self->{root},operation=>'queue ADD',condition=>'add_rejected',
        operation_status=>'review',message=>$why,hash=>$hash,task=>$old->{id},batch=>$old->{add_batch_id});
      return {ok=>0,problems=>[{error=>$why}]};
    }
    $db->do(q{INSERT INTO add_queue
      (id,hash,source_path,fingerprint,purpose,batch_id,created_on,checked_on,status,reason,save_path)
      VALUES (1+max(coalesce((SELECT max(id) FROM add_queue),0),
      coalesce((SELECT last FROM retired_numbers WHERE category='add'),0)),?,?,?,?,?,?,?,?,?,?)},undef,$hash,$row->{path},$row->{fingerprint},$purpose,
      $batch,time,time,$state,$error,$save);
    my $id=$db->sqlite_last_insert_rowid;
    my ($saved)=@{$self->add_tasks($id)};
    return {ok=>0,problems=>[{error=>'Transferred to volume_offline'}]} unless $saved;
    return {ok=>1,%$saved};
  });
}

# add_queue.batch_id records the originating relocation plan. ADD batches
# have an independent lifetime and never own or cancel relocation work.
sub _plan_id ($self,$created,$description) {
  my $db = $self->{dbh};
  $db->do('INSERT INTO execution_plans(created_on,description,batch_size) VALUES (?,?,?)',
          undef,$created,$description,$self->{limit});
  return $db->sqlite_last_insert_rowid;
}

# Run inside the discovery transaction. The first chunk keeps the original
# internal batch key. Public numbers are permanent within each category.
sub _split ($self,$id,$plan=undef) {
  my $db = $self->{dbh};
  my $old = $db->selectrow_hashref('SELECT * FROM execution_batches WHERE batch_id=?',undef,$id);
  my $pid = $self->_plan_id(@$old{qw(created_on description)});
  my $rows = $db->selectall_arrayref(
    'SELECT id,action,source_path,keeper_path,destination_path FROM execution_queue WHERE batch_id=? ORDER BY action,id',{Slice=>{}},$id);
  $_->{volumes}=QBTL::DB::Volumes::group_key($self,$_) for @$rows;
  @$rows=sort { $a->{action} cmp $b->{action} || $a->{volumes} cmp $b->{volumes}
                || $a->{id}<=>$b->{id} } @$rows;
  my $previous;
  my $assign = $db->prepare('UPDATE execution_queue SET batch_id=?,task_number=? WHERE id=?');
  my ($category,$number,$task,$count,$key);
  for my $r (@$rows) {
    if (!defined $category || $category ne $r->{action}) {
      $category = $r->{action};
      ($number) = $db->selectrow_array('SELECT coalesce(max(batch_number),0) FROM execution_batches WHERE category=?',undef,$category);
      ($task) = $db->selectrow_array(q{SELECT max(coalesce(max(task_number),0),
        coalesce((SELECT last FROM retired_numbers WHERE category=?),0)) FROM execution_queue WHERE action=?},undef,$category,$category);
      $count = 0;
    }
    $count=0 if defined $previous && $previous ne $r->{volumes};
    $previous=$r->{volumes};
    if ($count++ % $self->{limit} == 0) {
      ++$number;
      if (!defined $key) {
        $key = $id;
        $db->do('UPDATE execution_batches SET plan_id=?,category=?,batch_number=? WHERE batch_id=?',
                undef,$pid,$category,$number,$key);
      } else {
        $db->do(q{INSERT INTO execution_batches(created_on,description,status,started_on,completed_on,
          plan_id,category,batch_number) VALUES (?,?,?,?,?,?,?,?)},undef,
          @$old{qw(created_on description status started_on completed_on)},$pid,$category,$number);
        $key = $db->sqlite_last_insert_rowid;
      }
      push @{$plan->{batch_ids}},$key if $plan;
    }
    $assign->execute($key,++$task,$r->{id});
    if ($plan) {
      my $op = $plan->{by_id}{$r->{id}};
      @$op{qw(batch_id batch_number task_number plan_id)} = ($key,$number,$task,$pid);
    }
  }
  $plan->{plan_id}=$pid if $plan;
  # Keep links from imported repairs pointing to their restoration chunk.
  $db->do(q{UPDATE add_queue SET batch_id=(SELECT q.batch_id FROM execution_queue q
    JOIN execution_batches b USING(batch_id) WHERE b.plan_id=? AND q.action='restoration'
    AND q.source_path=add_queue.source_path) WHERE batch_id=?},undef,$pid,$id);
}

sub _upgrade_plans ($self) {
  my $db = $self->{dbh};
  QBTL::DB->_in_transaction($db,sub {
    return if $db->selectrow_array("SELECT 1 FROM sqlite_master WHERE name='execution_plans'");
    $db->do(q{CREATE TABLE execution_plans(plan_id INTEGER PRIMARY KEY AUTOINCREMENT,
       created_on INTEGER NOT NULL, description TEXT NOT NULL, batch_size INTEGER NOT NULL)});
    for my $table (qw(execution_batches add_batches)) {
      $db->do("ALTER TABLE $table ADD COLUMN plan_id INTEGER REFERENCES execution_plans(plan_id)");
    }
    $db->do('ALTER TABLE execution_batches ADD COLUMN category TEXT');
    $db->do('ALTER TABLE execution_batches ADD COLUMN batch_number INTEGER');
    $db->do('ALTER TABLE execution_queue ADD COLUMN task_number INTEGER');
    $db->do('CREATE UNIQUE INDEX category_batch ON execution_batches(category,batch_number)');
    $db->do('CREATE UNIQUE INDEX category_task ON execution_queue(action,task_number)');
    $self->_split($_) for @{$db->selectcol_arrayref('SELECT batch_id FROM execution_batches ORDER BY batch_id')};
    for my $b (@{$db->selectall_arrayref('SELECT * FROM add_batches ORDER BY add_batch_id',{Slice=>{}})}) {
      my $pid=$self->_plan_id($b->{created_on},'Existing ADD batch');
      $db->do('UPDATE add_batches SET plan_id=? WHERE add_batch_id=?',undef,$pid,$b->{add_batch_id});
    }
  });
}

sub task_batch_key ($self,$category,$number) {
  return $self->{dbh}->selectrow_array(
    'SELECT batch_id FROM execution_queue WHERE action=? AND task_number=?',
    undef,$category,$number) // die "Unknown $category task $number\n";
}

sub batch_key ($self,$category,$number) {
  return $self->{dbh}->selectrow_array(
    'SELECT batch_id FROM execution_batches WHERE category=? AND batch_number=?',
    undef,$category,$number) // die "Unknown $category batch $number\n";
}

sub plans ($self,$id=undef) {
  return $self->{dbh}->selectall_arrayref(q{
    SELECT p.*,category,count(distinct batch_number) AS batches,sum(n) AS tasks,
      sum(CASE WHEN status='pending' THEN n ELSE 0 END) AS pending,
      sum(CASE WHEN status='completed' THEN n ELSE 0 END) AS completed,
      sum(CASE WHEN status='transferred' THEN n ELSE 0 END) AS held
    FROM execution_plans p JOIN (
      SELECT plan_id,category,batch_number,CASE WHEN h.task IS NULL THEN q.status ELSE 'transferred' END AS status,1 AS n
      FROM execution_batches JOIN execution_queue q USING(batch_id)
      LEFT JOIN held_tasks h ON h.kind='move' AND h.task=q.id
      UNION ALL SELECT plan_id,'add',add_batch_id,CASE WHEN h.task IS NULL THEN status ELSE 'transferred' END,1
      FROM add_batches JOIN add_queue USING(add_batch_id)
      LEFT JOIN held_tasks h ON h.kind='add' AND h.task=id
      UNION ALL SELECT plan_id,category,batch_number,'transferred',transferred FROM execution_batches WHERE transferred>0
      UNION ALL SELECT plan_id,'add',add_batch_id,'transferred',transferred FROM add_batches WHERE transferred>0
    ) USING(plan_id) WHERE (? IS NULL OR plan_id=?)
    GROUP BY plan_id,category ORDER BY plan_id,category},{Slice=>{}},$id,$id);
}

sub create_add_batch ($self,@ids) {
  my $batches = $self->create_add_batches(@ids);
  return $batches->[0];
}

sub create_add_batches ($self,@ids) {
  die "Specify at least one ADD task\n" unless @ids;
  my $db = $self->{dbh};
  return QBTL::DB->_in_transaction($db,sub {
    my $pid = $self->_plan_id(time,'ADD grouping');
    my @batches;
    my $assign = $db->prepare(q{UPDATE add_queue SET add_batch_id=?
      WHERE id=? AND add_batch_id IS NULL AND status IN ('pending','deferred')});
    my %groups;
    my $get=$db->prepare('SELECT source_path,save_path FROM add_queue WHERE id=?');
    for my $id (@ids) {
      $get->execute($id);
      my $row=$get->fetchrow_hashref // die "ADD task $id is missing, inactive or already grouped\n";
      push @{$groups{QBTL::DB::Volumes::group_key($self,$row)}},$id;
    }
    for my $key (sort keys %groups) {
      my @ids=@{$groups{$key}};
      while (@ids) {
        $db->do('INSERT INTO add_batches(created_on,plan_id) VALUES (?,?)',undef,time,$pid);
        push @batches,$db->sqlite_last_insert_rowid;
        for my $id (splice @ids,0,$self->{limit}) {
          die "ADD task $id is missing, inactive or already grouped\n"
            unless $assign->execute($batches[-1],$id) == 1;
        }
      }
    }
    return \@batches;
  });
}

sub add_batches ($self) {
  return $self->{dbh}->selectall_arrayref(q{
    SELECT plan_id, add_batch_id, count(id)+transferred AS total, sum(status IS 'pending' AND h.task IS NULL) AS pending,
      sum(status IS 'deferred' AND h.task IS NULL) AS deferred, sum(status IS 'stale') AS stale,
      sum(status IS 'cancelled') AS cancelled, sum(status IS 'running') AS running,
      sum(status IS 'completed') AS completed, sum(status IS 'unconfirmed') AS unconfirmed,transferred+count(h.task) AS held
    FROM add_batches LEFT JOIN add_queue USING(add_batch_id)
    LEFT JOIN held_tasks h ON h.kind='add' AND h.task=id WHERE add_batch_id IS NOT NULL
    GROUP BY add_batch_id ORDER BY add_batch_id}, {Slice=>{}});
}

sub add_batch_rows ($self,$id) {
  my $rows = $self->{dbh}->selectall_arrayref(
    'SELECT * FROM add_queue WHERE add_batch_id=? ORDER BY id',{Slice=>{}},$id);
  die "Unknown ADD batch $id\n" unless @$rows || $self->{dbh}->selectrow_array(
    'SELECT transferred FROM add_batches WHERE add_batch_id=?',undef,$id);
  return $rows;
}

sub cancel_add_batch ($self,$id) {
  $self->add_batch_rows($id);
  return 0 + $self->{dbh}->do(q{UPDATE add_queue SET status='cancelled'
    WHERE add_batch_id=? AND status IN ('pending','deferred')},undef,$id);
}

sub check_add_batch ($self,$id,$live) {
  my $db = $self->{dbh};
  # Validate files before taking the write lock. Respect concurrent cancellation.
  my @changes;
  for my $row (@{$self->add_batch_rows($id)}) {
    next unless $row->{status} =~ /^(pending|deferred)$/;
    next if QBTL::DB::Volumes::blocked($self,"add",$row);
    push @changes, [_add_state($row,$live),time,$row->{id}];
  }
  return QBTL::DB->_in_transaction($db,sub {
    my $update = $db->prepare(q{UPDATE add_queue SET status=?,reason=?,checked_on=?
      WHERE id=? AND status IN ('pending','deferred')});
    $update->execute(@$_) for @changes;
    return $self->add_batch_rows($id);
  });
}

sub queue_repairs ($self,$batch,$live) {
  return $self->_queue_write(sub {
    my @results;
    for my $op (@{$self->rows($batch)}) {
      next unless $op->{action} eq 'restoration' && $op->{status} =~ /^(pending|deferred)$/;
      next if QBTL::DB::Volumes::blocked($self,'move',$op);
      push @results,$self->enqueue_add({%$op,path=>$op->{source_path}},$live,'repair',$batch);
    }
    my %ids = map { $_->{id} => 1 } grep { $_->{ok} && !defined $_->{add_batch_id} } @results;
    if (%ids) {
      my $groups = $self->create_add_batches(sort { $a <=> $b } keys %ids);
      for my $row (@results) {
        $row->{add_batch_id} = $self->add_tasks($row->{id})->[0]{add_batch_id} if $row->{ok} && $ids{$row->{id}};
      }
    }
    return \@results;
  });
}

my @fields = qw(action source_path destination_path keeper_path keeper_fingerprint
                torrent_name hash md5 size mtime device destination_device fingerprint reason status last_error);
my $active = "status IN ('pending','deferred','failed','running')";

sub new ($class, $root, $limit=100) {
  $limit //= 100;
  die "Invalid batch size" unless $limit =~ /^[1-9][0-9]*$/ && $limit <= 1000;
  my $audit = QBTL::DB::Queue->new($root);
  my $dbh = $audit->dbh;
  $dbh->do('PRAGMA foreign_keys=ON');
  $dbh->do(q{
    CREATE TABLE IF NOT EXISTS execution_batches (
      batch_id INTEGER PRIMARY KEY AUTOINCREMENT,
      created_on INTEGER NOT NULL, started_on INTEGER, completed_on INTEGER,
      description TEXT NOT NULL, status TEXT NOT NULL
    )
  });
  $dbh->do(q{
    CREATE TABLE IF NOT EXISTS execution_queue (
      id INTEGER PRIMARY KEY, batch_id INTEGER NOT NULL REFERENCES execution_batches(batch_id),
      action TEXT NOT NULL CHECK(action IN ('duplicates','problems','restoration','consolidate')),
      source_path TEXT NOT NULL, destination_path TEXT NOT NULL,
      keeper_path TEXT, keeper_fingerprint TEXT, torrent_name TEXT, hash TEXT,
      md5 TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL NOT NULL,
      device TEXT NOT NULL, destination_device TEXT, fingerprint TEXT NOT NULL, reason TEXT NOT NULL,
      status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, last_attempt INTEGER,
      last_error TEXT
    )
  });
  for my $col (qw(source_path destination_path)) {
    $dbh->do("CREATE UNIQUE INDEX IF NOT EXISTS active_$col ON execution_queue($col) WHERE $active");
  }
  $dbh->do('CREATE INDEX IF NOT EXISTS queue_batch ON execution_queue(batch_id)');
  $dbh->do(q{CREATE TABLE IF NOT EXISTS add_batches (
    add_batch_id INTEGER PRIMARY KEY AUTOINCREMENT, created_on INTEGER NOT NULL)});
  QBTL::DB->_in_transaction($dbh,sub {
    # SQLite cannot extend the status CHECK in place. Preserve the task IDs
    # and both batch references, including queues from before ADD batches.
    my $cols = $dbh->selectall_hashref('PRAGMA table_info(add_queue)','name');
    return if $cols->{attempted_on} && $dbh->selectrow_array(
      "SELECT 1 FROM sqlite_master WHERE name='add_queue' AND sql LIKE '%transferred%'");
    $dbh->do(q{CREATE TABLE add_queue_next (
      id INTEGER PRIMARY KEY, hash TEXT NOT NULL, source_path TEXT NOT NULL,
      fingerprint TEXT NOT NULL, purpose TEXT NOT NULL CHECK(purpose IN ('new','repair')),
      batch_id INTEGER REFERENCES execution_batches(batch_id),
      created_on INTEGER NOT NULL, checked_on INTEGER NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('pending','deferred','stale','cancelled',
                                            'running','completed','unconfirmed','transferred')),
      reason TEXT, save_path TEXT, add_batch_id INTEGER REFERENCES add_batches(add_batch_id),
      attempted_on INTEGER, finished_on INTEGER, http_code INTEGER
    )});
    if (keys %$cols) {
      my $fields = 'id,hash,source_path,fingerprint,purpose,batch_id,created_on,checked_on,status,reason,save_path';
      $fields .= ',add_batch_id' if $cols->{add_batch_id};
      $fields .= ',attempted_on,finished_on,http_code' if $cols->{attempted_on};
      $dbh->do("INSERT INTO add_queue_next ($fields) SELECT $fields FROM add_queue");
      $dbh->do('DROP TABLE add_queue');
    }
    $dbh->do('ALTER TABLE add_queue_next RENAME TO add_queue');
    $dbh->do(q{CREATE UNIQUE INDEX active_add_hash ON add_queue(hash)
               WHERE status IN ('pending','deferred','running','unconfirmed','transferred')});
    $dbh->do('CREATE INDEX add_batch_tasks ON add_queue(add_batch_id)');
  });
  my $self = bless { dbh=>$dbh,root=>$root,limit=>$limit },$class;
  $dbh->do('CREATE TABLE IF NOT EXISTS retired_numbers(category TEXT PRIMARY KEY,last INTEGER NOT NULL)');
  $self->_upgrade_plans;
  QBTL::DB::Volumes::schema($dbh,$root);
  local $QBTL::Process::Errors::ROOT = $root;
  $self->{mounts}=QBTL::DB::Volumes::snapshot();
  QBTL::DB::Volumes::sync($self,$self->{mounts});
  return $self;
}

sub _batch_status ($dbh,$batch=undef) {
  $dbh->do(q{
    UPDATE execution_batches SET status = CASE
      WHEN EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id
                   AND q.status='pending') THEN 'pending'
      WHEN EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id
                   AND q.status='deferred') THEN 'deferred'
      WHEN EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id
                   AND q.status='failed') THEN 'failed'
      WHEN transferred>0 AND NOT EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id AND q.status NOT IN ('completed','cancelled')) THEN 'closed'
      WHEN NOT EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id
                   AND q.status!='completed') THEN 'completed'
      WHEN EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id AND q.status='transferred')
       AND NOT EXISTS (SELECT 1 FROM execution_queue q WHERE q.batch_id=execution_batches.batch_id AND q.status NOT IN ('completed','transferred','cancelled')) THEN 'closed'
      ELSE 'stale' END
    WHERE status IN ('pending','deferred') AND (? IS NULL OR batch_id=?)
  },undef,$batch,$batch);
}

sub preview ($class, $plan) {
  my $path = "$plan->{root}/audit.db";
  if (-f $path && !-l $path) {
    my $db = DBI->connect("dbi:SQLite:dbname=$path",'','',
        {sqlite_open_flags=>1, sqlite_unicode=>1, RaiseError=>1, PrintError=>0});
    if ($db->selectrow_array("SELECT 1 FROM sqlite_master WHERE name='execution_queue'")) {
      my $rows = $db->selectall_hashref(
          "SELECT * FROM execution_queue WHERE $active",'source_path');
      my @new;
      for my $op (@{$plan->{items}}) {
        my $old = $rows->{$op->{source_path}};
        if ($old && $old->{action} eq $op->{action} && !-e $old->{destination_path}
            && !-l $old->{destination_path} && dirname($old->{destination_path}) eq $op->{directory}) {
          $op->{destination_path} = $old->{destination_path};
        } else {
          push @new, $op;
        }
      }
      local $plan->{items} = \@new;
      return $plan->destinations([map { $_->{destination_path} } values %$rows]);
    }
  }
  return $plan->destinations([]);
}

sub save ($self, $plan, $description) {
  my $db = $self->{dbh};
  return $self->_queue_write(sub {
    my $open = $db->selectall_hashref("SELECT q.*,b.plan_id,b.batch_number FROM execution_queue q JOIN execution_batches b USING(batch_id) WHERE q.$active",'source_path');
    my $held=$db->selectall_hashref("SELECT * FROM volume_holds WHERE action!='add'",'source_path');
    my @fresh;
    my $reused = 0;
    my %seen = map { $_->{path} => $_->{fingerprint} } @{$plan->{files}};
    my $stale = $db->prepare("UPDATE execution_queue SET status='stale', last_error=? WHERE id=?");
    my $locked=$db->selectall_hashref("SELECT task FROM held_tasks WHERE kind='move'",'task');
    # Old plans classified every metadata variant as a possible restore.
    # Supersede those entries without deleting batch history or touching files.
    my %choices = map { $_->{hash} => $_->{source_path} }
                  grep { $_->{action} eq 'restoration' } @{$plan->{items}};
    for my $path (sort keys %$open) {
      my $old = $open->{$path};
      next if $locked->{$old->{id}};
      if ($old->{action} eq 'restoration' && $plan->{live}) {
        my $hash = $old->{hash};
        if (!QBTL::Process::Plan::needs_metadata($plan->{live}{$hash})
            || (exists $choices{$hash} && $choices{$hash} ne $path)
            || ($seen{$path} && !exists $choices{$hash})
            || $old->{reason} !~ /^Loaded in qBittorrent with total_size/) {
          $stale->execute('Superseded by live restoration assessment', $old->{id});
          delete $open->{$path};
          next;
        }
      }
      my $k = $old->{keeper_path};
      next unless (exists $seen{$path} && $seen{$path} ne $old->{fingerprint})
               || ($k && exists $seen{$k} && $seen{$k} ne $old->{keeper_fingerprint});
      $stale->execute('Source or keeper changed', $old->{id});
      delete $open->{$path};
    }
    for my $op (@{$plan->{items}}) {
      if (my $held_row=$held->{$op->{source_path}}) {
        $op->{status}='transferred';
        ++$reused;
        next;
      }
      my $old = $open->{$op->{source_path}};
      if ($old && $locked->{$old->{id}}) {
        @$op{qw(batch_id plan_id batch_number task_number destination_path)} =
          @$old{qw(batch_id plan_id batch_number task_number destination_path)};
        $op->{status}='held';
        ++$reused;
        next;
      }
      if ($old) {
        if ($old->{action} eq $op->{action}
            && ($old->{keeper_path} // '') eq ($op->{keeper_path} // '')
            && dirname($old->{destination_path}) eq $op->{directory}
            && !-e $old->{destination_path} && !-l $old->{destination_path}) {
          $op->{destination_path} = $old->{destination_path};
          @{$op}{qw(batch_id plan_id batch_number task_number)} = @{$old}{qw(batch_id plan_id batch_number task_number)};
          @{$op}{qw(status last_error)} = @{$old}{qw(status last_error)};
          $reused++;
          next;
        }
        $stale->execute('Superseded by revised plan', $old->{id});
        delete $open->{$op->{source_path}};
      }
      push @fresh, $op;
    }
    _batch_status($db);
    $plan->{reused} = $reused;
    return undef unless @fresh;
    local $plan->{items} = \@fresh;
    $plan->destinations([map { $_->{destination_path} } values %$open,values %$held]);
    $db->do("INSERT INTO execution_batches (created_on,description,status) VALUES (?,?,'pending')",
            undef, time, $description);
    my $id = $db->sqlite_last_insert_rowid;
    my ($next) = $db->selectrow_array(q{SELECT max(coalesce(max(id),0),
      coalesce((SELECT last FROM retired_numbers WHERE category='_move'),0)) FROM execution_queue});
    my $sql = 'INSERT INTO execution_queue (id,batch_id,'.join(',', @fields).') VALUES (?,?' .
              (',?' x scalar @fields).')';
    my $insert = $db->prepare($sql);
    local $plan->{by_id} = {};
    for my $op (@fresh) {
      $insert->execute(++$next,$id, @{$op}{@fields});
      $plan->{by_id}{$db->sqlite_last_insert_rowid} = $op;
    }
    $self->_split($id,$plan);
    _batch_status($db);
    return $id;
  });
}

sub batches ($self) {
  return $self->{dbh}->selectall_arrayref(q{
    SELECT b.plan_id,b.category,b.batch_number,b.created_on,b.description,b.status,CASE WHEN h.task IS NULL THEN q.status ELSE 'held' END AS state,count(*) AS n
    FROM execution_batches b JOIN execution_queue q USING(batch_id)
    LEFT JOIN held_tasks h ON h.kind='move' AND h.task=q.id
    GROUP BY b.batch_id,state
    UNION ALL SELECT plan_id,category,batch_number,created_on,description,status,'transferred',transferred
    FROM execution_batches WHERE transferred>0 ORDER BY 1,2,3
  }, {Slice=>{}});
}

sub rows ($self, $id) {
  my $rows = $self->{dbh}->selectall_arrayref(
      'SELECT q.*,b.plan_id,b.batch_number FROM execution_queue q JOIN execution_batches b USING(batch_id) WHERE batch_id=? ORDER BY id', {Slice=>{}}, $id);
  die "Unknown batch $id\n" unless @$rows || $self->{dbh}->selectrow_array(
    'SELECT transferred FROM execution_batches WHERE batch_id=?',undef,$id);
  return $rows;
}

sub cancel ($self, $id) {
  my $db = $self->{dbh};
  return QBTL::DB->_in_transaction($db, sub {
    $self->rows($id);
    $db->do("UPDATE execution_queue SET status='cancelled' WHERE batch_id=?
              AND status IN ('pending','deferred','failed','stale')", undef, $id);
    $db->do("UPDATE execution_batches SET status='cancelled', completed_on=? WHERE batch_id=?",
            undef, time, $id);
  });
}

# Snapshot only this category and batch. Each member goes through the
# individual executor immediately before its move, even after a dry run.
sub execute_duplicate_batch ($self,$config,$number) {
  my $id = $self->batch_key('duplicates',$number);
  my $rows = $self->rows($id);
  my ($limit) = $self->{dbh}->selectrow_array(q{
    SELECT batch_size FROM execution_plans JOIN execution_batches USING(plan_id)
    WHERE batch_id=?},undef,$id);
  die "Invalid duplicate batch size\n" unless $limit && $limit <= 1000 && @$rows <= $limit;
  die "Invalid duplicate batch membership\n"
    if grep { $_->{action} ne 'duplicates' || !defined $_->{task_number} } @$rows;
  my $report = {moved=>0, skipped=>0, review=>[]};
  for my $row (@$rows) {
    my $task = $row->{task_number};
    if ($row->{status} =~ /^(completed|cancelled|transferred)$/) {
      ++$report->{skipped};
      next;
    }
    if ($row->{status} !~ /^(pending|deferred)$/ || $row->{attempts}) {
      push @{$report->{review}},"Task $task: $row->{status}, review required";
      next;
    }
    if (QBTL::DB::Volumes::blocked($self,'move',$row)) {
      ++$report->{skipped};
      ++$report->{held};
      next;
    }
    my ($exit,$message) = $self->execute_duplicate($config,$task,$id);
    if ($exit) {
      push @{$report->{review}},"Task $task: $message";
    } else {
      ++$report->{moved};
    }
  }
  return $report;
}


# Commit the claim first so a second invocation cannot repeat the move.
sub execute_duplicate ($self,$config,$number,$batch=undef) {
  local $QBTL::Process::Errors::ROOT = $self->{root};
  my $preview = __PACKAGE__->duplicate_relocation($config,'task',$number);
  my ($op) = @{$preview->{items}};
  return (1,'Batch membership changed') if defined $batch && $op->{batch_id} != $batch;
  return (1,$op->{last_error} // $op->{status}) unless $preview->{ready};
  my $why=QBTL::DB::Volumes::blocked($self,'move',$op);
  return (1,$why) if $why;
  my $db = $self->{dbh};
  my $claimed = $db->do(q{UPDATE execution_queue SET status='running',
    attempts=attempts+1,last_attempt=?,last_error=NULL WHERE id=? AND action='duplicates'
    AND task_number=? AND batch_id=? AND attempts=0 AND status IN ('pending','deferred') AND fingerprint=? AND keeper_fingerprint=?
    AND source_path=? AND destination_path=? AND keeper_path=?
    AND NOT EXISTS (SELECT 1 FROM volume_dependencies d JOIN volume_outages o USING(uuid,mount)
      WHERE d.kind='move' AND d.task=execution_queue.id AND d.task<=o.move_until)},
    undef,time,@$op{qw(id task_number batch_id fingerprint keeper_fingerprint source_path destination_path keeper_path)});
  return (1,'Task changed before claim') unless $claimed == 1;
  local %QBTL::Process::Errors::CONTEXT = (
    %QBTL::Process::Errors::CONTEXT, category => 'duplicates', task => $number,
    plan => $op->{plan_id}, batch => $op->{batch_number}, hash => $op->{hash},
    path => $op->{source_path}, size => $op->{size}, keeper_path => $op->{keeper_path},
    destination_path => $op->{destination_path}, torrent_name => $op->{torrent_name},
  );
  my $ok = eval {
    QBTL::DB::Queue->new($self->{root})->move_into('queued_for_deletion',
      @$op{qw(source_path destination_path)},duplicate=>$op,
      inventory_db=>$config->db_path,hash=>$op->{hash},keeper_path=>$op->{keeper_path},reason=>'byte-identical duplicate');
    1;
  };
  my $error = $ok ? undef : ($@ || 'Move failed');
  QBTL::Process::Errors::queue_operation(sub {
    QBTL::DB->_in_transaction($db,sub {
      my $saved = $db->do(q{UPDATE execution_queue SET status=?,last_error=? WHERE id=? AND status='running'},
        undef,$ok ? 'completed' : 'failed',$error,$op->{id});
      if ($saved != 1) {
        die "Duplicate task $number outcome not recorded. Review both paths.\n";
      }
      _batch_status($db);
    });
  },operation=>'record duplicate outcome');
  if ( !$ok ) {
    report_error( root => $self->{root}, message => $error, operation => 'duplicate relocation',
                  operation_status => 'failed' );
  }
  return $ok ? (0,"completed, moved to $op->{destination_path}") : (1,$error);
}


# Preview through a read-only connection. Never initialize an absent audit
# database, create a bin, reserve a destination or advance a task status.
sub duplicate_relocation ($class,$config,$scope,$number) {
  die "Expected duplicate task or batch\n" unless $scope =~ /^(task|batch)$/;
  my $root = $config->installation_root;
  my $path = "$root/audit.db";
  die "No readable relocation queue\n" unless -f $path && !-l $path;
  my $db = DBI->connect("dbi:SQLite:dbname=$path",'','',
    {sqlite_open_flags=>1,sqlite_unicode=>1,RaiseError=>1,PrintError=>0});
  my $self = bless {dbh=>$db,root=>$root},$class;
  my $id = $scope eq 'task' ? $self->task_batch_key('duplicates',$number)
                            : $self->batch_key('duplicates',$number);
  my $rows = $self->rows($id);
  die "No tasks remain in this batch\n" unless @$rows;
  die "Mixed relocation batch\n" if grep { $_->{action} ne 'duplicates' } @$rows;
  $rows = [grep { $_->{task_number} == $number } @$rows] if $scope eq 'task';
  my @active = grep { $_->{status} =~ /^(pending|deferred)$/ } @$rows;
  for my $op (@active) {
    next unless QBTL::DB::Volumes::held($db,'move',$op->{id});
    @$op{qw(status last_error)}=('held','Volume held pending revalidation');
  }
  @active=grep { $_->{status} ne 'held' } @active;
  $self->_assess(\@active,$config->storage_reserve,undef);
  my $conflict = $db->prepare(q{SELECT 1 FROM execution_queue
    WHERE source_path=? AND action='duplicates' AND status IN ('pending','deferred','failed','running')});
  my %keepers;
  my $ready = 0;
  for my $op (@active) {
    next unless $op->{status} eq 'pending';
    my $issue = $self->_duplicate_guard($op,$config->torrent_pool,$conflict);
    if ($issue) {
      @$op{qw(status last_error)} = ('deferred',$issue);
      next;
    }
    ++$ready;
    $keepers{$op->{keeper_path}}++;
  }
  return {items=>$rows,ready=>$ready,keepers=>scalar(keys %keepers),
    label=>"Dry run: plan $rows->[0]{plan_id} duplicates $scope $number"};
}

# Keeper consolidation can be planned, but a keeper must never itself be
# in the active deletion set. A later executor must repeat checks at claim.
sub _duplicate_guard ($self,$op,$pool,$conflict) {
  if ( !valid_hash($op->{hash},'duplicate guard',root=>$self->{root}) ) { return 'Invalid infohash'; }
  my ($src,$keep,$dest) = @$op{qw(source_path keeper_path destination_path)};
  my $dir = "$self->{root}/queued_for_deletion";
  return 'Invalid deletion destination' unless dirname($dest) eq $dir && $dest =~ /[.]torrent\z/i;
  return 'Deletion queue unavailable' unless -d $dir && !-l $dir && -w $dir && -x $dir;
  return 'Cross-volume duplicate relocation disabled' if (stat $src)[0] != (stat $dir)[0];
  return $self->_identity_guard($op,$pool,$conflict);
}

# Direct disposal and relocation share keeper and source protection.
sub _identity_guard ($self,$op,$pool,$conflict) {
  my ($src,$keep) = @$op{qw(source_path keeper_path)};
  my $parent = dirname($src);
  return 'Source directory unavailable' unless -w $parent && -x $parent;
  my $real = Cwd::abs_path($src);
  return 'Protected source' unless defined $real && $src =~ /[.]torrent\z/i
    && $real !~ m{/(BT_backup|queued_for_deletion|queued_for_restoration|problem_torrents)/}i;
  for my $protected ("$self->{root}/torrents",$pool) {
    next unless defined $protected && length $protected;
    my $resolved = Cwd::abs_path($protected);
    return 'Protected pool' if defined $resolved && index("$real/","$resolved/") == 0;
  }
  return 'Keeper is also a deletion candidate' if $conflict->execute($keep) && $conflict->fetchrow_array;
  return 'Source and keeper share an inode' if -f $src && -f $keep
    && (stat $src)[0] == (stat $keep)[0] && (stat $src)[1] == (stat $keep)[1];
  return 'Identity changed during comparison'
    if (QBTL::Process::Plan::fingerprint($src) // '') ne $op->{fingerprint}
    || (QBTL::Process::Plan::fingerprint($keep) // '') ne $op->{keeper_fingerprint};
  return undef;
}

sub _assess ($self,$rows,$reserve,$fetch) {
  my $live;
  if ( $fetch && grep { $_->{action} eq 'restoration' } @$rows ) {
    $live = eval { $fetch->() };
    if ( $@ ) {
      report_error( root => $self->{root}, operation => 'check restoration', message => "$@" );
    }
  }
  my %restoring;
  my $parser = QBTL::Local::Parser->new;
  my $space = QBTL::Process::Preflight->summarize($rows, $reserve);
  my %capacity;
  for my $volume (values %{$space->{volumes}}) {
    $capacity{$_} = $volume->{state} for @{$volume->{directories}};
  }
  for my $op (@$rows) {
    next unless $op->{status} =~ /^(pending|deferred)$/;
    my ($state,$error) = ('pending',undef);
    if ($op->{action} eq 'duplicates' && !$op->{keeper_path}) {
      @$op{qw(status last_error)} = ('stale','missing keeper reference');
      next;
    }
    for my $what (qw(source keeper)) {
      my $path = $op->{"${what}_path"} or next;
      my $fp = QBTL::Process::Plan::fingerprint($path);
      if (!defined $fp) {
        ($state,$error) = ('deferred',"$what unavailable");
        last;
      }
      if ($fp ne $op->{$what eq 'source' ? 'fingerprint' : 'keeper_fingerprint'}) {
        ($state,$error) = ('stale',"$what changed");
        last;
      }
    }
    my $dest = $op->{destination_path};
    my $parent = -d dirname($dest) ? dirname($dest) : $self->{root};
    my $device = (stat $parent)[0];
    if ($state eq 'pending') {
      if (-e $dest || -l $dest) {
        ($state,$error) = ('stale','destination occupied');
      } elsif (($capacity{dirname($dest)} // '') ne 'sufficient') {
        ($state,$error) = ('deferred','destination space ' . ($capacity{dirname($dest)} // 'unknown'));
      } elsif (-l dirname($dest) || !-w (-d dirname($dest) ? dirname($dest) : $self->{root})) {
        ($state,$error) = ('deferred','destination unavailable');
      } elsif (defined $op->{destination_device} && ($device // '') ne $op->{destination_device}) {
        ($state,$error) = ('deferred','destination volume changed');
      } elsif ($op->{action} eq 'duplicates') {
        my $cmp = QBTL::Process::FileIO::compare_files($op->{source_path},$op->{keeper_path},'duplicate preflight');
        if ($cmp < 0) {
          ($state,$error) = ('deferred','byte comparison unavailable');
        } elsif ($cmp > 0) {
          ($state,$error) = ('stale','byte comparison failed');
        }
      } elsif ($op->{action} eq 'restoration') {
        my $hash = $op->{hash};
        if (!$live) {
          ($state,$error) = ('deferred','Live qBittorrent inventory unavailable');
        } elsif (!QBTL::Process::Plan::needs_metadata($live->{$hash})) {
          ($state,$error) = ('stale','No longer loaded with unknown size');
        } elsif (!QBTL::Process::Plan::valid_source($parser,$op)) {
          ($state,$error) = ('stale','Invalid local restoration source');
        } elsif ($restoring{$hash}++) {
          ($state,$error) = ('stale','Another source already selected for this hash');
        }
      }
    }
    @{$op}{qw(status last_error)} = ($state,$error);
  }
}

sub check ($self, $id, $reserve = 0, $fetch = undef) {
  my $db = $self->{dbh};
  my $rows = $self->rows($id);
  my @available=grep { $_->{status} =~ /^(pending|deferred)$/ && !QBTL::DB::Volumes::blocked($self,'move',$_) } @$rows;
  $self->_assess(\@available,$reserve,$fetch);
  my $update = $db->prepare("UPDATE execution_queue SET status=?,last_error=? WHERE id=? AND $active");
  QBTL::DB->_in_transaction($db, sub {
    for my $op (@available) {
      next unless $op->{status} =~ /^(pending|deferred|stale)$/;
      $update->execute(@{$op}{qw(status last_error id)});
    }
    _batch_status($db);
  });
  return $self->rows($id);
}

1;
