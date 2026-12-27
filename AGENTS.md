# QBTL invariants

## Infohash integrity

Use QBTL::InfoHash. Never change case, repair, truncate, or compare infohashes case-insensitively. A v1 hash is exactly 40 lowercase ASCII hexadecimal characters. Only explicitly supported client interfaces may also accept an exact 64-character lowercase hash. Only a user-entered v1 text token may have surrounding ASCII whitespace. Never trim paths, stored values, filenames or client responses.

Validate before lookup, storage, planning and execution. Send failures with provenance to the central error handler. Stop work on the affected record and continue independent records. A rejected response cannot prove absence or authorize a new ADD. Never silently rewrite historical records.

## Metadata accounting

Rank promotion candidates primarily by distinct valid infohashes per key. Repeated scans, file copies and metadata variants of one torrent count once. Report physical instances, distinct values and observation frequency separately when useful.

Use Perlbrew Perl, never system Perl. Use common::sense.
