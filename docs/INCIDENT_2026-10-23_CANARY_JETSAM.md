# Incident 2026-10-23: Canary jetsam kill, container API outage, data-loss audit

Hand-off for planning and delegation. Status: investigated, nothing fixed. Line numbers are at
`35a51dccff`; every cited file is identical to the shipped Canary 0.10.3 (1021) `c9459455f3`.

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
