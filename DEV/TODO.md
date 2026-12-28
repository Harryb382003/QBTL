# QBTL development TODO

## Recovery from a clean start

A clean installation must be able to reconcile a disorganized filesystem without
prior QBTL history. A partial result can be intentional. Document which later
stage resolves each deferred question. Never treat an offline volume as absence.

- [ ] Phase A starts with each eligible torrent and seeks its payload. Account
  for each discovered torrent once. Track unresolved cases and their reasons.
  When this is complete, there should be no unprocessed in-scope local torrent
  left for Phase B. Today's inventory scan alone does not establish this.
- [ ] Phase B starts with remaining payloads. Reuse Phase A associations and
  unresolved candidates. Avoid another blanket torrent search. If no local
  metadata remains applicable, retain the payload as unresolved. Consider
  external metadata lookup separately, with explicit privacy controls.
- [ ] During payload recovery, recognize libtorrent resume data saved with
  a .torrent extension. Match the embedded identity to the client and retain
  historical save paths and piece flags as search clues. Verify actual files
  through the client. Never overwrite live resume data with historical state.
  Test with multiple copies, changed paths and historical pieces absent from
  the current client. Leave the originals in problem_torrents untouched.
- [ ] Defer UNREGISTERED entries before routine recovery work. Revisit only
  in a separate tracker re-upload workflow after higher-volume cases. Confirm
  registration status and tracker requirements before deciding whether to
  recreate the torrent. No automatic recreation or upload.
- [ ] Review storage before adding work to the scan. Local/Parser.pm already
  emits file_index, path, name and size. Process/Local.pm stores summary and
  probe fields. Process/Metadata.pm calls replace_torrent_payload_files,
  whose implementation was not found at cb07b87. The API file tables depend
  on client inventory. Evaluate indexed local manifests versus on-demand
  parsing of keepers. Allow multiple torrents to reference the same file.

## Recovery ADD

- [ ] Start with Process/QBT.pm's payload search and root inference. A probe
  suggests a location. Check the full manifest relative to that location.
  Ignore unrelated files in shared directories. Never assume exclusive
  ownership or require matching directory totals.
- [ ] For every required path accept an existing regular file of the expected
  length or exactly zero bytes. Mark zero as a recovery placeholder when
  positive length was expected. A genuine expected zero is an exact match.
  Missing, inaccessible, ambiguous or wrong nonzero lengths do not qualify.
  Example for 1.6 GB expected at the right path — exact length and 0 B
  qualify, 1 B does not. Never infer a placeholder from failed stat.
- [ ] A full structural match may authorize recovery ADD even if the bytes
  are corrupt. Do not checksum payloads in QBTL before ADD. Preserve MD5
  pre-culling of torrent metadata files. Distinguish recovery from new
  downloads and repairs to already loaded metadata-deficient entries.
- [ ] Establish save paths and client recheck sequencing before automating
  recovery. Let the client verify pieces and repair damaged or absent data.
  Do not skip checking or equate accepted submission with verified content.
  Define how to protect shared files from conflicting repairs.

## Client boundary

- [ ] Inject one $client into generic processing. Preserve qBittorrent as
  the initial implementation. Prefer moving existing functions behind
  that interface over adding pass-through wrappers. Keep client-specific
  CLI names, raw data and migrations compatible.
- [ ] Move total_size == -1 interpretation from Process/Plan.pm to the
  client. Keep it separate from BT_backup file counts. Have the client
  supply protected paths, metadata availability, inventory, submission,
  reconciliation and recheck capabilities. DB/Execution.pm currently calls
  $client->api->submit_one_file and matches qBittorrent reason text.
  Replace those dependencies with client operations and stable state.
- [ ] Keep private merge warnings and targeted refresh logic in the
  qBittorrent implementation. Never repeat a POST to verify an ADD.
- [ ] Later provide native piece verification and repair behind the same
  interface. Parser summaries intentionally omit the raw piece hashes.

## Deferred accessories and test fixtures

- [ ] Optional repository accessory for qBittorrent's external program on
  torrent addition. Remember infohashes even when removed before start or
  with zero downloaded. Warn on repeat encounters. An add hook runs after
  addition. A pre-add warning belongs in QBTL or Find Torrent. Distinguish
  confirmed removal from disappearance. History is optional for recovery.
- [ ] DEV splatter stage 1. A reproducible Bash or zsh script distributes
  fixture torrents across selected available drives, records a reversible
  manifest, runs QBTL from scratch and compares actual and expected results.
  Include shared directories, placeholders and same-size corrupt files.
- [ ] Stage 2. Reproduce the metadata-deficient state in an isolated
  qBittorrent profile. Observe displayed name and total_size independently,
  supply matching metadata and verify recovery through a fresh client query.
