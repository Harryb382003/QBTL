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
for missing files. Missing, busy or unreadable directories defer reconciliation
for that queue. Keep audit.db if you need original locations. Put Back is
not implemented. The audit does not enable automatic duplicate moves.
