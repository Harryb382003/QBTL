# QBTL

QBTL is a qBittorrent repair and recovery tool.

This is the 2026 rewrite, built database-first with separate QBT, Local/FS, Process, 
and Renderer layers.

## Queue audit

Run `qbtl audit` to reconcile both queues without starting a scan or contacting
qBittorrent. Operational CLI commands also reconcile at startup. Help skips
this work. Setup reconciles after preparing the directories.

The installation root holds a separate SQLite file, `audit.db`. Its tables
`queued_for_deletion` and `queued_for_restoration` describe the .torrent files
directly inside each folder. Rebuilding qbtl.db leaves this database in place.
New managed moves record the original path, destination filename, timestamp,
reason and keeper path when known. Existing files are catalogued with unknown
origins and queue times. The torrent name comes from the internal info dictionary.
An interrupted move leaves a pending fingerprint for the next pass to verify.

Only the user empties the deletion bin. A successful scan removes audit rows
for missing files. Regular local scans and refreshes recreate missing queue
folders under the existing installation root before reconciliation. A recreated
empty folder clears its old file records. Dry runs, cached scans and standalone
audits never recreate folders. Inaccessible, busy or symlinked queues defer
reconciliation independently. Keep audit.db if you need original locations. Put Back is
not implemented. The audit does not enable automatic duplicate moves.

## Relocation planning

Use the Perlbrew Perl 5.40+ installation from the repository root.
Discovery and planning never move or delete torrents. The CLI rejects
`queue execute`, `queue resume` and the legacy `qbt export-dedupe` command.

    qbtl local scan /path/to/folder --duplicates --dry-run --verbose
    qbtl local scan /path/to/folder --duplicates
    qbtl queue
    qbtl queue duplicates show 1 --verbose
    qbtl queue duplicates check 1
    qbtl queue duplicates cancel 1

Use the batch number within the listed category. A dry run skips startup reconciliation,
database creation, migrations and writes. Omit the path to use the configured
global scanner. A path limits matching to that scope. Inventory scans and
refreshes write identities to qbtl.db and planned operations to audit.db.
Refresh reuses unchanged identities. Repeating a plan reuses outstanding
operations. Cancellation retains history and allows a later scan to plan again.

The optional [relocation] keys duplicates, problems, restoration and consolidate
accept yes/no. CLI category switches override the config. With all options off
or --no-relocate, QBTL still plans all categories for review. --consolidate
also includes the other three categories. No setting enables movement.

- Duplicate candidates require matching bytes. The pool and then unsuffixed
  names take precedence. Compare results in the selected scope only.
- Malformed bencode goes to problem_torrents in the plan. Read errors and
  missing metadata are reported separately.
- Restoration targets missing metadata in a loaded qBittorrent entry. A live
  total_size of -1 and a usable local .torrent with the same infohash are
  required. Select one file per hash regardless of the displayed name.
  Cached-only scans and unavailable clients skip restoration. Queue checks
  revalidate the local file and live eligibility. No torrent is submitted.
  Preview with `qbtl local scan --restoration --dry-run --verbose`.
- Retained torrents outside the client inventory are consolidation candidates
  for the installation root's torrents directory. Existing pool files,
  BT_backup, problem_torrents and both queues are protected.

After a connected scan, use `qbtl local scan --cached` with an optional path
to prepare deferred work from saved identities without reading source files.
A previous inventory without migration 017 needs a connected scan first.
`queue CATEGORY check ID` rechecks fingerprints, duplicate bytes, keeper availability,
destination collisions, volume identity and space. Missing sources defer work.
Changed files invalidate the plan. Scan again to prepare replacement work.
Check before relying on any cached plan. Only duplicate tasks and batches can move files.

Space estimates group destinations by filesystem, round incoming files to
4 KiB each and budget a reserve once per filesystem. Same-device renames
are estimated to require no payload copy. Set [storage] minimum_free_space
in bytes or with K/M/G/T binary units. The effective reserve is the larger
of minimum_free_space (default 10G) and minimum_free_percent of the destination
filesystem's total capacity (default 2, minimum 1). This applies even to
same-volume plans. Missing capacity data defers the space check. Estimates are
advisory and include deferred operations. They do not reserve actual space.

### ADD queue (individual and batch execution)

`qbtl qbt add <infohash>` and `qbtl qbt add /path/to/file.torrent` queue
a previously scanned torrent. QBTL queries the live client for that hash.
An absent hash means a new ADD, a loaded entry with total_size = -1 means
metadata repair, and a known size needs no action. Manual planning requires
a live response. Repair tasks retain the client's save path. A new task may
include a suggested payload location. Neither path is acted on.

To prepare multiple repairs, use a persistent restoration scan and its batch ID.

    qbtl local scan --restoration
    qbtl queue add from-batch RESTORATION_BATCH_NUMBER
    qbtl queue add list
    qbtl queue add show TASK_ID
    qbtl queue add check TASK_ID
    qbtl queue add cancel TASK_ID

The batch import selects only active restoration rows. It does not require
a physical relocation. ADD tasks have their own IDs and cancellation history
in audit.db. Cancelling a relocation batch after import leaves ADD tasks
independent. Only one pending or deferred task can exist per infohash.
Check reparses the original source and queries live membership. Offline
checks defer work. Changed files and unloaded or recovered repair targets
become stale. Replan after a new scan if necessary.

Migration 018 adds qbt_last to the API info index. The individual execution
hook reconciles the exact submitted infohash even on a merge warning.
Only a fresh matching response with a known size confirms metadata.
Planning and checking never invoke that hook or submit to qBittorrent.

### ADD batches

Task IDs remain stable. Each task may belong to one ADD batch. For example,
`qbtl queue add show 35` displays task 35, while `qbtl queue add batch show 1`
displays every task in ADD batch 1. A dash means the task is ungrouped.

    qbtl queue add batch create 44 45 46
    qbtl queue add batch list
    qbtl queue add batch show BATCH_ID
    qbtl queue add batch check BATCH_ID
    qbtl queue add batch cancel BATCH_ID

Creation groups active unassigned tasks atomically. A restoration import
automatically groups eligible unassigned tasks and preserves existing groups.
The original relocation batch ID remains separate. Check uses one live snapshot
for all active members. Cancel affects only pending and deferred members.
Neither command submits torrents or moves files.

Preview ADD execution from the project root with Perlbrew active.

    ./bin/qbtl queue add task 35 --dry-run
    ./bin/qbtl queue add batch 1 --dry-run

Previews read audit.db without writing, revalidate active sources and check
live eligibility. A preview exits 1 if any member is ineligible or skipped.
Omit --dry-run to submit one task or the remaining work in a batch.
`./bin/qbtl queue add batch BATCH_ID` processes pending and deferred tasks
in ID order using the individual executor. Previously attempted, cancelled
and stale tasks are skipped. A nonzero exit flags work requiring review.
`./bin/qbtl queue add task TASK_ID` rechecks the source and live membership,
claims the task, submits one file and refreshes the matching hash in qbtl.db.
A known total size confirms completion even if
qBittorrent reports a merge warning. Review running or unconfirmed tasks
manually after an interruption. QBTL never automatically retries a POST.

### Plans and batch limits

Use `qbtl queue plan list` or `qbtl queue plan show 1` for global plans.
Each scan with new work creates a plan. Reused tasks retain their numbers.
ADD grouping creates its own plan. A plan cannot be executed.

The categories duplicates, problems, restoration, consolidate and add each
have independent task and batch sequences that continue across plans.
Use `qbtl queue duplicates list`, `qbtl queue duplicates show 1 --verbose`
or `qbtl queue duplicates task 35 --dry-run` to inspect relocation work. Always
include the category for check and cancel. ADD execution syntax is unchanged.

Set max_batch_size in [execution] in the installation .qbtlrc. The default
is 100 and the hard ceiling is 1000. Larger values allow more operations per
execution. New work splits automatically. Changing the limit never renumbers
existing batches. No command-line override is available.

### Preview duplicate relocation

    bin/qbtl queue duplicates batch 1 --dry-run
    bin/qbtl queue duplicates task 1 --dry-run

Append --verbose for source, keeper and destination paths. The preview opens
audit.db read-only and rechecks active files, including a byte comparison.
Exit 1 means some tasks are blocked or skipped. Without --dry-run, `bin/qbtl queue duplicates task ID` moves one verified
same-volume duplicate to queued_for_deletion. The original path and keeper
are recorded in audit.db. Interrupted or failed tasks require review before
retrying. No permanent disposal occurs.

`bin/qbtl queue duplicates batch ID` moves eligible duplicates in that batch
to queued_for_deletion. Each member is revalidated and claimed separately.
Completed and cancelled tasks are skipped. Blocked tasks are reported and
give exit code 1. Rerunning the batch can pick up unattempted tasks after
a blocker is cleared. Use `duplicates show ID --verbose` for inspection.

### Database-only duplicate review

Run `bin/qbtl queue duplicates direct review` after a regular scan. QBTL
creates a private directory under installation_root/tmp containing review.txt
and review.db. The SQLite view consolidated groups eligible duplicates by
keeper. Neither the inventory nor the relocation queue is changed. The
report covers unattempted pending and deferred duplicate tasks, excluding
completed moves. It never merges different metadata variants by infohash.

Preview one reviewed batch with
`bin/qbtl queue duplicates direct batch NUMBER REVIEW_DIRECTORY --dry-run`.
The text report is for reading only. Paths always come from the current
queue. The review must still match the inventory and files byte for byte.

Prefer ordinary relocation when possible. On one volume the hard-link move
does not require another full copy. Direct disposal bypasses the bin and
cannot be undone through QBTL. It requires replacing --dry-run with the
explicit --permanently-delete option and typing a batch-specific confirmation
at a terminal. There is no automatic fallback, script or plan-wide deletion.
Each attempt is recorded in audit.db (direct_disposal). A failed or interrupted
attempt requires manual review. Refresh the local inventory after disposal.

### Offline volume holds (inspection only)

    bin/qbtl queue volume_offline list
    bin/qbtl queue volume_offline "8TB Solid State"
    bin/qbtl queue volume_offline "8TB Solid State" batch 1

Opening the execution queue checks macOS mounts and records known volume
UUIDs, display names and task dependencies in audit.db. New work records
dependencies when queued. This is a command-time check, not a background
monitor. Names follow verified UUIDs. Duplicate held names are ambiguous.
The installation's .qbtlrc ends with an automatically maintained comment
block listing each known name, UUID and last known mount point. Offline
volumes stay listed. Only audit.db supplies identity and dependency data.
Keep custom settings outside the BEGIN/END QBTL KNOWN VOLUMES markers.

New batches group tasks by category and the set of volumes required for
source, keeper, destination and ADD save paths. Each group is split at
max_batch_size. Existing batches retain their numbers and membership,
including older batches with mixed dependencies.

A missing UUID or a replacement disk at the expected mount pauses affected
work. QBTL records one outage marker per UUID and mount with the highest
existing move and ADD IDs. The volume_offline SQL view lists remaining
pending or deferred tasks under each blocking volume. Plan totals count
each held task once. Completed tasks stay completed. No files or queue
entries move during this transition. Legacy physical holds remain readable.

A batch can finish its current pass with work still outstanding. Returning
a disk does not release its held tasks. Revalidation and resumption are
disabled. New tasks created after a verified return can run normally.
An unavailable file alone is not evidence of an offline volume.

Discovery currently supports the macOS Data volume and local disks mounted
below /Volumes that provide a VolumeUUID through diskutil. A previously
unseen offline volume has no verifiable identity. UUID-less external paths
are blocked at execution and cannot be assigned a named hold until identified.
Existing completed work is excluded. Keep audit.db when rebuilding qbtl.db.

### Volume synchronization errors

QBTL logs synchronization failures in installation_root/logs/errors.log.
A failed synchronization rolls back its registry and outage updates and
stops that pass. Already committed tasks keep their results. If logging
fails, QBTL warns on STDERR. A normal outage is not an error.

### Error reporting

The runtime maintains two private logs under the installation root.
Read-only previews do not write diagnostics. QBTL never edits its source.

* logs/errors.log contains one compact JSON occurrence (qbtl.error.v1)
  before dispatch and a result (qbtl.handler.v1) with the same event_id
  afterward. Count occurrences, not lines. A missing result means the
  outcome was not recorded. Existing historical records remain readable.
* DEV/errors.log contains indented JSON diagnostics for generic handling,
  including failed specific handlers. It is created on demand even when
  the developer tools are absent. Each object includes a suggested review
  action, origin, reporting stack, runtime versions, available queue details
  and Git revision when running from a checkout.

Handler completion means the diagnostic or specific handler ran. Check the
operation status and audit.db for the actual outcome. Logging never authorizes
retries, moves or submissions. Failure to write diagnostics falls back to
standard error. A secondary rollback failure retains the original cause.

Keep both logs private. Request objects, HTTP bodies, environment variables
and stack arguments are excluded. Filtering of free-form messages is best
effort. Review paths, torrent names, hashes and other personal details before
sharing an entry. Nothing is uploaded automatically.
