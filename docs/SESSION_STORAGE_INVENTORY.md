# Session storage inventory

Run this first from the checkout on the owner's Mac:

```sh
python3 -I scripts/session-storage-inventory.py --all-missing --out ~/Desktop/nucleic-inventory
```

This uses Python 3.9 or newer and the standard library only. It inventories evidence;
it does not recover or rewrite sessions. The default data root is
`~/Library/Application Support/Nucleic`. The output directory must be new or empty,
outside the data root, and separate from extra roots. Choose a fresh output directory
for another run. Paths are resolved before these checks, including symlinks.

Start with `summary.md`, then inspect each selected session's `<id>/inventory.json`.
`db.sqlite` is a consistent SQLite backup of the live metadata database, including
committed WAL records. The source is opened using a `file:…?mode=ro` URI; SQL queries
run only against the backup. Archive contents are read with `tarfile.extractfile`
streams, never extracted to disk. The command does not compress, unpack, rename,
repair, quarantine, or delete source storage, and never writes a `transcript.jsonl`.
Filesystem reads may update access times according to the filesystem's policy.

## Selecting sessions and backup sources

Choose exactly one selector:

- `--all-missing`: DB sessions with `last_seq > 0` whose standard local directory
  and archive lack a regular canonical transcript; skips ephemeral rows and moved
  tombstones when those columns exist. This tests presence, not transcript validity.
  An unreadable or corrupt archive is treated as suspect and its error is reported.
- `--project <uuid>`: all DB rows in that project, including archived sessions.
- `--sessions id,id,…`: explicit IDs, including unknown IDs, which are marked
  `db_row_missing`. Use complete IDs, not the incident document's short prefixes.

For an initial snapshot copy, a peer's copied `mirrors/` or `sessions/`, or a
mounted Time Machine backup, repeat `--extra-root` as needed:

```sh
python3 -I scripts/session-storage-inventory.py \
  --sessions FULL-SESSION-ID-1,FULL-SESSION-ID-2 \
  --extra-root '/path/to/snapshot/Nucleic/sessions' \
  --extra-root '/path/to/copied-peer/mirrors' \
  --extra-root '/Volumes/backup/2026-09-23-120000.backup/path/to/Nucleic' \
  --salvage-preview \
  --out ~/Desktop/nucleic-inventory-with-backups
```

Time Machine access requires **Full Disk Access** for the terminal/application
running Python. Mount the backup first and give the command a readable snapshot
path. This tool does not mount backups or enumerate unmounted APFS snapshots.
Permission errors appear in inventory `errors`; missing or unreadable evidence
must not be interpreted as proof that a backup never existed. Narrow extra roots
to useful snapshot directories: each selected session searches those trees.

`--copy-candidates-to ~/Desktop/nucleic-inventory-with-backups/evidence` optionally
streams candidate bytes into that subdirectory of `--out`, using names such as
`<id>/candidate-000.jsonl.evidence`. The destination must be strictly beneath
`--out`; existing output is refused. Copies are evidence, not installed history.
The output includes conversation text and a metadata DB; keep it private.

## Reading inventory.json

- `db_row`: all columns from the `session` row, including title, backend,
  `backend_session_id`, `last_seq`, `transcript_path`, `native_transcript_path`,
  `created_at`, `updated_at`, and `archived`. `non_standard_transcript_path` flags
  a path other than `sessions/<id>/transcript.jsonl` (relative to the data root or
  absolute). An existing custom transcript path is also inspected.
- `sessions_state`: path, type, size, mtime and ctime for the session's directory,
  archive, and matching temporary or transaction entries, including `.partial`,
  `.slim`, `.unpack`, `.retired`, `.read`, `.restore`, and quarantine entries.
  Quarantine index files mentioning the ID in their path are included. This is
  observation only; leftovers are never cleaned up.
- `archives`: local and extra-root `<id>.tar.gz` records, with size, mtime, ctime,
  SHA-256 and `members` (name, type, size, mtime, SHA-256 for regular files;
  nonregular members have null SHA-256 and are never followed). Times are Unix
  seconds; ctime is filesystem metadata-change time, not necessarily creation.
  `has_transcript` means a regular `<id>/transcript.jsonl` or root-level
  `transcript.jsonl` exists. `has_render_index_or_settled_sidecars` detects member
  names containing render/settled. `sidecars_without_transcript` is forensic
  evidence consistent with disappearance before archiving, pointing away from
  D3; it does not prove the mechanism. `newest_member_mtime` and
  `newest_member_minus_archive_mtime` compare member timestamps with archive mtime.
- `native_candidates`: native `.jsonl` files from archive
  `claude-home/projects/**`, the local session directory, host
  `~/.claude/projects/*/<backend_session_id>.jsonl`, the recorded native path,
  and matching extra-root evidence. Each includes source path (plus `member`
  for archive entries), SHA-256, physical `line_count`, `malformed_lines`, distinct
  `sessionIds`, first/last encountered timestamps, and
  `filename_matches_backend_session_id`. Counts are real user prompt records,
  assistant text blocks, thinking blocks, tool-use blocks, tool-result blocks,
  and meta lines. Meta means `isMeta` or a type other than user/assistant.
  The prompt rule ports `SessionController.isRealUserPrompt`: reject meta and
  tool-result records, accept string content or text blocks. Native candidates
  rank by filename match, then real prompt count, then line count.
- `canonical_candidates`: regular transcripts from archives, session directories,
  custom DB paths, and extra roots (`<id>/transcript.jsonl` or
  `mirrors/**/<id>*`). SHA-256 and physical line count describe actual bytes.
  `last_seq` comes from the **final physical line**, not the maximum earlier seq;
  an unparseable final line yields null. `db_last_seq`, `seq_difference`, and
  `matches_db_last_seq` provide the backup recovery signal. Exact sequence matches
  rank first, then higher final seq. A matching seq alone does not validate all
  transcript contents or prove completeness.
- `pre_2026_09_24_snapshot_dates`: dates before 2026-09-24 recognized from
  timestamp components of supplied backup paths. Present on archive/canonical
  records and `extra_session_directories`, including directories without a
  canonical transcript. These are path-derived leads, not verified backup dates.
- `errors`: archive/read/traversal failures. Investigate these before drawing
  conclusions. `generator_version` identifies this inventory format.

`summary.md` shows ID, title, DB last_seq, whether the local archive has a
transcript, best canonical candidate and its final seq, and best native candidate.
The full candidate lists remain in JSON. Candidates may contain duplicate bytes
from several locations; provenance is retained for each.

## Preview and next action

**Recover from backups first.** Look for a canonical candidate matching the DB's
`last_seq`, especially a Time Machine snapshot from before September 24. Preserve
that source and compare its contents before a separately authorized recovery.
This script never installs it, lifts quarantine, changes DB rows, or changes seqs.

With `--salvage-preview`, each selected session gets `salvage-preview.md` and
`salvage-summary.json`. The best native candidate supplies a readable dump of real
user prompts, assistant text, thinking, tool calls and tool results. The summary
records source path/member and SHA-256, generator version, generation time,
`originalLastSeq`, and estimated canonical counts for `userText`, `assistantText`,
`thinking`, `toolCallStarted`, `toolCallCompleted`, and `toolResult`. Tool starts
are deduplicated by tool ID; counts describe whole-message blocks, not replay of
ClaudeStreamDecoder or a lossless event reconstruction. No native source yields
an explicit unavailable preview and null provenance.

The summary explicitly lists what native salvage cannot recover: approvals,
notes/setup logs, fileChange, usage/rate limits, deltas, routing notes, original
seqs/timestamps of Nucleic-injected events, and revertEpoch history. Salvage is a
later explicit owner action; the preview is not canonical history.

Exit status is `0` when inventory completes with at least one candidate per
selected session (also when none are selected), `2` when any requested/selected ID
has neither a canonical nor a native candidate, and `1` for a fatal I/O/DB failure.
Argument refusals also use `2`. A zero exit does not assert that recovery is
complete or that `errors` is empty. Source storage can change during an active
app session: the DB is snapshotted, but filesystem reads are not one atomic
snapshot. Prefer a preserved storage copy when comparing forensic evidence.

Run the fixture suite from the checkout:

```sh
python3 -I -m unittest discover -s scripts/tests -p test_session_storage_inventory.py
```
