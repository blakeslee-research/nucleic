# Nucleic — Storage Growth Remediation

> **Status (doc written 2026-09-15): investigation complete, nothing yet fixed.** Measured on
> the Canary install on `atlas`-peer host: **356 GB** across the two Nucleic roots, of which
> **117 GB is one project's Hydrangea shard store** that no shipping code path is capable of
> reclaiming. Nothing in this document has been applied — the numbers below are the live
> state of that machine, and all of it is still on disk.
>
> The headline is not "a lot of data accumulated." It is that **ingest is uncapped and
> reclamation is compiled off at the same time**, so the store's only reachable steady state is
> "grows until the volume fills." That combination is the thing to fix; the byte counts are
> just how far it got in eight weeks.

## 1. Measured baseline

| Root | Size | Breakdown |
|---|---:|---|
| `~/Library/Application Support/Nucleic` | 270 GB | |
| ├─ `carbon/` — Hydrangea shards | 119 GB | one project holds 118 GB |
| ├─ `containers/` | 99 GB | `rootfs` 49 · `instances` 24 · `imagestore` 19 |
| ├─ `sessions/` | 50 GB | 2,121 archives (42 GB) + 140 live dirs (7.4 GB) |
| └─ `projects/`, db, logs | 2.6 GB | |
| `~/.nucleic/control` | 86 GB | 84 GB is the `nucleic` checkout + its worktrees |

Shard store interior (project `39E59D6F…`, the `nucleic` project):

- `objects/` 117 GB across 157,131 files; `manifests/` 403 MB across 100,895 files
- **58,922 objects are exactly 2,097,180 bytes** (2 MiB plaintext + 28-byte AEAD header) —
  **115 GB, i.e. 98% of the store, is full-size chunks**
- 2,948 heads (1,214 `history`, 1,067 `worktreeSnapshot`, 666 `nativeTranscript`, 1 `lock`)
- **~34 manifests per chain**, against a `snapshotManifestsPerChain` of 8
- By month: Jul 18.0 GB · Aug 98.1 GB · **Sep 0.7 GB**
- **No `quarantine/` directory has ever existed** in any project store

That last point is the load-bearing evidence. `orphanOnly` quarantines before it deletes
([`HydrangeaShardStore.swift:1598`](../Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift)),
so an absent quarantine directory after eight weeks of hourly passes means the
collector has never found a single eligible object. Not "reclaimed a little" — **zero, ever.**

## 2. Root causes

### 2.1 — Reclamation is structurally impossible in a shipping build ⟵ *the actual bug*

`HydrangeaGarbageCollectionActivation.shippingMode = .orphanOnly`
([`HydrangeaShardStore.swift:2458`](../Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift)).
The mark phase's own comment states the floor
([`:506`](../Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift)):

> nothing reachable from a current head or a non-retired ledger root is a candidate in *any*
> mode. The only thing that lowers that floor is a root transitioning to `retired`

…and that transition sits behind `if mode == .full`
([`:512`](../Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift)). So under `.orphanOnly`
every manifest reachable from any of the 2,948 heads is permanently ineligible — which, for a
chain that is only ever appended to, is all of it. `snapshotManifestsPerChain = 8` is dead
config: nothing reads it outside `.full`.

The manual "Clean Up" affordance does not escape this. `collectGarbageNow` hardcodes
`mode: shippingMode, fullModePolicy: nil`
([`HydrangeaDurabilityRuntime.swift:493`](../Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift)),
so the button a user presses when the disk is full runs the same no-op sweep.

**The runtime gate this was waiting on is already green.** `.full` is documented as "blocked
pending fleet attestation," but `garbageCollectionFullModeAuthorization`
([`HydrangeaReplicationProducer.swift:557`](../Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift))
only needs `retainedRestoreRoots` to pass, and on this fleet it does:

```
applicable = 1   confirmed = 1   unattested = []   regressed = []   → .passing
```

(`atlas` advertises `lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true` with a sticky
confirmation date; the paired iPhone is excluded from the denominator by kind.) The only thing
between this install and a working collector is **one compile-time constant**.

### 2.2 — Both budget backstops are no-ops under the shipped setting

Live settings: `{"paranoidMode":true,"snapshotSeconds":5,"storageMode":"all"}` (revision 19).

- `capBytes` returns `nil` when `storageMode == .all`
  ([`HydrangeaDurabilityRuntime.swift:89`](../Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift)),
  so `diskCapGiB` — default **2 GiB**, range `1...512` — is bypassed entirely. The store is
  **59× the default cap** and no code ever compares the two.
- Disk-pressure eviction explicitly excludes `.all` ("never under it — it holds everything by
  definition").
- `snapshotSeconds: 5` is the floor of `5...300`; the default is 20. Ingest runs at 4× default
  rate with both ceilings removed.

`.all` is a legitimate user choice — but it currently means "no cap, no pressure response, **and**
no collector," which is not a storage mode, it is an unbounded queue. Note the peer `atlas` runs
`optimize` with a 16 GiB budget and is fine; this host's problem is configuration meeting a
disabled collector.

### 2.3 — `git add -A` admits untracked build output into permanent shards

The snapshotter converges a persistent scratch index with `git add -A`
([`HydrangeaSnapshotter.swift`](../Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift),
step 3), so the capture basis is "everything not matched by `.gitignore`" — a denylist.
Large-object creation dates line up with the incidents `.gitignore` already documents in its
own comments:

| Window | Shard bytes | `.gitignore` comment for that date |
|---|---:|---|
| Jul 27–28 | 16.8 GB | — |
| Aug 3–4 | 33.4 GB | "a 4.8 GB `.build-host` was committed on 2026-08-03" |
| Aug 7–8 | 31.4 GB | "on 2026-08-07 a `git add -A` swept 2.5 GB of it into a source commit" |
| Aug 12–14 | 22.9 GB | "On 2026-08-13 … committed 633 MB into dev" |
| Aug 15–18 | 9.3 GB | — |
| **Jul 26 – Aug 18** | **115.0 GB** | = 98% of the store |

September is 0.7 GB, so the `/.*/ ` deny-by-default hardening worked. But it is still a
denylist, and `.gitignore` says so itself: *"a name-by-name ignore list is always one name
behind."* Each miss now costs permanently-unreclaimable gigabytes rather than a fat commit,
because of §2.1. **The 4.8 GB `.build-host` incident is ~33 GB of shards that will outlive the
branch, the worktree and the machine.**

### 2.4 — Roots with no owner

- **Container base images (68 GB, no reference counting).** `imagestore/content` (19 GB of
  compressed layers) and `rootfs/*.ext4` (49 GB expanded) hold the same content twice. 15
  images, **none pinned by any project's `sandbox_config`**, including six near-identical Swift
  bases (6.2, 6.2-bookworm, 6.2-noble, 6.3, 6.3-bookworm, 6.3.3 ≈ 22 GB). 12 images totalling
  **37 GB** have not been touched since August. `reclaimIdleSandboxes`
  ([`AppStore.swift:15030`](../Sources/NucleicCore/AppStore.swift)) reclaims *instance clones*
  only; nothing has ever looked at `rootfs/` or `imagestore/`.
- **Session archives (42 GB, no expiry).** 2,121 `.tar.gz`, 1,926 of them from August (851 on
  Aug 4 alone). Compression works; expiry does not exist. 46 archives (2.1 GB) have no row in
  `nucleic.sqlite` at all.
- **Orphaned worktree build trees (8.9 GB).** `lucid-glass-ibis-fcq2`,
  `fuzzy-drift-gecko-2sus`, `upbeat-willow-otter-syl8` are absent from `git worktree list` but
  still hold `.build-host/` (3.1 / 3.0 / 2.8 GB) from Aug 3. Worktree teardown does not remove
  untracked build output.

### 2.5 — Wrong Application Support root (correctness, not size)

`HydrangeaPersistenceRuntime.live` calls `.applicationSupportDirectory` directly
([`HydrangeaPersistenceCoordinator.swift:807`](../Sources/NucleicCore/Node/Persistence/HydrangeaPersistenceCoordinator.swift)),
bypassing `NucleicPaths.dataRoot` — the type that calls itself "the single source of truth for
Nucleic's on-disk locations" and exists specifically to stop this
([`NucleicPaths.swift:3`](../Sources/NucleicCore/NucleicPaths.swift)). It resolves
`~/Library/Application Support/carbon/` instead of `…/Nucleic/carbon/`.

Confirmed live: a stray settings document at the wrong root, written today, at `revision 0`
with empty values, while the real one is at `revision 19`. Today it is 12 KB of nothing. If it
ever gets populated, `HydrangeaStoreLocation.resolve` reports it as a `divergentStoreRoot` —
the exact two-stores-one-install state that type was written to make impossible.

### 2.6 — Test scratch in the live Control root

`GitTestSupport(controlled: true)` builds fixtures under `ProjectCloner.controlBase` —
`~/.nucleic/control/`, the *real* one — and relies on `defer { cleanup() }`, which a killed or
crashed run skips. **480 `nucleic-tests-*` directories, 296 MB, Jul 3 → today** (one created
during this investigation). Also 160 orphaned `nucleic-purge-*.plist` preference domains (725
nucleic plists, 2.9 MB), still accumulating.

## 3. Remediation

Ordered by leverage, not by size. Phase 1 is the one that matters at scale; Phase 0 is just
money on the floor.

### Phase 0 — Drain the unambiguous backlog (no code change, ~11.3 GB)

Four leaks with no live owner, safe to remove today without touching any policy:

| Item | Size | Test for "safe" |
|---|---:|---|
| 3 orphaned `.build-host` trees | 8.9 GB | absent from `git worktree list` |
| 46 session archives with no DB row | 2.1 GB | no `session.id` match |
| 480 `nucleic-tests-*` dirs | 296 MB | name prefix + no live test run |
| 160 `nucleic-purge-*.plist` | — | orphaned domains |

Do this as a reviewed script that **prints what it would remove and requires confirmation**,
not an automatic sweep. It buys headroom while the real fixes land, and none of it prejudges a
policy decision.

Cold container images (**37 GB**, 12 images untouched since August) belong here in spirit but
are a decision, not a cleanup — removing them costs a re-pull. See Phase 4.

### Phase 1 — Change the capture basis from denylist to allowlist ⟵ *do this first*

**Fix `git add -A` before fixing the collector.** A collector that works still cannot un-store
33 GB admitted by one missed ignore rule, and §2.3 shows the denylist losing roughly once a
week during active development.

Capture from a tracked-files basis plus an explicit allowlist of untracked paths worth
restoring (new source files, uncommitted edits), rather than "everything git doesn't already
ignore." Concretely, in `snapshotWorktreeWithActivity`:

- replace `add -A` with `add -u` plus an explicit add of untracked-but-wanted paths, **or**
- keep `add -A` but gate each untracked path on a size/extension policy before it enters the
  scratch index.

Either way, add a **hard per-snapshot byte ceiling**: a tick whose pack exceeds it refuses,
logs the offending paths, and surfaces a diagnostic, rather than silently storing 25 GB in an
afternoon. The current design has no upper bound on what one tick can admit, which is why a
single `--scratch-path` mistake is a permanent multi-gigabyte cost.

*Acceptance:* a worktree containing a 5 GB untracked build directory produces a snapshot of
the same size as one without it, and the refusal is visible in diagnostics.

### Phase 2 — Make reclamation possible

1. **Flip `shippingMode` to `.full`** ([`:2458`](../Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift)).
   The authorization path already fails closed and the gate is green on this fleet (§2.1);
   this is the change the rest of Stage 2b was built for.
2. **Give `collectGarbageNow` a real policy.** The manual path must construct the same
   authorization the producer does instead of passing `fullModePolicy: nil`, or "Clean Up"
   stays a no-op on exactly the installs that press it.
3. **Stage the first run.** `.full` is the first code path in this store's history that deletes
   reachable data, against 100,895 manifests. Run it `reportOnly` first, diff the eligible set
   against expectation (~34 → 8 manifests per chain ⇒ roughly 75% of chain history released),
   and only then enable deletion. The 14-day quarantine floor is the safety net — verify
   objects land in `quarantine/` and that a restore still works from the retained roots
   *before* the floor expires.
4. **Raise the cadence for backlogged stores.** One project per hour is right for steady state
   and wrong for a 118 GB backlog; let a store above its cap collect continuously until it
   isn't.

*Acceptance:* a `quarantine/` directory exists, manifests-per-chain trends to 8, and the store
shrinks across a week of normal use.

### Phase 3 — Restore the backstops

`.all` must not mean "unbounded." Give it a ceiling — an explicit user-set cap, or a fraction
of free space — so `capBytes` is never `nil`, and let crossing it escalate: collect harder,
then warn, then refuse new snapshots. A storage mode should change *what* is kept, never
*whether* there is a limit.

Also reconsider `snapshotSeconds: 5` as a reachable setting. At the floor, with a multi-GB
checkout, each tick is a pack; the cost curve is not obvious from the UI. Either raise the
floor or show the projected rate next to the control.

### Phase 4 — Give the unowned roots an owner

- **Container images:** reference-count `rootfs/` and `imagestore/` against live sandbox
  configs and recent use; LRU-evict cold images past a threshold. Decide whether the expanded
  `rootfs` ext4 needs to coexist with the `imagestore` layers it was built from — today the
  same content is resident twice, for 68 GB.
- **Session archives:** an expiry policy (age, count, or total bytes), plus a reconciliation
  pass that removes archives with no `session` row.
- **Worktree teardown:** remove untracked build trees when deregistering a worktree, or record
  them for the reclamation pass.

### Phase 5 — Hygiene

- Route `HydrangeaPersistenceRuntime.live` through `NucleicPaths.dataRoot` (§2.5) and delete
  the stray root once nothing writes to it. Worth a test asserting no store root resolves
  outside `dataRoot`.
- Point `GitTestSupport(controlled:)` at a temp Control base, or have the suite sweep
  `nucleic-tests-*` on startup — `defer` cannot survive a kill.
- Clean up `nucleic-purge-*` preference domains at the end of whatever creates them.

## 4. What I would not do

**Do not lead with a bigger disk or a one-off purge.** Both leave §2.1 and §2.2 intact, and the
store returns to this size in about eight weeks. The reason to fix Phase 1 and 2 in that order
is that Phase 1 bounds what enters and Phase 2 bounds what stays; either alone still admits
unbounded growth on a long enough timeline.

**Do not flip `.full` on without the staged run in Phase 2.3.** It is the only change here that
can destroy data a user wanted, and this store has never exercised the deletion path at all.

## 5. Open decisions

1. **Is `.all` supposed to be uncapped?** If yes, the collector plus a refusal path is the only
   thing making it survivable, and Phase 2 becomes a release blocker rather than an improvement.
2. **What is the `snapshotSeconds: 5` install for?** If it is deliberate (a dogfooding host
   wanting maximum recoverability), it argues for per-host budget rather than a global floor.
3. **How much chain history is worth keeping?** `snapshotManifestsPerChain = 8` has never been
   exercised against real data; the first `reportOnly` run is the chance to find out whether 8
   is right before it starts deleting.
4. **Re-pull cost for the 37 GB of cold images** — is bandwidth or disk the scarcer resource on
   a typical install?
