# Reviewing unclassified errors

Run from the repository root with your Perlbrew environment active.

    perl DEV/bin/qbtl-errors scan
    perl DEV/bin/qbtl-errors list
    perl DEV/bin/qbtl-errors show 1

Scan defaults to QBTL_LOG_DIR/errors.log or ~/QBTL/logs/errors.log.
For a different installation or an archived log, pass its path after scan.
Each scan replaces generated/unhandled_errors.json with a snapshot of
that log, grouped by signature and sorted by frequency. Row numbers are
local to each snapshot. First and last seen use Unix seconds. The example
comes from the latest occurrence. Legacy text has no reliable classification
and is skipped, as are operational diagnostics and known errors.

Keep reports local. They can contain private paths and raw error details.
Only the tooling and tests belong in Git. The entire DEV directory is
excluded from release archives. Review each signature before adding a
classification, handler and regression test to core. Older log entries
retain their original classification.

    perl -MTest::Harness -e 'runtests @ARGV' DEV/t/*.t
