package QBTL::DB::Volumes;
use v5.40;
use common::sense;
use feature qw(signatures);
use Encode qw(decode encode);
use File::Temp ();
use JSON::PP ();
use Unicode::Normalize qw(NFC);
use QBTL::DB;
use QBTL::Process::Errors ();

use XML::Parser ();
use QBTL::Process::Probe ();
use QBTL::Process::FileIO ();

# A failed mount listing cannot establish absence. Retain the mount key
# after a failed diskutil lookup so sync skips just that dependency.
sub snapshot () {
  my $map = QBTL::Process::Probe::checked('mount','/System/Volumes/Data',sub {
    my $raw = QBTL::Process::Probe::capture('/sbin/mount');
    my %vol;
    for my $entry (split /\n/,$raw) {
      if ($entry !~ m{^.+? on (/.*) \([^()]+\)$}) {
        die "Malformed mount listing\n";
      }
      if ($entry !~ m{^(/dev/disk\w+) on (/System/Volumes/Data|/Volumes/.+) \([^()]+\)$}) {
        # A different filesystem (for example a NAS) may occupy a
        # registered mount. Keep it unverified instead of implying absence.
        if ($entry =~ m{^.+? on (/Volumes/.+) \([^()]+\)$}) {
          my $path = decode('UTF-8',$1,Encode::FB_CROAK | Encode::LEAVE_SRC);
          $vol{$path} = {};
        }
        next;
      }
      my ($device,$path) = ($1,decode('UTF-8',$2,Encode::FB_CROAK | Encode::LEAVE_SRC));
      if (exists $vol{$path}) { die "Ambiguous mount listing\n"; }
      $vol{$path} = {device=>$device};
    }
    if (!exists $vol{'/System/Volumes/Data'}) { die "Incomplete mount listing\n"; }
    return \%vol;
  });
  if (!$map) { return undef; }
  for my $path (sort keys %$map) {
    my $device = $map->{$path}{device};
    if (!defined $device) { next; }
    my $identity = QBTL::Process::Probe::checked('diskutil',$path,sub {
      my $xml = QBTL::Process::Probe::capture('/usr/sbin/diskutil','info','-plist',$device);
      my $fields = _identity($xml);
      if ($fields->{DeviceNode} ne $device || $fields->{MountPoint} ne $path) {
        die "Mount changed during diskutil lookup for $device\n";
      }
      my @st = stat $path;
      if (!@st) { die "Cannot stat mounted volume $device: $!\n"; }
      return {device=>$device, uuid=>uc($fields->{VolumeUUID}),
              name=>NFC($fields->{VolumeName}), devno=>$st[0]};
    });
    if ($identity) { $map->{$path} = $identity; }
  }
  return $map;
}

# Only read direct dictionary fields. XML parsing also decodes escaped
# volume names and rejects truncated output before any UUID is trusted.
sub _identity ($xml) {
  my (%fields,$key,$text);
  my $parser = XML::Parser->new(NoExpand=>1, Handlers=>{
    ExternEnt=>sub { return ''; },
    Start=>sub ($p,$tag,@attrs) { $text = ''; },
    Char=>sub ($p,$chunk) { $text .= $chunk; },
    End=>sub ($p,$tag) {
      my @parents = $p->context;
      if (@parents != 2 || $parents[0] ne 'plist' || $parents[1] ne 'dict') { return; }
      if ($tag eq 'key') { $key = $text; return; }
      if ($tag eq 'string' && defined $key) { $fields{$key} = $text; }
      $key = undef;
    },
  });
  my $ok = eval { $parser->parse($xml); 1 };
  if (!$ok) { die "Malformed diskutil property list\n"; }
  for my $field (qw(VolumeName DeviceNode MountPoint VolumeUUID)) {
    if (!length($fields{$field} // '')) { die "Missing diskutil $field\n"; }
  }
  if ($fields{VolumeUUID} !~ /\A[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z/) {
    die "Invalid diskutil VolumeUUID\n";
  }
  return \%fields;
}

# Log outside the failing SQLite operation. Keep the original exception
# intact so callers owning a surrounding transaction still roll it back.
sub _volume_transaction ($db,$root,$phase,$code) {
  my $context={phase=>$phase};
  my $ok=eval {
    QBTL::DB->_in_transaction($db,sub { $code->($context) });
    1;
  };
  return if $ok;
  my $failure=$@ || "Volume transaction failed\n";
  eval {
    my $detail=join ' ',map { "$_=$context->{$_}" }
      grep { defined $context->{$_} } qw(phase volume uuid category batch task hold_batch hold_task);
    QBTL::Process::Errors::log_volume_error(
      root=>$root,path=>$context->{path} // "$root/audit.db",
      exception=>$failure, message=>"VOLUME_OFFLINE $detail: $failure");
    1;
  } or warn "Unable to record volume error: $@";
  die $failure;
}

sub schema ($db,$root) {
  $db->do(q{CREATE TABLE IF NOT EXISTS volume_registry(
    uuid TEXT PRIMARY KEY,name TEXT NOT NULL,mount TEXT NOT NULL)});
  $db->do(q{CREATE TABLE IF NOT EXISTS volume_dependencies(
    kind TEXT,task INTEGER,role TEXT,uuid TEXT REFERENCES volume_registry(uuid),
    mount TEXT,PRIMARY KEY(kind,task,role))});
  $db->do(q{CREATE TABLE IF NOT EXISTS volume_holds(
    kind TEXT,task INTEGER,uuid TEXT,batch INTEGER,number INTEGER,created INTEGER)});
  _upgrade($db,$root);
  # One outage marker per verified identity and expected mount. The high
  # water marks keep existing work locked after return without freezing
  # newly planned work. No task changes ownership or loses its address.
  $db->do(q{CREATE TABLE IF NOT EXISTS volume_outages(
    uuid TEXT,mount TEXT,move_until INTEGER,add_until INTEGER,PRIMARY KEY(uuid,mount))});
  $db->do(q{CREATE INDEX IF NOT EXISTS volume_lookup ON volume_dependencies(uuid,mount,kind,task)});
  $db->do(q{CREATE VIEW IF NOT EXISTS volume_offline AS
    SELECT DISTINCT o.uuid,d.kind,d.task,b.batch_number AS batch,q.task_number AS number,
      q.action,q.source_path FROM volume_outages o
      JOIN volume_dependencies d USING(uuid,mount)
      JOIN execution_queue q ON q.id=d.task JOIN execution_batches b USING(batch_id)
      WHERE d.kind='move' AND d.task<=o.move_until AND q.status IN ('pending','deferred')
    UNION ALL
    SELECT DISTINCT o.uuid,d.kind,d.task,q.add_batch_id,q.id,'add',q.source_path
      FROM volume_outages o JOIN volume_dependencies d USING(uuid,mount)
      JOIN add_queue q ON q.id=d.task
      WHERE d.kind='add' AND d.task<=o.add_until AND q.status IN ('pending','deferred')
    UNION ALL SELECT uuid,'hold',hold_id,batch,number,action,source_path FROM volume_holds});
  $db->do(q{CREATE VIEW IF NOT EXISTS held_tasks AS SELECT DISTINCT kind,task FROM volume_offline});
}

# Only operational data crosses the boundary. The old queue address is
# retired, not stored as a history record. Caller owns the transaction.
sub _transfer ($db,$context,$kind,$id,$uuid,$batch,$number,$created) {
  my ($table,$batches,$key) = $kind eq 'move'
    ? qw(execution_queue execution_batches batch_id)
    : qw(add_queue add_batches add_batch_id);
  %$context=(phase=>'transfer',category=>$kind,task=>$id,uuid=>$uuid,
             hold_batch=>$batch,hold_task=>$number);
  my $row=$db->selectrow_hashref("SELECT * FROM $table WHERE id=?",undef,$id)
    // die "Missing transfer source\n";
  my $action=$row->{action} // 'add';
  my $origin=$row->{$key};
  my $task=$row->{task_number} // $id;
  @$context{qw(category task path)}=($action,$task,$row->{source_path});
  ($context->{volume})=$db->selectrow_array('SELECT name FROM volume_registry WHERE uuid=?',undef,$uuid);
  ($context->{batch})=$kind eq 'add' ? ($origin) :
    $db->selectrow_array('SELECT batch_number FROM execution_batches WHERE batch_id=?',undef,$origin);
  my $retire=$db->prepare(q{INSERT INTO retired_numbers VALUES (?,?)
    ON CONFLICT(category) DO UPDATE SET last=max(last,excluded.last)});
  $retire->execute($action,$task);
  $retire->execute('_move',$id) if $kind eq 'move';
  $db->do("UPDATE $batches SET transferred=transferred+1 WHERE $key=?",undef,$origin)
    if defined $origin;
  delete @$row{qw(id task_number batch_id add_batch_id created_on checked_on status attempts last_attempt last_error)};
  $db->do(q{INSERT INTO volume_holds(uuid,batch,number,created,action,source_path,
    keeper_path,destination_path,hash,payload) VALUES (?,?,?,?,?,?,?,?,?,?)},undef,
    $uuid,$batch,$number,$created,$action,@$row{qw(source_path keeper_path destination_path hash)},
    JSON::PP->new->canonical->encode($row));
  my $new=$db->sqlite_last_insert_rowid;
  $db->do("UPDATE volume_dependencies SET kind='hold',task=? WHERE kind=? AND task=?",
          undef,$new,$kind,$id);
  $db->do("DELETE FROM $table WHERE id=?",undef,$id);
  QBTL::DB::Execution::_batch_status($db,$origin) if $kind eq 'move';
}

sub _upgrade ($db,$root) {
  die "Volume migration requires an independent transaction\n" unless $db->{AutoCommit};
  _volume_transaction($db,$root,'upgrade',sub ($context) {
    return if $db->selectrow_array("SELECT 1 FROM pragma_table_info('volume_holds') WHERE name='payload'");
    for my $table (qw(execution_batches add_batches)) {
      $db->do("ALTER TABLE $table ADD COLUMN transferred INTEGER NOT NULL DEFAULT 0");
    }
    $db->do('ALTER TABLE volume_holds RENAME TO old_holds');
    $db->do(q{CREATE TABLE volume_holds(
      hold_id INTEGER PRIMARY KEY AUTOINCREMENT,uuid TEXT NOT NULL REFERENCES volume_registry(uuid),
      batch INTEGER NOT NULL,number INTEGER NOT NULL,created INTEGER NOT NULL,
      action TEXT NOT NULL,source_path TEXT NOT NULL,keeper_path TEXT,destination_path TEXT,
      hash TEXT,payload TEXT NOT NULL, UNIQUE(uuid,number))});
    $db->do("CREATE UNIQUE INDEX held_move ON volume_holds(source_path) WHERE action!='add'");
    $db->do("CREATE UNIQUE INDEX held_add ON volume_holds(hash) WHERE action='add'");
    $db->do('DROP INDEX IF EXISTS hold_batch');
    $db->do('CREATE INDEX hold_batch ON volume_holds(uuid,batch)');
    QBTL::DB::Execution::_batch_status($db);
  });
  # Upgrades can resume after a failed transfer. Remove each legacy row
  # only in the same commit that installs its replacement.
  return unless $db->selectrow_array("SELECT 1 FROM sqlite_master WHERE name='old_holds'");
  my @errors;
  for my $old (@{$db->selectall_arrayref('SELECT kind,task,uuid,batch,number,created FROM old_holds')}) {
    eval {
      die "Volume migration requires an independent transaction\n" unless $db->{AutoCommit};
  _volume_transaction($db,$root,'upgrade',sub ($context) {
        my $n=$db->do('DELETE FROM old_holds WHERE kind=? AND task=?',undef,@$old[0,1]);
        _transfer($db,$context,@$old) if $n>0;
      });
      1;
    } or do {
      my $error=$@;
      if ( !$db->{AutoCommit} && !QBTL::Process::Errors::rollback( $db, $error ) ) {
        die $error;
      }
      push @errors,$error;
    };
  }
  die join("\n",@errors) if @errors;
  $db->do('DROP TABLE IF EXISTS old_holds');
}

sub _write_reference ($queue) {
  my $root=$queue->{root};
  my $file="$root/.qbtlrc";
  return unless -f $file && !-l $file;
  my $vols=$queue->{dbh}->selectall_arrayref(
    'SELECT name,uuid,mount FROM volume_registry ORDER BY name COLLATE NOCASE,uuid');
  return unless @$vols;
  my $start='# BEGIN QBTL KNOWN VOLUMES';
  my $end='# END QBTL KNOWN VOLUMES';
  my @lines=($start,'# Automatically maintained. Informational only. Edit settings outside this block.');
  for my $vol (@$vols) {
    s/[[:cntrl:]]/ /g for @$vol;
    push @lines,'#',"# Volume: $vol->[0]","# UUID: $vol->[1]","# Last known mount point: $vol->[2]";
  }
  push @lines,$end;
  my @st = stat $file;
  if (!@st) { die "Cannot stat $file: $!\n"; }
  my $read = QBTL::Process::FileIO::read_file($file);
  if (!$read->{ok}) { die "$file: $read->{problem}\n"; }
  my $old = $read->{bytes};
  my $nl=$old =~ /\r\n/ ? "\r\n" : "\n";
  my $block=encode('UTF-8',join($nl,@lines).$nl);
  my $new=$old;
  if (index($old,$start)>=0 || index($old,$end)>=0) {
    die "Ambiguous volume block in $file\n" unless (()=$old=~/\Q$start\E/g)==1
      && (()=$old=~/\Q$end\E/g)==1
      && $new =~ s/^\Q$start\E\r?\n(?:\#[^\n]*\n)*?\Q$end\E(?:\r?\n|\z)/$block/m;
  } else {
    $new.=$nl unless $new =~ /\n\z/;
    $new.=$nl.$block;
  }
  return if $new eq $old;
  my $tmp=File::Temp->new(DIR=>$root,TEMPLATE=>'.qbtlrc-XXXXXXXX');
  binmode $tmp,':raw';
  print {$tmp} $new or die $!;
  close $tmp or die $!;
  chmod($st[2]&0777,$tmp->filename) or die $!;
  my $check = QBTL::Process::FileIO::read_file($file);
  if (!$check->{ok}) { die "$file: $check->{problem}\n"; }
  my $current = $check->{bytes};
  die "Configuration changed during update\n" if $current ne $old || -l $file;
  rename($tmp->filename,$file) or die $!;
}

sub _mount ($path,$map) {
  return undef unless defined $path && $path =~ m{^/};
  if ($path =~ m{^(/Volumes/[^/]+)}) {
    my $prefix=$1;
    return $prefix unless $map;
    for my $mount (sort {length($b)<=>length($a)} keys %$map) {
      return $mount if index("$path/","$mount/")==0;
    }
    return $prefix;
  }
  return '/System/Volumes/Data';
}

# Keep the dependency set independent of role order. Include the mount
# because a UUID found at another path cannot satisfy the recorded paths.
sub group_key ($queue,$row) {
  my %set;
  for my $role (qw(source_path keeper_path destination_path save_path)) {
    my $mount=_mount($row->{$role},$queue->{mounts}) // next;
    my $v=($queue->{mounts}//{})->{$mount};
    $set{$mount}=($v//{})->{uuid} // '';
  }
  return JSON::PP->new->canonical->encode(\%set);
}

sub held ($db,$kind,$id) {
  return 0 unless $db->selectrow_array("SELECT 1 FROM sqlite_master WHERE name='volume_outages'");
  return scalar $db->selectrow_array(q{SELECT 1 FROM volume_dependencies d
    JOIN volume_outages o USING(uuid,mount) WHERE kind=? AND task=?
    AND task<=CASE kind WHEN 'move' THEN move_until ELSE add_until END LIMIT 1},undef,$kind,$id);
}

# Persist once. A replacement disk at the same path cannot inherit work.
sub sync ($queue,$map,$register_only=0) {
  my $db=$queue->{dbh};
  return unless $map;
  die "Volume synchronization requires an independent transaction\n"
    if !$register_only && !$db->{AutoCommit};
  my %online;
  for my $mount (keys %$map) {
    my $v=$map->{$mount};
    next unless $v->{uuid};
    push @{$online{$v->{uuid}}},$mount;
  }
  _volume_transaction($db,$queue->{root},'sync',sub ($context) {
    for my $uuid (keys %online) {
      next unless @{$online{$uuid}}==1;
      my $mount=$online{$uuid}[0];
      $db->do(q{INSERT INTO volume_registry VALUES (?,?,?) ON CONFLICT(uuid)
        DO UPDATE SET name=excluded.name,mount=excluded.mount
        WHERE name!=excluded.name OR mount!=excluded.mount},undef,$uuid,$map->{$mount}{name},$mount);
    }
    my $bind=$db->prepare('INSERT OR IGNORE INTO volume_dependencies VALUES (?,?,?,?,?)');
    my %tables=(move=>'execution_queue',add=>'add_queue');
    for my $kind (qw(move add)) {
      my $table=$tables{$kind};
      my @roles=$kind eq 'move' ? qw(source_path keeper_path destination_path) : qw(source_path save_path);
      my $fields=join(',',map {"q.$_"} @roles);
      # Retry unverified secondary mounts even when the source is local.
      my $missing=join ' OR ',map {
        "(q.$_ LIKE '/Volumes/%' AND NOT EXISTS (SELECT 1 FROM volume_dependencies d
          WHERE d.kind='$kind' AND d.task=q.id AND d.role='$_'))"
      } grep { $_ ne 'source_path' } @roles;
      my $rows=$db->selectall_arrayref("SELECT q.id,q.fingerprint,$fields FROM $table q
        WHERE q.status IN ('pending','deferred') AND ($missing OR NOT EXISTS
        (SELECT 1 FROM volume_dependencies d WHERE d.kind=? AND d.task=q.id AND role='source_path'))",
        {Slice=>{}},$kind);
      for my $r (@$rows) {
        for my $role (reverse @roles) {
          my $mount=_mount($r->{$role},$map) // next;
          my $v=$map->{$mount} // next;
          next unless $v->{uuid} && @{$online{$v->{uuid}}}==1;
          if ($role eq 'source_path' && $mount =~ m{^/Volumes/}) {
            next unless (QBTL::Process::Plan::fingerprint($r->{$role}) // '') eq $r->{fingerprint};
          }
          $bind->execute($kind,$r->{id},$role,$v->{uuid},$mount);
        }
      }
    }
    return if $register_only;
    my $deps=$db->selectall_arrayref(q{SELECT DISTINCT uuid,mount FROM volume_dependencies
      INDEXED BY volume_lookup WHERE kind IN ('move','add')});
    for my $d (@$deps) {
      my ($uuid,$mount)=@$d;
      next if exists $map->{$mount} && !$map->{$mount}{uuid};
      next if (($map->{$mount}//{})->{uuid}//'') eq $uuid && @{$online{$uuid}}==1;
      @$context{qw(uuid path)}=($uuid,$mount);
      ($context->{volume})=$db->selectrow_array('SELECT name FROM volume_registry WHERE uuid=?',undef,$uuid);
      $db->do(q{INSERT INTO volume_outages VALUES (?,?,
         coalesce((SELECT max(id) FROM execution_queue),0),coalesce((SELECT max(id) FROM add_queue),0))
         ON CONFLICT(uuid,mount) DO UPDATE SET move_until=excluded.move_until,add_until=excluded.add_until
         WHERE move_until<excluded.move_until OR add_until<excluded.add_until},undef,$uuid,$mount);
    }
  });
  return if $register_only;
  eval { _write_reference($queue); 1 } or do {
    my $failure = "$@";
    QBTL::Process::Errors::report_error(
      root => $queue->{root}, message => $failure, operation => 'update volume reference',
    );
    warn "Volume reference update skipped: $failure";
  };

}


# A mount can disappear between the initial batch snapshot and a claim.
# Re-probe on a device change. A failed probe blocks work without inventing
# a new volume identity or declaring the file missing.
sub blocked ($queue,$kind,$row) {
  my $db=$queue->{dbh};
  return "Volume held pending revalidation" if held($db,$kind,$row->{id});
  my $deps=$db->selectall_hashref(
    'SELECT * FROM volume_dependencies WHERE kind=? AND task=?','role',undef,$kind,$row->{id});
  my $map=$queue->{mounts};
  for my $role ($kind eq 'add' ? qw(source_path save_path) : qw(source_path keeper_path destination_path)) {
    my $path=$row->{$role} // next;
    my $d=$deps->{$role};
    return "Unverified volume for $role" if !$d && $path =~ m{^/Volumes/};
    next unless $d;
    my $mount=$d->{mount};
    my $v=($map//{})->{$mount};
    return "Unverified volume for $role" unless $v && ($v->{uuid}//'') eq $d->{uuid};
    return "Ambiguous volume for $role" if 1 < grep { ($_->{uuid}//'') eq $d->{uuid} } values %$map;
    next unless defined $v->{devno};
    my $now=(stat $mount)[0];
    next if defined $now && $now==$v->{devno};
    local $QBTL::Process::Errors::ROOT = $queue->{root};
    $queue->{mounts}=snapshot();
    sync($queue,$queue->{mounts});
    return "Volume changed for $role";
  }
  return undef;
}

sub report ($queue,$map,$name=undef,$batch=undef) {
  my $db=$queue->{dbh};
  my $vols=$db->selectall_arrayref(q{SELECT v.*,count(*) AS tasks,count(distinct action||'/'||batch) AS batches
    FROM volume_registry v JOIN volume_offline USING(uuid) GROUP BY uuid ORDER BY name},{Slice=>{}});
  if (defined $name) {
    @$vols=grep { NFC($_->{name}) eq NFC($name) } @$vols;
    die "No held volume named $name\n" unless @$vols;
    die "Ambiguous volume name. Rename one volume before selecting.\n" if @$vols>1;
  }
  say "VOLUME_OFFLINE (held execution disabled)";
  say "No held tasks." unless @$vols;
  for my $v (@$vols) {
    my $available=grep { ($_->{uuid}//'') eq $v->{uuid} } values %$map;
    my $state=$available ? 'returned' : exists $map->{$v->{mount}}
      ? ($map->{$v->{mount}}{uuid} ? 'identity mismatch' : 'unverified') : 'offline';
    say "$v->{name}  $state  batches=$v->{batches}  tasks=$v->{tasks}";
    next unless defined $name;
    my $rows=$db->selectall_arrayref(q{
      SELECT h.batch,h.number,h.kind,h.task,h.action,h.source_path FROM volume_offline h
      WHERE h.uuid=? AND (? IS NULL OR h.batch=?) ORDER BY h.number},{Slice=>{}},$v->{uuid},$batch,$batch);
    die "Unknown holding batch\n" unless @$rows;
    for my $r (@$rows) {
      my $deps=$db->selectall_arrayref(q{SELECT DISTINCT d.uuid,d.mount,v.name FROM volume_dependencies d
        JOIN volume_registry v USING(uuid) WHERE kind=? AND task=?},{Slice=>{}},$r->{kind},$r->{task});
      my @why;
      for my $d (@$deps) {
        my @matches=grep { ($_->{uuid}//'') eq $d->{uuid} } values %$map;
        next if @matches==1 && (($map->{$d->{mount}}//{})->{uuid}//'') eq $d->{uuid};
        if (exists $map->{$d->{mount}} && !$map->{$d->{mount}}{uuid}) {
          push @why,"$d->{name} unverified";
          next;
        }
        push @why,$d->{name}.(@matches ? ' remounted or ambiguous' : exists $map->{$d->{mount}} ? ' identity mismatch' : ' offline');
      }
      my $note=@why ? join(', ',@why) : 'returned, awaiting revalidation';
      my $number=$r->{batch} // '-';
      say "  Batch $number Task $r->{number}  $r->{action}  ($note)  $r->{source_path}";
    }
  }
  return 0;
}
1;
