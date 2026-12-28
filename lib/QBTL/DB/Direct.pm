package QBTL::DB::Direct;
use v5.40;
use common::sense;
use QBTL::Process::FileIO ();
use QBTL::Process::Errors qw( report_error );
use feature qw( signatures );
use utf8;
use DBI;
use File::Temp qw(tempdir);
use JSON::PP;
use QBTL::DB::Execution;
use QBTL::Util qw(human_bytes);

sub _open ($path,$flags=1) {
  die "Unavailable database: $path\n" if -l $path || ($flags==1 && !-f $path);
  return DBI->connect("dbi:SQLite:dbname=$path",'','',
    {sqlite_open_flags=>$flags,RaiseError=>1,PrintError=>0,sqlite_unicode=>1});
}

# All paths come from the live queue. A review can only narrow that set.
sub _inventory ($cfg,$batch=undef) {
  my $root = $cfg->installation_root;
  my $db = _open("$root/audit.db");
  $db->do('ATTACH DATABASE ? AS inventory',undef,$cfg->db_path);
  my $rows = $db->selectall_arrayref(q{
    SELECT q.*,b.batch_number,b.plan_id,p.batch_size,
      (s.hash=q.hash AND k.hash=q.hash AND s.md5=q.md5 AND k.md5=q.md5
       AND s.fingerprint=q.fingerprint AND k.fingerprint=q.keeper_fingerprint) AS verified
    FROM execution_queue q JOIN execution_batches b USING(batch_id)
    JOIN execution_plans p USING(plan_id)
    LEFT JOIN inventory.LOC_torrents s ON s.path=q.source_path
    LEFT JOIN inventory.LOC_torrents k ON k.path=q.keeper_path
    WHERE q.action='duplicates' AND b.category='duplicates'
      AND q.status IN ('pending','deferred') AND q.attempts=0
      AND (? IS NULL OR b.batch_number=?)
    ORDER BY b.batch_number,q.task_number},{Slice=>{}},$batch,$batch);
  my %protected;
  for my $sql (q{SELECT keeper_path FROM execution_queue WHERE status IN ('pending','deferred','failed','running','transferred') AND keeper_path IS NOT NULL},
               q{SELECT source_path FROM add_queue WHERE status IN ('pending','deferred','running','unconfirmed','transferred')}) {
    $protected{$_}=1 for @{$db->selectcol_arrayref($sql)};
  }
  if ($db->selectrow_array("SELECT 1 FROM pragma_table_info('volume_holds') WHERE name='payload'")) {
    $protected{$_}=1 for @{$db->selectcol_arrayref(
      'SELECT source_path FROM volume_holds UNION SELECT keeper_path FROM volume_holds WHERE keeper_path IS NOT NULL')};
  }
  if ($db->selectrow_array("SELECT 1 FROM sqlite_master WHERE name='volume_offline'")) {
    $protected{$_}=1 for @{$db->selectcol_arrayref('SELECT source_path FROM volume_offline')};
  }
  my $conflict = $db->prepare(q{SELECT 1 FROM execution_queue WHERE source_path=?
    AND action='duplicates' AND status IN ('pending','deferred','failed','running')});
  my $guard = bless {root=>$root},'QBTL::DB::Execution';
  my $check = sub ($r) {
    return 'Inventory changed' unless $r->{verified};
    my ($src,$keep) = @$r{qw(source_path keeper_path)};
    return 'Referenced by active work' if $protected{$src};
    return 'Invalid keeper' unless defined $keep && $keep =~ /[.]torrent\z/i
      && $keep !~ m{/(queued_for_deletion|queued_for_restoration|problem_torrents|BT_backup)/}i;
    for my $path ($src,$keep) {
      my @st=lstat $path;
      return 'Missing, linked or nonregular file' unless @st && -f _ && $st[3]==1;
    }
    my $why=$guard->_identity_guard($r,$cfg->torrent_pool,$conflict);
    return $why if $why;
    my $read = QBTL::Process::FileIO::read_file($src,1);
    if (!$read->{ok}) {
      report_error(operation=>'direct duplicate verification',path=>$src,message=>$read->{problem},
        condition=>$read->{condition},errno=>$read->{errno});
      return 'Unreadable source';
    }
    if ($read->{md5} ne $r->{md5}) { return 'Content changed'; }
    my $cmp = QBTL::Process::FileIO::compare_files($src,$keep,'direct duplicate comparison');
    if ($cmp < 0) { return 'Comparison unavailable'; }
    if ($cmp > 0) { return 'Content changed'; }
    return $guard->_identity_guard($r,$cfg->torrent_pool,$conflict);
  };
  return ($rows,$check);
}

sub review ($class,$cfg) {
  my ($rows,$check)=_inventory($cfg);
  my $tmp=$cfg->installation_root.'/tmp';
  die "Invalid tmp directory\n" if -l $tmp;
  mkdir($tmp,0700) or die $! unless -d $tmp;
  my $dir=tempdir('duplicate-review.XXXXXXXX',DIR=>$tmp,CLEANUP=>0);
  my $db=_open("$dir/review.db",6);
  $db->do(q{CREATE TABLE candidates(task INTEGER PRIMARY KEY, plan INTEGER,batch INTEGER,
    duplicate TEXT UNIQUE,keeper TEXT,hash TEXT,md5 TEXT,bytes INTEGER,source_fp TEXT,keeper_fp TEXT,blocked TEXT)});
  $db->do(q{CREATE VIEW consolidated AS SELECT keeper,hash,md5,bytes,count(*) AS copies,
    sum(bytes) AS duplicate_bytes FROM candidates WHERE blocked IS NULL GROUP BY keeper,hash,md5,bytes});
  my $put=$db->prepare('INSERT INTO candidates VALUES (?,?,?,?,?,?,?,?,?,?,?)');
  open my $out,'>:encoding(UTF-8)',"$dir/review.txt" or die $!;
  my $json=JSON::PP->new->allow_nonref;
  my ($ready,$bytes,$last)=(0,0,0);
  print $out "QBTL duplicate review — no files changed\nDirect deletion bypasses queued_for_deletion. BLOCKED entries are excluded.\n" or die "Cannot write review header: $!\n";
  $db->begin_work;
  for my $r (@$rows) {
    my $why=$check->($r);
    $put->execute(@$r{qw(task_number plan_id batch_number source_path keeper_path hash md5 size fingerprint keeper_fingerprint)},$why);
    if ($last != $r->{batch_number}) {
      $last=$r->{batch_number};
      print $out "\n=== Plan $r->{plan_id} / Duplicate batch $last ===\n" or die "Cannot write review batch: $!\n";
    }
    my $state=$why ? "BLOCKED ($why)" : 'CANDIDATE';
    print $out "\nTask $r->{task_number}  $state  ",human_bytes($r->{size}),"\n  Duplicate  ",
      $json->encode($r->{source_path}),"\n  Keep       ",$json->encode($r->{keeper_path}),"\n" or die "Cannot write review task: $!\n";
    unless ($why) { ++$ready; $bytes+=$r->{size} }
  }
  close $out or die $!;
  $db->commit;
  my ($keepers)=$db->selectrow_array('SELECT count(*) FROM consolidated');
  say "$ready eligible, ".(@$rows-$ready)." blocked, $keepers keepers, ".human_bytes($bytes)." logical duplicate size";
  say "$dir/review.txt";
  return $dir;
}

# Fail closed on a changed review. Never interpret text as shell commands.
sub batch ($class,$cfg,$dir,$batch,$apply=0) {
  die "Invalid batch\n" unless $batch =~ /\A[1-9][0-9]*\z/;
  my $review=_open("$dir/review.db");
  my $approved=$review->selectall_hashref(
    'SELECT * FROM candidates WHERE batch=? AND blocked IS NULL','task',undef,$batch);
  die "No eligible reviewed tasks\n" unless keys %$approved;
  my ($rows,$check)=_inventory($cfg,$batch);
  my @work;
  for my $r (@$rows) {
    my $a=$approved->{$r->{task_number}} or next;
    die "Review mismatch\n" unless $a->{duplicate} eq $r->{source_path}
      && $a->{keeper} eq $r->{keeper_path} && $a->{md5} eq $r->{md5}
      && $a->{source_fp} eq $r->{fingerprint} && $a->{keeper_fp} eq $r->{keeper_fingerprint}
      && $a->{plan} == $r->{plan_id};
    my $why=$check->($r);
    die "Task $r->{task_number}: $why\n" if $why;
    push @work,$r;
  }
  die "Review stale or oversized. Regenerate it.\n" unless @work && @work==keys(%$approved)
    && @work <= $work[0]{batch_size} && @work<=1000;
  say scalar(@work)." verified duplicates in batch $batch";
  return 0 unless $apply;
  die "Interactive confirmation required\n" unless -t STDIN;
  say "Permanent deletion bypasses the queue. Type DELETE BATCH $batch to proceed.";
  my $answer=<STDIN>;
  die "Cancelled\n" unless defined $answer && $answer eq "DELETE BATCH $batch\n";
  # Refresh dependencies after the user has finished reviewing the prompt.
  my $queue=QBTL::DB::Execution->new($cfg->installation_root,$cfg->max_batch_size);
  my ($fresh,$validate)=_inventory($cfg,$batch);
  my %allowed = map { $_->{id} => $_ } @$fresh;
  my $db=_open($cfg->installation_root.'/audit.db',2);
  $db->do(q{CREATE TABLE IF NOT EXISTS direct_disposal(
    task_id INTEGER PRIMARY KEY, original_path TEXT,keeper_path TEXT,md5 TEXT,
    started INTEGER,finished INTEGER)});
  for my $r (@work) {
    my $id=$r->{id};
    my $current=$allowed{$id} // die "Task no longer active\n";
    for my $key (qw(source_path keeper_path fingerprint keeper_fingerprint md5 hash)) {
      die "Task changed\n" unless $current->{$key} eq $r->{$key};
    }
    my $block=QBTL::DB::Volumes::blocked($queue,'move',$current) // $validate->($current);
    die "$block\n" if $block;
    QBTL::DB->_in_transaction($db,sub {
      my $n=$db->do(q{UPDATE execution_queue SET status='running',attempts=1,last_attempt=?
        WHERE id=? AND source_path=? AND keeper_path=? AND action='duplicates'
        AND attempts=0 AND status IN ('pending','deferred')},undef,time,$id,@$r{qw(source_path keeper_path)});
      die "Task no longer eligible\n" unless $n==1;
      $db->do('INSERT INTO direct_disposal VALUES (?,?,?,?,?,NULL)',undef,$id,@$r{qw(source_path keeper_path md5)},time);
    });
    # Persist the attempt first. Interrupted tasks require manual review.
    my $why=$validate->($current);
    unless ($why) {
      unlink($r->{source_path}) or $why="Cannot remove duplicate: $!";
    }
    QBTL::DB->_in_transaction($db,sub {
      $db->do("UPDATE execution_queue SET status=?,last_error=? WHERE id=?",undef,
        $why ? 'failed':'completed',$why,$id);
      $db->do('UPDATE direct_disposal SET finished=? WHERE task_id=?',undef,time,$id) unless $why;
      QBTL::DB::Execution::_batch_status($db);
    });
    if ( $why ) {
      report_error( message => $why, root => $cfg->installation_root, rethrow => 1,
                    path => $r->{source_path}, category => 'duplicates', batch => $batch,
                    task => $r->{task_number}, operation => 'direct disposal', operation_status => 'failed' );
      die "$why\n";
    }
  }
  return 0;
}
1;
