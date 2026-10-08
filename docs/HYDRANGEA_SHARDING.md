# Nucleic — Hydrangea Sharding (logical hydrangea copies across the Hydrangea mesh)

> **Status (doc updated 2026-08-07): built and shipped.** The layer described below is
> implemented — `Sources/NucleicCore/Hydrangea/` (14 files: `HydrangeaService`, `HydrangeaShardStore`,
> `HydrangeaCrypto`, `HydrangeaKeyCustody`, `HydrangeaManifest`, `HydrangeaPayload`, `HydrangeaPlacement`,
> `HydrangeaRestore`, `HydrangeaSnapshotter`, `HydrangeaSyncCoordinator`, `HydrangeaCadence`,
> `HydrangeaLockManager`, `HydrangeaLockLedger`, `HydrangeaLockFence`), the `v29-hydrangea` migration in
> `GRDBMetadataStore.swift`, the `canServeHydrangea` wire capability
> ([`WireMessages.swift:259`](../Sources/NucleicProtocol/Sync/WireMessages.swift)), 10 test files
> in `Tests/NucleicHydrangeaTests/`, and the Hydrangea Viewer window + Settings pane. Read the rest of
> this doc as the normative spec for what ships, not as a plan. Every Nucleic Control
> project's repo data — git history the origin doesn't have, plus each live session's
> *uncommitted* working-tree and index state — is decomposed into small, content-addressed,
> encrypted, immutable **shards** and replicated to a deterministic **replica set** across the
> Hydrangea mesh. The result is a **logical hydrangea copy**: no member holds a checked-out clone
> of another's work, but any key-holding member can *materialize* one from shards. If a device
> dies or loses its disk, the data stays fully recoverable from replicas until the device
> reconnects (it back-fills) or is replaced (the replacement back-fills).
>
> This doc supersedes [AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md) §7 (the deferred
> "mesh worktree-checkpoint") and is the local-first analogue of
> [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) §3.5's R2 checkpoint. Resuscitation consumes this layer
> (its §6.3 step 4 and §6.2 election preference); this layer never bypasses the resuscitation
> ownership fence. Design decisions below were resolved with the project owner on 2026-07-13
> (§0); code seams were verified by a 3-lane reconnaissance and are cited inline.
>
> **Amended 2026-07-21 (owner sign-off):** (1) **Hydrangea is mandatory** — the
> master toggle and per-project opt-out are removed (D17); the enrollment repo-shape gate
> remains an honest *inability*, never a preference. (2) **Hydrangea subsumes the locking
> system** — [LOCKING.md](LOCKING.md)'s `LockManager` moves into Hydrangea and becomes
> mesh-native (§17), and every lock release is **fenced on Hydrangea propagation**: no device
> observes a lock as released until it holds the updated project files via Hydrangea (§17.4).
>
> **Amended 2026-09-03 (owner sign-off): storage modes.** Every Mac now runs Hydrangea in one of
> two per-Mac **storage modes** — **All Copies** (`all`) or **Optimized storage** (`optimize`, the
> default) — persisted under `nucleic.carbon.storageMode` (D20). All Copies makes the Mac a pinned
> always-on member of every project whose key it holds or can receive and carries **no Hydrangea
> policy cap**; Optimized makes it an ordinary rendezvous member under a **per-Mac total cap** on
> the bytes it holds *for peers*. Members advertise a bucketed remaining budget and an
> accepts-new-placements bit (D21); eligibility for *new* placement follows that advertisement, and
> a budgeted Mac may **evict whole projects** it is not assigned to hold, under holder confirmation
> and a grace period (D22). Retention coupling is unchanged behavior, now written down (D23). The
> normative text is the new §5.4, with eviction in §7.3.
>
> **Still unbuilt (noted 2026-09-26).** Phase 4, resuscitation integration (§9.2), waits on the
> resuscitation fence. The §17.3 successor election is not built either.
> [AGENT_EVACUATION.md](AGENT_EVACUATION.md) moves sessions off a host that is leaving without
> needing either; the end of §15 lists where it touches this plan. The directory named above has
> since grown to 20 files, adding storage modes, eviction, project materialization and runner key
> custody.

---

## 0. Locked decisions (do not re-litigate; change only with owner sign-off)

| # | Decision | Choice | Spec section |
|---|---|---|---|
| D1 | Wave-1 streams | **All three**: `history` + `worktreeSnapshot` + `nativeTranscript`. (`history` is *mandatory* for correctness — snapshot packs are thin against the branch tip, which usually exists nowhere but the owner.) | §3 |
| D2 | Replication model | **R-replica placement**, not full replication | §5 |
| D3 | R and degradation | **R = 2** replicas beyond the owner; fewer eligible members ⇒ replicate to what exists and **warn** ("reduced redundancy" / "not protected"); never block the session | §5.3 |
| D4 | Placement algorithm | **Hybrid**: rendezvous hashing for the base set **plus pinned always-on members** (runners default-pinned; user can pin Macs) always included | §5.1–5.2 |
| D5 | Relay policy | Steady-state deltas **allowed over the relay by default**, ≤ 4 MiB per manifest payload; bulk backfill LAN/tailnet-only; per-project opt-out | §8.4 |
| D6 | At-rest crypto | **Encrypted from day one**: per-project key, deterministic (SIV-equivalent) AEAD, shard ID = SHA-256 of ciphertext, dedup preserved, mirrors verify without decrypting | §4 |
| D7 | Key escrow | **iCloud Keychain** (synchronizable item) escrow of each project key at enrollment; Linux runners receive keys via the credential mesh, never iCloud | §4.4 |
| D8 | Snapshot cadence | **20 s while dirty + exponential backoff to 2 min on identical trees + always at turn boundaries** | §6.4 |
| D9 | `localOnly` projects | **Enroll and shard the full graph** (first `history` manifest = entire object graph), bounded by the Optimized Mac's per-Mac disk cap (D20); oversize ⇒ "not protected" warning, not silent skip | §3.2 |
| D10 | Index fidelity | **Two trees per snapshot**: worktree tree *and* index tree, so restore reproduces staged-vs-unstaged exactly | §6.2–6.3, §9.1 |
| D11 | GC authority | **Mirror-autonomous** (pure local rules, no delete verbs on the wire), retention **K = 8** snapshot manifests per session | §7.3 |
| D12 | Sequencing | **Parallel tracks** with the resuscitation plan: Hydrangea phases 1–3 have no fence dependency; integration happens at Hydrangea phase 4 | §15 |
| D13 | Platforms | **Mac + Linux runner from day one**; iOS is a viewer. Shard replication/key/restore cases are inert on phones; unified-projection list/update/facet/tree-approval/app-event cases are active viewer input. | §8.1, §8.6, HYDRANGEA_SDK_DESIGN §10 |
| D14 | R2 / off-mesh sink | **Design the `ShardSink` interface, do not build the R2 implementation** in this effort | §11 |
| D15 | Wave-1 UI | **Full surface**: durability chip, Settings pane, **and the per-session snapshot/restore browser** | §12 |
| D16 | Origin-trust mode | Default: negatives may assume origin holds previously-fetched SHAs; per-project **paranoid mode** shards everything and trusts origin for nothing | §6.6, §13 |
| D17 | Mandatory status *(2026-07-21)* | **Hydrangea is mandatory**: no master toggle, no per-project opt-out (repo-shape / disk-cap remain honest inabilities); the Hydrangea mesh stack always runs | §12, §17.6 |
| D18 | Locking *(2026-07-21)* | The [LOCKING.md](LOCKING.md) system **moves into Hydrangea**: per-domain single-writer **lock ledger** stream arbitrated by a fenced **lock authority**; LOCKING's acquisition/queue/grant semantics stay normative | §17 |
| D19 | Release fence *(2026-07-21)* | A lock release names the Hydrangea heads carrying the landed files (autoship/worktree: base-branch `history` head; nvrsion: trunk `history` head); **no device observes "released" until it holds them** | §3.2, §17.4 |
| D20 | Storage modes *(2026-09-03)* | **Two per-Mac modes**, persisted under `nucleic.carbon.storageMode`. **All Copies** (`all`): a **pinned always-on member** (D4 pinning) for every project whose key it holds or can receive, pulling every such project's chains, with **no Hydrangea policy cap** — physical disk exhaustion is surfaced honestly and never solved by placement. **Optimized storage** (`optimize`, the **default**): an ordinary rendezvous member (R = 2, D2/D3) under a **per-Mac total cap** (`nucleic.carbon.diskCapGiB`, default **2 GiB**, range **1–512**) bounding the bytes this Mac holds **for peers**; the Mac's own projects' snapshots are **exempt** from the cap and never pause (D3 never-block), but do count in displayed usage | §5.4, §7.3, §12 |
| D21 | Budget advertisement *(2026-09-03)* | Members advertise `hydrangeaStorage` in presence (both dialects, additive): mode, **remaining budget rounded DOWN to 256 MiB buckets**, `acceptsNewPlacements`, `alwaysOn`; **raw disk size is never sent**, and a live `hydrangeaStorageChanged` host→client message republishes on change. `acceptsNewPlacements` carries **advertiser-side hysteresis** (false below 256 MiB effective remaining, true again only at ≥ 512 MiB); **observers never recompute hysteresis**, and the bucket is **diagnostic only — never a placement weight**. A member with **no** advertisement is ineligible for **new** placement | §5.1, §5.4 |
| D22 | Eviction *(2026-09-03)* | A budgeted Mac may release **whole projects** it is not assigned to hold — never individual objects (that stays the §7.3 object GC, unchanged). Requires: idle 14 days, a **known** hold decision outside {pinned, replica}, absence from every current head's replica set, complete strict-loaded heads, **holder confirmation from ≥ min(2, replica-set size) other connected devices via a live full head fetch at the decision edge**, and either the 14-day unassigned grace or **store pressure**. **Owner-held projects are candidates only under pressure** — the per-Mac cap exceeded by peer-held bytes, or the volume's effective remaining below the **256 MiB low-water mark** on an **Optimized** Mac — **never on elapsed time**, and never without the same never-evict checks and the same holder confirmation. Two-phase (**prepare — journal, park heads, retract, stop serving and refuse writes — → live holder confirmation → commit**, cancel on any failure), at most one project per hourly pass, cancel/crash restores after a parked-head audit. **No "evict now" and no "heads changed" verbs** — D11 preserved | §7.3 |
| D23 | Retention coupling *(2026-09-03)* | Unchanged behavior, now normative: **All Copies compresses** expired archived chats; **Optimized deletes** them past the user's retention setting | §7.3, §12 |
| D24 | Content-defined chunking *(2026-09-26)* | Payloads are cut into shards by **normalized gear-hash CDC** (FastCDC: min 256 KiB, target 1 MiB, max 2 MiB; SplitMix64 gear table from a fixed seed, pinned by golden vectors), not fixed 2 MiB slices, so bytes two payloads share dedup wherever they sit. Producer-only: manifests stay ordered shard lists; restore, replication and GC are unchanged, and fixed-size manifests stay valid. Compaction re-cuts an archived chat's fixed-size history chain once, as an ordinary head advance | §6.1, §6.7 |
| D25 | Lifecycle coupling *(2026-09-26)* | A chat's Hydrangea streams live exactly as long as its chat row. Deleting the row records a **durable retire obligation in the same DB transaction**. The owner then writes tombstone heads, clearing the obligation only on success and retrying on every maintenance pass. A pending obligation holds the project's store back from eviction. Only the owner retires; mirrors reclaim through their own GC (D11). There is no separate archived-history expiry | §7.3.3 |

---

## 1. Thesis and substrate (read once, then build)

**Hydrangea's job changes from *moving* a copy on request (`SessionHydrangeaCopy`,
[`SessionCopy.swift:35`](../Sources/NucleicCore/Transfer/SessionCopy.swift)) to
*maintaining* copies continuously.** Three facts make it cheap:

1. **Git is already a content-addressed store.** A snapshot taken with a throwaway index
   (`git write-tree`) yields only changed objects; unchanged files dedup to the same blob SHA
   and never travel twice. We shard the *incremental pack*, never the worktree — that is what
   satisfies "no constant git ops, no syncing of entire worktrees."
2. **Every enrolled full worktree carries its own durable base.** An origin is only a sanitized
   clone fallback; it is never a negative in project history and is never required to restore it.
3. **The replication pattern exists.** The transcript mirror
   ([`TranscriptMirrorStore.swift`](../Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift),
   [`TranscriptSyncCoordinator.swift:87-136`](../Sources/NucleicCore/Mirror/TranscriptSyncCoordinator.swift))
   is a pull-based, holder-probing replicator. Hydrangea reuses that shape with content addressing
   (reconciliation = set difference) and placement (D2).
   *(Coordinator anchors in this document re-derived from HEAD 2026-08-15; the pre-Phase-5 offsets
   `:62-79`, `:96-111`, `:59-62` and `TranscriptMirrorStore` `:112-116` are stale. Both files now
   also exist as convergent package twins under `hydrangea/Sources/HydrangeaMirror/`, at the same
   line numbers, and under `.replicationProducer` the coordinator is driven by the node's
   `HydrangeaMirrorPolicy` — HYDRANGEA_SDK_DESIGN §5.5. The pattern being reused here is unchanged
   by either.)*

Substrate facts an implementor must know before writing code:

- Chunking/flow-control precedent: `TransferChunk.maxDataBytes = 2 MiB` under the 16 MiB frame
  cap, stop-and-wait window 4, per-item resume cursors
  ([`TransferMessages.swift:327-363`](../Sources/NucleicProtocol/Sync/TransferMessages.swift),
  [`WireFraming.swift:8-10`](../Sources/NucleicProtocol/CBOR/WireFraming.swift),
  `SessionTransferCoordinator.swift:31-33`).
- Wire extensibility rules: independent per-subsystem format versions
  (`TranscriptSyncMessages.swift:16-20`); capability bits decode-default-false
  (`WireMessages.swift:130-295`); **`ClientMsg` throws on unknown tags**
  (`MessageEnvelope.swift:435-438`) so every new client verb must be gated on the receiver's
  advertised capability; every new `HostMsg` needs a `SyncClient.Event` case + branches in all
  four exhaustive switches (two are iOS-only, compiled solely under `xcodebuild`).
- Git seams: WIP-capture recipe `finalize(.auto)`
  ([`WorktreeManager.swift:449-476`](../Sources/NucleicCore/Git/WorktreeManager.swift)); commits
  land only at ship/integrate (`SessionController.swift:1667`), transfer quiesce, reclaim
  (`WorktreeManager.swift:913`); only `createPR` pushes (`:673-703`); bundle restore recipe
  `createFromTransfer` (`:834-865`); repo-shape gate (shallow/partial/LFS block, mirrored here)
  ([`TransferGit.swift:38-67`](../Sources/NucleicCore/Transfer/TransferGit.swift)); project
  identity triple UUID / root commit / normalized remote (`TransferGit.swift:72-106`).
- Topology: full mesh of paired Macs/runners (`PeerClient.swift:60-68,577-599`), relay as E2EE
  fallback; realistic mesh size 2–6 members.
- Nothing content-addressed exists today; transcript fetch has **no** flow control
  (fire-and-stream, `ConnectionHandler.swift:646-658`) — shard fetch must NOT copy that; it
  copies the transfer ack window instead.

---

## 2. Vocabulary (used precisely throughout)

> **Platform amendment (2026-10-08).** The owner decided that phones may keep an opt-in, capped
> (~2 GiB, most recent sessions) cache of sealed shards under a new `canCacheHydrangea`
> capability. A phone still never becomes a **member**: it is not counted toward R, is not an
> eligible member for placement, and the restore planner reads from it only as a last resort.
> Until that ships (it needs the iOS app to consume the SDK, SDK_DESIGN Phase 12), everything
> below holds as written. See
> [HYDRANGEA_PLATFORM_PLAN.md](../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) B8.

- **Member** — a paired Mac or runner on the mesh. Phones are never members for Hydrangea.
- **Eligible member** — a member advertising `canMirrorHydrangea` that holds (or can receive) the
  project key.
- **Owner** — the single host currently running a session (single-writer,
  [MESH_TRANSFER.md](MESH_TRANSFER.md) invariant #1). Only owners produce.
- **Replica set** — the deterministic set of eligible members assigned to hold a project's
  shards (§5). The owner holds its own data implicitly and is *not* counted in R.
- **Shard** — immutable encrypted blob of ≤ 2 MiB plaintext cut at a content-defined boundary
  (D24), ID = SHA-256 hex of its ciphertext.
- **Manifest** — immutable encrypted CBOR document describing one snapshot event; ID = SHA-256
  hex of its ciphertext.
- **Head** — the newest manifest of a stream: `(manifestID, ownerGeneration, snapshotSeq)`.
- **Mesh-durable** — a head is mesh-durable when ≥ min(R, |replica set|) replica-set members
  have gossiped holding it (§5.3).
- **Lock ledger** — the per-domain `lock` stream (§17.2): the append-only, single-writer record
  of lock events; a member's current lock table is a pure fold of it.
- **Lock authority** — the single host arbitrating a lock domain (§17.3), fenced by
  `authorityGeneration` under the §10 head-advance discipline.
- **Release fence** — the rule that a `released` ledger event is observed by a device only once
  that device holds the event's `requiredHeads` — the landed project files (§17.4).

---

## 3. Streams — what gets sharded per project

Every stream is a chain of manifests. Three stream kinds (D1, all wave 1):

### 3.1 `worktreeSnapshot` (per session)

The uncommitted state of a live session worktree: **two trees** (D10) — the working files as
they sit on disk, and the git index (staged state) — captured by §6, shipped as a thin
incremental pack. This is the headline stream; RPO = one cadence interval.

### 3.2 `history` (per session, plus one per-project base chain)

Git objects the origin does not have, without which snapshot packs cannot be applied:

- **Per session:** commits on `nucleic/<slug>` from `baseSHA` to the branch tip, produced every
  time the tip moves (§6.6). *Required* for restore whenever the branch tip was never pushed —
  i.e. almost always.
- **Per project (`sessionID = nil`)** — every enrolled full worktree, regardless of origin.
  First capture and recognized legacy reseed stage a parentless `full` default group and, when
  distinct, a `selfContainedDelta` current branch group, plus a parentless root checkpoint. Later
  deltas subtract only tips proven in the exact writer/generation/key lane; `origin`,
  `lastKnownOriginDefault`, and `refs/remotes/origin/*` are forbidden negatives.

**Materialization boundary (slice 5).** Every enrolled full worktree produces a self-contained
default-plus-current project-history closure and paired root checkpoint, regardless of origin. A
Mac or Linux runner with exact pinned keys prefers that closure to cloning. Shallow,
partial/promisor, and LFS sources are unenrolled and clone-only for non-holders.

### 3.3 `nativeTranscript` (per session)

The agent CLI's own resume file (`<backendSessionID>.jsonl`, today only shipped inside a live
transfer, [`TransferChannel.swift:116-132`](../Sources/NucleicCore/Transfer/TransferChannel.swift)).
Append-only: each manifest's payload is the byte range since the previous manifest
(`payloadKind = .jsonlSegment`). Restoring the full concatenation + the `backendSessionID`
gives true `claude --resume` after resuscitation.

### 3.4 `lock` (per lock domain) *(added 2026-07-21, D18 — not wave-1; ships with §15 phase 7)*

The append-only **lock ledger** of §17.2. Not a file stream — it carries no project content;
its payloads are small CBOR lock events (`payloadKind = lockEvent`, usually one shard) and its
`released` events *reference* content heads (§17.4). Ledger manifests reuse the §6.3 schema
with `stream = "lock"`, `sessionID = nil`, `branch` = the domain ref, and `ownerGeneration`
carrying the **`authorityGeneration`** (§17.3) — the §10 head-advance rule applies verbatim.
Single writer: the domain's lock authority.

**Not sharded:** the Nucleic transcript (already mirrored byte-faithfully by the existing
mirror — do not duplicate), the GRDB database (gossip + transfer records already carry its
durable content), credentials (never replicated — MESH_TRANSFER invariant), and `.gitignore`d
files (rebuildable, unbounded). **Enrollment gate:** `TransferGitProbe.repoShape` — shallow,
partial/promisor, or LFS repos do not enroll; the UI must show "not mesh-protected: <reason>",
never silently skip (§13).

---

## 4. Cryptography (D6, D7)

### 4.1 Keys

- Per project, at enrollment, the enrolling host generates a random 32-byte **project master
  key** `K_p`.
- Derived subkeys via HKDF-SHA256 (swift-crypto, works on Darwin + Linux):
  - `K_enc  = HKDF(K_p, info: "nucleic.carbon.enc.v1",  32 bytes)`
  - `K_siv  = HKDF(K_p, info: "nucleic.carbon.siv.v1",  32 bytes)`
- `K_p` never leaves key custody paths; only subkeys are used by the store.

### 4.2 Deterministic AEAD (SIV-equivalent, buildable with swift-crypto)

swift-crypto has no AES-SIV, so use the standard derived-nonce construction, which gives the
same guarantee (same plaintext ⇒ same ciphertext; nonce reuse impossible across distinct
plaintexts):

```
nonce      = HMAC-SHA256(K_siv, plaintext)[0..<12]
sealed     = AES-256-GCM.seal(plaintext, key: K_enc, nonce: nonce)
blob       = nonce ‖ sealed.ciphertext ‖ sealed.tag
shardID    = SHA256(blob).hexString        // lowercase, 64 chars
```

Decrypt: split `blob`, open with `K_enc`/nonce, GCM tag authenticates. Properties the design
relies on:

- **Determinism** ⇒ identical plaintext shards dedup to one stored blob and one wire transfer,
  and `shardID` is derivable by re-encryption (the producer never needs a plaintext→ID map).
- **Verify-without-decrypt** ⇒ any holder (including a future untrusted `ShardSink`) validates
  a shard by re-hashing `blob` and comparing to `shardID`. Required on write and on every read
  before serving (§7.2).
- Accepted leak: equality of identical plaintext within one project is visible to
  non-key-holders. All replica members hold the key anyway; documented in §13.

Manifests are encrypted with the exact same construction (`manifestID = SHA256(ciphertext)`).
Replica members decrypt manifests in memory to index/GC; a dumb sink never needs to.

**Versioning (added 2026-08-22 — everything above is now "v1", and v1 is byte-unchanged.)** The
layout above carries no version marker, so a reader cannot tell which key schedule sealed a blob
before it opens one. `HydrangeaCrypto` therefore defines an eight-byte cleartext header —
`"HYDRA!" ‖ version(1) ‖ 0x00` — prepended for v2 and *absent* for v1, so unprefixed bytes on disk
mean v1 by definition and no existing shard changes. When present the header is both the GCM
associated data and part of the nonce PRF input (`nonce = HMAC-SHA256(K_siv, header ‖ plaintext)`),
and `blobID`/`shardID` still hashes the whole blob, header included — so dedup, verify-without-
decrypt and content addressing stay exactly as described above. v2 swaps the §4.1 info strings to
`nucleic.hydrangea.enc.v2` / `.siv.v2`; both schedules are derived up front and selected by the
recorded version. Sealing still defaults to v1 and is gated on `HydrangeaCryptoFloor`, which stays
down until every paired device advertises `canOpenSealedV2` — the reader ships ahead of the writer
because a binary already in the field cannot be taught the header retroactively. Full rationale:
`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §7.1.1.

### 4.3 Distribution

Project keys ride the **existing credential mesh** (HYDRANGEA_RUNNER §6 — the machinery that
already places agent credentials on eligible hosts) as one canonical, versioned, all-project
credential kind: `hydrangea-project-key-bundle`. A producing Mac derives the bundle read-only
from durability custody and produces a seal only for a request from a pin-authenticated peer
that remains paired as exactly `.cloud` and whose requested 32-byte sealing key equals the key
learned from that same authenticated peer's manifest; phones and other Macs are not recipients.
Distribution is fenced by its own epoch. Live/whole-kind revoke, leave, reset, and node-owned
deletion advance it before suspension; producers revalidate after inventory export and immediately
before every reactive seal or proactive seal/send. A mismatch is dropped and rescheduled, and
export is unavailable while quarantine, cleanup, tombstone persistence, or a lifecycle owner is
pending.
The runner merges it into one owner-only aggregate, retaining
each unsuppressed generation independently, and advertises only exact `(projectUUID,
generation)` pairs that a custody read can actually recover. A higher generation does not remove
an older generation.

A per-project tombstone names `revokedThroughGeneration`; landing it removes the covered
generations from the runner aggregate, purges local custody, and republishes presence before the
next dispatch drain. The runner store first preflights the complete candidate (including fork and
conflict validation); an invalid candidate suppresses nothing. The exact tombstoned slots returned
by a successful preflight are durably suppressed before its digest-bound commit. If another
producer advances the aggregate first, landing re-preflights in a bounded three-attempt loop and
retains older-plan-only suppression as unresolved work; it never falls back to token-less commit or
silently unsuppresses. This is
**local-use suppression**, not proof that an offline or untrusted runner erased bytes it already
received. The fleet-wide rotation transaction—provision the new
generation everywhere, advance the active generation only after acknowledgements, then revoke
and eventually garbage-collect the old generation—is deliberately deferred; slice 4 implements
the bundle/generation/revocation substrate, not that transaction. A member missing the exact key
still serves opaque shards but reports `keyMissing`; it is not eligible to materialize the pin.

Once that future transaction has re-keyed every protected shard, the producer's live revoke closes
admission and drains existing leases before calling
`HydrangeaService.purgeProjectKeys(projectUUID:throughGeneration:)`. The service suppresses and
directory-durably unlinks the revoked local generation before committing and announcing the
inventory advance. Returning permits admission to reopen; failure does not. A revoke before re-key
completion is not a legal operation. Exactly one attempt per project is in flight: the obligation is
recorded before the first suspension and the coalesced credential worker sweeps the same map, so a
sweep that found a parked revoke would otherwise start a second attempt whose lifecycle transaction
outlives the call the caller awaited — leaving distribution closed after the revoke was observed to
finish. The sweep skips a project already in flight and lets the owning attempt clear or rearm it.

Suppression, admission, and lifecycle purge are restart-fail-closed. AppStore production custody
and the standalone `.live` seam use `startLatched: true`, and `startLatched` now *defaults* to true
in `HydrangeaKeyCustody.init`, `HydrangeaService.init`, and the
`HydrangeaDurabilityEscrowSeam` memberwise initializer, so a forgotten argument latches rather than
opening. Unlatched construction exists only under the named
`unsafeUnlatchedForTesting(...)` statics on both types, used by fixtures and nothing else; `.none`
stays unlatched only because it constructs no custody. A recover-only standalone live runtime
without reconstruction authority fails
construction. Direct reads and project-key activity are unavailable before reconstruction. The node checks the live
materialization capability before forwarding an inbound request, and the AppStore delegate checks
again while acquiring a lease. Landing, leave, reset, whole-kind revocation, and node-owned
deletion synchronously close the gate and invalidate leases before their first suspension. After
empty presence is published, a bounded drain precedes purge; an in-flight acquisition checks the
lease at every journal phase boundary and returns the protocol transient refusal if invalidated.
The close/publish/drain step, custody-slot capture/suppression, and verified custody purge apply on
Macs as well as runners; only the physical vault-aggregate unlink is runner-specific. Landing has
a separate epoch captured at authenticated entry and checked before merge, and applies the
authenticated verb's whole-kind tombstones — with the same `deletedAt`-monotonic freshness rule as
generic vault landing — *before* the sealed box is opened, so a bundle covered by a durable stone is
never decrypted and an uncensused generation inside it cannot replay into the aggregate. Capture
and every revalidation also refuse quarantine, v49 cleanup, and tombstone-persistence work, even
after the final lifecycle owner releases. The shared
whole-store purge helper is itself a lifecycle owner: closing the materialization gate alone left
admission open, because admission consults the owner set and the landing epoch rather than that
flag. An enclosing transaction's owner is always distinct from the helper's, so a nested purge
cannot reopen the enclosing verb's admission, and the helper reopens only once the complete owner
set is empty. Reset advances both epochs and
re-arms custody first, stops node/sync credential channels before purge, then mutates identity,
reconstructs under that identity, releases, and starts. Leave holds one owner across its whole body
and purges before it retires membership, but does not bounce the node: the owner set and both epochs
refuse authenticated landings at admission and invalidate in-flight seals transport-independently —
covering a provision already queued behind the connection, which stopping a channel never did — so
leave runs drain, verified purge, tombstone, retire, reconcile and release on one uninterrupted
client generation. Reset still stops and starts, because a fresh identity has to be minted with the
node down. A missing durability runtime never proves the disk empty. For the un-overridden default
root under Application Support, no absence or filesystem-UUID proof is required: the purge always
constructs startup-latched runtime-independent custody and a disk-backed producer inventory,
creating `keys/` and `control/` if needed, unions `heldKeySlots()`, `heldKeyGenerations()`, suppressed
and unresolved slots, suppresses durably, runs verified `purgeAllKeys()`, and only then clears v49.
Thus a fresh Linux runner still performs a verified purge without `/dev/disk/by-uuid`; inability to
create, enumerate, or write the default root's parent/root is `.unprobeable`.

Effectively overridden roots retain an instance-owned media proof because they may be removable or
bind-mounted. Preflight canonicalizes only the trusted Application Support data root, appends the
entire default-relative suffix lexically, and compares that path with the symlink-followed root.
A redirect at the root or any parent below the trusted boundary is therefore an override without a
settings entry, and the returned resolved locations fix that canonical target for the process lifetime. The nearest-existing-ancestor resolver follows symlinks, appends missing components
with directory semantics, and compares a normalized canonical path, so creating the leaf cannot
change equality through a trailing slash. Darwin uses filesystem canonical spelling and folds case
only for a volume that reports case-insensitive names; Linux remains exact. Darwin requires
`st_dev` and `volumeUUIDStringKey`.
Linux requires `st_dev`, the filesystem UUID mapped through `/dev/disk/by-uuid`, and the owning
`/proc/self/mountinfo` zero-based `fields[3]` (`root`) plus `fields[4]` (mount point), the one-based
fourth and fifth fields; a vanished bind mount exposing
its empty underlying directory therefore has different provenance. If any field or the
instance-owned preflight proof is unavailable, the root is `.unprobeable`. When the proof holds and
the root exists, the purge opens the same disk-backed custody/inventory and performs the full
census, suppression and verified purge; emptiness alone is never permission to clear v49.

An unprobeable override retains v49 and keeps startup custody/admission latched, but no longer
unconditionally blocks leave/reset. If the independent boot-volume v49 obligation is written and
read-back-verified, the membership or identity transition may proceed and the surfaced error says
cleanup will retry; reachable custody also attempts to verify `purge-pending`. A failed v49
verification aborts; a reachable-custody marker failure remains diagnosed and retried but does not veto the
transition after v49 has verified. Startup retries the obligation before its
absent-runtime shortcut, and once the expected volume returns it censuses, suppresses and destroys
material before clearing v49 and releasing the latch. Accepted slice-6 residual: a bit-identical
block-level clone at the same path with recycled `st_dev`, filesystem UUID and mount provenance can
pass this proof. Its copy is destroyed; binding a later-returning original requires physical-device
identity from `/dev/disk/by-id` or the IORegistry media UUID.

Every default or effectively overridden root also carries the owner-only, directory-durable
`control/store-authority` file with exact contents
`hydrangea-store-authority-v1:<lowercase UUID>\n`. Preflight reads or creates it with `SecretFile`
and carries the UUID as instance-owned proof. GRDB migration v51 stores strict root-keyed bindings
`(canonical root, UUID, epoch, active|retired)` on the boot volume and reads every transition back.
A Hydrangea-root relocation retires the source binding, omits its authority file from the copy,
installs a fresh destination UUID and active binding, and only then publishes the new root. A
failure before publication leaves the old root active and the destination inert; best-effort source
deletion never reactivates a surviving old copy. Recovery selection of a retired or unknown root
keeps startup latched until verified census, suppression, and purge explicitly reactivate it with a
new epoch. Renaming root A aside and creating an empty same-volume root B likewise retains the
obligation. A bit-identical block clone remains the accepted residual because it copies the UUID.

A slot-bearing
`suppression-unverified` marker and the whole-store `purge-pending` marker live in custody's
independent control location; the latter counts only after a durable write/read-back verification.
On every startup, before any clean-state return, explicit suppression retry first revalidates a
repaired directory/control authority; only then does the runner reconstruct tombstoned slots from its
recipient aggregate and a Mac reconstructs them from producer inventory
`revokedKeyGenerations()`. The producer inventory retains revocation authority for later exports;
custody suppression is the separate local-read projection. A decode/read or suppression failure is
never interpreted as empty: materialization and decryptable-pair advertisement remain disabled and
the coalesced retry stays armed. The startup latch is released only after the entire reconstruction
and suppression pass verifies; every retry keeps it held until that pass succeeds. Reconstruction is
the one pass that may still stay vacuous on a missing runtime, because it destroys nothing and owes
nothing: with no custody at
all there is no key store to revalidate, no suppression marker to retry and no latch to release, so
the pass is vacuous and reset's node start — which is gated on it — still runs instead of leaving the
device on a fresh identity that was never installed. A runner aggregate present without custody is a
broken pairing rather than an empty device, and one slot from the census, the durable tombstone scan
or the cleanup obligation makes custody mandatory again and fails closed.

Leave/reset may continue after a failed physical purge only when the independent boot-volume v49
obligation is written and read-back-verified; reachable custody additionally writes and verifies
`purge-pending` for defense in depth, but only a failed v49 write/read-back aborts identity/pairing
mutation. A lease drain that times
out arms the same v49 obligation and verifies it before throwing; a failed write travels out inside
the timeout error so quarantine retries it, surfaces it, and refuses the transition rather than
discarding it. An authenticated legacy whole-kind
revocation is always written to the durable revocation ledger. Independently, a
`projectKeyMaterialCleanupPending` row in the session metadata database is set before cleanup,
survives custody-control failure and restart, and clears only after directory-durable unlink of
every custody copy plus the runner aggregate when that store exists. The v49 state is exactly one strict singleton row: missing,
duplicate, malformed, or failed read-back state throws and leaves startup fail-closed; setting the
obligation uses an upsert plus read-back. Whole-kind revocation also persists captured slot identities in monotonic
suppression before the tombstone-ledger write.
The coalesced retry processes this v49 obligation through runtime-independent verified purge before
requiring live custody, then reacquires custody for per-slot work; a returned volume can clear while
the runtime is still absent.
Purge also reacquires live custody after the awaited root probe, so a runtime installed during that
await wins over fallback construction. Joining an already-released custody coordinator never
re-latches startup implicitly; only `rearmStartupLatch()` does so, while a never-released
coordinator remains latched.
`RunnerCredentialVault.remove` deliberately refuses the project-key kind so this verified two-store
transition cannot be reduced to a Boolean file delete.
For a whole-store Mac purge, the identity-only producer census is broader:
`heldKeyGenerations()` returns every active, retained, or revoked generation. AppStore durably
suppresses the union before `purgeAllKeys()` or clearing v49, and startup under a durable whole-kind
tombstone repeats that all-generation census. This covers a generation that survives only in
Keychain plus producer inventory with no custody file to enumerate.
Project-key writers accept `SecretFile.write(_:to:) throws -> SecretFile.CommitState` only when it
returns `.committed`; its `.notCommitted`, `.committedButNotDurable`, and `.notOwnerOnly` errors
are failures. A committed-but-not-durable rename must not trigger deletion of the installed
destination.

**Custody hardening (shipped 2026-09-18).** Four additions close the gaps this section previously
left open; the full statement lives in
[HYDRANGEA_MATERIALIZATION.md §5](HYDRANGEA_MATERIALIZATION.md#5-project-key-custody-and-distribution).

- **Advisory directory locks.** `HydrangeaAdvisoryDirectoryLock` gives custody and both project-key
  bundle stores cross-process exclusion — `Mode.shared` for reads, `Mode.exclusive` for mutations.
  It opens the directory `O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW` and `fstat`s the
  descriptor, requiring `S_IFDIR`, `st_uid == geteuid()` and mode exactly `0o700`; anything else is
  `LockError.unsafeDirectory`. A platform that cannot provide the lock reports
  `Diagnostic.unsupportedSingleDaemonFallback(canonicalDirectory:errno:)` **once per canonical
  directory** and proceeds single-daemon; Windows throws `unavailable(path:errno: -1)`. Lock order
  is stated once and never inverted: custody takes `registryLock` → `Coordinator.lock` →
  keys-directory flock, and each bundle store takes its `private static let processLock` **before**
  `HydrangeaAdvisoryDirectoryLock.withLock`.
- **Descriptor-bound custody IO.** Key reads are TOCTOU-safe end to end:
  `openat(dirfd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)` (`ENOENT` ⇒ nil), `fstat` on the opened
  descriptor requiring `S_IFREG`, `st_uid == geteuid()` and `mode & 0o7177 == 0`, then
  `fstatat(..., AT_SYMLINK_NOFOLLOW)` comparing **both `st_dev` and `st_ino`** so the name still
  resolves to the very file that is open, an exact-length read, and a directory-identity
  revalidation **before and after**. Writes are
  `openat(..., O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)`.
- **Typed read diagnostics.** A failed read is no longer a bare nil.
  `HydrangeaKeyCustody.key(for:onFailure:)` (generation 1) and
  `key(for:generation:onFailure:)` report `HydrangeaKeyReadDiagnostic` with exactly eight `Reason`
  cases — `startupLatched`, `suppressionUnreadable`, `directoryIdentityChanged`,
  `directoryLockUnavailable`, `unsafeKeyFile`, `malformedKeyFile`, `recoveryFailed`,
  `persistenceFailed` — logged as
  `hydrangea: project-key-read-failed project=… generation=… reason=…`, never key bytes.
- **v52 tombstone-retry intent.** Migration `v52-project-key-tombstone-retry` adds a strict
  singleton row (`pendingProjectKeyCredentialTombstone()` /
  `setPendingProjectKeyCredentialTombstone(_:)`, violations throwing
  `ProjectKeyTombstoneRetryPersistenceError.{malformedState, unexpectedKind, verificationFailed}`).
  The intent is written **and read back** before any lease drain — on persist failure **no key
  material is purged** — survives the physical purge and the node-owned ledger commit, and clears
  only once the ledger tombstone is read back and covers it
  (`CredentialTombstone.merged(recorded, projectIntent) == recorded`, custody cleanup complete),
  with a nil read-back verify. Startup reads it before any absent-runtime shortcut and keeps
  custody latched until it clears.
- **Physical media proof.** `StorageVolumeIdentity.physicalDeviceID` binds a purge to real media:
  Darwin `"darwin-iomedia:\(mediaUUID)"` from the IORegistry, Linux `"linux-by-id:\(alias)"`
  resolved through `/proc/self/mountinfo` → `/dev/disk/by-uuid` → `/dev/disk/by-id` with exact
  partition match and the priority `wwn-` > `nvme-eui.` > `ata-` > `scsi-` > lexical. A missing
  physical identity makes only an **effective override** unprobeable — the default Application
  Support root still takes a verified purge on a runner without `/dev/disk/by-uuid` — and an
  overridden root without it fails closed.

Rotation itself — provision the successor everywhere, advance the active generation on
acknowledgement, revoke, then collect — remains the named follow-up
`HydrangeaProjectKeyRotationTransaction`
([HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)). What ships here
is the bundle, generation and revocation substrate it will be built on.

### 4.4 Escrow (D7)

At enrollment the Mac writes `K_p` to the user's **iCloud Keychain** as a synchronizable item
(`kSecAttrSynchronizable = true`, service `"nucleic.carbon.projectKey"`, account =
projectUUID). Recovery path for total-device-loss: new Mac signs into iCloud → pairs → reads
escrowed keys → decrypts shards back-filled from any surviving holder or future sink. Linux
runners never touch iCloud (they get keys via §4.3). If Keychain write fails, enrollment still
proceeds but the durability chip shows "key not escrowed" (§12).

---

## 5. Placement (D2, D3, D4)

### 5.1 Inputs, computed identically by every member with no coordination

```
eligible(project) = members m where:
    m.capabilities.canMirrorHydrangea           // Macs + runners only; never phones
  ∧ m holds (or can receive) hydrangeaProjectKey(project)   // §2, §5.4.2 — custody/escrow
  ∧ ( m.hydrangeaStorageMode == all             // §5.4: All Copies never declines placement
    ∨ m.hydrangeaAcceptsNewPlacements )         //   otherwise the advertiser's own bit;
                                                //   absent advertisement ⇒ false
  ∧ m is not the project's current owner-of-record for this computation
pinned(project)   = { m ∈ eligible : m.alwaysOn ∨ m.hydrangeaStorageMode == all }
                                                    // runners default alwaysOn=true;
                                                    // user may pin Macs in Settings;
                                                    // All Copies Macs are pinned by mode (§5.4.1)
```

Membership comes from the existing mesh-roster gossip (`PeerClient` roster,
`PeerClient.swift:840-843,908-912`). `alwaysOn` is a new roster flag, additive/decode-default
false. `hydrangeaStorageMode` and `hydrangeaAcceptsNewPlacements` come from the additive
`hydrangeaStorage` presence block (§5.4.3): the **advertiser** computes
`acceptsNewPlacements`, hysteresis and all, and an observer takes it verbatim — never
recomputing it and never treating the advertised remaining-budget bucket as a weight
(§5.4.4). A member advertising nothing is ineligible for **new** placement; it is not thereby
told to drop anything it already holds (that is §7.3's eviction pass, on its own rules).

### 5.2 The replica set (hybrid rendezvous, D4)

```
score(m)     = SHA256(projectUUID_bytes ‖ m.hostID_bytes)  // interpret as big-endian UInt256
base         = top-R of (eligible \ pinned) by descending score, R = 2
replicaSet   = pinned ∪ base
```

`score` is unchanged by the 2026-09-03 amendment: storage mode and budget gate *eligibility*,
never the ordering within it.

Deterministic: every member computes the same set from the same roster. **Placement is a pure
function of the roster snapshot** — no placement map is gossiped, and none is persisted. There
is no on-disk placement cache (the former `placement.json` never existed as anything but a
cache and is removed from §7.1); every member recomputes on demand.
Membership change ⇒ recompute:

- **New winner** ⇒ it back-fills (§8.5).
- **Ex-member** ⇒ keeps its shards for a **14-day grace** (free extra redundancy), then its
  normal GC (§7.3) reclaims them. There is no "evict now" message (D11).

### 5.3 Durability accounting and degradation (D3)

The owner tracks, per stream head, which replica-set members' gossiped heads include it. A head
is **mesh-durable** when `count ≥ min(2, |replicaSet|)`. Surfacing (never blocking):

| Condition | Chip state |
|---|---|
| head durable on ≥2 replicas | `protected ×N` (N = holders incl. owner) |
| exactly 1 replica holds it | `reduced redundancy` (amber) |
| `replicaSet` empty (mesh of one, or no key-holders) | `not protected` (red) + first-run nudge "pair a second device or add a runner" |
| enrolled but repo-shape-blocked / over disk cap / key not escrowed | `not protected: <reason>` |

### 5.4 Storage modes, budget eligibility, and local holding state *(added 2026-09-03; D20–D23)*

Everything above says *whether* a member holds a project. It never said **how much** a Mac is
willing to hold. This section says that, and it is normative.

#### 5.4.1 The two modes (D20)

Storage mode is **per Mac, not per project**, persisted under the frozen key
`nucleic.carbon.storageMode`:

| Mode | Value | Placement role | Cap |
|---|---|---|---|
| **All Copies** | `all` | a **pinned always-on member** (D4 pinning) of **every** project whose key it holds or can receive; it pulls every such project's chains | **none** — Hydrangea imposes no policy cap in this mode |
| **Optimized storage** *(default)* | `optimize` | an ordinary **rendezvous** member (R = 2, D2/D3) | a **per-Mac total cap**: `nucleic.carbon.diskCapGiB`, default **2 GiB**, range **1–512** |

- All Copies is a *placement* statement, not a fetch-everything special case: the Mac enters
  `pinned(project)` for every eligible project (§5.1) and the ordinary §8 coordinator does the
  rest. Because Hydrangea imposes no cap in this mode, All Copies can exhaust the physical disk.
  That is **surfaced honestly** (§13) and is **never** solved by quietly declining placement,
  evicting, or trimming — a mode the user chose to mean "keep everything" does not get to keep
  less and stay silent about it.
- The Optimized cap is a **total for this Mac**, across every project, and it bounds **only the
  bytes this Mac holds for peers**. The Mac's **own** projects' snapshots are **exempt**: they
  are never paused, deferred, or declined for cap — D3's never-block rule is not weakened by
  this amendment — though they **do** count in the usage figure shown to the user, because the
  disk they occupy is real and a usage number that hid them would be a lie.

#### 5.4.2 Key eligibility

Read §2's "holds (or can receive)" literally: **any paired member advertising
`canMirrorHydrangea` is treated as holding, or able to receive, the project key**, because key
delivery is a custody/escrow matter (§4.3 credential mesh, §4.4 iCloud escrow) that is *queued*
rather than negotiated. No extra probe exists and none is added; a member that turns out to lack
the key still serves opaque blobs and reports `keyMissing` (§4.3), which is a durability surface,
not an eligibility input.

#### 5.4.3 Advertisement (D21)

Presence gains one **additive** block, in **both dialects**, under the JSON key
`hydrangeaStorage`:

```
hydrangeaStorage {
  hydrangeaStorageMode:            "all" | "optimize"
  hydrangeaRemainingBudgetBytes:   UInt64      // bucketed, see below
  hydrangeaAcceptsNewPlacements:   Bool        // advertiser-computed, hysteresis applied (§5.4.4)
  hydrangeaAlwaysOn:               Bool        // the §5.1 pin, restated here so one block answers
}                                              //   the whole placement question
```

Remaining budget:

```
effectiveRemaining = storageMode == optimize
                   ? min(diskCapGiB·2^30 − bytesHeldForPeers, filesystemFreeBytes)
                   : filesystemFreeBytes                      // All Copies: only the disk bounds it
advertised         = floor(effectiveRemaining / 256 MiB) · 256 MiB       // rounded DOWN
```

- Only the *bucket* travels. **Raw disk size is never sent** — not the capacity, not the exact
  free bytes. Bucketing down means the advertisement never overstates what a peer can place.
- The block is **republished only when `(mode, bucket, acceptsNewPlacements, alwaysOn)`
  changes**, so ordinary write traffic does not turn presence into a byte-counter feed.
- A live **`hydrangeaStorageChanged`** host→client message carries the same block when it
  changes mid-connection, so peers do not wait for the next presence round. It is a `HostMsg`
  and follows the §8.1 checklist verbatim (envelope tag, `SyncClient.Event` case, all four
  exhaustive switches; the iOS cases **inert**, D13).

#### 5.4.4 Eligibility filter and hysteresis (D21)

`acceptsNewPlacements` is computed **on the advertiser** and flips with hysteresis:

```
acceptsNewPlacements := false   when effectiveRemaining <  256 MiB
                     := true    when effectiveRemaining ≥  512 MiB
                     := unchanged otherwise                     // the band is deliberate
```

Two rules that make this safe to reason about:

- **Observers never recompute hysteresis.** A peer reads the advertised bit and uses it. If
  observers re-derived the bit from the bucket, two members watching the same Mac across a
  bucket boundary could disagree about eligibility and compute different replica sets — the one
  thing §5.2's determinism must not permit.
- **The bucket is diagnostic only.** It is shown in the viewer and logged; it is **never** a
  placement weight, never a tiebreak, and never enters `score`. Placement remains rendezvous
  hashing over a *set*, which is what makes it stable and minimally-reshuffling (D4).

The resulting formulas (restating §5.1–5.2 in one place):

```
eligible = canMirrorHydrangea
         ∧ holds-or-can-receive the project key
         ∧ (storageMode == all ∨ acceptsNewPlacements)
         ∧ not the project's owner
pinned   = eligible ∧ (alwaysOn ∨ storageMode == all)
score    = SHA256(projectUUID_bytes ‖ hostID_bytes)            // unchanged
```

A member with **no** advertisement is ineligible for **new** placement (fail closed: we do not
place on a Mac whose budget we cannot see). It is not thereby asked to give anything up.

The `not the project's owner` term and the `alwaysOn ∨ all` term compose in one direction only:
**pinning never rescues an ineligible member.** In particular an **always-on member in Optimized
mode whose `acceptsNewPlacements` is false is *not* eligible**, and therefore not pinned — the
`alwaysOn` bit chooses *how* an eligible member is held, never *whether* it is.

**Staged rollout.** While the mesh is mixed, a peer on a build that predates the `hydrangeaStorage`
advertisement (§5.4.3) has **no** advertisement and is therefore ineligible for new placement by
the rule above. Its replica slots are filled by the members that do advertise, and they reshuffle
again as it upgrades and starts advertising — so a project can show a transient **`reduced
redundancy`** during the rollout window. This is expected and self-clearing; it is not a durability
regression, and nothing is deleted on account of it (eviction requires live holder confirmation,
§7.3.1).

#### 5.4.5 Owner, and why decisions are per (project, owner)

**The owner of a head is the encrypted manifest's `ownerDeviceID` (§6.3) — never the sender.**
A blob arrives over a connection; the connection says who *relayed* it, and relaying is exactly
what mirrors do (§8.2 step 2). Trusting the sender would let any member's fetch path rewrite
who is thought to own a chain.

A project can carry heads from **several** owners at once — different sessions on different
hosts, plus the project-base chain. So every holding decision is per **(project, owner)**, and
the project-level answer **aggregates conservatively**. The aggregation is an **ordered** rule —
the first row that fires is the project's answer:

| Order | Project-level answer | Fires when |
|---|---|---|
| 1 | **unknown** | any head's owner cannot be determined. Fail closed: unknown wins over every row below, for any decision that could delete data |
| 2 | **pinned** / **replica** | this Mac is pinned for, or in the replica set of, **any *other* owner's** chain in this project. An assignment to hold someone else's data **outranks owning data here**, because dropping the project would drop a copy the mesh is counting on. Report **pinned** when every such assignment is pinned, **replica** otherwise |
| 3 | **owner** | this Mac owns **any** of the project's heads and no row above fired |
| 4 | **not assigned** | none of the above |

Owning a head is therefore *not* the top of the order: a Mac that owns one session's chain and is
also a placed replica for a peer's chain in the same project reads as **replica**, and is held to
the replica's obligations. `owner` is the answer only when this Mac carries no one else's
assignment in the project — which is exactly when releasing it can only cost this Mac's own copy
(§7.3.1 rule 6).

#### 5.4.6 Accept gate (pull side)

A member deciding whether to accept an incoming head runs these checks **in order**, and stops
at the first that declines:

1. **Stale** — the §10 head-advance rule. A lower `(ownerGeneration, snapshotSeq)` never
   advances a head; nothing further is evaluated.
2. **Key** — no project key ⇒ the blobs are opaque; serve, report `keyMissing` (§4.3), do not
   pretend to a durability ack.
3. **Concurrency** — the §8.2 caps (`maxConcurrentChains = 3`, one in-flight fetch per stream
   key, reserved synchronously before awaiting).
4. **Owner preflight** — resolve `ownerDeviceID` from the manifest (§5.4.5). Unresolvable ⇒
   unknown ⇒ decline, keep what is already held.
5. **Hold decision** — should this Mac hold this (project, owner) at all? `declined: not
   assigned` is the **expected** answer for a project this Mac was never placed on. It is
   **not** a durability failure, is not counted as one, and never colors a chip red; the owner's
   own accounting (§5.3) already measures durability against the *replica set*.
6. **Segment preflight** — bound the work before starting it: the manifest's declared
   `shards[].byteCount` total is checked against what this accept is willing to pull, so an
   oversized chain is declined up front rather than half-fetched.
7. **Relay check (D5)** — steady-state deltas ride any transport iff the manifest total is
   ≤ 4 MiB; otherwise defer for a direct link (§8.4) and surface
   `reduced redundancy (awaiting direct link)`.
8. **Capacity reservation (atomic)** — in Optimized, reserve the manifest's bytes against the
   per-Mac cap in one atomic step, so two concurrent chains cannot both "fit" into the same
   remaining budget. Failure ⇒ `deferred: disk cap` on this accept, surfaced as
   `not protected: disk cap` on the affected head. **Own ingest is exempt: when the step-5 hold
   decision is `owner`, this step is skipped entirely** — the cap bounds bytes held *for peers*
   (D20), and this Mac's own snapshots never pause on it (D3 never-block).
9. **Persist, then advance the head — in that order, last.** Shards, then manifests, then the
   head (§8.2 step 3). The gossiped head stays an honest "I hold everything reachable" claim;
   every check above happens *before* anything is claimed.

#### 5.4.7 Local holding state

Two additive files (§7.1 shows where they live):

- **`holding-ledger.json`** — per project, why this Mac holds it:
  `reason ∈ { owner, pinned, replica, unassigned, unknown }`, plus `previousAssignedReason` (the
  last of owner/pinned/replica this Mac had, for diagnostics and for restoring state on a
  cancelled eviction), `unassignedSince` (the instant `reason` first became `unassigned`) and
  `lastAcceptedHeadAt` (the instant this Mac last advanced a head for the project — the idle
  clock of §7.3.1 rule 1 reads it, so a project still receiving chains is never idle).
  **Staying unassigned never restarts the clock** — only a transition *into* `unassigned` from
  an assigned reason sets `unassignedSince`; recomputing the same answer leaves it alone, so a
  Mac that recomputes placement hourly cannot postpone its own grace forever.
  **Absent or unreadable ⇒ `unknown` ⇒ never evict** (§13). A parse failure is not license to
  delete.
- **`eviction-history.json`** — one file at the store root: **every completed record not yet
  back-filled**, plus the newest **32** that *have* been back-filled, plus **any prepared**
  record. The trim is deliberately not a flat "newest 32": a completed record doubles as the
  **"locally evicted"** marker for that project until a back-fill clears it (§5.4.8), so trimming
  a not-yet-back-filled record by age would erase the very marker the back-fill path reads. Only
  once a project has been back-filled does its record become ordinary history, subject to the
  32-record cap. **Unreadable** ⇒ the store cannot tell evicted from never-held, so capture is
  blocked for the projects where that distinction matters — those with **no local store directory
  or no honest local heads** — and the condition is surfaced as `evictionHistoryUnreadable` in
  diagnostics (§13). Projects with real local heads are unaffected; their own store is the
  evidence.

#### 5.4.8 Back-fill and restore of an evicted or partial project

On demand only — nothing here runs on a timer:

- **Direct (LAN/tailnet) holders: no limit.** This is the §8.5 bulk path, unchanged.
- **Over the relay:** permitted **only while every manifest that still needs shards is ≤ 4 MiB
  of shard bytes** (D5). Otherwise the answer is an honest **`needs a direct link`** and **no
  head is advanced** — a partially back-filled project must never look complete.
- **Partial local chains are re-audited, never trusted as stop points.** A chain walk that
  meets locally-present objects re-verifies them rather than assuming an earlier interrupted
  fetch left a valid frontier; **heads advance only after a full closure audit**. The walk is
  bounded so a corrupt or adversarial chain cannot run forever: **4,096 manifests** when a local
  honest head exists (the walk only has to close the gap behind it), and **65,536** for a fully
  evicted project, which is rebuilding its history from nothing.
- **A locally evicted project's producer must back-fill before its first new snapshot.**
  `ownerGeneration` is currently constant `1`, so a fresh chain starting at `snapshotSeq = 1`
  would sit *below* the surviving heads under the §10 rule and could never converge. Back-fill
  first, then produce.

Product entry points: the Store Viewer's **"Fetch Copies"** (whole project) and **"Rebuild
here"** (one session), and the **unarchive** path when the preserved branch is missing.

#### 5.4.9 Diagnostics

Per project: the holding reason (§5.4.7), the holder count, the durability state of the **worst**
head — `protected` / `reduced redundancy` / `not protected` (§5.3) — and, when unassigned, the
grace deadline. Store-level: bytes used, cap, whether over cap, how many accepts were
`declined: disk cap`, and the last evictions (from `eviction-history.json`).

---

## 6. Producer — `HydrangeaSnapshotter` (owner-side only)

An actor owned by `AppStore`, one instance per host, driving all enrolled projects. Mirrors
NEVER produce. All git work for a session must serialize with `WorktreeManager` structural ops
(run through the same actor) and must **skip** any session under a transfer claim or
mid-integrate. *(Anchor corrected 2026-08-15: the `transferringSessions` set named here no longer
exists. SDK Phase 4 re-homed the claim to `HydrangeaTransferClaimAuthority`, a node-mediated
writer/read-lease arbitrating durability captures (readers) against session moves (writers),
hosted by `HydrangeaNode` under `HydrangeaNodeRollout.replicationProducer`. The producer now reads
its synchronous main-actor projection: the predicate is `AppStore.sessionIsTransferClaimed(_:)`
(`AppStore.swift:2073`) over `transferClaimSnapshot` (`:2070`, published by
`publishTransferClaims(_:)` at `:18166`), and the producer's own skip is in
`hydrangeaCapturableSessionInputs()` (`AppStore.swift:17218`, guards at `:17229`, `:17232` and
`:17245`). Further corrected 2026-08-18: `HydrangeaNodeRollout` and its `.replicationProducer`
value no longer exist — the selector was deleted at retirement, so the claim authority is hosted by
`HydrangeaNode` unconditionally rather than under any rollout value. See HYDRANGEA_SDK_DESIGN.md
§5.4 and §9.1.)*

### 6.1 Per-tick pipeline for one dirty session worktree

Every command runs with `cwd = worktree path`; `<wt>` below. Fixed committer identity
`Nucleic Hydrangea <hydrangea@nucleic.local>` via `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env (do NOT use
the user's identity or the Managed-Git signing path — snapshot commits are plumbing, never
shown, never pushed).

1. **Dirty check (cheap, always first):** `git status --porcelain --no-renames`; empty output ⇒
   record no-op, apply backoff (§6.4), stop. Enroll-time: set `core.untrackedCache=true` on the
   repo.
2. **Index tree (D10):** `indexTree = git write-tree` against the session's real index.
   - If it fails with unmerged entries (exit ≠ 0, stderr mentions "unmerged"): set
     `indexTreeSHA = nil`, set manifest flag `indexUnavailable = true`, continue (working files
     still captured; restore then leaves everything unstaged).
   - `write-tree` does not mutate tracked content (it may refresh the cache-tree extension —
     harmless).
3. **Worktree tree (throwaway index — never touch the session's real index):**
   ```
   export GIT_INDEX_FILE=$(mktemp -u)           # unique path, not created yet
   git read-tree <branchTipSHA>
   git add -A                                    # tracked mods + untracked; .gitignore respected
   worktreeTree=$(git write-tree)
   rm -f $GIT_INDEX_FILE; unset GIT_INDEX_FILE
   ```
   `branchTipSHA` = `git rev-parse refs/heads/<branch>` read at step start; if the tip moves
   mid-snapshot (a ship raced us), abort this tick — the tip-move trigger (§6.6) will re-enter.
4. **Skip identical:** if `worktreeTree == previous.worktreeTreeSHA` AND
   `indexTree == previous.indexTreeSHA` ⇒ no-op (backoff), stop.
5. **Hidden anchor commits** (keep objects reachable so repo `git gc` never collects them; give
   pack negatives stable anchors; invisible to porcelain):
   ```
   wtCommit  = git commit-tree <worktreeTree> -p <prevWtCommit> -p <branchTipSHA> \
                 -m "hydrangea wt snapshot seq=<seq>"
   idxCommit = git commit-tree <indexTree>    -p <prevIdxCommit> \
                 -m "hydrangea idx snapshot seq=<seq>"          # only when indexTree ≠ nil
   git update-ref refs/nucleic/hydrangea/<sessionID>/wt  <wtCommit>
   git update-ref refs/nucleic/hydrangea/<sessionID>/idx <idxCommit>
   ```
   First snapshot of a session: omit the `prev*` parents.
6. **Thin incremental pack** (exactly the new objects):
   ```
   git pack-objects --revs --thin --delta-base-offset --stdout <<EOF
   <wtCommit>
   <idxCommit>                # if present
   ^<prevWtCommit>            # if present
   ^<prevIdxCommit>           # if present
   ^<branchTipSHA>
   EOF
   ```
   The `^branchTipSHA` negative is safe **because the `history` stream (§6.6) guarantees the
   tip's objects are independently sharded** — this coupling is the reason D1 requires both
   streams. Typical agent-cadence packs: KBs to a few hundred KB.
7. **Shard + manifest + notify:** cut the pack into ≤ 2 MiB content-defined chunks (D24, §6.7) → encrypt each
   (§4.2) → `HydrangeaShardStore.put` each blob → build + encrypt + `put` the manifest (§6.3) →
   advance the local head → send `hydrangeaHeadAdvanced` to the replica set (§8.2).

### 6.2 What a snapshot captures / does not capture

Captured: tracked modifications, deletions, renames, untracked-unignored files, file modes,
symlinks (as git stores them), the staged/unstaged split (via the two trees). Not captured:
`.gitignore`d files, `.git` internals beyond the trees, filesystem xattrs/ACLs, in-flight
editor buffers. State this in the Settings pane footnote verbatim.

### 6.3 Manifest schema (canonical CBOR v1, then encrypted per §4.2)

Canonical encoding = RFC 8949 §4.2 core deterministic encoding (sorted map keys, definite
lengths). Field order/names are frozen by tests.

```
HydrangeaManifest v1 {
  v:                1
  project:          { uuid, rootCommitSHA, normalizedRemote?, cloneURL?, localOnly: Bool }
  stream:           "worktreeSnapshot" | "history" | "nativeTranscript" | "lock"   // "lock": §3.4, §17
  sessionID:        String?              // nil only for the localOnly project-base history chain
  branch:           String?              // session streams
  baseSHA:          String?              // session streams; the diff anchor, preserved verbatim
  ownerDeviceID:    String
  ownerGeneration:  UInt64               // the resuscitation fence stamp (§10)
  snapshotSeq:      UInt64               // monotonic per (stream, sessionID, ownerGeneration), starts 1
  parentManifest:   String?              // manifestID of the previous manifest in this chain
  branchTipSHA:     String?              // worktreeSnapshot: tip at capture; history: the new tip
  wtCommitSHA:      String?              // worktreeSnapshot only
  worktreeTreeSHA:  String?              //   "
  idxCommitSHA:     String?              //   "  (nil when indexUnavailable)
  indexTreeSHA:     String?              //   "
  indexUnavailable: Bool                 // default false
  payloadKind:      "gitPack" | "jsonlSegment" | "lockEvent"
  segmentOffset:    UInt64?              // jsonlSegment: byte offset of this segment in the file
  backendSessionID: String?              // nativeTranscript stream
  shards:           [ { id: String, byteCount: UInt64 } ]   // ordered; plaintext concatenation = payload
  createdAtMs:      UInt64               // producer wall clock, informational only — never used for ordering
}
```

### 6.4 Cadence state machine (D8)

Per enrolled session: `interval = 20 s`. After each tick that no-ops at step 1 or 4:
`interval = min(interval × 2, 120 s)`. Any of the following resets `interval = 20 s` and
schedules an immediate tick: turn boundary (the seams `finalize(.auto)` was built for), a
`sendInput`, a worktree file event if a watcher is available. Turn boundaries **always**
snapshot even if the last tick was < 20 s ago. Producer pauses entirely while the session is
transferring/integrating and while the app is quiescing for shutdown.

### 6.5 `nativeTranscript` producer

On each turn boundary (piggyback the §6.4 trigger): `stat` the native file; if
`size > lastOffset`, read `[lastOffset, size)`, cut into ≤ 2 MiB content-defined shards (§6.7), manifest
with `payloadKind = jsonlSegment`, `segmentOffset = lastOffset`. If `size < lastOffset` (CLI
rewrote/compacted the file): emit a **rebase manifest** — `segmentOffset = 0`, whole file,
`parentManifest = nil` (chain restart); mirrors GC the orphaned old chain normally.

### 6.6 `history` producer and origin-trust (D16)

Trigger: the branch tip moved — hook the existing `onCommit` callback that `finalize` already
fires (`WorktreeManager.swift:449-476`) plus the ship/integrate/reclaim sites. *(2026-07-21:)*
base-branch and nvrsion-trunk tip moves at the integrate/promote/interceptor-landing sites and
at each nvrsion land also produce **project-base chain** manifests (§3.2) — emitted
**synchronously at the landing site, before any lock-release publication**, because those
heads are the release fence (§17.4). Pack:

```
positives:  <defaultTipSHA>, then the distinct checked-out <currentTipSHA>
negatives:  ^<prior tip proven in this exact writer/generation/key lane>
```

There is no origin-derived project-history negative for any enrolled project. First capture
and recognized legacy reseed stage a parentless `full` default group plus, when distinct, a
`selfContainedDelta` current branch group and a parentless root checkpoint; both heads publish in
one transaction. The complete default-plus-current attempt shares one budget: `maxTraversedObjects`
2,000,000, `maxExpandedBytes` 8 GiB, `maxObjectBytes` 256 MiB, `maxCiphertextBytes` 2 GiB
(`2_147_483_648`), `maxSegments` 512, and `maxDuration` 900 seconds. The object dimension is
`maxTraversedObjects`, not a unique-object count: traversal charges `adding: 1` per visit, so two
refs that reach the same object consume **two** units — the name bounds the traversal, which is the
cost actually being bounded, and a breach reports the `.objectCount` dimension. A budget refusal
publishes neither pin nor head for that fingerprint and uses a sanitized clone fallback when
possible; otherwise dispatch reports `captureBudgetExceeded`.

Clone-URL publication is network-only. `ProjectDescriptor.validatedCloneURL` accepts `https`,
`ssh`, `git` and `file` schemes with a `URLComponents` scheme cross-check and a non-empty host (or
path, for `file`), plus scp form; bracketed IPv6 literal authorities are accepted like any other
host. It rejects empty values, a leading `-` (argument injection), any whitespace or control
character, and an `ext::` prefix — the `ext::` guard is **scoped to the scheme position** and
case-insensitive (`value.lowercased().hasPrefix("ext::")`), precisely so a legitimate path
containing those characters elsewhere is not falsely refused. Published URLs keep their host/path
(including a valid remote `host:/absolute/path`) while URL credentials and the scp username are
removed. Password-shaped scp authorities, `localhost:/...`, `file://`, and bare local paths are
never published.

At the receiver, `ProjectDescriptor.receiverCloneURL(_:)` restores Git's conventional SSH user at
the execution boundary: a userless scp form defaults to `git@`, a URL-form remote is returned
unchanged, and every refusal is `nil` rather than a best-effort string. Routing-only tests use
`https://example.invalid/...`; the one loopback clone-arm test that executes `git clone` injects
its local bare source at the receiver-side fixture boundary, after the published request has been
recorded and checked, so no test can make a locally-publishable URL look publishable.

Every git child runs in **its own process group** (`posix_spawnattr_setpgroup(&attributes, 0)`),
and a timeout or cancellation tears down that group — SIGTERM, a 3-second grace
(`killGraceNanos = 3_000_000_000`), then SIGKILL — so no grandchild outlives a refused capture or
a half-staged clone.

### 6.7 Content-defined chunking *(added 2026-09-26, D24)*

Every payload a producer shards — `history` and snapshot packs, transcript segments — is cut by
`HydrangeaChunker` (`HydrangeaPayload.swift`). It is normalized gear-hash CDC (FastCDC, Xia et al.
2016):

- no cut before **256 KiB**;
- a strict mask (22 leading zero bits) up to the **1 MiB** target, and a loose one (18 bits) after
  it;
- a forced cut at **2 MiB**, the §2 shard limit.

The gear table is 256 SplitMix64 words from the fixed seed `0x6879_6472_616E_6765` ("hydrange").

**Why.** With fixed 2 MiB slices, a shard's bytes depended on where they sat in the payload, so the
same git objects in two packs almost never sealed to the same shard. On one measured 130 GB store,
96% of history bytes were objects some other chat's chain already carried. A CDC cut depends only on
the bytes just before it, so a shared run re-synchronizes within one chunk, seals to an identical
plaintext, and the deterministic AEAD (§4.2) stores it once.

**Producer-only.** A manifest is still an ordered shard list whose concatenation is the payload,
however it was cut. So:

- restore (§9.1), replication (§8), verification (§7.2) and GC (§7.3) are unchanged;
- manifests cut by the old fixed-size slicer remain valid and restorable;
- no wire or capability change is needed.

The streaming path (`shard(fileURL:)`) holds one 2 MiB window and cuts at the same boundaries as the
in-memory path, byte for byte.

**The parameters are dedup identity.** Changing any of them cuts every new payload differently from
every old one. `HydrangeaChunkerTests` pins them with golden vectors; a vector change is a store
format decision, not a test fix.

**Re-cutting existing chains.** Archived-chat compaction (`compactSessionHistory`) detects a chain
cut fixed-size (`HydrangeaPayload.isFixedSizeCut`). It re-cuts that chain as a single CDC pack and
advances the head past it — an ordinary head advance, so mirrors adopt it and orphan GC frees the
old chain everywhere (D11). A re-cut is skipped:

- for a chain under `historyRechunkMinimumBytes` (8 MiB; an ordinary compaction needs 64 MiB of
  savings);
- when it would add more than it supersedes (`insufficientSavings`).

**Residual.** Only session `history` chains are re-cut. Snapshot and transcript chains, and the
project lane, dedup with CDC only for payloads written after D24.

---

## 7. Store — `HydrangeaShardStore` (every member)

### 7.1 Layout

Actor, sibling of `TranscriptMirrorStore`, rooted beside the mirror root:

```
<root>/hydrangea/
  eviction-history.json             # store-wide (§5.4.7): every completed eviction record not yet
                                    #   back-filled + the newest 32 that have been + any prepared
                                    #   record; a completed record is also the "locally evicted"
                                    #   marker until back-fill clears it (§5.4.8)
  <projectUUID>/
    objects/<aa>/<shardID>          # aa = first two hex chars; ciphertext blobs; write-once
    manifests/<aa>/<manifestID>     # ciphertext CBOR; write-once
    heads.json                      # this member's head per stream + durability ack cache (plaintext:
                                    #   contains only IDs/seqs/generations — no content, no secrets)
    heads.evicting.json             # present only during a pending eviction (§7.3.1): the parked
                                    #   heads, retracted from heads.json but not yet dropped, so a
                                    #   cancel or crash can put them back after the audit
    holding-ledger.json             # why this member holds this project (§5.4.7): reason,
                                    #   previousAssignedReason, unassignedSince. Additive; absent
                                    #   or unreadable ⇒ unknown ⇒ never evict
```

There is **no** placement file. Placement is a pure function of the roster snapshot (§5.2): it
is neither gossiped nor persisted, and the former `placement.json` cache is removed — a stale
cache of a recomputable set is only a way to disagree with the rest of the mesh.

*(Since Phase 5 that mirror root is the **app-owned, node-borrowed** one — a single filesystem
owner constructed once at `AppStore.swift:1428` and lent to `HydrangeaNode` under
`.replicationProducer`, never reconstructed inside the package. The shard store's "beside the
mirror root" siblinghood therefore points at that app-owned root on every route, and a shard-store
root must be derived from the same `transcriptsDir` parent rather than from a second store
handle.)*

Writes: temp file in the same directory + `rename()` (atomic), `fsync` the file before rename.
A `put` of an existing ID is a no-op success (idempotent). Eviction of a project = directory
drop, mirroring `TranscriptMirrorStore.removeSource` (`:167-169`).

### 7.2 Verify on write AND on read (load-bearing, not optional)

`put`: re-hash the blob; mismatch ⇒ reject, log, never store. `get` for *serving a peer or a
restore*: re-hash before returning; mismatch ⇒ quarantine the file (`objects/quarantine/`),
reply `notHeld`, schedule a re-fetch. A bit-rotted mirror must degrade to "doesn't have it,"
never poison the mesh. Required tests in §16.

### 7.3 Retention + GC (D11 — mirror-autonomous, pure local rules)

> **Superseded in part 2026-08-25 (owner decision, recorded in
> [HYDRANGEA_SDK_DESIGN.md](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md) §7.4, garbage-collection
> slice):** rule 3 below starts a grace timer on session archive and then drops the session's
> chains, and rule 6 deletes its snapshot refs. Only the ref half stands. **Archived sessions'
> reachable chains are preserved indefinitely** — archive retires the local git anchor refs so the
> repo's own `git gc` can reclaim snapshot objects, and nothing else. The shard store keeps
> archived history restorable, and no GC mode collects head-reachable data: the shipped collector
> is reachability-graph-based and fail-closed, with no session-lifecycle input at all. Read rules
> 1, 3 and 4 as deferred design for a capability-gated `full` mode, not as shipped behavior. The
> stage-2a slice recorded alongside it (same §7.4, 2026-08-25/26) adds the retained-restore-root
> head vocabulary and local retention ledger that any such mode must honour before deleting
> anything; it still deletes nothing itself.

Run per project on the existing sweep cadence (piggyback the 60 s auto-archive timer,
`AppStore.swift:6481-6493`, but a full GC pass at most hourly). Rules, in order:

1. **Retained manifests** =
   - last **K = 8** manifests of every `worktreeSnapshot` chain, per (sessionID, highest
     observed ownerGeneration) — lower-generation chains are retained only until rule 3;
   - the **entire** `history` and `nativeTranscript` chains of every live session;
   - the entire project-base `history` chain while the project is enrolled.
2. **Mark**: decrypt retained manifests (members hold the key), mark every referenced shard.
3. **Session end**: a session gossiped shipped/archived/tombstoned starts a grace timer
   (default = the archived-worktree cleanup interval already in Settings,
   `AppStore.swift:6548-6569`); on expiry drop its three chains from "retained."
4. **Ex-replica-member**: if this member left a project's replica set (§5.2), start a 14-day
   grace, then treat the whole project as unretained.
5. **Sweep**: delete unmarked blobs whose mtime is > 48 h old (the 48 h floor protects
   shards that landed before their manifest).
6. **Producer-side**: on session archive, delete `refs/nucleic/hydrangea/<sessionID>/*` so the
   repo's own `git gc` can reclaim snapshot objects.

**Disk budget *(amended 2026-09-03, D20 — this replaces the former per-project cap)*.** The cap
is now **per Mac and total**, not per project: `nucleic.carbon.diskCapGiB` (default **2 GiB**,
range **1–512**) bounds the bytes this Mac holds **for peers**, across every project, and applies
**only in Optimized storage**. All Copies has no Hydrangea policy cap at all. The Mac's **own**
projects' snapshots are exempt and never pause (D3), but count in displayed usage (§5.4.1).

**Which bytes count against the cap.** A project's bytes count **only** when its holding ledger
(§5.4.7) is **present** and its reason is `pinned`, `replica` or `unassigned` — the three ways
this Mac is holding bytes on the mesh's behalf. Bytes are **not** counted when the reason is
`owner` (own data, exempt by D20) or `unknown`, and not when the ledger is **absent or
unreadable**: an unreadable ledger is already a never-evict condition, and charging it to the cap
would let a parse failure push the Mac into pressure and start dropping *other*, legible projects.
Uncounted bytes are still shown in usage (§5.4.9) — they are simply not what the policy cap
bounds.

At cap, in Optimized: the accept gate declines with `deferred: disk cap` (§5.4.6 step 8) and the
affected head surfaces `not protected: disk cap`. **Never trim retained data to make room** —
rollback depth is the product promise. What store pressure *may* do is let the eviction pass below
release a whole project — normally one this Mac is not assigned to hold, and under pressure
(cap exceeded by peer-held bytes, or effective remaining below the **256 MiB low-water mark** on
an Optimized Mac) also one this Mac merely **owns**, under the same never-evict checks and the
same holder confirmation (§7.3.1 rule 6). It never deletes objects out from under a project it is
still assigned to hold for a peer.

**Project-key generations are retained, not collected.** Each unsuppressed generation a runner
merges is kept independently: a higher generation never removes a lower one, and no pass here
garbage-collects an unrevoked old generation, so an older pin whose `keyGeneration` names a
superseded key stays decryptable. Reclaiming them is deliberately deferred to the named follow-up
`HydrangeaProjectKeyGenerationRetirement`
([HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)); it cannot be
designed independently of `HydrangeaProjectKeyRotationTransaction`, and retention without it is
safe and correct — only space is left on the table. Revocation (§4.3) remains the only thing that
removes a generation from use, and it is local-use suppression rather than remote-erasure proof.

`HydrangeaHoldingReason.materialized` is an **assigned** reason and is the one exception to the
accounting above: materialized bytes are this host's own working project, so they are **cap-exempt**,
and the project is **never evicted while bound** — the namespace binding, the applied-pin marker,
the nonterminal acquisition journal and the registered `Project` row each independently keep it
bound, and no eviction path may remove a checkout an agent could be running in.

### 7.3.1 Project eviction *(added 2026-09-03, D22)*

Eviction is **whole projects only**, and it is a different mechanism from the object GC above:
rules 1–6 collect unreachable *objects* within a project this Mac keeps, and they are
**unchanged**. Eviction releases a project this Mac was never assigned to hold in the first
place — or, **only under store pressure**, one it merely owns a copy of. Neither one ever deletes
an object that a retained manifest or live head reaches.

A project is an eviction **candidate** iff **all** of the following hold:

1. **Idle** — not open, and no session active in the last **14 days**.
2. **Known hold decision** — the (project, owner) aggregate of §5.4.5 is *known* and is **not**
   `pinned` or `replica`. `unknown` never qualifies (§5.4.7). `owner` qualifies **only under
   pressure** (rule 6) — never on elapsed time.
3. **Not in any replica set** — this Mac is absent from **every current head's** replica set.
   The planner checks this **independently of the hold decision**: it is recomputed against the
   live roster snapshot (§5.2) for every current head, not read off the ledger, so a stale or
   merely-agreeable decision can never stand in for it. Both rule 2 and rule 3 must pass.
4. **Complete inventory** — **all** current heads load strictly and are **non-empty**. A head
   this Mac cannot fully read is a reason to keep the project, not to drop it.
5. **Holder confirmation** — see below.
6. **Grace or pressure** — for a project that is *not assigned*, `unassignedSince + 14 days ≤
   now`, **or** store pressure. For an **owner-held** project, **store pressure only**. Store
   pressure means either: the per-Mac cap is exceeded by **peer-held bytes** (§7.3), or the
   volume's **effective remaining bytes are below the 256 MiB low-water mark** on a Mac in
   **Optimized** storage. The disk-pressure trigger is **Optimized-only** — All Copies has no cap
   and never evicts to hide exhaustion (§13). **Free space this Mac cannot read is *not*
   pressure**: an unknown remaining figure fails the test closed, exactly like an unreadable
   ledger, rather than being treated as zero.

**Relinquished projects.** A project that is **absent from this Mac's complete inventory of
projects** but whose heads **this Mac produced** is treated as **unassigned** for eviction
purposes — the honest reading is that the user deleted the project locally and this Mac is now
holding the leavings of something it no longer has. It is *not* treated as `owner`, so it does
not need pressure to become a candidate; it does need everything else, including holder
confirmation. Its **grace clock starts when the condition is first observed**, not when the
project was last active, so a Mac that has just noticed a relinquished project waits the full
grace before releasing it. Manual **Clean Up** runs this same pass against the **currently
connected peers** — it does not lower the bar, it just runs the pass now rather than on the hour.

**Holder confirmation (the load-bearing check).** At least **min(2, |replica set|) *other*
connected devices** must confirm, via a **live full head fetch issued at the decision edge**
(not a cached roster answer, not a stale gossip snapshot), that their heads are **identical** to
every current local head — same `key`, `manifestID`, `ownerGeneration`, `snapshotSeq`, and
retention. `keyMissing` is ignored in that comparison (it says nothing about who holds bytes).
A `nil` reply and a conflicting reply **never count as confirmation**; neither does a shard ack,
ever — an ack says a blob moved, not that a peer holds the chain this Mac is about to drop.

Each decision-edge fetch is **bounded by a deadline** (20 s by default) and the loser of that race
is cancelled. Confirmation runs *between* the phases, with this Mac's heads already parked, so an
unbounded fetch would let one peer that accepts a request and then goes silent hold a project
retracted for as long as it stays silent — the pass never returns, never reaches its cancel, and
the project serves nothing until the next launch's crash recovery. **A peer that misses the
deadline is not a holder**: silence is unknown, and unknown never counts toward the threshold.
Likewise, a confirmation that **throws or is cancelled** (a quit, a stopped producer) is
*unproven*, which is *unconfirmed* — it cancels the preparation and restores the heads before the
pass returns, rather than unwinding and leaving the project parked.

Head presence is compared on the **ciphertext manifest** (§4.2 IDs are content addresses over
sealed bytes), so the comparison **needs no project key**. A key-less mirror (§4.3 `keyMissing`)
can therefore still confirm holders and still be reclaimed — not holding the key is a reason it
cannot *restore*, never a reason its bytes are stranded on disk forever.

**Store pressure skips only the grace** — and, for an owner-held project, is what makes it a
candidate at all (rule 6). It never skips holder confirmation, never skips the never-evict checks,
and never trims assigned history: a Mac over its cap with nothing safely droppable stays over its
cap and says so (§13). At most **one project per pass**, and passes rotate **hourly** — eviction
is a slow, reversible trickle, not a sweep.

**Two-phase, so a crash cannot half-evict — and confirmation happens *between* the phases:**

1. **Prepare** — write the journal record into `eviction-history.json` (§5.4.7); **park the
   current heads in `heads.evicting.json`** and write an **empty `heads.json`** (§7.1); stop
   serving the project; and **refuse writes as well as reads** for it — no new activity lease, and
   no accept advances a head for a project with a pending record. The project is now inert but
   still on disk.
2. **Confirm** — run the live holder confirmation above, at this edge, against the now-retracted
   local state.
3. **Commit** — remove the project directory (`TranscriptMirrorStore.removeSource` shape, §7.1)
   and mark the record **completed**.

**Any failure at any step cancels** rather than continuing. Ordering confirmation *after* the
retraction is the whole point: two Macs that decide to evict the same project in the same window
cannot both confirm each other, because each one asks *after* it has already parked its own heads,
so each sees the other's retracted (empty) heads and reads them as a non-confirmation. Confirming
first and retracting second would let both pass and delete the last two copies.

Cancelling **restores** the parked heads and the prior state from the prepared record (including
`previousAssignedReason`). A **live cancel restores exactly what it parked, with no audit**:
nothing was deleted between prepare and cancel, so the bytes are the same bytes, and auditing
there could only *lose* an intact project to a transient read error — the failure the audit
prescribes is finalization, which is irreversible. The audit exists for the other case.

**Crash recovery is audited.** For a project found **prepared but still present**, restoration is
gated on **verified reads** — the content address is re-derived from the bytes, so a blob left
half-written by an interrupted removal is caught (and quarantined) rather than counted as present
— across the **whole closure the parked heads reach**: every shard of every manifest reachable
through `parentManifest`, plus every **retained restore root** the heads promise (§10). Any miss
finalizes. Republishing a head whose closure this Mac no longer holds would be a dishonest "I hold
everything reachable" claim (§5.4.6 step 9), and republishing a *retained root* it no longer holds
is worse: the mesh would stop keeping its own copies of a segment nobody can serve. The audit is
**key-gated** — a key-less mirror can verify nothing, so it finalizes rather than guessing. The
record is then **finalized as completed** and the project is treated as **locally evicted**, which
back-fill (§5.4.8) can clear honestly. Recovery processes **every prepared record independently**
— one project's failed audit neither blocks nor decides another's — and a record it **cannot
resolve keeps its serving gate on**, so an ambiguous project stays refused rather than
half-served. A **completed** record is the "locally evicted" marker until a back-fill clears it
(§5.4.8).

**Cancel writes in one order, and recovery cleans up after it.** A cancel puts the heads back,
then removes the journal record, then removes `heads.evicting.json` — **record before sidecar**. A
crash in that window leaves a sidecar with no record, which is inert residue describing heads that
are already live again; recovery **sweeps** it. The reverse order would leave a *record with no
sidecar*, which the next recovery reads as "prepare crashed before parking the heads" and
finalizes — retracting an intact project. So a sidecar that survives a crash always belongs to a
record that is still prepared.

**Capture is gated on the same marker.** A locally-evicted project must not be re-populated by
this Mac's own snapshot capture before back-fill clears it, so **both** the periodic pass and the
**turn-boundary capture** ask one shared admission predicate before producing. When the eviction
history itself is unreadable the predicate fails closed, with one narrow exception: capture is
admitted for a project whose current head this Mac can **verify as self-owned** (decrypt the head
manifest and read its own device ID). No verifiable self-owned head — including on a key-less
mirror, which can verify nothing — means no capture.

**No new wire verbs — D11 is preserved.** There is **no "heads changed" push** and **no "evict
now" message**. Peers learn that this Mac no longer holds the project the same two ways they
already learn everything else: their own live head fetch, and full-snapshot replacement on
reconcile (§8.2 step 4, heads are state, not events).

Manual **Clean Up** routes through this same pass — same candidacy rules, same confirmation, same
two phases. There is no manual path that deletes a project the automatic pass would refuse to.

### 7.3.2 Retention coupling *(documented 2026-09-03, D23)*

Behavior is unchanged; it was simply never written down here. Expired archived chats follow the
Mac's storage mode: **All Copies compresses** them; **Optimized deletes** them past the user's
retention setting. The Settings copy must say so plainly (§12) — a user in Optimized is choosing
deletion, and must be told that in the same place they choose it.

A deletion here is a chat deletion, so it also retires the chat's Hydrangea streams (§7.3.3, D25).
All Copies compression leaves them in place; an archived chat's history chain is only compacted
(§6.7).

### 7.3.3 Lifecycle coupling — retire obligations *(added 2026-09-26, D25)*

A chat's Hydrangea data lives exactly as long as the chat. There is no separate archived-history
expiry: the archived chat's chain goes when the chat goes, by an explicit delete or by the §7.3.2
retention sweep, which deletes through the same path.

**Durable obligation.** `AppStore.deleteSession` deletes the chat row and inserts a
`hydrangea_pending_retirement` entry (migration `v53`) in **one** `GRDBMetadataStore` write
transaction. The entry holds the session ID, the project UUID and the encoded `ProjectInput`. A
crash can leave a retire undone, but never forgotten.

Once the transaction commits, the owner retires immediately: it writes tombstone heads for every
owned stream of the session (`HydrangeaService.deleteSessionStreams`). `deleteSessionStreams`
returns one of:

- a count, including **0** when there is provably nothing to retire (no heads, the project store
  locally evicted, or an unverifiable head for a key we do hold). The entry is cleared.
- **nil** for a retryable skip (no owner identity, custody key unavailable, or unreadable eviction
  history). The entry stays.

Pending entries are drained:

- ahead of each background storage sweep;
- at the start of Clean Up.

An entry whose chat row exists again is cleared without retiring.

**Who retires.**

- Only the owner, and only for a chat that has not moved to another Mac (`movedToDeviceID == nil`).
  A moved chat keeps its row, so it is never mistaken for a deleted one.
- A viewer's delete travels to the host as `MessageEnvelope.deleteSession` and is recorded there.
- Mirrors adopt the tombstone heads and reclaim through their own orphan GC (D11). There are no
  delete verbs on the wire.
- The 48 h sweep floor (§7.3 rule 5) still applies: a retired chain's shards are freed on the first
  GC pass after they have aged past it.

**Project delete.** `deleteProject` records an obligation for each chat through the same path.
While any obligation for a project is pending, `storageInventory` still reports the project as
owned, which holds its store back from eviction until the tombstones exist. After that, the
deleted project is an ordinary eviction candidate, under §7.3.1's holder-confirmation safeguards.

**Catch-up.** Chats deleted before D25 left owned heads with no chat row and no obligation. The
storage sweep lists these (heads this Mac owns, for a session that is neither a chat row nor a
pending obligation) and retires them. Each project is listed once per launch; Clean Up always
relists.

**Residual.** The project lane (the `history` stream with no session) is **not** tombstoned when a
project is deleted: a chat moved to another Mac may restore thin against it
(`sessionOwnerProjectLane`). Locally it goes with the project store's eviction; on mirrors it
remains until their own project-level rules release it.

### 7.4 Store API (as built, phase 1 — `Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift`)

```swift
actor HydrangeaShardStore {
  // One store spans every project, so keys resolve per project (credential vault / escrow),
  // not via a single injected HydrangeaCrypto. A nil key ⇒ blobs stay opaque: serving works,
  // manifest decode throws .keyMissing, GC retains everything (safe).
  init(root: URL, keyProvider: @Sendable (UUID) -> HydrangeaCrypto.ProjectKey?)
  func putShard(ciphertext: Data, expectedID: String, projectUUID: UUID) throws  // verifies, atomic, idempotent
  func shard(id: String, projectUUID: UUID) -> Data?                   // verifies; quarantines on rot
  func hasShard(id: String, projectUUID: UUID) -> Bool
  func putManifest(ciphertext: Data, expectedID: String, projectUUID: UUID) throws
  func manifestBlob(id: String, projectUUID: UUID) -> Data?            // what a mirror serves — no key needed
  func manifest(id: String, projectUUID: UUID) throws -> HydrangeaManifest?   // decrypts + decodes
  func heads(projectUUID: UUID) -> [HydrangeaStreamKey: HydrangeaHead]
  func advanceHead(_ head: HydrangeaHead) throws                          // enforces §10 fencing rules
  func missingShards(for manifest: HydrangeaManifest) -> [String]
  func collectGarbage(project: UUID, policy: HydrangeaRetention) throws -> HydrangeaGCReport
  func evict(project: UUID) throws
}
```

---

## 8. Replication — wire vocabulary + `HydrangeaSyncCoordinator`

### 8.1 Wire messages (new file `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift`)

`HydrangeaFormat.version = 1`, independent of `SyncProtocol.version` (the
`TranscriptSyncFormat` pattern). Capability bits: `WireClientCapabilities.canMirrorHydrangea`
(Macs/runners only), `WireCapabilities.canServeHydrangea`. Every client verb below is sent only
to peers advertising the capability (unknown `ClientMsg` tags disconnect old peers — hard
rule). Roster addition: `alwaysOn: Bool` (decode-default false).

Naming note: the `hydrangea*` names in this section's prose are Swift case names only — the
serialized wire discriminators remain `carbon*` until the §7 cutover of HYDRANGEA_SDK_DESIGN.md.

```
struct HydrangeaStreamKey { projectUUID, stream, sessionID? }
struct HydrangeaHead      { key: HydrangeaStreamKey, manifestID, ownerGeneration, snapshotSeq,
                         keyMissing: Bool }                    // keyMissing: §4.3

ClientMsg.fetchHydrangeaHeads(projectUUID: UUID?)                 // nil = all enrolled
HostMsg.hydrangeaHeads([HydrangeaHead])                              // full state, idempotent

HostMsg.hydrangeaHeadAdvanced(HydrangeaHead)                         // owner push on every manifest

ClientMsg.fetchHydrangeaManifests(ids: [String])                  // ≤ 64 per request
HostMsg.hydrangeaManifestData(id: String, blob: Data)             // one per manifest; blob = ciphertext
HostMsg.hydrangeaManifestUnavailable(id: String, reason)          // notHeld | internalError

ClientMsg.fetchHydrangeaShards(ids: [String])                     // ≤ 256 per request
HostMsg.hydrangeaShardData(id: String, blob: Data)                // one frame per shard (≤2MiB+ε)
HostMsg.hydrangeaShardUnavailable(id: String, reason)
ClientMsg.hydrangeaShardAck(ids: [String])                        // window ack, see §8.3
```

**Project-materialization additions (shipped).** All are additive and decode-defaulted; the full
statement is in
[HYDRANGEA_MATERIALIZATION.md §2](HYDRANGEA_MATERIALIZATION.md#2-vocabulary-and-authority-model)
and [§4](HYDRANGEA_MATERIALIZATION.md#4-placement-capability-and-eligibility).

```
struct HydrangeaPinnedHead   { projectUUID, stream, writerDeviceID, manifestID,
                               ownerGeneration, snapshotSeq, keyGeneration? }  // absent ⇒ gen 1
struct HydrangeaPinnedBranch { ref, tipSHA }                                   // full refs/heads/...
struct HydrangeaMaterializationPin { sourceDeviceID, projectUUID,
                                     history, rootCheckout,                    // exactly two heads
                                     branches, headBranch, headTipSHA }
enum   HydrangeaProjectAcquisition { held, materialized, cloned }
struct HydrangeaDecryptableProjectKey { projectUUID, generation }
```

Project-scoped content lives in the **nil-session** lanes — `history` and the existing
`worktreeSnapshot` literal with `sessionID == nil` — and its heads are **writer-discriminated**,
keyed `HydrangeaStoredHeadKey { streamKey, writerDeviceID }`. Ordering exists only *within* one
writer lane: there is deliberately no global newest project head and no wall-clock arbitration
across writers. The pin is pure vocabulary and asserts nothing about the values it carries; every
claim is checked at the destination.

Two capability bits carry it, and their omission semantics are uniform (absent decodes false):

- `WireCapabilities.canMaterializeProjects` — **Welcome only.** The host's receive-direction
  promise that it understands writer-discriminated project content heads *and* can complete a
  materialization. There is deliberately **no second host bit** for writer-head reads; this one
  carries both.
- `WireClientCapabilities.canReadHydrangeaWriterHeads` — **Hello only.** Whether this client can
  receive more than one writer-discriminated head for a bare stream key.

**Host-side writer-head proxy fence (landed).** A host serves writer-discriminated heads only to a
client that advertised `canReadHydrangeaWriterHeads`. Otherwise `hydrangeaHeadsForClient` projects
the head set down to the reader's own uniquely-proven lane, and a pushed `hydrangeaHeadAdvanced`
for a writer-discriminated key is re-derived from the local store snapshot and suppressed when it
does not survive that projection. The filter is correct **only** because its input is the local
store's canonical snapshot, which holds at most one head per `(streamKey, writerDeviceID)`; feeding
it peer inventory or a merged multi-device view breaks both halves silently. This is what makes
mixed-version serving safe — an old client omits the bit, decodes false, and sees exactly the
single-head view it has always seen.

**Release-side writer-head proxy fence (landed).** The serving-side projection above is only half
of it: heads also travel *outward*, as the §17.4 fence carried on a lock release. So
`PeerClient.hydrangeaLockRelease` (`Sources/NucleicCore/Sync/PeerClient.swift`, twin
`hydrangea/Sources/HydrangeaMesh/PeerClient.swift`) refuses locally, without sending, when any
`requiredHeads` entry is writer-bearing and the authority has not advertised
`WireCapabilities.canMaterializeProjects`. Writer-bearing is decided by
`PeerClient.isWriterBearingProjectContentHead`: the two project-scoped lanes (`history`,
`worktreeSnapshot`) with `sessionID == nil` and an `ownerDeviceID`. An authority without the bit
holds a single-lane view, so it would key those heads by bare stream key and silently collapse two
writers' fences into one — the release-direction mirror of the projection failure the host-side
filter prevents. Refusing before the send returns false, which keeps the claim for retry; that is
the same fail-closed reading as an unreachable peer, and no weaker than it. Legacy single-lane and
session-scoped releases carry no writer-bearing head and still need only `canServeHydrangea`, so
old authorities keep working unchanged. Pinned by
`Tests/NucleicCoreTests/HydrangeaWireLoopbackTests.swift`
(`writerBearingReleaseIsFencedByAMissingAuthorityBit` — claim retained,
`writerBearingReleaseProxiesToACapableAuthority`, `legacyFenceHeadsStillOnlyNeedHydrangeaServing`,
and the lane classification case).

Presence carries `canMaterializeProjects` and the normalized, de-duplicated, sorted
`decryptableProjectKeyGenerations`; both are **omitted unless true/non-empty**, so an old peer's
card stays byte-identical. Previously-pinned protocol fixtures are unchanged.

Checklist per new case (copy of the HYDRANGEA_RUNNER §11.4 recipe): envelope tag +
`SyncClient.Event` case + branches in `ConnectionHandler.messageLoop`,
`SyncClient.messageLoop`, iOS `RemoteStore` (×2), iOS `HostConnection` — the iOS ones compile
only under `xcodebuild`. “Inert on iOS” applies to the shard replication cases listed above, not
to the unified-projection additions in HYDRANGEA_SDK_DESIGN §10: `sessionList`,
`sessionUpdated`, tree approvals, `appEvent`, facets, `.queued` and projection capabilities are
active inputs to the iOS store/router and require behavior tests, not empty switch arms.

### 8.2 Steady-state flow (push-notify, pull-fetch)

1. Owner writes manifest → sends `hydrangeaHeadAdvanced` to reachable replica-set members.
2. A replica member receiving a head it lacks: `fetchHydrangeaManifests([manifestID])` → decrypt →
   walk `parentManifest` links until it reaches a manifest it holds (or chain start) →
   `fetchHydrangeaShards(missing)` from the sender; on `shardUnavailable`/disconnect, probe other
   holders (owner first, then replica-set members claiming the head) — the
   `TranscriptSyncCoordinator.attempt` fallthrough discipline (`runFetch` `:196-201`, `attempt`
   `:225`).
3. Member persists shards → manifests → then advances its head (this order makes the gossiped
   head an honest "I hold everything reachable" claim = the durability ack, §5.3).
4. On (re)connect to any peer: exchange `fetchHydrangeaHeads` both ways — heads are state, not
   events; missed pushes are irrelevant.

Concurrency: per-member coordinator caps — `maxConcurrentChains = 3` (the transcript
coordinator's number), one in-flight fetch per stream key (reserve synchronously before
awaiting, the `inFlight` guard pattern).

### 8.3 Flow control

Shard fetch uses the transfer window, not transcript fire-and-stream: server sends up to **4**
un-acked `hydrangeaShardData` frames, then waits for `hydrangeaShardAck`; client acks every frame
(batched ids allowed). A shard is one frame (2 MiB ciphertext + overhead ≪ 16 MiB cap). Server
inserts `Task.yield()` between frames (the `ConnectionHandler` streaming discipline).

### 8.4 Transport policy (D5)

- **Steady-state** (`hydrangeaHeadAdvanced` + resulting manifest/shard pulls): any transport,
  including the relay, **iff** the manifest's total `shards[].byteCount ≤ 4 MiB` (default,
  Settings). Larger payloads over the relay: the mirror defers that chain until a LAN/tailnet
  path exists and the durability chip shows `reduced redundancy (awaiting direct link)`.
- **Bulk backfill** (§8.5): LAN/tailnet candidates only — verbatim the transcript-sync
  restriction (`TranscriptSyncCoordinator.swift:84-86`, enforced by its callers at
  `AppStore.swift:17141-17143` and `HydrangeaMirrorPolicy.directCandidates`, `:103-107`).
- Per-project opt-out of relay entirely (Settings).

### 8.5 Backfill (new replica member, returning device, replaced device)

Same coordinator, no special mode: exchange heads → walk chains → fetch missing, oldest chain
first, LAN/tailnet only, throttled to `maxConcurrentChains`. A replaced device is just a new
member that happens to hold nothing. A Mac with the pinned key generation may materialize a
`localOnly` project from its complete `history` plus root `worktreeSnapshot`; cloned projects still
obtain base history through normal `createProject` clone until slice 5, so their backfill volume is
deltas only. Redundancy is restored when its heads match; the chip returns to `protected`.

### 8.6 Platforms (D13)

Producer + mirror + session restore compile and run on macOS and Linux (`nucleicd`).
Project materialization is **permanently** available on exactly those two platforms: there is no
build gate, no rollout flag and no settings toggle. The temporary staged-rollout
build gate of the earlier slices is deleted from both trees, and
the whole predicate is now one property — `AppStore.canMaterializeProjectsHere` — combining a
compile-time `#if os(macOS) || os(Linux)` branch with live runtime conjuncts (no project-key
quarantine, no pending material cleanup, no pending tombstone persistence, no lifecycle gate
owners, a constructed node, a durability port, sync running, durability diagnostics `.running` with
a producer generation). Both capability producers — the Welcome bit and the presence cast — read
that one property, so a host can never advertise the ability on one channel and deny it on the
other; they fail closed together.

The bit is also read in the *peer* direction, not just advertised: a landing host will not send a
writer-bearing §17.4 release fence to an authority whose Welcome omitted
`canMaterializeProjects` (§8.1, "Release-side writer-head proxy fence"). A Windows or otherwise
excluded peer therefore never receives writer-discriminated heads it would have to collapse into
one lane — the exclusion holds in both directions from the same bit.

**Windows is excluded**, compiled `false`: it has no advisory directory lock
(`unavailable(path:errno: -1)`) and no owner-only file semantics to bind custody against, so
materialization is refused there rather than approximated. Restoring it is the named follow-up
`HydrangeaWindowsProjectKeyCustody`
([HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)).

A Linux runner advertises
`canMaterializeProjects` only when its runtime is otherwise ready, and advertises only the exact
project-key generations recoverable from its persistent runner bundle; without those pairs it
remains clone-only for that pin. Runners still ship `alwaysOn = true` by default (⇒ pinned into
every replica set they're eligible for, §5.2). iOS: no **shard** store, no key custody, no
producer/replica/restore/lock authority;
those cases remain inert. It does link the separate schema-blind `HydrangeaProjectionStore` and
`NucleicProjection`, so projection cases are not inert: phones consume owner-authored
projects/sessions/facets, worker trees and approvals and may route capability-gated intents.
Durability state remains display-only projection data.

---

## 9. Restore — `HydrangeaRestore`

### 9.1 Materialize a session worktree from shards (the algorithm)

Preconditions: caller holds the project key; for resuscitation, caller has already claimed the
ownership fence (AGENT_RESUSCITATION §4) — restore itself is ownership-agnostic and also
serves the manual restore browser (§12) and device-replacement flows.

**Shipped project acquisition transaction.** This is *project* acquisition, and it is distinct
from — and precedes — the session restore algorithm below, which is unchanged by it. The normative
statement is [HYDRANGEA_MATERIALIZATION.md](HYDRANGEA_MATERIALIZATION.md); what follows is the
summary a reader of this section needs.

Before the session algorithm can run on a host with no Project row, dispatch pins the project
`history` head and root-checkout `worktreeSnapshot` head. Only a projection-ready macOS host or
Linux runner that advertises
`canMaterializeProjects` and the matching entry in `decryptableProjectKeyGenerations` is eligible.
It stages a bare repository, verifies and applies the two chains on their separate project-history
and root-snapshot writer lanes, reserves a collision-free destination, renames atomically, and
then registers the Project. Its durable acquisition journal advances monotonically through
`.staging`, `.objectsVerified`, `.destinationReserved`, `.renamed`, and `.registered`; an exact
retry returns `.held`, a fresh reconstruction returns `.materialized`, and an origin-backed
fallback returns `.cloned`. The root snapshot reproduces staged, unstaged, untracked, renamed,
deleted, executable and symlink state in the registered root checkout before an agent starts.

Registration is the commit point: only after the Project row lands does the app call
`commitMaterializedTenancy`. The namespace binding, applied-pin marker, nonterminal journal, and
registered Project inventory keep the holding ledger at `.materialized`, so eviction cannot remove
the checkout. Crash recovery finishes or rolls back the same journal phases. Both macOS hosts and
Linux runners materialize; there is no build gate (§8.6), and the pinned history is self-contained,
so the destination never fetches from origin to complete it.

This does not change session transfer: an already-running session still moves through the existing
two-phase transfer protocol, rebalance and transfer remain holder-only, and no progress `HostMsg`
was added. Those two are the named follow-ups `HydrangeaTransferMaterializationIntegration` and
`HydrangeaMaterializationProgressWire`
([HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)).

1. **Ensure project.** Resolve by identity triple (UUID / root commit / normalized remote,
   `AppStore.swift:9802-9813` pattern); absent ⇒ `createProject(cloneURL)` from the manifest's
   `project.cloneURL`; `localOnly` ⇒ `git init` an empty repo (the base chain supplies
   everything).
2. **Select manifests.** Newest mesh-durable `worktreeSnapshot` manifest M for the session (or
   a user-chosen older one, restore browser); its `history` chain head; its `nativeTranscript`
   head. Verify chain integrity by walking `parentManifest` to a chain start; any missing
   manifest ⇒ fetch (§8.2) before proceeding.
3. **Apply packs, oldest→newest, `history` chain first, then `worktreeSnapshot` chain:** for
   each manifest with `payloadKind == gitPack`: fetch/read shards in order, decrypt,
   concatenate → `git index-pack --fix-thin --stdin` into the project repo's objects. Chain
   order guarantees thin bases exist (§6.1 step 6 negatives are always prior-chain positives
   or origin objects present from step 1). An index-pack failure here is terminal for this
   manifest ⇒ retry once from a different holder (corrupt-blob suspicion), then fall back to
   the newest older snapshot manifest whose pack applies, surfacing "restored to older
   snapshot <time>".
4. **Branch + worktree.** `git branch <branch> <M.branchTipSHA>` (must not already exist —
   if it does and points elsewhere, abort: another live copy may exist; surface, don't force);
   `git worktree add <path> <branch>` (path allocation via the existing importer discipline,
   `SessionTransferImporter` path-component validation); preserve `M.baseSHA` as the diff
   anchor.
5. **Re-dirty the tree (exact working files):**
   `git read-tree -u -m <M.branchTipSHA> <M.worktreeTreeSHA>` — two-tree merge updates working
   files including deletions; untracked-at-snapshot files materialize (they are tracked in
   worktreeTree).
6. **Replay the index (D10):** if `M.indexTreeSHA != nil`:
   `git read-tree <M.indexTreeSHA>` (index only), then `git update-index --refresh` (best
   effort; non-zero exit here is fine — it just reports files whose stat differs).
   Result: `git status` shows staged = tip→indexTree, unstaged = indexTree→worktree, untracked
   = files in worktreeTree but not indexTree — byte- and stage-identical to the dead host at
   snapshot time. If `indexTreeSHA == nil` (`indexUnavailable`), skip: everything shows
   unstaged; the manifest flag drives an honest note in the UI.
7. **Native memory:** concatenate the `nativeTranscript` chain segments (honor
   `segmentOffset`; a rebase manifest restarts the file) to the CLI's expected path; keep
   `backendSessionID` ⇒ true `claude --resume`. Chain absent/incomplete ⇒ drop the id, use the
   existing fresh-context fallback (`SessionTransferImporter.swift:513-526`).

Post-conditions to assert in tests (§16): `git status --porcelain=v2` output equals the
producer's at capture; file bytes equal; branch tip and `baseSHA` equal.

### 9.2 Resuscitation integration (AGENT_RESUSCITATION §6.3 step 4 replacement)

The elected resuscitator, after claiming the fence, runs §9.1 with M = newest mesh-durable
snapshot whose `ownerGeneration` ≤ the generation it observed (never a stale-generation
manifest, §10). Election preference (feeds AGENT_RESUSCITATION §6.2): among candidates, prefer
**replica-set members holding the newest mesh-durable head**, then lowest hostID. RPO = one
cadence interval; UI copy: "recovered to within ~20 seconds."

### 9.3 Returning partitioned owner

On reconnect it back-fills as a mirror. For sessions where it observes a higher
`ownerGeneration`: its own unshipped local snapshots are **stale by fencing** — manifests
stamped with the old generation are retained as chain ancestors but can never advance a head
(§10), and every member ignores them for durability/restore selection. Discarded, not merged;
no CRDT (MESH_TRANSFER invariant #1).

### 9.4 Restore browser (D15)

Per-session UI: list retained snapshot manifests (time, seq, changed-file count = cheap
`git diff-tree --name-only <tip> <worktreeTree> | wc -l` at display time, durability state).
Actions:
- **"Open as new worktree"** (safe, default): §9.1 into a fresh worktree + new session branch
  fork — never touches the live session.
- **"Roll back this session's worktree"** (destructive): only for the session's current owner
  on its live worktree; snapshot first (so rollback is itself undoable), then steps 5–6 onto
  the existing worktree. Confirm dialog states exactly what will be overwritten.

---

## 10. Consistency & fencing (composes with AGENT_RESUSCITATION §4 — never weakens it)

- **Single producer per stream**: only the session owner snapshots; only a project's enrolling
  hosts produce base-history manifests. Mirrors are read-only. Shards/manifests are immutable
  and content-addressed ⇒ replication can never conflict; the only ordered structure is the
  manifest chain.
- **Project writer lanes**: project `history` and the root-checkout `worktreeSnapshot` each have one
  serialized writer lane. A materializer consumes one exact pin from both lanes and does not
  publish the registered Project until both have verified and the destination rename is durable.
- **Materialized tenancy**: a successful registration records the namespace binding and committed
  tenancy before ordinary ledger reconciliation. Those durable facts fence eviction independently
  of replica-placement changes; transfer ownership and its two-phase commit remain unchanged.
- **Head-advance rule (enforced in `advanceHead`, everywhere, no exceptions):** a head may
  only advance to `(gen', seq')` if `gen' > gen`, or `gen' == gen ∧ seq' > seq`. A manifest
  whose `ownerGeneration` is lower than the highest generation this member has observed for
  the session (via `SessionSummary` ownership gossip) is stored if referenced as an ancestor
  but **never advances a head** and is never selected for restore.
- Heads are CRDT-free by construction: single writer per (stream, generation), merge = max on
  `(generation, seq)` — the same monotonic-scalar discipline as the runner-pool epoch
  (`pool.ts:72-74`) and the session fence. Deliberately not consensus.
- `createdAtMs` is informational only. Ordering NEVER uses wall clocks.

---

## 11. `ShardSink` (D14 — design only, do not build)

```swift
protocol ShardSink {          // an off-mesh shard holder, e.g. R2 via nucleic-edge
  func put(blobs: [(id: String, ciphertext: Data)]) async throws
  func has(ids: [String]) async throws -> Set<String>
  func get(id: String) async throws -> Data
}
```

Because shards/manifests are encrypted and self-verifying (§4.2), a sink needs zero trust and
zero keys; it is simply another holder the coordinator can push to / restore from. The R2
implementation belongs to the CLOUD_RUNTIME effort; §3.5's checkpoint set should adopt these
IDs rather than invent a parallel format. Total-device-loss recovery then = iCloud key escrow
(§4.4) + sink shards.

---

## 12. Settings & UI (D15) — Settings ▸ Hydrangea

Hydrangea is its own **top-level Settings tab** (symbol `atom`), a *sibling* of Hydrangea and
Control in the "Core" section — not a pane nested under Hydrangea
([`SettingsView.swift:161,179,214`](../Sources/NucleicApp/SettingsView.swift)). The Hydrangea
Viewer window is likewise the sibling of the Hydrangea Mesh Viewer
([`HydrangeaStoreViewerWindow.swift:63-64`](../Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift)).

- **No master toggle, no per-project opt-out — Hydrangea is mandatory (D17, 2026-07-21).** Every
  project enrolls; the only non-enrolled states are honest *inabilities* (repo shape, disk
  cap), surfaced per §5.3/§13, never a preference. (The former `nucleic.hydrangea.enabled`
  toggle and per-project opt-out are removed; §17.6 explains why locking requires this.)
- **Storage mode (per Mac, D20, 2026-09-03)** — a two-way choice persisted under
  `nucleic.carbon.storageMode`: **All Copies** (`all`) or **Optimized storage** (`optimize`,
  the default). All Copies must say what it means — this Mac becomes a pinned always-on holder
  of every project whose key it holds or can receive, there is **no Hydrangea cap**, and the
  physical disk is the only bound (§13's exhaustion row is the honest consequence).
- **Optimized cap (per Mac)** — `nucleic.carbon.diskCapGiB`, default **2 GiB**, range
  **1–512**, shown only in Optimized. Copy must state the two facts users get wrong: the cap is
  a **total for this Mac across all projects**, and it bounds **only what this Mac holds for
  peers** — this Mac's **own** projects' snapshots are never paused by it (D3), though they do
  appear in the usage figure.
- **Advertisement (read-only, D21)** — what this Mac tells the mesh: mode, remaining budget
  **as a 256 MiB bucket**, whether it currently accepts new placements, and `alwaysOn`. State
  that the exact free space and the raw disk size are **never** sent, and that the bucket is
  diagnostic only — it never influences where anything is placed (§5.4.4).
- **Retention warning (D23)** — wherever the archived-chat retention setting appears: in
  **All Copies** expired archived chats are **compressed**; in **Optimized** they are
  **deleted** past the retention setting. Say "deleted," not a euphemism.
- Per-project: paranoid mode (D16), relay policy + 4 MiB threshold. *(The per-project disk cap
  is gone — superseded 2026-09-03 by the per-Mac cap above, D20.)*
- Cadence `nucleic.hydrangea.snapshotSeconds` (default 20, clamp 5…300).
- Pinned members editor (surface `alwaysOn`; runners pre-checked). All Copies Macs show as
  pinned **by mode** and cannot be unpinned there — the mode is the control.
- Read-only: per-project replica set + per-member sync lag; per-session durability chip
  (states table §5.3); key-escrow status.
- The restore browser (§9.4) on every session's detail pane.
- **Store Viewer additions (2026-09-03)** — per project: holding reason, holder count, the
  worst head's durability state, and the grace deadline when unassigned; store-level: used /
  cap / over-cap, the count of accepts `declined: disk cap`, and the last evictions (§5.4.9).
  Actions: **"Fetch Copies"** (back-fill a whole project) and **"Rebuild here"** (one session),
  both on-demand and both subject to §5.4.8's relay rule — over the relay they say
  `needs a direct link` rather than advancing a head. **Clean Up** routes through the §7.3.1
  pass and can drop nothing that pass would refuse.
- All copy rules from §13 (never promise losslessness; always name the reason a thing is
  unprotected).

---

## 13. Failure handling (implementors: treat this table as normative)

| Failure | Behavior |
|---|---|
| `write-tree` unmerged index | `indexUnavailable = true`, single-tree snapshot, amber note |
| Branch tip moved mid-snapshot | Abort tick; tip-move trigger re-enters |
| `pack-objects` non-zero | Log + retry next tick; 3 consecutive failures ⇒ chip `not protected: snapshot failing` + notification |
| Per-Mac disk cap reached, Optimized *(2026-09-03, replaces the per-project cap row)* | Peer-held bytes only: the accept gate answers `deferred: disk cap` (§5.4.6 step 8) and the head chips `not protected: disk cap`. This Mac's **own** projects' snapshots continue unpaused (D3). Never trim retained data to make room; store pressure may only let the §7.3.1 pass release a whole project — an **unassigned** one, or under pressure an **owner-held** one — always under full holder confirmation |
| Volume nearly full, Optimized (effective remaining < 256 MiB) | A store-level **`diskPressure`** diagnostic, with the byte figures. It is the second §7.3.1 rule-6 pressure trigger: owner-held projects become eviction candidates, still under every never-evict check and live holder confirmation. Free space this Mac **cannot read** is not pressure (fail closed) |
| Physical disk exhaustion in All Copies | Surfaced as a store-level **`diskPressure`** diagnostic with the byte figures. All Copies **never** declines placement, evicts, or trims on account of it — the mode means "keep everything," and there is no cap to raise. The user frees space or switches this Mac to Optimized |
| Holding ledger absent or unreadable | Hold reason is **unknown**; diagnostics say `holding: unknown`; the project is **never** an eviction candidate (§7.3.1 rule 2), and its bytes do **not** count against the cap (§7.3). A parse failure is never license to delete |
| A current head cannot be read (not strict-loaded) | Never an eviction candidate (§7.3.1 rule 4); the hold reason reads `holding: unknown` and the pass reports keep reason **`headsUnreadable`**. Keep the project and let back-fill (§5.4.8) re-audit and close the chains |
| `eviction-history.json` unreadable | Capture is blocked **only** for projects with **no local store directory or no honest local heads** — the cases where the file was the sole evidence of a prior eviction. Surfaced as **`evictionHistoryUnreadable`** in diagnostics (§5.4.7). Projects with real local heads are unaffected |
| Missing or stale holder evidence at the eviction decision edge | Eviction declines and the project stays. Only a **live** full head fetch from ≥ min(2, replica-set size) *other* connected devices, returning heads identical to every current local head, confirms; `nil`/conflicting replies and shard acks never count |
| Parked heads fail the restore audit (cancel or crash recovery) | The heads are **not** republished — a head whose closure is missing would be a dishonest claim. The record is finalized **completed** and the project treated as locally evicted, clearable by back-fill (§5.4.8). An unresolved record keeps its serving gate **on** |
| No eligible replica members for a project | Degrade per §5.3 — `reduced redundancy`, or `not protected: no eligible replica members` when none exist. Never block the session (D3); the nudge names the fix (raise a Mac's cap, switch one to All Copies, or add a runner) |
| Shard fails verify on read | Quarantine, reply `notHeld`, schedule re-fetch from another holder |
| Replica member missing project key | Serves blobs it has, reports `keyMissing = true`; owner surfaces "replica cannot restore (no key)" |
| No replica ack for a head after 10 min of connectivity | Chip degrades per §5.3; no retries beyond the coordinator's normal cadence |
| Relay payload over threshold | Defer chain until direct path; chip `reduced redundancy (awaiting direct link)` |
| `index-pack --fix-thin` fails at restore | Retry from another holder once; then fall back to newest older applicable snapshot; surface "restored to older snapshot" |
| Origin force-push GC'd assumed-present objects | Restore may fail for affected chains; producer emits re-seed manifests on next non-fast-forward fetch observation; per-project paranoid mode (D16) eliminates the class |
| iCloud Keychain escrow write fails | Enroll anyway; chip `key not escrowed`; retry on next launch |
| All key-holders + escrow lost | Data unrecoverable — by design; documented in Settings footnote |
| Mesh of one | Chip `not protected` + pair-a-device nudge; producer still runs (local snapshots power the restore browser) |
| Capture budget exhausted (§6.6) | No pin and no head publish for that fingerprint. Sanitized clone fallback when publishable, else dispatch reports `captureBudgetExceeded`. Budget is a local producer outcome — never a wire enum, DTO field, or scorer input |
| Pin absent, incomplete, or not exactly matched | Not a materialization candidate; fall through to the cloner tier. There is no partial pin, no "nearest" head, and no re-resolution against a different writer |
| No host can decrypt every pinned generation | Dispatch reports `noDecryptingHost`; clone is never treated as a shard source |
| Custody read fails | Typed `HydrangeaKeyReadDiagnostic.Reason` (§4.3); `canMaterializeProjects` and the decryptable-pair advertisement both go false together; the coalesced retry stays armed |
| Advisory directory lock unsupported on this platform | `unsupportedSingleDaemonFallback(canonicalDirectory:errno:)`, reported **once** per canonical directory; single-daemon operation proceeds. Windows throws `unavailable(path:errno: -1)` |
| Keys directory substituted mid-read | `directoryIdentityChanged` — the pre/post revalidation fails the read rather than returning a value from the substituted directory |
| Key file unsafe (mode, owner, type, symlink, inode mismatch) | `unsafeKeyFile`; nothing is read. Wrong length is `malformedKeyFile`; an unreadable suppression marker is `suppressionUnreadable` and is never read as "nothing suppressed" |
| v52 tombstone-intent persistence fails | **No key material is purged.** The intent must be durable and read back before any drain; if the ledger commit later fails, the row survives and startup replays it with materialization closed |
| Overridden Hydrangea root, physical identity unavailable | `.unprobeable`; purge fails closed. Leave/reset may continue only on a verified v49 obligation, and the surfaced error says cleanup remains pending. The default root needs no such proof |
| Journal phase boundary sees a closed lease | Protocol **transient** refusal, so the origin retries another host rather than treating it as terminal |
| Git child times out or is cancelled | Its whole process group gets SIGTERM, a 3-second grace, then SIGKILL — no grandchild outlives a refused capture or a half-staged clone |
| Create/start ambiguous twice | The job parks **on that assignment** (sticky host, stable acquisition ID, exact pin) rather than duplicating onto another host; a *terminal* refusal may exclude the host and continue down the tier order |
| Identity coordinates conflict at the destination | `materializationIdentityMatch` answers `.conflict`; never force-adopt, never overwrite — surface it. A `.match` against an existing holder is an adoption and the acquisition is `.held` |

Honesty rules for all user-facing copy: RPO is the cadence ("your last ~20 seconds may be
re-derived by the agent, not byte-recovered"); deterministic encryption leaks intra-project
equality to non-key-holders (invisible in practice — replicas hold keys); repo-shape-excluded
projects say so; ignored-file churn is the user's `.gitignore` problem and the snapshotter
logs the top offenders to help.

---

## 14. New files & types (build checklist)

| File | Contents |
|---|---|
| `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift` | §8.1 verbs, `HydrangeaFormat`, `HydrangeaHead`, `HydrangeaStreamKey`, capability bits |
| `Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift` | §4 key derivation, seal/open, ID computation; Keychain escrow (Darwin-only compiled) |
| `Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift` | §7 actor |
| `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift` | §6.3 model + canonical CBOR codec |
| `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift` | §6 producer actor (all three streams) |
| `Sources/NucleicCore/Hydrangea/HydrangeaPlacement.swift` | §5 pure functions (roster in, replica set out) |
| `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift` | §8 reconciler |
| `Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift` | §9 algorithm |
| `Sources/NucleicCore/Hydrangea/ShardSink.swift` | §11 protocol only |
| `Sources/NucleicCore/Hydrangea/HydrangeaLockLedger.swift` | §17.2 event model, fold, compaction snapshots |
| `Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift` | LOCKING's `LockManager` relocated (§17.7): authority arbitration + ledger append/fold collaborators |
| `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift` (same file as row 1) | + §17.5 lock verbs |
| GRDB migration (next version slot) | enrollment/opt-out flags, paranoid mode, disk caps — additive columns, the v23/v24 pattern (`GRDBMetadataStore.swift:203-238`) |

---

## 15. Phasing (parallel track to AGENT_RESUSCITATION §10 per D12; integration at phase 4)

Each phase lands only with its acceptance criteria green.

1. **Crypto + store + manifest.** `HydrangeaCrypto`, `HydrangeaShardStore`, `HydrangeaManifest`,
   placement pure-functions. *Accept:* §16 store/crypto/placement tests green on macOS +
   Linux; a scripted round-trip (encode→encrypt→put→get→decrypt→decode) is byte-stable across
   platforms.
2. **Producer + local restore.** `HydrangeaSnapshotter` (all three streams), hidden refs,
   `HydrangeaRestore` against the *local* store only. *Accept:* kill-a-worktree fixture restores
   byte- and stage-identical (porcelain=v2 equality) with no network; producer provably never
   mutates user-visible git state (status/branch/index hashes unchanged around a tick).
3. **Wire + replication.** `HydrangeaMessages`, capabilities, `HydrangeaSyncCoordinator`, transport
   policy, durability accounting. *Accept:* 3-member loopback (the `SessionTransferTests`
   style) converges through partition/rejoin; relay threshold honored; iOS builds via
   `xcodebuild` with inert cases.
4. **Resuscitation integration** (requires the resuscitation fence, its §10 items 1–2).
   Restore-from-shards replaces §6.3 step 4; election preference; stale-generation manifest
   rules end-to-end. *Accept:* the resuscitation loopback test recovers uncommitted +
   staged state, RPO ≤ cadence, and a returning partitioned owner's late snapshots never win.
5. **Backfill + GC hardening + key escrow.** Replaced-device flow, ex-member grace, disk caps,
   Keychain escrow + recovery flow. *Accept:* a fresh member reaches `protected` from zero;
   GC never collects reachable data (property test); escrow round-trip on a second Mac.
6. **Surfaces.** Chip, Settings pane, restore browser (§9.4), notifications. *Accept:* every
   §13 row has a visible, worded surface; restore browser's "open as new worktree" and
   "roll back" both covered by UI tests.
7. **Hydrangea Locks** *(added 2026-07-21; requires phases 1–3, parallel to 4–6).* Ledger stream
   + fold (§17.2), authority + generation fencing (§17.3), the release fence in both the
   autoship/worktree and nvrsion release flows (§17.4), project-base `history` chains for
   cloned projects (§3.2), relocation of `LockManager` → `HydrangeaLockManager` (§17.7), lock
   wire verbs (§17.5), lock-viewer re-source. *Accept:* §17.9 suites green; the LOCKING §10
   matrix passes unchanged against `HydrangeaLockManager` on a single host (degenerate case);
   3-member contention loopback — never a double grant, release invisible without content, a
   partitioned straggler keeps seeing "held".

> **Evacuation amendment (2026-09-26).** [AGENT_EVACUATION.md](AGENT_EVACUATION.md) specifies
> moving every session off a host that is leaving: low battery, lid closed off AC power, a runner
> being stopped. It is not started. Where it touches this plan:
>
> - **It does not wait on phase 4.** A departing owner is still alive, so it moves each session
>   through the transfer engine's source-driven 2PC and needs no fence. Resuscitation still needs
>   one, and phase 4 stays gated on it. Session manifests are still stamped with the constant
>   generation 1 (`HydrangeaService.ownerGeneration`).
> - **§6.4 gains a "pre-departure" state** (R9). An Advisory trigger, such as losing AC power,
>   tightens the cadence so that a later move sends only a tail.
> - **Native-transcript adoption is shared** (R9). Evacuation lets a refuge adopt the native
>   transcript from shards; phase 4 needs the same for §9.1 step 7. Build it once, in the importer.
>   `HydrangeaRestore.restoreNativeTranscript` exists, but only tests call it.
> - **Refuge ranking reads placement** (R6). It prefers members that already hold the session's
>   shards, so there is least to send.
> - **Stranded sessions become phase 4's candidates** (R13). A session that cannot leave stays
>   owned by the departed host, with a final snapshot flushed if there is time.
> - **Lock authority (§17.3, §17.5).** The successor election reuses the AGENT_RESUSCITATION §6.2
>   election, which is not built. Only off-roster succession exists
>   (`HydrangeaService.claimLockAuthority`). So a departing authority hands over instead (R15),
>   through a handover verb to be added under §17.5.
> - **Phase 5.** Retiring a Mac or leaving the mesh relies on phase 5's replaced-device and
>   ex-member backfill (R15).

## 16. Tests (required deliverables, per house discipline)

- **Crypto:** determinism (same plaintext ⇒ same blob/ID), tamper detection (any flipped bit
  fails open), cross-platform vector fixtures (encrypt on macOS, decrypt on Linux, and vice
  versa), HKDF vectors frozen.
- **Store:** idempotent put; atomic write (kill mid-put leaves no partial visible); verify-on-
  read quarantines and falls through; GC property test — never collects anything reachable
  from a retained manifest or live head; eviction = directory drop.
- **Placement:** pure-function table tests — pinned always included; R winners stable under
  irrelevant roster changes; minimal reshuffle on join/leave; empty/one-member meshes degrade
  per §5.3.
- **Producer:** captures tracked+untracked+deletes+modes; respects `.gitignore`; identical
  trees ⇒ no manifest; index tree captures staged hunks; unmerged-index fallback; hidden refs
  survive `git gc`; user-visible git state untouched (before/after porcelain + `HEAD` +
  index checksum equal); thin pack applies on a receiver holding only the negatives; history
  `originSafeSHA` cases 1/2/3 each exercised; native rebase manifest on file shrink.
- **Restore:** full §9.1 on real temp repos — porcelain=v2 equality incl. staged/unstaged
  split, deletions, untracked; older-snapshot fallback; `localOnly` restore with no origin;
  branch-collision abort; fresh-context fallback when native chain absent.
- **Replication:** 3-member convergence with partition/rejoin; stale-generation manifests
  never advance heads or get selected; durability ack only after shards+manifests persisted;
  window flow control (server never exceeds 4 unacked); relay size threshold; bulk backfill
  restricted to LAN candidates; `keyMissing` surfaced.
- **Locks:** the §17.9 suite (ledger fold determinism, release fence under autoship + nvrsion,
  authority election/fencing, cross-host contention, repo-shape gate).
- **Project materialization:** pin/head/capability round-trips in both dialects and both trees;
  `canMaterializeProjects` and `canReadHydrangeaWriterHeads` absent-decodes-false; true-only
  presence encoding; previously-pinned fixtures byte-identical; the host-side writer-head proxy
  fence (a non-advertising client sees only its own lane, on both the full-state reply and the
  push arm); `maxTraversedObjects` charging one unit per traversal (two refs over one object ⇒ two
  units) and each budget dimension breaching independently; atomic two-head publication; every
  journal phase and its crash recovery; collision reservation; identity `.match`/`.noMatch`/
  `.conflict`; root-checkout replay of staged/unstaged/untracked/renamed/deleted/exec/symlink
  state; an exact retry returning `.held` without staging a second repository.
- **Custody and clone URLs:** every `HydrangeaKeyReadDiagnostic.Reason`; symlinked and mode-wrong
  key files; a directory substituted between the pre- and post-checks; short and long key files;
  lock ordering and the once-only fallback diagnostic; v52 persist-before-drain,
  survival-across-purge-and-ledger, clear-only-after-read-back, and the strict-singleton
  violations; Linux `/dev/disk/by-id` alias priority and exact partition match, Darwin media UUID,
  overridden-root-unprobeable failing closed while the default root still purges; the URL
  sanitization and refusal table including scheme-position `ext::` in mixed case, IPv6
  authorities, and receiver `git@` defaulting; GitRunner process-group teardown (the grandchild
  dies with the group, and the 3-second grace is honoured before SIGKILL).
- **Cross-platform:** protocol + core suites green on Linux and Darwin; iOS `xcodebuild` with
  every new wire case inert.

---

## 17. Hydrangea Locks — the locking system, mesh-native (added 2026-07-21)

> **What changed:** the file-locking system specified in [LOCKING.md](LOCKING.md) **moves into
> Hydrangea** and its state becomes mesh state. Locking's semantics — all-or-nothing acquisition,
> the waiter queue with demotion, update-on-grant + re-ground, cascade, and the landing
> detection of LOCKING §4.4 — are **unchanged and stay normative in LOCKING.md**. What Hydrangea
> adds is *where the state lives* (a replicated lock ledger), *who can contend* (every mesh
> device, not just the host that happens to run the sessions), and *when release is visible*
> (fenced on the landed files having propagated). This is possible only because Hydrangea and
> Hydrangea are mandatory (D17): a lock subsystem cannot sit behind a feature flag.

### 17.1 Why Hydrangea owns locks

A lock is a claim about **data integrity** — "this file's next content is being produced by
exactly one session, and everyone else must see that content before acting on the file." That
is a data-layer statement, and Hydrangea is the data storage/integrity layer: it already owns the
authoritative replicated record of every project's content (manifest chains) and the machinery
to move that content (replication, heads, durability accounting). Housing locks anywhere else
would force the lock and the content it guards to travel separately and reunite — the exact
race the release fence (§17.4) exists to close.

### 17.2 The lock ledger (stream `lock`)

Per **lock domain** — `(project identity, domainRef)`, where `domainRef` is the LOCKING §2
`rootRef` for worktree projects, or the trunk branch for nvrsion projects — Hydrangea keeps one
append-only **lock ledger**: a manifest chain (stream `lock`, §3.4) of lock events:

```
HydrangeaLockEvent (CBOR, the manifest payload — small, usually one shard)
  kind:            acquired | queued | released | retargeted | authorityChanged | snapshot
  sessionID:       String?
  deviceID:        String                      // the host running the session
  paths:           [String]
  requiredHeads:   [HydrangeaHead]?               // `released` only — the release fence (§17.4)
  ledgerSeq:       UInt64                      // per-domain, monotonic within one authority generation
```

Single writer per chain (§10 discipline): the domain's **lock authority** (§17.3). Every mesh
member replicates the ledger like any other stream; a member's *current* lock table is a pure
fold of the chain (compacted periodically by a `snapshot` event so replay stays bounded). The
LOCKING §8 lock/queue viewer re-sources from the local fold on Macs/runners; phones hold no
Hydrangea store (D13) and keep rendering the existing sync-protocol lock snapshots (LOCKING §8
iOS parity), now sourced from their host's ledger fold — read-only, as ever.

### 17.3 The lock authority

Exactly one host arbitrates a domain at a time — acquisition, queue order, grant, demotion all
run there, preserving LOCKING §4's single-actor semantics (the `LockManager` actor simply runs
on the authority; §17.7). Concretely:

- **Who:** the project's owner-of-record host — for a control project, the host running its
  shared control container. Bootstrap: the first host to open a session in the domain appends
  `authorityChanged(gen+1)` and becomes the authority.
- **Fencing:** `authorityGeneration` rides `ownerGeneration` on every ledger manifest (§3.4);
  the §10 head-advance rule applies verbatim — a stale authority's events are stored as chain
  ancestors but never advance the head. Same discipline as the resuscitation fence;
  deliberately not consensus.
- **Remote sessions:** a session on another host acquires/releases via the §17.5 verbs, routed
  to the authority; `arbitrate` on the remote host becomes a thin proxy. The agent-facing
  contract (LOCKING §4.6) is unchanged — the suspension just spans the wire.
- **Authority loss:** if the authority dies, the AGENT_RESUSCITATION §6.2 election (preferring
  replica-set members holding the newest ledger head) elects a successor, which folds the
  ledger, bumps the generation, and resumes arbitration. In-flight waiter continuations on the
  dead host died with it (so did its agents); their sessions re-acquire — exactly the LOCKING
  §6.2 restart argument, mesh-wide.
- **Unreachable ≠ dead:** a partitioned remote session's acquire waits, surfaced as "waiting
  for lock authority" — never fail-open (fail-open would permit a concurrent edit, the one
  thing the system exists to prevent). A mesh of one degenerates to today's fully local
  behavior with zero added latency (§17.4).
- **Off the roster ≠ unreachable (implemented 2026-08-22).** The election above is not built
  yet; what *is* built is the case it would otherwise leave wedged. Authority is resolved from
  the ledger stamp **and** this host's paired roster: a stamp naming a device that is not a
  member cannot be dialed at all (`PeerClient` sends §17.5 verbs to `liveClients`, which only
  ever holds paired devices), so it is authority loss, not a partition, and this host succeeds
  it — `HydrangeaService.claimLockAuthority` appends `authorityChanged` at `incumbent + 1` on
  its first local grant, and the §10 head-advance rule makes the claim stick. A roster that is
  not yet knowable (no committed server generation) keeps the fail-closed wait, so the startup
  window can never hand away a live peer's authority. **This is not only a mesh case:** a host
  whose own identity rotates orphans its own stamps, which is what made a single-Mac install
  wait forever on itself. Identity stability is enforced separately, by the machine-anchored
  secret in `KeychainOwnedAccess` — two builds of the app on one Mac share one data root, and
  therefore must share one host ID.

### 17.4 The release fence — no device sees "released" before it has the files

**Requirement (load-bearing):** before a lock releases, Hydrangea updates the project files
across the mesh; a device must not observe the lock as released until it holds all of the
updated files via Hydrangea.

Release is therefore **two-stage**:

1. **Publication (authority-side).** When the landing is certain, the authority appends
   `released(paths, requiredHeads)` to the ledger. `requiredHeads` names the Hydrangea heads that
   *carry the landed content*, per release flow:

   | Release flow | Landing signal (unchanged) | `requiredHeads` |
   |---|---|---|
   | **Standard autoship / worktree** (LOCKING §4.4: mediated merge, interceptor event, `hasLanded` poll) | the work landed in the session's `parentRef` | the **project-base `history` head** (§3.2) whose pack covers the parent tip now containing the work — emitted *synchronously at the landing site* (§6.6), before the release is appended; plus the session-branch `history` head when the parent is another session's branch (nested child) |
   | **nvrsion** (NVRSION §4: host-certain release at turn-end / idle / file-switch) | the trunk commit(s) already landed per edit | the **trunk `history` head** (§3.2) covering the last landed commit touching `paths` — emitted per land, so it always exists before any release fires |

2. **Observation (per-device).** A device treats the lock as released **iff** its local
   `HydrangeaShardStore` holds every `requiredHead` — manifests *and* all referenced shards (the
   honest-head rule, §8.2 step 3) — and, for a device with a local clone of the project, the
   coordinator has applied the heads' `gitPack` payloads (`index-pack`) and **fast-forwarded
   the named local branch ref** to the manifest's `branchTipSHA`. Until then the device's fold
   renders the lock as **`releasing — syncing files`**: a local session's acquire of those
   paths queues exactly as if the lock were still held, and the UI says why.

Properties:

- **The landing host releases immediately.** It holds `requiredHeads` by construction (it
  produced them), so single-host operation — and a mesh of one — has zero added latency.
  Today's behavior is the degenerate case, not a special case.
- **A granted remote session always has the content.** Its device could not have observed the
  release (and so could not be granted) without holding the landed objects, so LOCKING §4.5
  update-on-grant always finds its merge source present locally. The fence is what makes a
  mesh-wide grant *sound*, not merely visible.
- **Non-fast-forward on ref apply** (the local base diverged from the manifest's tip — e.g.
  the user committed to `dev` on that host out-of-band): never force; hold the lock at
  `releasing`, surface the divergence like an update-on-grant conflict (LOCKING §4.5), let a
  human resolve, then the fold resumes.
- **Fail toward safety on readers, progress on the writer.** A device that cannot fetch
  (partition, relay-deferred bulk) simply keeps seeing the lock held — correct, since it
  provably lacks the content. The authority and the landing host are never blocked by a
  straggler.

### 17.5 Wire additions (extends §8.1; same rules — capability-gated, additive)

```
ClientMsg.hydrangeaLockAcquire(domain, sessionID, paths: [String])     // remote session → authority
ClientMsg.hydrangeaLockRelease(domain, sessionID, paths: [String]?)    // remote → authority; nil = all
HostMsg.hydrangeaLockDecision(domain, sessionID, outcome)              // granted | queued | cancelled
HostMsg.hydrangeaLockLedgerAdvanced(HydrangeaHead)                        // authority push; pull-fetch per §8.2
```

Ledger manifests/shards ride the existing fetch verbs unchanged. All four cases follow the
§8.1 checklist (envelope tag, `SyncClient.Event`, the four exhaustive switches); the iOS cases
are **inert** (phones hold no Hydrangea store and never acquire, D13) — the phone lock viewer
keeps riding the sync-protocol lock snapshots (LOCKING §8), sourced from its host's fold.

**Ownership is enforced per verb (2026-07-27).** `sessionID` arrives as data on the wire; it is
not a capability, and `requireControl()` is a *pairing*-scope check, not a session one. So the
authority binds each remote session to the authenticated `deviceID` that acquired it
(`remoteLockSessions`) and checks that binding on every verb:

- **acquire** refuses a session id that names a session running locally on the authority (those
  arbitrate in-process and never route over the wire), and refuses one already claimed by a
  different device *while that device still holds locks* — a stale claim holding nothing stays
  re-claimable so a transferred session can arbitrate from its new host.
- **release** is honored only from the owning device, and only for the project it was acquired
  under. It also takes the same `formatVersion` gate `acquire` already had.

Refusal always leaves the lock **held** (fail closed, §17.3): the owning host's own
landing-driven release retries and the manual force-release remains the escape hatch. Without
this, any control-scope peer could free any session's locks — including a session editing
locally on the authority — by naming its id. Note that `requiredHeads` on a release is a
*liveness* hint (when each device observes the release, §17.4), never a proof that anything
landed; trusting it off the wire is only safe because the release itself is authorized here.

### 17.6 Mandatory status (D17) and the enrollment gate

Hydrangea has **no master toggle and no per-project opt-out** (§12 amended); Hydrangea's mesh
stack likewise always runs (the old `hydrangeaEnabled` gate is removed — HYDRANGEA_QUEUE §1).
This is what lets locking live here: behind a feature flag, flipping the flag would change
*correctness*, not preference. What remains honest and unchanged:

- **The repo-shape gate (§3) is an inability, not an opt-out.** A shallow/partial/LFS repo
  cannot be sharded, so its lock domain cannot be mesh-fenced: locking for it stays
  **single-host exactly as today** (LOCKING applies locally; no ledger), the chip says
  `not mesh-protected: <reason>`, and Hydrangea dispatch of its sessions to other hosts is
  refused — running them elsewhere without mesh locks would reintroduce the unlocked race.
- **Paranoid mode and relay thresholds** stay per-project knobs, and the **disk cap is per Mac**
  (D20, 2026-09-03 — it was per-project when this section was written) — they tune transport,
  trust and how much a given Mac holds for peers, never whether Hydrangea runs.
- Locking remains **Nucleic-Control-only** (LOCKING §4.4 scope note) — unchanged by the move.

### 17.7 What moves, what retires

| LOCKING.md component | Disposition |
|---|---|
| `LockManager` actor (acquire / queue / demotion / grant / re-ground) | **Moves** to `Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift`, semantics intact; runs on the domain authority; gains ledger append + fold collaborators |
| Landing detection (mediated, interceptor, `hasLanded` poll) | **Kept** — now the *publication* trigger (§17.4 stage 1) |
| Release effect (`releaseAll` → waiters granted) | **Split**: publication (authority) + per-device observation (the fence) |
| Launch reconstruction (LOCKING §6) | **Kept** on the authority for its own sessions; cross-checked against the folded ledger (the ledger wins on conflict — it is the authoritative record; divergence is logged and corrected with follow-up events) |
| nvrsion release governor (NVRSION §4) | **Kept**; its release calls now publish with trunk `requiredHeads` |
| `lockQueueSnapshot` / lock viewer | **Re-sourced** from the local ledger fold on Macs/runners; phones keep the sync-protocol snapshots (LOCKING §8), fed from their host's fold |

### 17.8 Failure handling (extends §13; normative)

| Failure | Behavior |
|---|---|
| Device cannot fetch `requiredHeads` | Lock renders `releasing — syncing files`; local acquires queue; **no timeout-release, ever** |
| Authority host dies | §6.2-style election; successor folds the ledger, bumps the generation; the dead host's waiters re-acquire |
| Stale authority partitioned back | Its ledger events never advance the head (§10); its local grants are void — those sessions re-acquire against the live authority |
| Release published, then the landing host dies before any replica holds `requiredHeads` | If a replica got the shards, normal durability recovers; if none did, the content is lost with the host and the lock **stays `releasing` on other devices** — surfaced after 10 min as `release stranded: content lost with <host>` with a manual force-release (re-opens the file at its pre-landing content; destructive, confirm dialog) |
| A remote session's host stops or leaves the mesh before its work lands, while the session holds locks at this authority | The authority starts a per-device unreachable clock (reachable = connected to its server or to its client). After `AppStore.remoteLockHolderExpiry` (15 min, owner decision 2026-10-01) it releases that session's locks **unfenced** — nothing landed, so there is nothing to fence on — and ends its reap exemption. Waiters meanwhile see `“<chat>” is on <host>, unreachable since …; its locks release at …` with **Take over now**. A release that later arrives from that same device is acknowledged, not refused. Accepted cost: the returning chat's merge may conflict on those files (reported; its branch is kept). This is a *holder-liveness* rule, distinct from the fence row above, which keeps its no-timeout guarantee |
| Fold divergence from the authority's live state | The ledger wins; the authority logs and appends corrective events |
| Non-fast-forward applying a base-branch head | Hold at `releasing`; surface as a conflict (§17.4); never force |

### 17.9 Tests (extends §16)

- **Ledger:** fold determinism (same chain ⇒ same table on every member); compaction-snapshot
  equivalence; stale-generation events ignored by the fold.
- **Fence:** a release is invisible on a member until manifests + shards are held AND packs
  applied — exercised under both the autoship/worktree flow and nvrsion; the landing host
  releases immediately; a granted remote session finds its update-on-grant merge source
  present (soundness).
- **Authority:** remote acquire/queue/grant round-trip; authority death → election →
  generation bump → re-acquire; a partitioned stale authority's grants are void.
- **3-member loopback:** two hosts contending on one file — never both granted; release
  propagates only with content; a partitioned straggler keeps seeing "held".
- **Gate:** a repo-shape-blocked project keeps single-host locking and refuses cross-host
  dispatch.
