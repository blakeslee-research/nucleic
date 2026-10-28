# Incident 2026-10-23: Canary jetsam kill, container API outage, data-loss audit

Hand-off for planning and delegation. Status: investigated, nothing fixed. Line numbers are at
`35a51dccff`; every cited file is identical to the shipped Canary 0.10.3 (1021) `c9459455f3`.

**Update 2026-10-27:** the findings below have since been worked; see [Resolution](#resolution) for what
landed and what remains.

**Verification key:** **V** = verified in code or reproduced by the investigator; **W** = reported
by an audit worker and not re-verified (treat as a lead); **E** = established from host
evidence (diagnostic reports, logs, on-disk state).

## 1. What happened

| When (PDT) | Event | Evidence |
|---|---|---|
| Oct 22 20:55 | Canary 1021 pid 49384 launches. | launchd |
| Oct 22 22:09 | 1.5 GB footprint, 5,920 VM regions; 7 container VMs hold 18.7 GB. | `JetsamEvent-2026-10-22-220905.ips` |
| Oct 22 22:13–22:45 | `file_table pressure_critical`: up to 111k of 245k open files, one VM holding ~70k. | unified log, `container.health` |
| Oct 22 22:36 | 6.9 cores: 17 threads in `LaneCapturer.walk`; TREEWATCH events=728k. | `cpu-reports/cpu-2026-10-23T05-36-13Z.txt` |
| Oct 23 00:17–00:23 | **Every Claude session in the shared control container fails**: 10/10 `api_retry`, `error_status: null`, then `ECONNRESET`. The orchestrator run (3.5 h, $430) ends. | session transcripts CAAF084B, 47D1D041, 20BFEDCF, F04C2B47, E11F5763 |
| Oct 22 22:06 → Oct 23 05:56 | 137 GB of file-backed writes (4.8 MB/s), mostly `persistHeads` → `atomicWrite`. | `nucleic-canary_2026-10-23-055635_octopus.diag` |
| Oct 23 15:00:31 | **Jetsam kill**, `low-swap`, at 91–93 GB resident with 500,582 VM regions (~186 KiB each). No `.ips` crash report. | `JetsamEvent-2026-10-23-150106.ips`; launchd `OS_REASON_JETSAM` |

This is the 4th jetsam kill since Oct 19. The first three were the NW send queue
(`MeshUnboundedSendQueueJetsam`), which 1021 caps at 512 MiB per connection. This kill has a
different allocation shape: ~186 KiB blocks, consistent with lane chunk frames, versus ~6.5 MB
frames then.

The two incidents are separate. The API outage was 14.5 h before the kill.

**On-disk state after the kill (E):**
- Clean: SQLite `quick_check`, every shard-store JSON file, `gzip -t` of recently rewritten archives, and `git fsck --connectivity-only` of the main repo.
- Stale `.git/objects/info/commit-graphs/commit-graph-chain.lock` left by a host `git commit-graph write` SIGSEGV (Oct 22 19:14, `git-2026-10-22-191432.ips`).

## 2. Confirmed existing customer data loss (E)

**Transcripts lost.** 7 archived sessions in project `39E59D6F` (July, titles "Cloud Runner
Lifecycle Debug", "Main Actor Code Review", "Connection Indicator Update", "Cloud Runner Fixes",
"Sidebar Menu Entry Update", "Disable Covalence Toggle", "NAROS N3 Documentation Review"):
- Their `sessions/<id>.tar.gz` archives, written Sep 24 16:21 during the one-time re-slim pass (63375bea2d), contain `claude-home/` but **no `transcript.jsonl`**.
- The DB says they had 35–2,934 events.
- No other copy exists on disk, and every other archive (2,491) has its transcript.

**Mechanism:** undetermined; D1 and D3 below both fit.

**Recovery:**
- Time Machine (network destination on atlas, `IRONWOLF-1-TM`) may still hold a pre-Sep-24 copy. Listing it needs Full Disk Access.
- The native Claude transcripts survive inside each archive's `claude-home/projects/**/*.jsonl`.

## 3. Issues

### P0: customer data loss, reachable in normal operation

| ID | Issue | Where | Status |
|---|---|---|---|
| D1 | **Compress loses the session on interruption.** The archive is published, then the session dir is deleted recursively, which is not atomic. A kill mid-delete leaves a partial dir, and "directory wins" then deletes the good archive on next hydrate, or the next sweep re-compresses the partial dir over it. A `removeItem` that throws midway (EBUSY/ENOSPC) runs the `catch`, which deletes the archive and keeps the partial dir, with no kill needed. | `SessionStorageArchiver.swift:302-312, 469-476` | V |
| D2 | **Extract loses the session on interruption.** `tar -xzf` writes straight into `sessions/<id>/`. A kill or ENOSPC leaves a partial dir, and the next call deletes the archive. | `SessionStorageArchiver.swift:478-486` | V |
| D3 | **Archive validation only proves the archive is listable.** The member list is built with a `FileManager.enumerator` that silently skips unreadable entries. `slimArchive` re-archives an extraction and `rename(2)`s it over the original with no member or size comparison. | `SessionStorageArchiver.swift:319-385, 395-433` | V |
| D1–3 exposure | ~112 archives cycle (unpack → re-compress) every 30 min on this host (E). Mesh reads and hydration unpack them (W: `AppStore.swift:5215, 27530`), so the dangerous windows are exercised continuously. | | |
| D4 | **Lane capture turns a failed read or partial listing into a streamed `.delete`.** `read()` returns nil on `stat` or `contents` failure (EMFILE/EACCES/iCloud dataless files), and an unlisted shadow path is treated as removed. `git ls-files` **exits 0** while omitting unreadable dirs (V: reproduced, git 2.47, only a stderr warning). `walk()` is silently partial or empty. `seed` drops unreadable files, and the follower's `finishReset` then deletes them. Many worktrees here live under iCloud Drive. | `LaneCapturer.swift:97-102, 116-133, 148, 176-188, 291-312`; `LaneReplica.swift:538-542` | V (capture), W (reset) |
| D5 | **The walk fallback ignores `.gitignore`.** A git timeout or failure lists `.build`, `node_modules`, `.env` etc. These stream as writes and overwrite followers' own ignored files; when git recovers they stream as a mass delete. | `LaneCapturer.swift:97-133` | V (code), W (follower effect) |
| D6 | **The follower's pre-overwrite backup fails open.** `prepare` returns Void and uses `try? copyItem`. The backup stamp is fixed per replica lifetime, so a second backup of the same path collides and silently skips. An unreadable local file means no backup. Directory removal is recursive. The file is overwritten or deleted regardless. | `LaneReplica.swift:756-780, 927` | V |
| D7 | **One undecodable transcript line hides the whole history.** `TranscriptReader.read()` throws on any bad line (torn tail, or an **unknown event kind**), and `prepareSession` maps that to `[]`. `TranscriptWriter(appendingTo:)` does no torn-tail repair. All channels share one data root on macOS (`NucleicPaths.swift:51-53`), so an older Beta opening Canary-written kinds (`stepStarted`/`stepCompleted`) should see empty chats. Confirm whether on-disk kinds are gated (the code comment covers only the wire). | `TranscriptReader.swift:44-88`; `AppStore.swift:5217`; `AgentEvent.swift:793-800` | V (code) |

### P1: data loss in narrower conditions (W: verify before scheduling)

| ID | Issue | Where |
|---|---|---|
| D8 | **Autoship can strand the user's uncommitted root-checkout work.** It goes into `git stash` with no journal; a kill before pop leaves it hidden, and nothing restores or surfaces it at launch. A kill mid-merge leaves MERGE_HEAD, which wedges autoship for that target. | `WorktreeManager.swift:829-940, 987-995` |
| D9 | **Nvrsion promote can discard uncommitted tracked edits.** It runs `reset --hard HEAD` / `checkout trunk -- files` in the user's root checkout with no dirty-tree guard (feature-gated). | `NvrsionTrunk.swift:480-548, 600-710` |
| D10 | **Revert can leave a corrupt transcript.** `TranscriptWriter.truncate(to:)` rewrites the canonical transcript in place (seek 0, write, truncate). | `TranscriptWriter.swift:153-171` |
| D11 | **Native-transcript restore overwrites in place, non-atomically.** | `HydrangeaRestore.swift:388` |
| D12 | **Worktree reclaim can commit a mid-rebase/merge tree.** It commits and force-removes without checking `operationInProgress`, then may `branch -D`. | `WorktreeManager.swift` ~`1460-1490` |
| D13 | **Files over 256 MiB are deleted on followers.** They are digest-only writes, and the follower removes its copy. | `LaneReplica.swift:650-662`; `LaneCapturer.swift:314` |
| D14 | **Parked (withheld) edits lose protection on owner restart.** They are in memory only, so after SIGKILL the reseed resets them onto the lock holder. | `ImplicitPathLocks`, `HydrangeaNodeLanes.swift:482-499` |
| D15 | **Reset listings aren't verified.** No check against `treeID`, and no part count or `frameSeq` check (defense in depth). | `LaneReplica.swift:382-387, 538` |
| D16 | **Orchestra supervisor recovery re-dispatches interrupted workers at least once.** Non-idempotent steps (push, merge) may repeat. | `AppStore.swift:4741-4830` |

### Memory: the cause of the jetsam kills

| ID | Issue | Where | Status |
|---|---|---|---|
| M1 | **Unbounded lane outbox (leading suspect).** Each per-follower outbox is an `AsyncStream` with the default unbounded buffer. Capture-driven lanes enqueue chunk-bearing frames with no depth check (only `pumpSession` is paced). In 1021 the sink parks in `waitForOutboundCapacity` above 8 MiB, the backlog stops moving, so the shed never trips and frames accumulate here. | `HydrangeaNodeLanes.swift:1454-1456, 1626-1631, 1655-1674`; `ConnectionHandler.swift:1708` | V (mechanism); attribution unproven |
| M2 | **Stall re-attach amplifier.** A follower re-attaches after 15 s without frames (keepalives sit in the same parked outbox). Each re-attach does a whole-tree `flushNow(scope: nil)`, opens a second outbox (the old one keeps draining), and replays the ring. After a reset, the follower's ack names every chunk, which is re-read and re-sent unpaced. | `HydrangeaNodeLanes.swift:133, 461-473, 1920`; `LanePublisher.swift` ~`268` | V (re-attach, flush), W (receive) |
| M3 | **The op-log ring under-counts.** It ignores `nativeAppend` bytes (≤1 MiB each, 4,096 ops), so it's up to ~4 GiB per lane, refilled from offset 0 on each reset. | `LaneOpLog.swift:48-65`; `LaneOp.swift:21` | V |
| M4 | **Relay, Multipath and RUDP channels get no back-pressure.** They report `outboundBacklogBytes == nil` (protocol default), so there's no deferral, gate or shed; the relay WebSocket send buffer is unbounded. This is the Oct-19 bug one layer down, for sessionList, dashboard, events and transcripts. | `FrameChannel.swift:33`; `RelayListener.swift:321`; relay WebSocket send stream | V (nil), W (buffer) |
| M5 | **Shard-store metadata churn.** Every publication strict-loads, decodes, re-encodes and rewrites the whole `heads.json` (13.6 MB) and `retention-roots.json` (19.4 MB) for project `5AE5DAAD`: 52–91 MB decoded per commit. Retained roots, tombstones and `.retired` records are never compacted (`normalized()` only sorts; shipping GC is `.orphanOnly`). This explains the 137 GB of writes (~415 GB/day of SSD wear at this rate); it is transient, not retained. | `HydrangeaShardStore.swift:519-540, 2617-2628, 3825, 4389` | V (sizes, E), W (costs) |
| M6 | **`LaneCapturer.walk` CPU runaway.** O(files×scope), scope check after `stat`, no `.gitignore`. A likely trigger is the git argv of `:(literal)` pathspecs from watcher floods hitting E2BIG. Known gotcha `LaneCapturerWalkFallbackRunaway`; a fix is in progress in session F04C2B47. | `LaneCapturer.swift:87-133` | V |

### API outage (Oct 23 07:17–07:23Z): undetermined

`error_status: null` means the CLI-to-proxy connection itself failed. The proxy's own errors return 502, 503, 504 or 429. Logs from that hour had rotated out.

| ID | Candidate | Where | Status |
|---|---|---|---|
| A1 | **Proxy listener can die while leases say it's live.** Liveness is never checked on re-lease (`tokenProxyIsActive` only reads the lease count). An `await` gap in acquire/release lets an old `stop()` unlink a new listener's socket. An orphaned proxy's `[weak self]` handler closes every request with no status. | `ApprovalServerRegistry.swift:80-150, 165-175`; `ControlSocketServer.swift:164, 248`; `ClaudeTokenProxy.swift:698-702` | W (V: refcount logic) |
| A2 | **Host vsock→unix relay fails per connection under fd or accept-backlog pressure.** The proxy runs on a 2-thread NIO group with listen backlog 128. | `UnixSocketRelay.swift:211-257`; `ControlSocketServer.swift:32, 268` | W |
| A3 | **No logging on the path.** `ControlSocketServer` has no logger; proxy lifecycle logs at `.debug`; `claudeauth`/`mesh-backpressure` at `.info` aren't persisted. This is why the incident is undiagnosable. | as listed | W |

### Hygiene

| ID | Issue |
|---|---|
| O1 | **Stale git lock.** `commit-graph-chain.lock` + `tmp_graph_*` from the git SIGSEGV block future commit-graph writes in the main repo (fsck is clean). Remove both. |
| O2 | **Shard temp files are never swept.** `atomicWrite` `.tmp-*` files are filtered out by readers but never deleted, so each kill can strand a 13–19 MB temp (W, `HydrangeaShardStore.swift:2146-2174`). |
| O3 | **Orphan session dirs.** 23 session dirs have header-only transcripts and no DB row (leaked storage). |
| O4 | **`atomicWrite` isn't fully durable.** It ignores `open`/`fsync` errors and never fsyncs the parent dir (power-loss durability only). |

## 4. Immediate actions (owner decisions)

1. **Snapshot** `~/Library/Application Support/Nucleic/sessions/` now (D1–D3 run continuously), and try Time Machine recovery of the 7 transcripts in §2.
2. **Kill switch** for the idle-session compress sweep and the mesh/hydration unpack cycle until D1–D3 ship.
3. **Decide** whether atlas should keep following root lanes from this host until D4–D6 ship. A follower is where those deletes land.
4. **Don't open this data root with an older channel build** (Beta) until D7 is resolved.
5. **Remove** the stale git commit-graph lock (O1).

## 5. Suggested workstreams

| Stream | Scope | Notes |
|---|---|---|
| WS1 Session storage integrity | D1, D2, D3, D10, D11, O3 | **Ship first.** Staged extract into `.<id>.unpack/` + rename. Tombstone-rename the dir before delete. Treat dir+archive as ambiguous and reconcile by member list. Validate the member set before replacing an archive. Add a one-time scan to quarantine archives without a transcript. |
| WS2 Lane safety | D4, D5, D6, D13, D14, D15 | **Never delete on a degraded observation.** Treat git stderr warnings and fallback/timeout as "skip capture, keep the shadow". Never walk inside a git repo. Retry failed reads instead of deleting. Make the backup transactional (unique name, verified copy, abort the apply on failure). Verify `treeID` on reset. Needs fault-injection tests (EACCES, EMFILE, dataless iCloud files, git timeout). |
| WS3 Transcript robustness | D7 | Tolerate and report a torn tail; truncate to the last `\n` on `appendingTo`. Map unknown kinds to `raw` on disk reads. Never surface a decode error as an empty history. |
| WS4 Memory bounds | M1–M4 | **Byte-bounded outboxes** that pace captures (coalesce instead of queue). Count `nativeAppend` in the ring. Don't open a new outbox or replay while the old one is parked. Backlog accounting for the relay, Multipath and RUDP channels. |
| WS5 Shard metadata | M5, O2, O4 | Incremental or append-only heads/ledger with compaction; tombstone and retired-root pruning; batch publications; sweep `.tmp-*`; checked fsync. |
| WS6 Git-op recovery | D8, D9, D12, D16 | Journal stashes; refuse destructive ops on dirty or mid-op trees. |
| WS7 Observability | A1–A3, M1 confirmation | `.notice` lines for proxy lifecycle, `ControlSocketServer` rejects/closes, relay errno. A periodic footprint + total-outbox-bytes line. An automatic `vmmap`/memgraph when footprint passes N GB. A guest-side `:9098` probe. Then confirm M1 (expect ~186 KiB `Data` blocks under `AsyncStream<LaneFrame>`) or M4 (blocks under the relay WebSocket) on the next growth. |
| WS8 CPU | M6 | Already in progress (session F04C2B47). |

## 6. Open questions

- Was M1 the retained memory? Needs a memgraph taken while the app is growing; the relaunched process sat at ~1 GB at first.
- What broke the container proxy path at 07:17Z (A1 vs A2)? Only answerable after WS7.
- How did the 7 Sep-24 transcripts disappear (D1 vs D3 vs an older storage layout)?
- Did atlas (lane follower) lose files during the 17 h of degraded capture? Inspect atlas's lane backups and worktrees.
- Which component ran `git commit-graph write` with Xcode's git, and why did it segfault (NULL `strcmp` in `write_commit_graph`)?

## Resolution

Status as of 2026-10-27, on `dev`. The incident was worked in three waves. Wave 1 landed as five
commits: `9079530712` (LaneOpLog ring accounting, M3), `e323ac134f` (session-storage inventory
script), `902f1929eb` (diagnostics), `498dc59a00` (root-lane follower policy) and `d060751cab`
(session storage containment and the data-root format-version guard). Waves 2 and 3, plus the
2026-10-25 file-table crash fixes ([INCIDENT_2026-10-25_CANARY_FILE_TABLE.md](INCIDENT_2026-10-25_CANARY_FILE_TABLE.md)),
landed together as ONE commit, `2f5f9f98d1` "Nucleic: Hydrangea Platform Conversion" (123 files). They
were prepared as seven concern slices, but the commit gate was down when they were to be landed, so the
notes below, condensed from those slice messages, are that commit's record of what changed and why. The
same commit carries one small Darwin-only test fix (`HydrangeadCoreTests`: the host-launch test compares
the launched shell's working directory through `realpath(3)`, because `/tmp` is a symlink to
`/private/tmp` on macOS and `resolvingSymlinksInPath()` strips the prefix).

Each "Verified" line states what the slice's message states. Linux means the build container (the whole
hydrangea package builds with `--build-tests`; the full serial run passes 4,274 Swift Testing tests + 36
XCTest). Darwin means the owner's Mac through `host_exec` with `--build-system native` (the full
`make test` passes 4,240 tests; the hydrangea SDK's full suite passes 4,190 tests serially; `make dev`
builds the app), with no failure outside the known load-sensitive suites listed under "Watch items and
deferred work", which pass in isolation.

### Containment and diagnostics (wave 1)

Interim measures that made the data root and the lanes safe while the real fixes were built. Owner
decisions are dated 2026-10-25.

- **M3** (`9079530712`). `LaneOpLog` attributes each entry its chunk bytes + the op's inline payload
  (`LaneOp.payloadBytes`) + `LaneSealer.approximateSize(of:)`, so `nativeAppend` is counted twice and
  errs safe. The counter is `heldBytes`; `evict()` no longer keeps a last-entry exemption, so a single
  200 MiB capture is no longer held whole (at the op limit a lane could hold ~4 GiB, against a 64 MiB
  budget). An oversized write op keeps its record and drops its chunk bytes (the publisher falls back to
  `capturer.chunkBytes`, then an explicit reset); an oversized inline op becomes a replay barrier
  (`replayFloor`) so earlier cursors reset explicitly. `chunk(_:)` is O(1) through a
  `[chunkID: opSeq]` index.
- **Section 2 recovery** (`e323ac134f`). `scripts/session-storage-inventory.py` is a read-only inventory
  and salvage preview for the seven archives without a transcript (guide:
  `docs/SESSION_STORAGE_INVENTORY.md`). Owner decision: recover from backups first, then offer
  native-history salvage with explicit provenance, never silently manufacturing a canonical equivalent.
  It never writes into the data root and never writes a `transcript.jsonl`.
- **A3 and M1 confirmation, part of WS7** (`902f1929eb`). Always-on counters and durable lifecycle logs,
  no behaviour change: queued/sent bytes per follower outbox with a high-water mark,
  `ConnectionBacklogSnapshot`, relay room-socket buffered bytes (`diagnosticBufferedBytes`, which does not
  engage the shedding gate), `HydrangeaNode.queueDiagnostics()`, a 60 s `ProcessFootprintReporter` line
  (`com.nucleic/footprint`), and `.notice` lifecycle logs for the approval proxy, token proxy and control
  socket, limited to 5 lines per 60 s per site. Owner decision: always-on lightweight counters and durable
  lifecycle logs now; threshold-triggered captures (the automatic `vmmap`/memgraph) stay a later opt-in.
- **Immediate action 3, D4–D6, D13, D15 interim** (`498dc59a00`). `LaneFollowerPolicy` is `destructive` or
  `nonDestructive`; `default(for:)` is `nonDestructive` for `.projectRoot` only. Under it `LaneReplica`
  judges every operation against the disk and parks deletes, reset omissions, digest-only writes onto an
  existing file and renames of an existing source as `PendingReconcile` records; a pure add applies; an
  overwrite applies only for an unmodified copy with a verified pre-image backup. The Mesh Viewer shows
  "N files pending reconcile on <host>". Owner decision 2026-10-25: pause destructive apply on root-lane
  followers until those paths pass fault-injection tests, but let overwrites of untouched copies through.
  The lane-safety subsection below supplies the fixes and the suite; the policy default is unchanged.
- **Immediate actions 2 and 4, D1–D3 and D7 exposure** (`d060751cab`). `SessionStorageSettings.archiveMutations`
  defaults OFF and gates every mutation call site in `AppStore` (compress, slim, runtime prune, the manual
  reclamation and full-storage branches). Archived chats stay readable:
  `SessionStorageArchiver.withStagedSession` and `restoreForHydration` extract into `.<id>.read/` /
  `.<id>.restore/` and keep the archive. `DataRootFormatVersion` stamps `format-version.json`
  (`currentVersion` 1; bump it whenever the on-disk transcript, database or archive format gains records an
  older reader cannot understand); a higher stamp puts an older build in read-only mode (read-only
  `GRDBMetadataStore`, read-only `TranscriptWriter`, every send entry refuses with `DataRootReadOnlyError`,
  an amber READ-ONLY strip, `dataRootReadOnlyNotice`). Owner decisions 2026-10-25: disable archive
  mutations but keep archived chats readable; keep the shared root with tolerant readers plus an explicit
  guard so an older build refuses to WRITE a root a newer build advanced.

Verified: `9079530712` on Linux 21 tests in the LaneOpLog filters, on Darwin the SDK lane filter (374 tests
in 61 suites); `e323ac134f` by 15 tests under `python3 -I -m unittest`; `902f1929eb` on Linux the node
diagnostics, ControlSocket, ClaudeTokenProxy and Relay filters, on Darwin the SDK filter (374 tests) and the
root filter, and the app builds; `498dc59a00` on Linux the LaneReplica, L1 and Wave3 filters (51 tests), on
Darwin the SDK lane filter (374 tests in 61 suites), and the app builds; `d060751cab` on Linux the archiver
harness against GNU tar (26 checks) and the SDK Transcript filter (66 tests), on Darwin the root filter (362
tests in 20 suites) and the full `make test` (4,120 Swift Testing tests + 53 XCTest) with no failure in any
file the change touches (HydrangeaGateCoordinator, TerminalHost, MeshDispatchCloudflaredAdoption,
TraceVMEndpointSecurityWiring and OrchestraSupervisorLock failed only under full-suite load and passed twice
in isolation), and the app builds.

### Session storage integrity (D1–D3, D7, D10, D11, O3; WS1 and WS3)

Owner decisions 2026-10-25: archive mutations stay off by default until these fixes land with
fault-injection tests (the switch itself is unchanged, so with it off reconcile only classifies and logs);
archived chats stay readable; tolerant readers on the shared root; quarantined storage is evidence, and an
explicit user delete is the only thing that removes it.

- **D1, D2, D3.** `SessionStorageArchiver+Transaction` makes compress and extract one verified transaction
  and owns every name a session's storage can take under `sessions/` (`.<id>.tar.gz.partial`, `.verify`,
  `.unpack`, `.retired`, `.deleting`, `.quarantine-<UTC>`, plus containment's staging names). Compress
  writes the partial and proves it member for member (`tar -tzf` must list exactly the walked members; an
  extraction into `.verify` must match every member's type, size, SHA-256 and link target; a required member
  such as `transcript.jsonl` must be present before anything is written; a walk that cannot read an entry
  fails instead of listing less), fsyncs it and the parent, renames it into place, then renames `<id>/` to
  `.<id>.retired` (the commit point) and deletes that. Extract stages into `.<id>.unpack/` and publishes by
  rename. `slimArchive` replaces the original by one rename only after the new archive verifies against the
  pruned directory. No path deletes an archive. `ReconcileRule` orders what an interrupted transaction left
  and runs at the start of every entry point (scope `.full`, `.leftovers` or `.reportOnly`).
- **The seven lost transcripts, going forward.** `AppStore+SessionStorageIntegrity` runs once per launch
  before the first compress/slim/prune sweep: a chat the DB says has events must have `transcript.jsonl` in
  its directory or listed in its archive, otherwise it is recorded in `sessions/.quarantine/<id>.json` and
  every automatic storage pass skips it. A read-only root writes neither records nor the cache.
- **D7.** `TranscriptLineDecoder` classifies each canonical line as an event, an unknown kind kept losslessly
  as raw (`AgentEvent.tolerateUnknownKindsKey`, a disk-only opt-in; wire decoders never set it, so a peer
  still refuses kinds it cannot understand, which answers the question of whether on-disk kinds are gated),
  an event recovered from behind torn bytes, or corrupt (reported and skipped). `TranscriptReader.read()` is
  tolerant and `readWithReport()` returns a `TranscriptReadReport`; only an unreadable file or a header that
  does not decode (`headerCorrupt`) throws. `TranscriptTailRepair` runs only from
  `TranscriptWriter(appendingTo:)` and copies a torn tail to `<name>.torn-<offset>-<UTC>.bin` before
  truncating. A header that does not decode opens the chat with a read-only writer and a `headerCorrupt`
  quarantine record, leaving the file alone.
- **D10, D11.** `DurableFileReplace` stages a new file beside the destination, fsyncs it, checks the size and
  renames over the destination.
  `TranscriptWriter.replace(keepingThroughSeq:header:boundary:refuseToDropEvents:expectedRetainedEvents:)`
  keeps a byte prefix of the file instead of re-encoding from memory, so a revert cannot write an empty
  in-memory history over a file that holds events. `TranscriptMirrorStore.truncate`, `HydrangeaRestore`
  (streams the segment chain into a staged file) and `HydrangeaSessionResuscitator` (`moveOver` instead of
  remove-then-move) use the same discipline.
- **O3.** `SessionOrphanInventory` is a dry run that never deletes. A missing row plus a header-only
  transcript is a candidate, proven unowned only when every ownership check is clean; proven entries are
  moved by atomic rename into `sessions/.orphans/` after a durable manifest. Nothing calls it on its own.

Verified: Linux builds the whole hydrangea package with `--build-tests` and the full serial run passes 4,274
Swift Testing tests + 36 XCTest (one racy test fixed afterwards); new suites include
`SessionStorageTransactionTests` (12 tests in 4 suites, with a crash matrix that snapshots the sessions root
at every fault point and real interruptions with a SIGKILLed tar and an ENOSPC root),
`SessionOrphanInventoryTests` (8), `TranscriptToleranceTests` (12), `TranscriptReplaceTests` (16) and
`DurableFileReplaceTests` (21). Darwin: the full `make test` passes 4,240 tests with no failure outside the
known load-sensitive suites, and the hydrangea SDK's full suite passes 4,190 tests serially.

### Lane safety (D4–D6, D13–D15; WS2)

Owner decision 2026-10-25 (the previous lane commit `498dc59a00`): root-lane followers stay paused
(`LaneFollowerPolicy.nonDestructive`, with overwrites of unmodified copies allowed) until these paths pass
fault-injection tests. The change supplies the fixes and the acceptance suite and does not change that
policy default.

- **D4, D5 (owner).** `LaneListing` carries `Completeness` (`complete`, `notRepository`, `degraded(reason)`).
  Inside a git repository only git lists, and a failure, a timeout or anything on git's stderr is a degraded
  listing with no paths, never the disk walk; only a root git says is not a repository is walked.
  `LaneCapturer.seed(_:retaining:)` refuses a degraded listing (`LaneSeedOutcome.refused`); a listed path
  that cannot be read is seeded as `LaneEntry.unavailable` and is uncertain. `capture` changes nothing on a
  degraded listing and removes a path only when `lstat` says it is gone (ENOENT, ENOTDIR).
  `LanePublisher.reset` sends an uncertain path without its chunk list so a follower keeps its bytes. All
  file system calls go through `LaneFileSystem` (each throwing `LaneFileError` with the errno; Darwin's
  `SF_DATALESS` is reported, never read), which is also the fault-injection seam, since a scratch container
  runs as root and `chmod` cannot inject EACCES.
- **D15 (follower).** A reset is held until its parts prove it arrived whole (every index exactly once, one
  tree ID equal to `reset.manifestID`, and `LaneEntry.treeID(assembled)` equal to it); anything else is
  dropped (`resetsRejected`) and the tree is untouched.
- **D6 (follower).** `finishReset` is two phases: the first changes nothing and backs up and verifies the
  pre-image of every path the reset will remove or overwrite; the second is announced by
  `apply-intent.json`. `LaneBackup.preserve` copies a path into its own `<ms>-<opSeq>-<uuid8>/<path>`
  directory, fsyncs, renames, reads back and compares the digest, so two backups of a path never collide and
  an unreadable or cloud-only file is never "backed up" by skipping it. A failed apply no longer advances
  the cursor: `state.blocked` (`LaneApplyBlock`) holds the lane and every later frame retries it.
  `HydrangeaNode.laneApplyBlocks()` exposes the blocks beside the pending reconciles.
- **D13.** Digest-only writes keep whatever the tree has and are reported ("oversized" or "unavailable").
  `unwrittenPaths` records paths the lane never wrote that a non-destructive replica parked, closing the
  `localEdit` hole in the previous change.
- **D14.** `ImplicitPathLocks` persists its parked set to
  `<durabilityStoreRoot>/convergence/parked/<namespace>/parked.json` and sets each newly parked path's local
  version aside through `LaneBackup`. After a restart `startServing` reads the set back (`restoredParked`,
  judged against the checkout's current content) and seeds with `LaneCapturer.seed(_:retaining:)`; `capture`
  withholds every parked path.

Verified: Linux passes the full serial run (4,274 Swift Testing tests + 36 XCTest) plus purity 180/8,
convergence 549/0 and protocol-abi 541/541; the new suites are `LaneCapturerDegradedTests` (16),
`LaneReplicaResetVerifyTests` (6), `LaneReplicaBackupTests` (11), `ImplicitPathLocksPersistenceTests` (8),
`HydrangeaNodeLanesParkedRestartTests` (2) and the acceptance suite `RootLaneDestructiveGateTests` (10 tests,
each run with the follower `.destructive` and `.nonDestructive` on a real owner node and a real root-lane
follower node over real directories, asserting what is on the follower's disk and in its pending-reconcile
records). Darwin: the SDK lane filter passes 166 tests, the full `make test` passes 4,240 tests with no
failure outside the known load-sensitive suites, and Xcode's compiler rejected three logger autoclosures in
`LaneCapturer` that captured mutating `self`, now bound to locals first.

### Outbound byte budget (M1, M2, M4; M3 was fixed in wave 1; WS4)

Owner decision: a hard cap of 256 MiB per peer device and 1 GiB per process, bytes reserved before a frame
exists so a slow peer stalls its own producer instead of growing a queue; protocol order and wire format are
untouched.

- **Budget.** `OutboundByteBudget` (HydrangeaProtocol) keeps an `OutboundByteAccount` per peer device
  (anonymous ones before the handshake count in the process total) with `reserved` and `inFlight`. Bulk
  producers (lane frames, transcript batches) use `tryReserve` / `reserve`, which succeed only below the limit
  minus headroom; control sends use `admitsControl` against the full limits and a refused one sheds the
  connection. It is lock-based, not an actor, because `FrameChannel.send` must stay synchronous.
  `HYDRANGEA_OUTBOUND_BUDGET=off` lifts the limits and keeps the accounting (the rollback).
- **M4.** `FrameChannel` gains `bindOutboundAccount`; `OutboundBacklog` gains bind/close.
  `RelayRoomSocket.send(_:onWritten:)` completes exactly once, written or abandoned, so the relay WebSocket's
  send buffer is bounded and released. Relay, RUDP and Multipath channels now report their own backlog, and
  LAN, NIO and FD channels bind and close theirs, so `ConnectionHandler` has something to defer, gate or shed
  on. RUDP's output buffer is consumed by offset and Multipath removes an acked prefix in one operation
  (both were quadratic).
- **M1.** `HydrangeaNodeLanes` replaces the unbounded `AsyncStream` with an actor-held FIFO per follower of at
  most `outboxWindow` (4) admitted frames plus header-sized ones. `produce()` reserves on the follower
  device's account and refuses when the peer or process budget is past its bulk limit; the refused follower
  is parked and caught up when its outbox drains or its budget frees, and one follower's park never holds
  another up.
- **M2.** `LanePublisher` no longer produces everything at once: every producing call takes an `Admission`
  closure asked once per frame before it is sealed, and `catchUp` derives what is owed in order (reset
  parts, chunks the acks named missing through a bounded 262,144-ID queue with an in-flight ledger, then the
  ring's ops after `producedOpSeq`). A follower behind the ring is reset explicitly (`stats.budgetResets`). A
  re-attach supersedes the outbox (queued frames dropped and released) and the stall allowance doubles (15,
  30, 60, 120 s) with each re-attach that brings no frame.
- **Diagnostics.** `HydrangeaNode+QueueDiagnostics` adds `reservedBytes`, `parked` and `admissionsRefused` per
  outbox and stops double counting a relay room's share.

Verified: Linux passes the full serial run (4,274 Swift Testing tests + 36 XCTest), purity 180/8,
convergence 549/0 and protocol-abi 541/541. New suites include `OutboundByteBudgetTests` (34),
`RelayBacklogAccountingTests` (8), `SyncHostBudgetTests` (6) and `LanePublisherAdmissionTests` (7); the soaks
are `SyncHostBudgetSoakTests` (3), `HydrangeaMeshBudgetSoakTests` (2) and `RootLaneDestructiveGate1021Tests`
(1, run with both follower policies: a 1021-style run of 30 captures against a slowly draining follower on a
private small budget stays under budget and every follower converges). Two racy tests were fixed
(`OutboundByteBudgetTests.waitersAreGrantedInArrivalOrder`; `HydrangeaNodeLanesWave3Tests`, which now waits
on `stats.worktreesAttached`). Darwin: the full `make test` passes 4,240 tests with no failure outside the
known load-sensitive suites, and the hydrangea SDK's full suite passes 4,190 tests serially (Wave3 three
times in isolation).

### Token-proxy path (A1–A3; WS7)

The 07:17Z cause was never confirmed, and the logs from that hour had rotated out. This change fixes the
ownership races, which are real regardless of what broke then, and adds evidence. It changes no capacity
constant, admission limit, deadline, thread count or backlog; a capacity change needs its own proposal once
the numbers exist.

- **A1.** `TokenProxyLifecycle` (HydrangeaPluginClaude) is one slot per canonical socket path, in a phase
  (stopped, starting, listening, stopping, failed/unhealthy) whose transitions are installed on the actor
  before their first `await` and carry a generation, so a late completion changes nothing.
  `tokenProxyIsActive` now asks the listener (`TokenProxySocketIdentity`), a lease survives a dead listener,
  and the next acquisition repairs it without inflating the count. `ApprovalServerRegistry` drives it, and an
  orphaned handler answers 503 instead of a bare EOF. `ControlSocketServer`'s Unix listener claims its path
  with `ControlSocketUnixClaim` (an exclusive `flock` on `<path>.lock` plus the bound socket's device, inode
  and ctime), so a stop unlinks only the socket whose identity still matches.
- **A2.** `ControlSocketTelemetry` (observation only): failure counters, an errno table, histograms, a
  bounded ring of recent events, active-connection counts and `ControlSocketBridgeCounts` parsed from the
  guest bridge. Vendored containerization patch #24 (PATCHES.md) adds `UnixSocketRelayTelemetry` to the host
  vsock-to-unix relay (failure counters by kind, a `kind:errno` table, connect-latency and relay-lifetime
  histograms, started/completed/active/peak counts, a rate-limited `relay-telemetry` warning line).
  `scripts/diagnostics/proxy-pressure-harness.py` gathers evidence (ramp, slow, idle and low-RLIMIT_NOFILE
  scenarios) before anyone changes a constant, and never sends a credential.
- **A3.** `ProxyHealthLog` is a persistent, bounded, versioned JSONL log written by typed events at explicit
  call sites. `ClaudeTokenProxy` answers `GET`/`HEAD /__proxy/health` before the input budget, the token
  provider and the upstream are touched, so a 200 proves a request framed by this listener reached this
  proxy. `control-bridge.js` probes it once per container through guest `127.0.0.1:9098`, the path claude
  takes. Diagnosis from the two probes: a host-probe failure with a healthy listener points at the listener;
  a bridge-probe failure with a healthy host probe points at the relay or bridge.

Verified: Linux passes the full serial run (4,274 Swift Testing tests + 36 XCTest) and scripts unittest 25;
new suites include `TokenProxyLifecycleTests` (12), `ControlSocketOwnershipTests` (8),
`ControlSocketTelemetryTests` (16), `ClaudeTokenProxyHealthTests` (9), `ProxyHealthLogTests` (34 XCTest
methods), `control-bridge-health.test.js` (11 node tests) and `test_proxy_pressure_harness.py` (10). Darwin:
the full `make test` passes 4,240 tests with no failure outside the known load-sensitive suites, the
control-socket suites twice in isolation, and `make dev` builds the app, which compiles the vendored
`UnixSocketRelay` patch (it has no test target of its own).

### Shard store (M5 phase 1, O2, O4; WS5)

Phase 1 of M5 changes how often and how much work each publication costs, never what a publication means.

- **O4.** `HydrangeaDurableFileWriter` replaces the store's atomic write with a checked sequence (temp,
  write, fsync, close, rename, fsync of the parent) that types every failure by what the caller may conclude
  about the destination: `Outcome.destinationUnchanged` before the rename, `publishedDurabilityUncertain`
  from it onwards. A filesystem that reports directory fsync unsupported still succeeds and the `Receipt`
  says `processDeathAtomicOnly`. `HydrangeaShardStore.atomicWrite` is now this writer.
- **M5 phase 1.** `HydrangeaShardMetadataStore` takes one strict snapshot per transaction (an unreadable
  ledger stays unreadable and is never overwritten), detects semantic no-ops before encoding, and
  `publishHeads(_:)` batches publications the caller already holds (at most 64 per transaction, validated in
  order against the state the earlier ones produced, one write per changed file). Write order and the
  over-pin-only failure mode are unchanged. `scripts/diagnostics/shard-metadata-benchmark.swift` is the
  benchmark recipe.
- **O2.** `HydrangeaShardTempMaintenance.sweepStaleTemps(policy:now:)` removes a `.tmp-<UUID>` file only when
  it is provably nobody's work in progress, using a `<root>/.shard-maintenance/` sidecar (a lock file and
  per-write owner records with process start identity, so a recycled PID is not mistaken for the writer). A
  live owner, an owner whose liveness cannot be determined, quarantine directories, symlinks, directories and
  multiply-linked files are retained. It is never run implicitly.

Verified: Linux passes the full serial run (4,274 Swift Testing tests + 36 XCTest) and the whole
`HydrangeaCoreTests` target passes 788 tests; new suites are `HydrangeaDurableFileWriterTests` (20),
`HydrangeaShardMetadataPublicationTests` (10), `HydrangeaShardMetadataRecoveryTests` (8),
`HydrangeaShardStoreMemoryTests` (5) and `HydrangeaShardTempMaintenanceTests` (26). Darwin: the full
`make test` passes 4,240 tests with no failure outside the known load-sensitive suites, the durable-writer
suite twice in isolation, and `make dev` builds the app; the writer's crash harness now parks the child's
thread after `kill(getpid(), SIGKILL)`, because on macOS a process-directed signal can land on another
thread.

### Git operations (D8, D9, D12; WS6)

D16 (Orchestra supervisor re-dispatch) is not touched.

- **Common contract.** `GitOperationJournal` keeps one record per operation under the repository's common
  Git directory: intent is written durably before every effect, a record is claimed by a lease (so a live
  owner is never "recovered"), and anything set aside is pinned under `refs/nucleic-recovery/<op>/` and
  applied only by its exact OID, never `pop`. `GitOperationSafety` supplies the fail-closed precondition: a
  `Probe` whose `Blocker` is unreadable, an operation in progress, a sequencer, unmerged entries, a staged
  `merge --squash` or an unsettled journaled operation. `GitOperationReconciler` finishes a kill anywhere
  using only what the repository proves.
- **D8.** `WorktreeManager.integrate` settles any earlier interrupted operation first and refuses a
  mid-operation or unreadable target or source. `stashDirt` journals the label and base commit, finds the
  stash by its unique label (never `stash@{0}`), proves it ours, pins it and journals the OID. The stash is
  kept until its application is proven against the expected merged tree.
- **D12.** `reclaim` and `removeWorktree` share one journaled core (intent, pin, WIP commit, recheck, removal,
  recheck that the branch is still at the pinned commit, `branch -D`) and refuse a mid-operation checkout.
  `GitReclaimReconciler` concludes it after a kill; `AppStore.restoreReclaimedBranch` recreates a branch from
  a retained pin.
- **D9.** `GitPromotion` (`GitPromotionSafety`) refuses before touching anything, builds the commit in a
  private detached worktree (`<repo>/.nucleic/promotions/<op>`, never a user checkout), pins it, and
  publishes with a compare-and-swap (`update-ref`, or `merge --ff-only` in the holder of base).
  `NvrsionTrunk.promote` and `promoteSession` go through it; the legacy `.nucleic/promote` worktrees are never
  reused or force-cleaned.
- **Launch.** `AppStore.gitRecovery` (`GitRecoveryState`) is filled once per launch by
  `recoverInterruptedGitOperations`; `GitRecoveryItem` is `needsDecision`, `stashRetained`,
  `journalUnreadable` or `branchRetained`, and `acknowledgeGitRecoveryItem` and `restoreReclaimedBranch` are
  the user's way out.

Verified: Linux builds NucleicCore and the five git suites (169 tests) pass serially against real git (the
Linux GitRunner/libdispatch crash under parallel tests is pre-existing and recorded). Darwin: the first run
failed three missing-directory reclaim cases because `URL.resolvingSymlinksInPath` cannot canonicalise a
path whose leaf is gone, so the caller's `/var` spelling never matched git's `/private/var` registration;
`registeredAdminDirectory` now canonicalises the longest existing prefix with `realpath(3)`, and after that
the git suites pass 143 tests, the full `make test` passes 4,240 tests with no failure outside the known
load-sensitive suites, and `make dev` builds the app.

### Watch items and deferred work

- **Mesh-soak head-of-line observation.** With the brief's small budget, one saturated peer can hold a
  healthy peer's 16 MiB transcript batch. At production defaults that needs ~4 peers saturated at their bulk
  caps.
- **M5 phase 2.** Compaction of retained roots, tombstones and `.retired` records is not in these commits;
  shipping GC is still `.orphanOnly`, so the metadata files still grow.
- **D16.** The Orchestra supervisor still re-dispatches interrupted workers at least once; non-idempotent
  steps (push, merge) may repeat.
- **Inbound-buffer bounds.** The byte budget bounds outbound bytes only; inbound buffers are not bounded by
  it.
- **`HydrangeaNode` `lanesOutboundBudget` test seam.** The lane budget is
  `HydrangeaNodeLanesEnvironment.outboundBudget` (default `OutboundByteBudget.process`), and `HydrangeaNode`
  exposes no `lanesOutboundBudget`, so node-level tests cannot set a private budget through it.
- **`LaneFileSystem` seam on `HydrangeaNodeLanesEnvironment`.** The capturer takes the `LaneFileSystem` seam,
  but the node's environment has no such field, so node-level tests cannot inject file-system faults.
- **Owner decision: should `LaneReplica.backUp` always keep a pre-image on destructive overwrites?** Under
  the destructive policy a failed backup still fails open (unlike `nonDestructive`, which parks
  `backupFailed`).
- **Owner-run items.**
  - Run `python3 -I scripts/session-storage-inventory.py --all-missing --out ~/Desktop/nucleic-inventory` for
    the seven archives (Full Disk Access is needed to list Time Machine; see
    `docs/SESSION_STORAGE_INVENTORY.md`).
  - O1: remove the stale `.git/objects/info/commit-graphs/commit-graph-chain.lock` and the `tmp_graph_*`
    files left by the Oct 22 `git commit-graph write` SIGSEGV. This is a manual step; nothing in these
    commits does it.
  - Audit the Atlas backup (Time Machine, `IRONWOLF-1-TM`) for a pre-Sep-24 copy of the seven transcripts.
- **Known load-sensitive Darwin suites** that fail only under full-suite load and pass in isolation:
  AppStoreHydrangeaNodeLifecycle, ContextSwitch, OrchestraSupervisorLock, OrchestraRebind,
  HostConditionWiring, TerminalHost, TraceVMEndpointSecurityWiring.
