# Nucleic — Carbon Sharding (logical carbon copies across the Covalence mesh)

> **Status (2026-07-13): design investigation; nothing built.** This doc specifies the **Carbon
> shard layer**: every Nucleic Control project's repo data — git history the origin doesn't have,
> plus each live session's *uncommitted* working-tree state — is decomposed into small,
> content-addressed, immutable **shards** and replicated across the Covalence mesh. The result is
> a **logical carbon copy** of every control project on every eligible mesh member: no member
> holds a checked-out clone of anyone else's work, but any member can *materialize* one on demand
> from shards it already holds. If a device dies or loses its disk, the data stays fully
> accessible from the survivors until the device reconnects (it back-fills) or is replaced (the
> replacement back-fills). Design derived from a 3-lane code reconnaissance (Carbon/transfer
> payloads, mirror/sync substrate, git/worktree durability), seams cited inline.
>
> Relationship to the rest of the doc set: this is the subsystem
> [AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md) §7 deferred (the "mesh worktree-checkpoint"),
> redesigned from checkpoint-bundle streaming into a content-addressed shard store, and it is the
> local-first analogue of [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) §3.5's R2 checkpoint (same
> producer, different sink). Resuscitation consumes this layer; it does not depend on it for its
> wave 1 (transcript + committed state), but shards are what upgrade resuscitation from
> "re-derive lost edits" to "byte-recover them."

---

## 0. Thesis

**Carbon's new job is not to *move* a copy when asked (today's `SessionCarbonCopy`) but to
*maintain* copies continuously.** Three facts make the design cheap:

1. **Git is already a content-addressed store.** A worktree snapshot taken with a throwaway
   index (`git write-tree`) produces only the objects that actually changed; unchanged files
   dedup to the same blob SHA and never travel again. Sharding the *incremental pack* of new
   objects — not the worktree, not a bundle-per-checkpoint — is what satisfies "no constant git
   ops, no syncing of entire worktrees."
2. **The origin remote is the durable base for almost all history.** Control projects are clones
   (`ProjectCloner.clone`, [`ProjectCloner.swift:91-105`](../Sources/NucleicCore/Git/ProjectCloner.swift));
   any member can re-acquire the base from origin. Carbon therefore only needs to shard the
   **delta over origin**: session-branch commits, snapshot trees/blobs, and (for from-scratch
   `git init` projects with no remote) the whole graph. The mesh carries kilobytes-to-megabytes
   per snapshot, not repos.
3. **The replication pattern already exists and works.** The transcript mirror is a pull-based,
   cursor-driven, holder-probing replicator with path-encoded provenance
   ([`TranscriptMirrorStore.swift:10-14`](../Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift),
   [`TranscriptSyncCoordinator.swift:62-79`](../Sources/NucleicCore/Mirror/TranscriptSyncCoordinator.swift)).
   Carbon sharding is the same shape with two upgrades: content addressing (shards are immutable
   and keyed by SHA-256, so reconciliation is set-difference, not seq-cursor) and a producer
   that snapshots git state instead of appending transcript events.

What is genuinely new: a **shard store** (`CarbonShardStore`), a **snapshot producer**
(`CarbonSnapshotter`), a **reconciler** (`CarbonSyncCoordinator`), the **manifest** object that
makes a pile of shards reconstructable, and a small capability-gated wire vocabulary. What is
deliberately *not* new: consensus (single-writer stands, [MESH_TRANSFER.md](MESH_TRANSFER.md)
invariant #1), erasure coding (§9 rejects it), and any change to user-visible git state (the
producer never touches the session branch, the user's index, or the network remote).

---

## 1. Substrate audit — what exists, what's missing

**Exists and is reused:**

- **Whole-item replication with integrity.** `SessionCarbonCopy` stages transcript + native
  transcript + git bundle, each with `{byteCount, sha256, chunkCount}`
  ([`SessionCarbonCopy.swift:52-108`](../Sources/NucleicCore/Transfer/SessionCarbonCopy.swift),
  descriptor at [`TransferMessages.swift:216-228`](../Sources/NucleicProtocol/Sync/TransferMessages.swift)).
  Chunking precedent: `TransferChunk.maxDataBytes = 2 MiB` under the 16 MiB frame cap
  (`TransferMessages.swift:327-329`, [`WireFraming.swift:8-10`](../Sources/NucleicProtocol/CBOR/WireFraming.swift)),
  stop-and-wait ack window of 4 (`SessionTransferCoordinator.swift:31-33`), per-item resume
  cursors (`TransferMessages.swift:267-273`).
- **The mirror pattern.** Store keyed off a mirror root with cheap eviction; verbatim writes;
  `heldSeq` tip; coordinator with in-flight guards, `maxConcurrent = 3`, owner-first holder
  probing with `notHeld` fallthrough, and bulk sync restricted to LAN/tailnet so the metered
  relay is never saturated (`TranscriptSyncCoordinator.swift:49,59-62,96-111`).
- **Snapshot mechanics.** `finalize(.auto)` is the existing "capture everything including
  untracked" recipe (`git add -A` → commit,
  [`WorktreeManager.swift:449-476`](../Sources/NucleicCore/Git/WorktreeManager.swift)); incremental
  transport exists as prerequisite-filtered bundles (`createTransferBundle`, `:811-832`) and
  bundle→fetch→worktree-add restore (`createFromTransfer`, `:834-865`).
- **Wire extensibility.** Independent per-subsystem format versions
  ([`TranscriptSyncMessages.swift:16-20`](../Sources/NucleicProtocol/Sync/TranscriptSyncMessages.swift)),
  capability bits with decode-default-false ([`WireMessages.swift:130-295`](../Sources/NucleicProtocol/Sync/WireMessages.swift)),
  and the hard rule that `ClientMsg` throws on unknown tags
  ([`MessageEnvelope.swift:435-438`](../Sources/NucleicProtocol/CBOR/MessageEnvelope.swift)) so
  every new client verb must be capability-gated.
- **Topology.** Full mesh of paired Macs/runners, each dialing every sibling
  ([`PeerClient.swift:60-68,577-599`](../Sources/NucleicCore/Sync/PeerClient.swift)), relay as
  E2EE fallback hub. Mesh size in practice: 2–6 members. This number drives §9's replication
  choice.

**Missing (the gap this doc fills):**

- No content-addressed / chunk / blob store anywhere in the codebase (confirmed by sweep; the
  only content addressing is whole-item SHA-256 verify in transfers).
- No off-host durability for uncommitted worktree state: commits happen only at ship/integrate,
  transfer quiesce, and archived-worktree reclaim; only `createPR` ever pushes
  (`WorktreeManager.swift:673-703`). A dead disk loses everything since the last ship.
- No flow control on the bulk-read path (transcript fetch is fire-and-stream,
  [`ConnectionHandler.swift:646-658`](../Sources/NucleicCore/Sync/ConnectionHandler.swift));
  shard fetch needs the transfer-style ack window instead.

---

## 2. The Carbon object model

Two object kinds, both immutable, both content-addressed by SHA-256:

- **Shard** — an opaque byte blob, ≤ `CarbonShard.maxBytes = 2 MiB` (same rationale as
  `TransferChunk.maxDataBytes`: one shard ≤ one frame with headroom). Large payloads (a pack, a
  native-transcript segment) are split into consecutive shards; the split is dumb byte-ranging —
  dedup granularity is provided by git's object model underneath, not by content-defined
  chunking (§9). A shard's identity is `sha256(bytes)`; identical content never travels or
  stores twice per member.
- **Manifest** — the small, canonical-CBOR document that makes shards meaningful, itself
  content-addressed. One manifest per snapshot event:

  ```
  CarbonManifest v1 {
    project:        { uuid, rootCommitSHA, normalizedRemote, cloneURL? }   // TransferGitProbe identity
    stream:         .history | .worktreeSnapshot | .nativeTranscript      // per sessionID
    sessionID, branch, baseSHA
    ownerDeviceID, ownerGeneration                                        // the resuscitation fence stamp
    snapshotSeq:    UInt64                                                // monotonic per (session, generation)
    parentManifest: sha256?                                               // the chain
    branchTipSHA                                                          // committed state at snapshot time
    snapshotCommitSHA, snapshotTreeSHA                                    // the hidden snapshot commit (worktree streams)
    shards:         [{ sha256, byteCount }]                               // ordered; concatenation = payload
    payloadKind:    .gitPack | .jsonlSegment
    createdAt
  }
  ```

  `project` reuses the transfer identity triple (UUID / root commit / normalized remote,
  [`TransferGit.swift:72-106`](../Sources/NucleicCore/Transfer/TransferGit.swift)) plus the real
  `cloneURL` so a member that has never seen the project can create it — the same field
  AGENT_RESUSCITATION §5.3 adds.

A **head** is the tip of a manifest chain: `{stream, sessionID → (manifestSHA, ownerGeneration,
snapshotSeq)}`. Heads are what members gossip; shards and manifests are what they fetch. Because
everything below a head is immutable and hash-linked, reconciliation is: compare heads → walk
missing manifests → fetch missing shards by hash. No seq-cursor bookkeeping, no overwrite
semantics, no conflict resolution.

---

## 3. What gets sharded for a control project

Three streams per project, all riding the same store and wire:

1. **`history` — local-only git objects.** Everything reachable from session branches and
   snapshot commits that origin does not have. For cloned projects this is exactly the
   session-branch delta (commits made by ship/integrate/WIP, typically small). For from-scratch
   projects (`createProject(name:parentDir:)` → `git init` + seed commit,
   [`AppStore.swift:1744-1820`](../Sources/NucleicCore/AppStore.swift)) there is no origin, so the
   first `history` manifest carries a **full pack of the entire graph** and the project is marked
   `localOnly` — the mesh *is* its only durability. (Recommend surfacing this in UI: a local-only
   control project with zero mirrors has no redundancy.)
2. **`worktreeSnapshot` — the uncommitted state of each live session worktree.** The headline
   stream; produced on a cadence + at turn boundaries (§4). Payload = a thin incremental pack of
   the new objects introduced by the snapshot tree.
3. **`nativeTranscript` — the agent's own `<backendSessionID>.jsonl`.** Append-only; new bytes
   since the last manifest become `jsonlSegment` shards. This closes AGENT_RESUSCITATION §1
   limit 2 / §5.5 (the native file is today only shipped inside a live transfer,
   [`TransferChannel.swift:116-132`](../Sources/NucleicCore/Transfer/TransferChannel.swift)) and
   lifts resuscitation from fresh-context fallback to true `--resume`. The Nucleic transcript is
   *not* a Carbon stream — its existing mirror already replicates it byte-faithfully; don't
   duplicate it.

Explicitly out of scope: the GRDB metadata DB (session rows travel as gossip + transfer records
already), credentials (never replicate — MESH_TRANSFER invariant), and ignored files
(`git add -A` respects `.gitignore`; build artifacts are rebuildable and unbounded). The repo
shapes that block transfer today — shallow, partial/promisor, LFS
([`TransferGit.swift:38-67`](../Sources/NucleicCore/Transfer/TransferGit.swift)) — block sharding
for the same reasons; `repoShape` gates enrollment and the UI says why.

---

## 4. Producer — `CarbonSnapshotter` (owner-side, per dirty session)

Runs only on the session's owning host (single-writer preserved; mirrors never produce). Per
eligible session, on a cadence (default 20 s while dirty, Settings-tunable) **and** at turn
boundaries (the moments `finalize(.auto)` was designed around):

1. **Cheap dirty check.** `git status --porcelain` in the worktree; empty → skip. (Enable
   `core.untrackedCache` on enrollment to keep this fast on big trees.)
2. **Throwaway-index snapshot** — never touches the user's index, branch, or working files:
   ```
   GIT_INDEX_FILE=<tmp> git read-tree <branchTip>
   GIT_INDEX_FILE=<tmp> git add -A          # tracked mods + untracked, .gitignore respected
   tree=$(GIT_INDEX_FILE=<tmp> git write-tree)
   ```
   If `tree == previous snapshotTreeSHA` → nothing changed since last snapshot → skip.
3. **Hidden snapshot commit** `commit-tree <tree> -p <prevSnapshotCommit> -p <branchTip>`,
   ref'd at `refs/nucleic/carbon/<sessionID>` (a hidden ref: keeps snapshot objects reachable so
   repo GC never eats them, gives pack negatives a stable anchor, and is invisible to `git
   branch`/porcelain — this is the "no constant git ops" property: zero commits on the session
   branch, zero pushes, zero index churn).
4. **Thin incremental pack** of exactly the new objects:
   `git pack-objects --revs --thin --stdout` with `<snapshotCommit>` positive and
   `^<prevSnapshotCommit> ^<branchTip>` negative. Unchanged blobs/trees are excluded by git
   itself. Typical agent-edit cadence yields packs of a few KB–few hundred KB.
5. **Shard + manifest.** Split pack into ≤2 MiB shards, write them and the manifest into the
   local `CarbonShardStore`, advance the head, notify the mesh (`carbonHeadAdvanced`, §6).

The `history` stream producer is the same pipeline triggered by branch-tip movement (the three
commit sites: ship/integrate `SessionController.swift:1667`, transfer quiesce, reclaim) with
negatives = `^origin/<default> ^<prevHistoryHead>`. The `nativeTranscript` producer is a file
tail: bytes appended since last manifest → segment shards.

**Cost containment:** snapshotting is O(changed files) for `add -A` + `write-tree` (git stat
cache), and pack-objects sees only new objects. Cadence backs off exponentially (20 s → 2 min)
when snapshots repeatedly no-op, resets on worktree events. Per-session snapshot work runs on
the `WorktreeManager` actor's queue discipline — serialized, never concurrent with a
finalize/integrate on the same repo.

---

## 5. Store — `CarbonShardStore` (every eligible member)

An actor, sibling of `TranscriptMirrorStore`, rooted beside the mirror root:

```
<root>/carbon/<projectUUID>/
  objects/<aa>/<sha256>          # shards, immutable, write-once (temp + atomic rename)
  manifests/<sha256>.cbor        # manifests, immutable
  heads.json                     # this member's current head per stream (the only mutable file)
```

- Content addressing makes provenance-by-path unnecessary (shards from any producer coexist);
  eviction of a whole project is a directory drop, mirroring `removeSource`
  (`TranscriptMirrorStore.swift:112-116`).
- **Verify on write and on read**: a shard is re-hashed before serving (a bit-rotted mirror must
  reply `notHeld`, not poison the mesh) — the shard-grain version of the transfer's whole-item
  re-hash (`SessionTransferImporter.swift:199-205`).
- **Retention & GC (refcount by manifest walk):** keep the last `K = 8` manifests per
  `worktreeSnapshot` stream + everything reachable from any retained manifest or live `history`
  head. Chains for shipped/archived/tombstoned sessions are dropped after the same grace the
  archived-worktree sweeper uses (`AppStore.swift:6548-6569`); orphaned shards referenced by no
  retained manifest are pruned. Producers prune their hidden `refs/nucleic/carbon/<sessionID>`
  ref on session archive so repo `gc` reclaims the snapshot objects too.
- Disk budget: a Settings-visible per-project cap with oldest-chain eviction; hitting the cap
  surfaces as a degraded-redundancy warning, never a silent stop.

At-rest trust model is unchanged from the transcript mirror: shards live under the Nucleic root
on trusted, paired devices, E2EE in transit over Noise. (A per-project at-rest key is a possible
follow-up, aligned with CLOUD_RUNTIME §3.5's per-account R2 key; not wave 1.)

---

## 6. Replication — `CarbonSyncCoordinator` + wire vocabulary

Push-notify, pull-fetch — the transcript-mirror shape, upgraded to set-difference reconciliation:

1. **Gossip.** Owners broadcast `HostMsg.carbonHeadAdvanced(CarbonHead)` on every manifest;
   members answer `ClientMsg.fetchCarbonHeads(projectUUID?)` with their full head map (also
   exchanged on reconnect, replacing any missed notifications — heads are idempotent state, not
   events).
2. **Reconcile.** For each stream where a peer's head is ahead: fetch the manifest chain back to
   the local head (`ClientMsg.fetchManifests([sha256])`), then the missing shards
   (`ClientMsg.fetchShards([sha256])` → `HostMsg.shardData` chunks with the transfer-style
   stop-and-wait ack — bulk reads get flow control, unlike transcript fetch). Holder probing is
   owner-first then any member advertising the head, `notHeld` falls through — identical
   discipline to `TranscriptSyncCoordinator.attempt` (`:96-111`), same `maxConcurrent`/in-flight
   guards.
3. **Transport policy.** Bulk backfill (new member, returning device, big `history` seed) is
   LAN/tailnet-only like transcript sync (`TranscriptSyncCoordinator.swift:59-62`). Steady-state
   snapshot deltas are small enough to permit over the relay, **on by default for
   `worktreeSnapshot` heads + shards under a size threshold** (default 4 MiB/manifest) — a
   Mac-at-home + runner-in-cloud mesh must still converge; threshold and opt-out in Settings.
4. **Durability acknowledgement.** A snapshot is **mesh-durable** when ≥ `R` distinct members'
   gossiped heads include it (default `R = min(2, eligible mirrors)`). The owner tracks this per
   session and surfaces it (session chip: "carbon ×3" / "no mirror!"). All eligible members
   eventually hold everything (§9: full replication of deltas, no placement map needed); `R` is
   the *synchronous* bar for calling a snapshot safe, not a placement count.

**Wire additions (the COVALENCE_RUNNER §11.4 recipe, verbatim):** new
`CarbonMessages.swift` beside `TransferMessages.swift`; `CarbonFormat.version = 1` independent of
`SyncProtocol.version`; capability bits `WireClientCapabilities.canMirrorCarbon` (Macs/runners —
**never phones**, same rule as transcript mirroring) and `WireCapabilities.canServeCarbon`;
every new `ClientMsg` verb gated on the receiver's advertised capability (unknown-tag decode
throws); every new `HostMsg` needs its `SyncClient.Event` case + all four exhaustive switches
including the two iOS ones only `xcodebuild` compiles, where each case is inert.

---

## 7. Recovery paths

### 7.1 Resuscitation restore (replaces AGENT_RESUSCITATION §6.3 step 4)

The elected resuscitator, holding the fence (owner-generation claim), materializes the worktree
from shards instead of from "whatever was pushed":

1. **Ensure project** — resolve by the manifest's identity triple; absent →
   `createProject(cloneURL)`; `localOnly` project → init bare-equivalent and rely wholly on the
   `history` stream.
2. **Apply packs** — walk the `history` then `worktreeSnapshot` manifest chains in order,
   `git index-pack --fix-thin` each reassembled pack into the project repo. (Chain order
   guarantees thin-pack delta bases exist; every object referenced by the final snapshot commit
   is now present.)
3. **Branch + worktree** — `git branch <branch> <branchTipSHA>`; `git worktree add` (the
   `createFromTransfer` recipe minus the bundle,
   `WorktreeManager.swift:834-865`); preserve `baseSHA` as the diff anchor.
4. **Re-dirty the tree** — restore the *uncommitted* state exactly as the dead host had it:
   two-tree `git read-tree -u -m <branchTipSHA> <snapshotTreeSHA>` updates working files
   (including deletions and untracked-at-snapshot files), then reset the index to
   `<branchTipSHA>` — so `git status`/`git diff` on the resuscitated host show precisely the
   dead host's uncommitted edits. Honest limit: staged-vs-unstaged distinction is not preserved
   (the snapshot captures one tree); agents effectively never stage without committing, and the
   RPO note covers it.
5. **Native memory** — reassemble `nativeTranscript` segments to
   `<backendSessionID>.jsonl`, keep the id → true `claude --resume`. Missing/partial stream →
   the existing fresh-context fallback (`SessionTransferImporter.swift:368-390`).

**RPO = one snapshot cadence** (default ≤ 20 s of agent work), stated honestly in UI copy.
Election preference (AGENT_RESUSCITATION §6.2) gains a criterion: prefer the member holding the
**newest mesh-durable snapshot head**, then lowest hostID.

### 7.2 Device returns (was partitioned, not destroyed)

On reconnect the returning member exchanges heads and back-fills what it missed — as a *mirror*.
For sessions where it was superseded (sees a higher `ownerGeneration`), its own newer local
snapshots are **discarded, not merged** (manifests stamped with a stale generation are ignored
by every member — the shard layer inherits the fence's discipline; no CRDT). Its shard store
remains valid for everything else; nothing to rebuild.

### 7.3 Device replaced (disk loss)

A newly paired Mac/runner advertising `canMirrorCarbon` back-fills from any survivor:
`fetchCarbonHeads` → full reconcile over LAN/tailnet. Base history comes from origin (a normal
`createProject` clone), so the transfer volume is deltas only. Redundancy is restored when its
heads match the mesh; the durability chip goes back to ×R.

### 7.4 Degraded reads while a member is down

Because every eligible member converges on the full shard set, any single member's death leaves
the data fully readable (diff previews, resuscitation, ship-from-elsewhere) from the survivors —
the "still fully accessible until re-connected or replaced" requirement. The failure mode to
surface is a mesh of size 1 (nothing to mirror to): the durability chip must say so rather than
imply safety.

---

## 8. Consistency & fencing

- **Single producer per stream.** Only the session owner snapshots; only the project's hosts
  produce `history` manifests for their own branches. Mirrors are read-only. Shards being
  immutable and content-addressed means concurrent replication can never conflict — the only
  ordered structure is the manifest chain, and it is ordered by `(ownerGeneration, snapshotSeq)`
  with parent links.
- **The resuscitation fence extends to manifests.** A manifest whose `ownerGeneration` is lower
  than the highest generation a member has observed for that session is stale: stored (it may be
  an ancestor) but never allowed to *advance a head*. A superseded host's post-partition
  snapshots therefore die with its claim, exactly like its transcript events
  (AGENT_RESUSCITATION §4.2).
- **Heads are CRDT-free by construction:** per-stream, per-generation monotonic `snapshotSeq`
  from a single writer; the merge function is `max` — the same monotonic-scalar discipline as
  the runner-pool epoch and the session fence, deliberately not consensus.

---

## 9. Rejected alternatives (and why)

- **Erasure coding (k-of-n striping).** Wrong scale: the mesh is 2–6 members, the sharded data
  is deltas-over-origin (small), and git packs want to be read whole for `index-pack`. Erasure
  saves disk only at high n and costs rebuild coordination + partial-read complexity. Full
  replication of small deltas is simpler, gives read-anywhere for free, and matches the
  transcript mirror precedent. Revisit only if runner fleets grow past ~10 members holding
  multi-GB local-only projects.
- **Content-defined chunking (FastCDC/restic-style) of working files.** Redundant with git: the
  producer already gets file-grain dedup from blob hashing and delta compression from
  pack-objects. CDC would add a second content-addressing scheme for marginal gains on large
  frequently-edited binaries — which are exactly the files `.gitignore`/LFS policy excludes.
- **Streaming checkpoint bundles (the original AGENT_RESUSCITATION §7).** A bundle per
  checkpoint re-ships the full snapshot ("keep newest only" was the workaround) and is opaque —
  no dedup across sessions, no set-difference reconciliation, no partial backfill. The shard
  design strictly dominates it; §7 of that doc is superseded (see the cross-edit note there).
- **Constant push to origin (`nucleic/*` refs).** CLOUD_RUNTIME §3.5 already enumerates why this
  can't be the primary: needs write scope, trips CI/webhooks/org policy, and is per-project
  opt-in at best. It remains a fine *additional* sink; the mesh must not depend on it.
- **Sharding the SQLite metadata store.** The session rows' durable content already replicates
  via gossip + transfer records + the transcript itself; replicating the DB file would add a
  second source of truth with real conflict semantics. Out.

---

## 10. Risks / honesty notes

- **RPO is the cadence, and copy must say so.** "Your last ~20 seconds of edits may be
  re-derived by the agent rather than byte-recovered." Never claim losslessness at the instant
  of death.
- **Mesh of one = no redundancy.** A single-Mac user gets zero benefit; a `localOnly` project on
  one device is the most exposed state in the system. The durability chip and a
  first-run nudge ("pair a second device or add a runner") are part of the feature, not polish.
- **Disk growth on mirrors.** Untracked-file churn (generated files not yet ignored) can bloat
  snapshot packs; retention K + per-project caps + the degraded-redundancy warning bound it, and
  the snapshotter should log the top offenders so users can `.gitignore` them.
- **Repo-shape exclusions.** Shallow/partial/LFS projects don't shard (same `repoShape` gate as
  transfer); the UI must show "not mesh-protected" rather than silently skipping.
- **Relay bandwidth.** Steady-state deltas over the relay are new ground (bulk sync today is
  LAN-only); the size threshold + Settings opt-out keep a pathological repo from turning the
  relay into a firehose.
- **Producer/`finalize` interleaving.** Snapshotting must serialize with worktree structural ops
  on the `WorktreeManager` actor, and skip while a transfer/integrate holds the session — reuse
  the `transferringSessions` discipline, don't reinvent.
- **Verify-on-read is load-bearing.** A silently corrupt mirror shard must degrade to `notHeld`
  fallthrough, never propagate; this is a required test, not an optimization.

---

## 11. Phasing (ordered work queue)

1. **`CarbonShardStore` + manifest model.** Store actor, canonical-CBOR manifest hashing,
   retention/GC walk, verify-on-write/read. Pure local; test exhaustively (the safety of
   everything above is "shards are immutable and verified").
2. **`CarbonSnapshotter` (worktreeSnapshot stream only).** Throwaway-index pipeline, hidden ref,
   thin packs, cadence/backoff, no-op dedup. Local restore test: kill a worktree, materialize
   from local shards byte-identically (§7.1 steps 2–4 against the local store).
3. **Wire + `CarbonSyncCoordinator`.** `CarbonMessages.swift`, capability bits, head gossip,
   manifest/shard fetch with ack window, LAN/relay policy, durability-R tracking. Loopback tests
   in the `SessionTransferTests` style.
4. **Resuscitation integration.** Swap AGENT_RESUSCITATION §6.3 step 4 for §7.1 here; election
   preference for newest-durable-head; RPO surfacing. (Depends on the resuscitation fence
   shipping first — this layer *feeds* it, never bypasses it.)
5. **`history` + `nativeTranscript` streams.** From-scratch/`localOnly` full-graph seeding; true
   `--resume` on resuscitation.
6. **Surfaces.** Durability chip, Settings (cadence, caps, relay policy, per-project opt-out
   feeding `canBeResuscitated`-style gating), degraded-redundancy warnings.

## 12. Tests (required deliverables)

- **Store:** shard immutability + atomic write; verify-on-read rejects a flipped bit and the
  coordinator falls through to another holder; GC never collects anything reachable from a
  retained manifest or live head; directory-drop eviction.
- **Producer:** snapshot captures tracked mods + untracked, respects `.gitignore`; identical
  tree → no manifest; hidden ref keeps objects alive across `git gc`; never dirties the user's
  index/branch (porcelain status unchanged before/after); thin pack applies with
  `--fix-thin` on a repo that has only the negatives.
- **Restore:** full §7.1 on real temp repos — resulting worktree's `git status` and file bytes
  match the producer's at snapshot time, including deletions and untracked files; branch tip and
  `baseSHA` preserved; `localOnly` project reconstructs with no origin.
- **Reconciliation:** head convergence across 3 members with a partition and rejoin; stale
  `ownerGeneration` manifest never advances a head; relay size-threshold respected; bulk
  backfill restricted to LAN candidates.
- **Cross-platform:** protocol + core suites green on Linux (runners are first-class mirrors)
  and Darwin; iOS builds under `xcodebuild` with every new wire case inert.
