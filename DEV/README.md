# Reviewing unclassified errors

Run from the repository root with your Perlbrew environment active.

    perl DEV/bin/qbtl-errors scan
    perl DEV/bin/qbtl-errors list
    perl DEV/bin/qbtl-errors show 1

Scan defaults to DEV/errors.log under the configured installation root.
If absent, it reads the primary log from QBTL_LOG_DIR or the installation
logs directory. Pass a filename explicitly to bypass configuration loading.
For a different installation or an archived log, pass its path after scan.
Each scan replaces generated/unhandled_errors.json with a snapshot of
that log, grouped by signature and sorted by frequency. Row numbers are
local to each snapshot. First and last seen use Unix seconds. The example
comes from the latest occurrence. Legacy text has no reliable classification
and is skipped. Specific successes stay out of the report. A failed
specific handler appears in the detailed log alongside the original fault.
Use event_id to find the original occurrence and handler outcome in the
primary log. The tool reads one log per scan and never modifies it.

Keep reports local. They can contain private paths and raw error details.
Only the tooling and tests belong in Git. The entire DEV directory is
excluded from release archives. Review each signature before adding a
classification, handler and regression test to core. Older log entries
retain their original classification.

    perl -MTest::Harness -e 'runtests @ARGV' DEV/t/*.t
