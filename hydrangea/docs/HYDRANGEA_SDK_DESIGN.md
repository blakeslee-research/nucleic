# Hydrangea SDK — Architecture & Migration Design

Status: APPROVED working design — decisions 1–23 approved 2026-08-12; amendments and open-question resolutions through 2026-08-22 approved by owner. API surfaces in §3 are sketches, not frozen signatures. Every REVIEW block in this document now carries its resolution inline; the one thing still genuinely undecided is licensing (§8.1, the last item in §9's open-questions list). Per-phase execution status is recorded in the phase that carries it.

This document specifies how the `hydrangea/` package grows into the complete Hydrangea SDK: the single in-process library that owns the mesh runtime, durability, continuity, transfer, mirroring, dispatch, identity, and — eventually — the cloud services and a standalone daemon. Nucleic (the app) keeps the GUI and agent-backend integration and consumes the SDK like any other client.

It was written against the phase-0 foundation (protocol + durability + continuity, 432 tests green on Linux) and is no longer describing a future for most of that: the package now ships eight modules — `HydrangeaProtocol`, `HydrangeaCore`, `HydrangeaContinuity`, `HydrangeaMesh`, `HydrangeaMirror`, `HydrangeaNode`, `HydrangeaTailnet`, `HydrangeaTransfer` — with 826 tests green on Linux. Read the phase table in §9 as a mix of shipped and pending work, not a plan; during the parallel period the monorepo keeps byte-convergent twins of the moved files (`tools/hydrangea-convergence/check.py`), and `hydrangea/` is authoritative for anything that has moved.

## Contents

1. [Vision & goals](#1-vision--goals)
2. [Module graph & rename map](#2-module-graph--rename-map)
3. [HydrangeaNode API sketch](#3-hydrangeanode-api-sketch)
4. [Daemon-readiness](#4-daemon-readiness)
5. [Subsystem migration phases](#5-subsystem-migration-phases)
6. [Persistence design](#6-persistence-design)
7. [ABI rename-with-migration design](#7-abi-rename-with-migration-design)
8. [Repo rollout](#8-repo-rollout)
9. [Phasing summary & risks](#9-phasing-summary--risks)
10. [Unified projection layering](#10-unified-projection-layering)
11. [Platform](#11-platform)

## 1. Vision & goals

Hydrangea is one technology: durable, encrypted session and worktree data that moves safely
between a person's own devices — durability, replication, coordination, and continuity as a single
substrate. Today that substrate is split: the portable engine lives in this package, while the
mesh runtime that animates it (host adapters, transports, identity, transfer, mirroring, dispatch
orchestration) still lives in the Nucleic monorepo, hand-wired through `AppStore`. This design
closes that split.

**End state.** The `hydrangea` repository contains everything Hydrangea is: the wire protocol and
transports, the durability and locking engine, continuity, session transfer, transcript mirroring,
the dispatch/parked-work/rebalance scheduler, device identity and pairing, node-owned persistence,
the cloud services (`nucleic-edge` relay, runner control plane), and a standalone headless daemon
(`hydrangead`, the successor to `nucleicd`). Nucleic keeps what is genuinely the app: GUI, agent
backends, container/VM management, and Orchestra — and consumes Hydrangea as an SDK through one
facade, `HydrangeaNode` (§3).

### Goals

1. **One facade, no hand-wiring.** A single `HydrangeaNode` owns store, crypto, locks, mesh,
   transports, and continuity. The app supplies configuration and delegates; the ~dozen
   subsystems `AppStore` currently constructs and cross-connects by hand become internal wiring.
2. **SDK-first, incremental, always shippable.** Every migration phase (§5) ends with the
   monorepo app building, its tests green, and the product releasable. The extracted package is
   the foundation — extend it, never restart it.
3. **Zero-data-loss in-place upgrades — hard requirement.** An existing install upgraded across
   any phase keeps every sealed shard, snapshot ref, escrowed key, lock ledger entry, paired
   device, and mirror record (§6, §7). This constraint outranks schedule and aesthetics.
4. **Deliberately daemon-ready.** The SDK ships as an in-process Swift library, but its API is
   shaped so the same surface can later sit behind a process boundary in `hydrangead` (§4).
5. **Hydrangea owns the generic vocabulary.** The wire's transport, session, project, worktree,
   transcript, approval, capability and schema-blind extension vocabulary is Hydrangea's. Product
   meanings are not: Nucleic owns its facet schemas and app-message bodies and maps them onto the
   generic carriers in §10. Hydrangea carries those values opaquely and never imports their names.
6. **One SDK on every platform.** macOS, Linux, and Windows nodes run the full profile; iOS runs
   the same SDK with a phone profile (replication and lock authority inert; dispatch, observation,
   and mirroring active). Cloud services build from the same repository. "Mirroring active" on the
   phone means the *document* half — reading a mirrored transcript and fetching one on demand — not
   the proactive reconcile policy, which is a first-class node-profile switch rather than an
   accident of configuration: `HydrangeaMirrorPolicy` is constructed only when a
   `TranscriptMirrorStore` is injected, so a phone profile leaves it inert by supplying none (§5.5).
7. **Diagnostics are API.** Everything the Hydrangea viewer windows and the Systems sidebar
   display today is available as typed, subscribable SDK state — no reaching into internals.

### Non-goals

- **Not a rewrite.** Moved subsystems are refactored against SDK delegates and DTOs, not
  reimplemented. Behavior-preserving moves, verified by the moved tests.
- **No big-bang cutover.** A parallel period with bidirectional subtree projection (§8) precedes
  the flip; there is no moment where both repos must change in lockstep to stay working.
- **Not absorbing the app.** Agent backends, container and sandbox management, Orchestra
  **supervision**, Orchestra **projection vocabulary**, and all UI stay in Nucleic. Hydrangea
  schedules and moves work; it does not run agents. Generic parent/root lineage, liveness and
  opaque facets are SDK data, but interpreting a row as an Orchestra worker is not.
- **No early rename of frozen spellings.** The historical `carbon`/`covalence` literals in the
  README's compatibility table stay byte-frozen until the automated dual-read/dual-write
  migration of §7 ships. Target names rename now (§2); wire and storage spellings do not.
- **Not yet a public SDK.** The child repository starts private (§8). API stability guarantees
  for third parties are out of scope for this document.

> **Owner decision (2026-09-03) — supervision and projection are different boundaries.**
> Orchestra supervision remains app-side and unchanged. Hydrangea owns only the generic tree,
> liveness, approval-carriage and extension primitives in §10; Nucleic owns the Orchestra facet
> vocabulary and every product fold. No Orchestra identifier may enter `hydrangea/Sources`.

> **Owner decision (2026-10-08) — Hydrangea becomes the platform.** The "not absorbing the app"
> non-goal is superseded for agent execution, containers/VMs and tracing: an agent-runtime port
> moves into the SDK with the backends as plugins, the container and VM engines and cross-host
> workspace leases become SDK targets, and shell-to-kernel tracing gets an SDK trace model, with
> `os/`, `shell/` and `third_party/containerization` moving under `hydrangea/`. Orchestra
> supervision, product facets and all UI still stay in Nucleic, so the 2026-09-03 decision above
> is unchanged. The plan and tracker is [HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md);
> see §11.

## 2. Module graph & rename map

### 2.1 Rename map (first implementation step)

Target names rename to `Hydrangea*` now. This is a **module rename only**: type names, wire
discriminators, storage paths, and every literal in the README compatibility table are untouched.
The byte-frozen fixture corpus stays at `fixtures/protocol-abi/v1`.

| Today (target / product) | Renamed | Notes |
| --- | --- | --- |
| `NucleicProtocol` | `HydrangeaProtocol` | Directory `Sources/NucleicProtocol` → `Sources/HydrangeaProtocol`. |
| `NucleicTailnet` | `HydrangeaTailnet` | Directory move; conditional `TailscaleKit` binary target unchanged. |
| `HydrangeaCore` | `HydrangeaCore` | Already named. |
| `HydrangeaContinuity` | `HydrangeaContinuity` | Already named. |
| `NucleicProtocolTests` | `HydrangeaProtocolTests` | Test directory renames with it. |
| `NucleicHydrangeaTests` | `HydrangeaCoreTests` | Aligns test target with its subject. |
| (monorepo) `Sources/NucleicProtocolC` | `HydrangeaProtocolC` | Renamed when it moves here (§5.12); the exported `np_*` C symbol names it declares are ABI and do **not** change. |
| (monorepo) `Sources/nucleicd` | `HydrangeaDaemon` (executable `hydrangead`) | Created when the daemon phase lands (§5.10). |

**Execution plan.**

1. `git mv` the two source directories and two test directories; update target, product, and
   dependency names in `Package.swift`.
2. Rewrite import lines inside the package: 53 files `import NucleicProtocol` →
   `import HydrangeaProtocol` (plus `@testable` variants). Nothing in the package imports
   `NucleicTailnet`, so that rename is Package.swift-only.
3. Update the README package-layout and provenance tables.
4. Verify: `swift test --disable-automatic-resolution` still reports the 432-test baseline; then
   `grep -rn "NucleicProtocol\|NucleicTailnet" Sources Tests Package.swift` must return only
   deliberate hits (provenance comments, frozen-literal documentation) — no module references.

**Import/test implications.** Inside the package the rename is mechanical (step 2). The monorepo
is untouched: its live copies keep the old module names, and its ~190 files importing
`NucleicProtocol` keep building against `Sources/NucleicProtocol` until the flip (§8), at which
point their import lines are rewritten by script in the same commit that deletes the monorepo
copies.

**Parallel-period diff impact.** After the rename, every file shared between
`hydrangea/Sources/HydrangeaProtocol` and the monorepo's `Sources/NucleicProtocol` differs by at
least its import lines, so the copies are no longer byte-identical and naive diffing between them
stops working. This is acceptable because the drift policy (§8) makes `hydrangea/` authoritative
for moved code — patches flow one way, ported with a small normalizer script that applies the
rename map (module names only) before diffing. The rename does not perturb subtree sync itself:
the projected prefix is `hydrangea/`, and the monorepo's live `Sources/` copies are outside it.

### 2.2 Target graph — today and end state

Today's package: `NucleicProtocol` (leaf; swift-crypto + NIO on Linux/Windows) ←
`NucleicTailnet`, `HydrangeaCore`, `HydrangeaContinuity`.

End-state SwiftPM targets (arrows point at dependencies):

```
HydrangeaProtocol            wire layer: CBOR, Noise, framing, envelope, relay/direct
    ▲    ▲    ▲    ▲         transports, full message vocabulary (leaf target)
    │    │    │    │
    │    │    │    HydrangeaTailnet      Tailnet transport (+ optional TailscaleKit binary)
    │    │    HydrangeaCore              durability + locking engine (unchanged role)
    │    HydrangeaContinuity             dispatch queue, parked work, rebalance, session mirror
    HydrangeaMesh                        mesh runtime: PeerClient/ConnectionHandler/SyncHost,
        ▲                                dialer, roster, path monitor, identity & pairing
        │                                (depends on HydrangeaProtocol + HydrangeaTailnet)
        │
HydrangeaTransfer            session copy/import engine (→ Protocol, Core)
HydrangeaMirror              transcript mirror store + sync (→ Protocol, Core)
HydrangeaRemoteProjection    remote transcript projection + render-diff ABI (→ Protocol)
        ▲
        │
HydrangeaNode                the facade (§3): owns persistence, wires Mesh ↔ Core ↔
    ▲       ▲                Continuity ↔ Transfer ↔ Mirror, exposes delegates + diagnostics
    │       │                (depends on every library target above)
    │   HydrangeaDaemon      executable `hydrangead` (§4/§5.10)
    │
HydrangeaProtocolC           C ABI for the Windows host (→ HydrangeaProtocol,
                             HydrangeaRemoteProjection — see §5.12)
```

Layering rules: `HydrangeaMesh` stays below `HydrangeaCore` — it moves frames and answers
capability questions but never interprets durability semantics; the binding between a peer
connection and the sync coordinator (today hand-made in `AppStore`) is `HydrangeaNode`'s job.
Only `HydrangeaNode` may depend on every other target; nothing depends on `HydrangeaNode` except
executables and the app.

*(`HydrangeaMirror`'s edge above is as-built since Phase 5 (§5.5), not a target:
`Package.swift:69–71` declares `["HydrangeaProtocol", "HydrangeaCore"]`. The **Core** half was
corrected here from the originally-projected "→ Protocol" — it is the promoted transcript codec
(`HydrangeaCore/Transcript/`), a real and intended dependency, not a layering slip. The Protocol
half became true when `TranscriptFetchUpdate` re-homed to
`hydrangea/Sources/HydrangeaProtocol/Sync/TranscriptSyncMessages.swift:135` in stage B.)*

Non-SwiftPM residents of the repository at end state: the cloud services (`nucleic-edge` relay
and runner control plane — TypeScript/Wrangler projects, §5.9) and the docs. They live beside
`Sources/`, not inside the package manifest.

`HydrangeaHostSafety` (added 2026-12-10, host-git round U0) exists as a library product of the
package, but it is **not SDK surface**: everything in it is behind the SPI group `HostSafety`
(`@_spi(HostSafety) public`), a consumer has to write `@_spi(HostSafety) import HydrangeaHostSafety`
to see it, its non-SPI public surface is empty, and it carries **no compatibility promise** (an
SPI declaration may change or go in any release, even though API-breakage tools report it). It
exists so that the app and the package use one copy of the host-safety primitives; the approved
declarations are listed in `hydrangea/Sources/HydrangeaHostSafety/SPI-APPROVED.txt` and the build
check `tools/hydrangea-purity/check.py --surface` holds them. The module has no dependencies and
`HydrangeaProtocol` does not depend on it.

## 3. HydrangeaNode API sketch

> **Status: sketch for review.** Signatures below are grounded in the monorepo's real call sites
> (cited by path and approximate line) but are proposals, not frozen API. Expect names and
> shapes to move during implementation review.

### 3.1 What the facade replaces

Today `AppStore` hand-builds and cross-wires every Hydrangea subsystem:

- constructs `HydrangeaService` with escrow/recover closures and an owner-device closure
  (`Sources/NucleicCore/AppStore.swift:1233–1248`);
- runs `startSyncServer()` — identity load, paired-device store, `SyncHost` with a bridge,
  per-transport listener bring-up with degrade-to-health-row semantics
  (`AppStore.swift:14864–15046`);
- runs `startPeerClient()` — dialer construction plus ~ten closure handlers installed one by one:
  roster merge, runner-pool credential, credential manifest/seal/land, intelligence executor,
  cast cursors/ingest, transcript revert, `chatStarted`/`projectCreated` dispatch outcomes
  (`AppStore.swift:15793–15870`);
- binds replication by hand: a `HydrangeaSyncCoordinator.PeerTransport` whose closures call back
  into `PeerClient`, plus a head-push observer (`AppStore.swift:15897–15912`);
- drives the producer: a 10-second ticker feeding `hydrangeaService.tick(sessions:)`, and
  rebroadcasts `onHeadAdvanced` / `onLockLedgerAdvanced` to connected devices
  (`AppStore.swift:16039–16057`);
- answers peers' lock-authority traffic itself (`hydrangeaLockAcquire/Release/WouldBlock`,
  `AppStore.swift:17554–17601`, with `remoteLockAuthority` at `AppStore.swift:6194`).

All of that becomes `HydrangeaNode`'s constructor and `start()`. The app keeps exactly two jobs:
supply configuration, and implement delegates for the questions only the app can answer.

### 3.2 Lifecycle

```swift
public actor HydrangeaNode {
    public init(configuration: HydrangeaNode.Configuration,
                delegates: HydrangeaNode.Delegates)

    /// Brings up store, identity, locks, listeners, dialer, replication, continuity —
    /// the whole of today's startSyncServer + startPeerClient + startHydrangeaProducer.
    /// Idempotent; transport failures degrade to health rows, not thrown errors
    /// (matching AppStore.swift:14857–14863).
    public func start() async
    public func stop() async
    /// Re-reads transport settings and restarts listeners without tearing down the node
    /// (today's restartIfRunning stop→start pair).
    public func restartTransports() async
    /// Applies the viewer's storage mode, disk cap, snapshot cadence, relay-permission and
    /// paranoid-mode changes as one versioned DTO; persists and emits the resulting snapshot.
    public func updateSettings(_ patch: HydrangeaSettingsPatch) async throws

    public nonisolated let diagnostics: HydrangeaDiagnostics      // §3.5
    public nonisolated let events: AsyncStream<HydrangeaNode.Event>
}

public struct Configuration: Sendable {
    public var dataDirectory: URL            // node-owned persistence root (§6)
    public var profile: Profile              // .full, .phone, .headless (§1 goal 6)
    public var deviceLabel: String
    public var releaseChannel: ReleaseChannel?
    public var selfKind: PeerKind            // .mac / .cloud / .iphone (AppStore.swift:15800)
    public var transports: TransportSelection  // LAN / tailnet / relay + direct-path policy/config
    public var cadence: HydrangeaCadence.Policy
    public var intelligenceProfile: MeshIntelligenceProfile?     // AppStore.swift:15803
}
```

Events replace today's scattered observation: `case peersChanged([MeshPeer])`,
`headAdvanced(HydrangeaHead)`, `lockLedgerAdvanced(HydrangeaHead)`, `transportHealthChanged`,
`dispatchOutcome(...)`, `transferProgress(...)`, `settingsChanged(...)` — the stream the app folds
into its observable UI state, replacing the ad-hoc presence loop at
`AppStore.swift:15913–15928`.

### 3.3 Delegates (the app-supplied half)

Grouped by the question being answered, each grounded in the closure or protocol it replaces:

```swift
public struct Delegates: Sendable {
    public var host: any HydrangeaHostDelegate            // required
    public var durability: any HydrangeaDurabilityDataSource  // required on .full
    public var dispatch: any HydrangeaDispatchDelegate    // required on .full
    public var credentials: (any HydrangeaCredentialDelegate)?
    public var intelligence: (any HydrangeaIntelligenceExecutor)?
    public var transferPayloads: (any HydrangeaTransferPayloadDelegate)?
    public var appMessages: (any HydrangeaAppMessageDelegate)?
}
```

The optional `appMessages` slot is the one schema-blind escape hatch specified in §10.6. It does
not enlarge `HydrangeaHostDelegate`: `ConnectionHandler` authenticates and capability-gates an
app request, then forwards its namespace and `JSONValue` body unopened. The delegate is absent for
an SDK embedding with no app protocol.

*(As-built, 2026-08-16 — factual reconciliation of the sketch above with HEAD after Phase 6; the
shape of the contract is unchanged, the spelling is not.
`hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift:140–156`. Four differences.
The 2026-09-03 `appMessages` slot is prospective §10 work and is not counted among these four
differences from the earlier sketch.
**One:** the single `host` slot became the pair `hostObservation: any
HydrangeaHostObservationDelegate` (required) and `hostControl: (any HydrangeaHostControlDelegate)?`
— the observation/control split landed in `b2e3138d3`, so a headless or observe-only host can
conform to half the surface. **Two:** `durability` is unconditionally required, not `.full`-gated —
every profile replicates, so there is no profile for which a nil data source is meaningful.
**Three:** `dispatch` is declared `(any HydrangeaDispatchDelegate)?` — optional-*typed* but
required at every construction site, because "required on `.full`" is not expressible in the type
system; it is enforced instead by `HydrangeaNode.validate(configuration:delegates:)`
(`HydrangeaNode.swift:132–135`), which is why §3.2's `init(configuration:delegates:)` is now
`throws` (`:120`); `Delegates` likewise gained a sibling initializer — a `host:`-shorthand one that
populates both halves, and an explicit `hostObservation:hostControl:` one. **Four:**
`Configuration` (`:83–90`) spells the persistence root
`durabilityStoreRoot` rather than `dataDirectory`, `deviceLabel` is `hostName`, and it carries
`inboundPairingPolicy`; `cadence` and `intelligenceProfile` are not yet configuration fields. It
does carry `profile` as sketched (§5.6).)*

**`HydrangeaHostDelegate`** — the app-owned subset of today's remote-control surface, seeded from
`SyncHostBridge` (`Sources/NucleicCore/Sync/SyncHostBridge.swift:10`): session summaries and
snapshots; approvals, input, interrupt, queued-message cancellation and stall resolution;
dashboard/todos; session mutation, diff and transcript projection; model/intelligence catalogs;
and provider-auth status. Mesh serving, capabilities, host kind, addresses, pairing/roster,
casts, Hydrangea replication/locks, transfer framing, and dispatch correlation move to the node
or to the more specific delegates below. The moved protocol cannot remain literally unchanged:
its `broadcasts()` stream and `beginAgentLogin(...send:)` closure become typed
`Codable & Sendable` event/request DTOs so the daemon adapter can marshal them.

**`HydrangeaDurabilityDataSource`** — what may be captured this tick. Replaces
`hydrangeaSessionInputs()` (`AppStore.swift:16061–16079`):

```swift
public protocol HydrangeaDurabilityDataSource: Sendable {
    /// Live, worktree-backed, non-terminal, quiesced sessions (never mid-transfer), including
    /// session id, worktree path, branch/base SHA, project identity, native transcript URL and
    /// backend session id — every field in today's SessionInput.
    func capturableSessions() async -> [HydrangeaService.SessionInput]
    /// Full project identity batch (UUID, root path, default branch) — AppStore.swift:16083–16090.
    func projectInputs() async -> [HydrangeaService.ProjectInput]
    /// App-owned lock-domain and local-session ownership facts needed by §5.7. The batch also
    /// carries Orchestra supervisor-held lock ownership (the session→supervising-session mapping
    /// behind `AppStore.orchestraLockOwner(of:)`, LOCKING.md §11), so node-internal arbitration
    /// resolves supervisor ownership from this data rather than calling back into the app
    /// (owner decision 2026-08-14).
    func lockContexts() async -> [HydrangeaLockContext]
    /// Update/re-ground every affected app-owned worktree before node-granted locks are used.
    func prepareWorktreesForLockGrant(_ batch: HydrangeaLockPreparationBatch) async
        -> HydrangeaLockPreparationBatchResult
}
```

*(As-built, 2026-08-15 — a plain factual update, no design change. Both methods shipped in Phase 3
with the names and signatures sketched above, at
`Sources/NucleicCore/Node/HydrangeaDurabilityDataSource.swift:17` and `:25` and the twin
`hydrangea/Sources/HydrangeaNode/HydrangeaDurabilityDataSource.swift:18` and `:26`; neither is
protocol-defaulted, because a defaulted `lockContexts()` returning `[]` would report every session
as non-local and turn a missing conformance into a §17.5 authorization bypass rather than a compile
error. The DTOs live in `Node/Lock/HydrangeaLockContext.swift` (twin
`HydrangeaNode/Lock/HydrangeaLockContext.swift`) and are **project-keyed**, not session-keyed: one
`HydrangeaLockContext` per project carries an optional `HydrangeaLockProjectContext` (uuid,
rootPath, defaultBranch, isNucleicControlled, resolvedTrunkPath) and its
`[HydrangeaLockSessionContext]` (sessionID, `liveness`, worktreePath, branch, parentRef, rootRef,
`domainRef`, `domainOrigin`, isNvrsionTrunkSession, and `lockOwnerSessionID` — the Orchestra
supervisor mapping §5.7 promises). `HydrangeaLockPreparationBatch` is `[Item(sessionID, domainRef,
paths)]`. `HydrangeaLockPreparationBatchResult` is `[Item(sessionID, outcome)]` and exposes
`outcome(for:) -> Outcome`, **not** the earlier sketch's `lockUpdateResult(for:)`: the engine's
`LockUpdateResult` lives in core and deliberately does not cross this facade, so the DTO file
imports only `Foundation` plus the protocol module. The lookup is fail-closed — an omitted session
yields `.failed(reason: HydrangeaLockPreparationBatchResult.missingOutcomeReason)`, never `.clean`,
and duplicates collapse to the most severe of `failed > conflicted > changed > clean`; the node maps
`.failed` to a held-lock conflict at the engine boundary. `AppStore` conforms in
`AppStore+HydrangeaNode.swift:432–440`, delegating to `hydrangeaLockContextBatch()`
(`AppStore.swift:17113`) and `runHydrangeaLockGrantPreparation(_:)`.)*

**`HydrangeaDispatchDelegate`** — the scheduler moves in (decision 15); starting an actual chat
stays app-side. Replaces the `chatStarted`/`projectCreated` correlation handlers
(`AppStore.swift:15864–15870`) and presence publication (`AppStore.swift:15882`):

```swift
public protocol HydrangeaDispatchDelegate: Sendable {
    /// Execute a dispatched chat on this host; the result echoes request.requestID.
    func startDispatchedChat(_ request: StartChatRequest) async -> WireChatStarted
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated
    /// The complete scorer input: load/capacity, acceptance, available backends, held-project
    /// identity descriptors, and cloneability (today's RunnerPresence).
    func presenceCard() async -> RunnerPresence
}
```

The peer-side `chatStarted` / `projectCreated` outcome handlers at `AppStore.swift:15864–15870`
are correlation machinery and therefore node-internal; they are not delegate methods.

**`HydrangeaCredentialDelegate`** — today's `setCredentialHandlers` quartet (manifest /
seal-for-need / land-update / land-revocation, `AppStore.swift:15821–15838`). It also owns the
app-side vault questions now exposed through `SyncHostBridge`: credential need/provision, deleting
the underlying vault material on revocation, provider-auth status, and begin/callback/cancel for
remote agent login. Tombstone merge, persistence, snapshots and gossip moved node-internal with
`CredentialTombstoneStore`; manifest/seal calls carry the complete current tombstone batch so the
delegate cannot re-offer a suppressed revision. The separately installed runner-pool credential
merge/host methods remain byte-unchanged delegate callbacks: the
`com.nucleic.host.runner-pool-credential` account and `RunnerPoolClient.swift` stay app-owned until
the runner personality moves with `hydrangead` in §5.10 / Phase 11. Phase 7 deliberately created
no persistence source ID, marker or node store for that account.

*(As-built, 2026-08-18 — persistence is not another app delegate. A selector-less
`HydrangeaPersistenceCoordinator` inside `HydrangeaNode` owns eight independently verified source
gates and the node-facing attribution, mirror, tombstone, settings, identity, relay, pairing and
dispatch facades. `HydrangeaVerifyingUserDefaults` and the strict legacy adapter are rollback-media
ports supplied at composition; they are not a second settings authority. The lifecycle admits no
server/client/producer or public persistence facade until the exact eight-source table verifies.)*

**`HydrangeaIntelligenceExecutor`** — today's `setIntelligenceExecutor`
(`AppStore.swift:15842–15846`): run a delegated intelligence job, or answer with an error result
so the requesting runner falls back.

**`HydrangeaTransferPayloadDelegate`** — the app-owned edges of session transfer (decision 13):
produce a transferable session/project descriptor; quiesce, detach, restore or finalize the
source session; enumerate backend-native artifacts (transcripts, resume state, caches); resolve a
destination project; choose destinations for backend-native payloads; and activate or discard an
imported session. These are the DTO-shaped replacement for today's `TransferImportEnvironment`
plus the source-side `AppStore.moveSession` setup/teardown; the 2PC engine and mirror fast path
are SDK-internal (§5.4).

> REVIEW: The transfer wire cannot yet express that delegate contract. `TransferItemKind` is a
> closed three-case enum (`bundle`, `transcript`, `nativeTranscript`), and the source/importer are
> coupled to app `Session`, `Project`, `WorktreeManaging`, `SessionMetadataStore`, and controller
> lifecycle. Before phase 4, introduce a versioned opaque backend-payload item (or a raw-string
> extensible kind plus manifest), and specify the source lease + destination activation DTOs.
> Resolved in direction by owner decision 2026-08-14: the extensible format is a versioned opaque
> backend-payload item (not a raw-string kind); the source-lease and destination-activation DTO
> design remains phase-4 work.

*(As-built, 2026-08-15 — a plain factual update, no design change. Phase 4 shipped the delegate at
`Sources/NucleicCore/Transfer/HydrangeaTransferPayloadDelegate.swift:4` (twin
`hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPayloadDelegate.swift:4`) as **seven**
methods, against the six clauses of the prose list above:
`acquireTransferSourceLease(_: TransferSourceLeaseRequest) -> TransferSourceLeaseAcquisition`,
`releaseTransferSourceLease(_: TransferSourceLeaseRelease)`,
`resolveTransferDestinationProject(_: TransferDestinationProjectRequest) ->
TransferDestinationProjectResolution`,
`resolveTransferPayloadDestinations(_: TransferPayloadDestinationBatchRequest) ->
TransferPayloadDestinationBatchResult`,
`finalizeRecoveredTransfer(_: TransferSourceRecoveryFinalize)`,
`activateTransferredSession(_: TransferDestinationActivation)`, and
`discardTransferredSession(_: TransferDestinationDiscard) throws`. The naming differences are
deliberate. **Quiesce / detach / restore / finalize are not separate calls**: they collapse into
the lease pair, because a source that has quiesced but not yet been told the outcome is exactly the
state a separate call would leave unrepresentable. The acquisition carries the quiesce evidence
(`TransferSourceQuiesceProof`, `TransferQuiesceDisposition`) and the enumerated artifacts
(`TransferPayloadInventory`, `TransferBackendPayloadSource`, `TransferTranscriptSource`), and
release carries a closed three-state `TransferSourceReleaseOutcome` — `.restore` / `.finalize` /
`.committedButUnconfirmed` — so the source can only land in a state the 2PC admits.
"Enumerate backend-native artifacts" is therefore part of the acquisition result, and "produce a
transferable session/project descriptor" is `TransferSourceWorktreeFacts` plus
`TransferDestinationProject` rather than a standalone method. `finalizeRecoveredTransfer(_:)` is
the addition beyond the sketch (supervisor-approved, 2026-08-15): after a relaunch there is no
lease ID and no detached-controller context to release, so it is idempotent app-side bookkeeping
driven by DTO-only recovery facts — see §5.4. All of these DTOs are `Codable, Sendable, Equatable`
in `HydrangeaTransferDTOs.swift`. The 2PC engine and the mirror fast path stayed SDK-internal as
promised: the mirror seam is the `package`-scoped `HydrangeaTransferMirrorSource` (`:23` of the
delegate file), which never crosses the public facade. The REVIEW's wire blocker above is closed —
`TransferItemKind.backendPayload` is the versioned opaque item
(`Sources/NucleicProtocol/Sync/TransferMessages.swift:34`) and the format gate is hard v2 (§5.4).)*

**Deliberately not delegates.** Lock authority answering (`AppStore.swift:19018–19104`, re-anchored
2026-08-15 from `:17554–17601`) becomes SDK-internal end-to-end (decision 16) — the app only
observes fold state for UI (`hydrangeaLockFold`, `AppStore.swift:7071`, re-anchored from `:6312`). Head broadcasting, roster merge, transcript-revert
application, cast cursor bookkeeping, and paired-device persistence
(`FilePairedDeviceStore`, `AppStore.swift:14885`) likewise move inside the node. Explicit Mac-pair
approval remains an app UX decision through `HydrangeaHostDelegate`; it is not roster policy.
Credential-revocation tombstone merge is likewise internal; deleting app-owned credential
material remains the credential delegate's job.

> REVIEW: Lock *authority selection and wire answering* can be SDK-internal, but the current six
> delegates still need the localized `HydrangeaDurabilityDataSource` additions above. Today
> `AppStore` decides whether a session is local (`controllers[sid]`), whether its project is
> Nucleic-controlled, its `rootRef`/`parentRef`/nvrsion domain, and how to update/re-ground its
> worktree before grant (`AppStore.swift:6122–6129`, `6194–6202`, `6246–6254`, `6319–6332`,
> `6554–6565`, `17574–17589`). Without typed ownership/domain snapshots and the worktree hook,
> “no lock delegate” is not implementable and a remote peer could be mistaken for a local owner.
> Resolved by owner decision 2026-08-14: `lockContexts()` and `prepareWorktreesForLockGrant(_:)`
> are approved as sketched; supervisor-held lock ownership rides the lock-context snapshots
> per §5.7.

### 3.4 DTO vocabulary

Hydrangea defines the session/project/worktree/transcript vocabulary (decision 8); Nucleic maps
its richer GUI state onto these DTOs. Much of the vocabulary already exists as wire types and is
simply promoted to "the canonical descriptor":

| Descriptor | Exists today as | Where |
| --- | --- | --- |
| Session summary | `WireSessionSummary` | `Sources/NucleicProtocol/Sync/WireMessages.swift` (already aliased by `HydrangeaContinuity`) |
| Session snapshot / events | `SessionSnapshot`, event payloads | wire layer |
| Dashboard / todos / chat start | `DashboardSnapshot`, `StartChatRequest`, … | `Sources/NucleicProtocol/Sync/Dashboard.swift` |
| Replication head | `HydrangeaHead` | `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:62` |
| Dispatch queue record | `MeshDispatchRecord` | `Sources/HydrangeaContinuity/MeshDispatchQueue.swift:7` |
| Store snapshot | `HydrangeaStoreSnapshot` | `Sources/HydrangeaCore/HydrangeaService.swift:495` |
| Peer/host identity | `HostInfo`, `PeerKind`, `WireCapabilities` | wire layer |

New DTOs the SDK must add (today they are app types in the monorepo): `MeshPeer` (the presence
record behind `AppStore.meshPeers`), `MeshGraph`/`MeshGraphPoint` (promoted from
`Sources/NucleicCore/Cast/MeshGraph.swift:14`), `HydrangeaSessionDiagnostic` (from
`Sources/NucleicCore/Cast/MeshDiagnostics.swift:152`), `TransferDiagnostic`,
`HydrangeaLockContext`, `HydrangeaLockPreparationBatch/Result`, the complete existing
`RunnerPresence`, `HydrangeaSettingsSnapshot`/`HydrangeaSettingsPatch`,
`HydrangeaHealthSummary`, and the transport-health row model. Several named existing shapes —
`HydrangeaService.ProjectInput`/`SessionInput`, `HydrangeaStoreSnapshot`, `MeshGraph`,
`MeshDispatchRecord`, `MeshDiagnosticsEvent`, `HydrangeaSessionDiagnostic`, and
`SessionTransferLock` — are currently only `Sendable`, not `Codable`; their promoted SDK forms
must add stable coding keys and fixtures rather than merely being exposed as-is. The rule is about
**semantic ownership**, not the number of renderers. A fact with product-neutral meaning to any
agent host — parent/root lineage, owner paths, session liveness, capabilities and approvals — is
SDK vocabulary. A Nucleic feature may render on Mac and iPhone and still remain Nucleic
vocabulary: Orchestra grouping, nvrsion state, autoship alarms and card actions ride `appFacets`
or `appRequest`/`appEvent` (§10) and are never interpreted by Hydrangea. Palettes and layout remain
UI-only.

> **Owner decision (2026-09-03) — one opaque extension mechanism, not product DTO creep.**
> Hydrangea gains one optional namespaced facet map and one namespaced app-message envelope pair.
> It carries, compares and routes them; it never promotes a Nucleic facet key or command case into
> SDK vocabulary.

*(As-built, 2026-08-16 — the `Codable` promotion list above is now discharged for the continuity
half. Six of the named shapes carry stable coding keys in `HydrangeaContinuity` at HEAD (paths
relative to `hydrangea/Sources/HydrangeaContinuity/`, which is flat — the monorepo twins live under
`Sources/NucleicCore/Cast/`): `MeshGraph` (`MeshGraph.swift:68`) and `MeshGraphPoint` (`:347`),
`MeshDiagnosticsEvent` (`MeshDiagnostics.swift:38`) and `HydrangeaSessionDiagnostic` (`:182`),
`CastTip` (`CastPersistence.swift:24` — promoted alongside them, not on the original list), and
`MeshDispatchRecord` (`MeshDispatchQueue.swift:7`), whose conformance is now load-bearing
rather than cosmetic: it is what lets §5.6's `queue.json` envelope be the queue's durable form.
`HydrangeaService.ProjectInput`/`SessionInput` and `HydrangeaStoreSnapshot` are now `Codable`,
`Sendable`, and `Equatable`, with explicit `CodingKeys` and exact-JSON round-trip pins in
`HydrangeaNodeDTOCodingTests` (in both the package and monorepo twin suites); this debt is
discharged. Phase 7 likewise shipped `HydrangeaSettingsSnapshot` and `HydrangeaSettingsPatch` as
`Codable`, `Sendable`, `Equatable` SDK DTOs with explicit coding keys, frozen defaults and ranges,
a monotonic snapshot revision, and an explicit reset set so `nil` never ambiguously means both
“unchanged” and “restore the legacy default.” The five-key snapshot is now the node-owned settings
vocabulary consumed by the app and durability cadence.)*

*(As-built, 2026-08-25 — the package-local diagnostics vocabulary now also includes the existing
`MeshPeer` and `HydrangeaTransportHealthRow` projections plus the promoted `MeshStatus`,
`TransferDiagnostic`, and `HydrangeaHealthSummary` DTOs. The new DTOs are `Codable`, `Sendable`,
and `Equatable`, use explicit coding keys and deterministic transport encoding, and pin the
transfer direction/status and sidebar count vocabulary in both package and monorepo tests.)*

### 3.5 Diagnostics surface

Decision 22: diagnostics are first-class, typed, and sufficient to render everything the
existing surfaces show — enumerated here against those surfaces so the API can be checked off:

**Hydrangea Mesh Viewer** (`Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift`) needs:
mesh running/starting state, connected-vs-total peers, phone controller count (inbound ∩ paired
phones, line 181), active transports with per-transport health rows, the mesh graph in both of
its readings (line 285), per-host capability badges (accepts dispatched chats, clones at
dispatch, lines 388–396), load ratio, presence age, project count and last error (line 416), live
session diagnostics with title/project/origin/status/rebalance/cooldown fields
(`hydrangeaSessionDiagnostics`, line 160), the parked dispatch queue with removal
(`queuedMeshDispatchRecords` / `removeQueuedMeshDispatch`, lines 138–158), in-flight transfer
locks with direction, peer and status (line 527), and the filterable structural event log with
its clear action (line 548).

**Hydrangea Store Viewer** (`Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift`) needs:
the store snapshot — per-project shard counts and bytes, head, missing-key/blocked state,
per-peer reported/caught-up/behind/quarantine state, and totals (lines 133–236) — member listing
(this host + session-owning peers, line 143), project-UUID→name resolution
(`hydrangeaProjectName`, `AppStore.swift:16101`), and all five settings it edits: storage mode,
disk cap, snapshot cadence, relay permission, and paranoid mode (lines 51–71; node-owned after
§6).

**Systems sidebar panel** (`Sources/NucleicApp/SystemsPanelView.swift`) needs: the terse health
summary (`systemsHydrangeaSnapshot`, line 46), connected-peer union count (line 39), and
starting/running/off tri-state (lines 105–110).

```swift
public struct HydrangeaDiagnostics: Sendable {
    public var mesh: MeshStatus { get }                    // running/starting/off, transports, health rows
    public var selfHost: HostInfo { get }                  // self label/id for store-member rendering
    public var peers: [MeshPeer] { get }
    public var graph: MeshGraph { get }
    public func storeSnapshot() async -> HydrangeaStoreSnapshot
    public func projectName(for projectUUID: UUID) async -> String?
    public func settingsSnapshot() async -> HydrangeaSettingsSnapshot
    public func sessionDiagnostics() async -> [HydrangeaSessionDiagnostic]
    public func dispatchQueue() async -> [MeshDispatchRecord]
    public func removeQueuedDispatch(id: String) async
    public func transferDiagnostics() async -> [TransferDiagnostic]
    public func lockFold(projectUUID: UUID) async -> HydrangeaLockFold?
    public func logSnapshot() async -> [MeshDiagnosticsEvent]
    public func clearLog() async
    public func summary() async -> HydrangeaHealthSummary  // the Systems-panel terse rollup
}
```

The summary must preserve the sidebar's blocked-project, missing-key, quarantine, empty/total
project and shard counts, not collapse them into a generic health enum. Diagnostics are
read-only except for the two curated viewer actions, `removeQueuedDispatch` and `clearLog`;
anything else that mutates state goes through the node proper. `MeshDiagnosticsLog` itself is a
live app object, so the daemon-ready surface exposes snapshots rather than that object.

*(As-built, 2026-08-18 — the sketch above remains the target. The actor
(`hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift:182`) exposes `serverSnapshot()`,
`clientSnapshot()`, `durabilitySnapshot()`, `storeSnapshot()` and `lockFold(projectUUID:)`, and now
also exposes `dispatchQueue()`, `removeQueuedDispatch(id:)` and `sessionDiagnostics()` under their
sketched names. The queue methods use the dispatch delegate's injected node-owned durable store;
session diagnostics use an optional host snapshot provider because neither host summaries nor
durability inputs carry the complete viewer DTO. `AppStore.queuedMeshDispatchRecords()`,
`removeQueuedMeshDispatch(id:)` and `hydrangeaSessionDiagnostics()` now route through the node's
diagnostics actor, preserving the store's ordering, durable targeted removal and the viewer's
title ordering. The Phase 6 facade-completion debt for these three members is discharged.)*

*(As-built, 2026-08-25 — the actor now also exposes `mesh`, `selfHost`, `peers`, `graph`,
`transferDiagnostics()`, and `summary()` under their sketched names. A private, weak node provider
reads the node's generation-scoped peers, paired devices, inbound connections, runner presence,
host observation, transport state, and injected durable transfer persistence without changing the
public node initializer/configuration surface. `summary()` preserves blocked-project,
missing-key, quarantined-item, store-empty, empty/total-project, and total-shard counts alongside
the mesh/device counts, and `storeAvailable` distinguishes an unavailable durability runtime from
a live but genuinely empty store. The graph host-label resolver deliberately adds a paired-device
label tier after peer and runner-presence labels, improving on `AppStore.meshHostLabel` while
retaining its established precedence. Three sketched members remain honestly unbuilt: `projectName(for:)`
because `HydrangeaDurabilityDataSource.projectInputs()` carries UUID/root/default-branch but no
display name (the name still lives in `AppStore.projects`/`hydrangeaProjectName(for:)`), and
`logSnapshot()`/`clearLog()` because the only live ring buffer remains the app-owned
`AppStore.meshDiagnostics`; the node owns no diagnostic log store and this phase adds no new
delegate or public configuration surface.)*

*(As-built, 2026-08-26 — the final two diagnostics gaps above are closed without changing the
node's public initializer or configuration. `HydrangeaService.ProjectInput` now compile-forces a
`displayName`; the app supplies `Project.name`, and `projectName(for:)` resolves the current
durability inputs on demand (an explicit empty lock-only name is honestly returned as absent,
never inferred from a folder). The node now owns an in-memory, oldest-first 500-entry ring and
exposes `logSnapshot()`/`clearLog()` using the typed, Codable `HydrangeaDiagnosticsLogEntry`
(timestamp + server/client/durability/garbage-collection subsystem + structural message). Its
existing event choke point records server lifecycle, client/peer connection and durability-pass
outcomes, while the GC completion point records per-pass candidate/removal/failure summaries.
The remaining adoption caveat is app-side: `AppStore.meshDiagnostics` is still the app's own live
buffer and is not rerouted into this node log; the app viewer continues reading that buffer until
it adopts the SDK snapshot and clear methods in a follow-up.)*

### 3.6 Review caveats

Open shape questions flagged for API review: (a) one `Delegates` struct vs. constructor-injected
protocols per subsystem; (b) whether `HydrangeaHostDelegate` should be split into
observation (summaries/snapshots) vs. control (approvals/input) halves to match the phone's
scope ladder; (c) whether events should be one stream or per-topic streams (per-topic is kinder
to the daemon boundary, §4); (d) error taxonomy — today's `WireError` vs. a new `HydrangeaError`.

Owner decision 2026-08-14: the as-built shape is ratified — one `Delegates` aggregate of
per-subsystem protocol witnesses (host, credential, intelligence, durability) and a single typed
`HydrangeaNode.Event` stream. `HydrangeaHostDelegate` additionally splits into observation and
control scopes ahead of the phone profile, scheduled as near-term work rather than waiting for
phase 12. The error taxonomy is decided together with the daemon control protocol.

The host-delegate scope split landed 2026-08-14.

## 4. Daemon-readiness

The SDK ships in-process (decision 5), but `hydrangead` — the eventual standalone daemon that
succeeds `nucleicd` — must be able to put the same surface behind a process boundary without a
redesign. Today's headless hosts already share GUI-free bring-up
(`Sources/NucleicCore/NucleicHeadless.swift` serves both `nucleicd` and `nucleic-hostd`), which
proves the object graph runs without UI; what it does not prove is that the *API* survives
serialization. So the facade obeys rules that keep every call marshallable:

**What the API must avoid.**

- **Non-Sendable or non-Codable payloads.** Every DTO in §3.4 must be `Codable & Sendable`.
  Nothing crosses the facade holding a live object: no `SessionController`, no file handles, no
  git worktree objects — paths and identifiers only.
- **Closures as ambient wiring.** Today's style — `PeerTransport` closures capturing `[weak
  client]`, escrow closures capturing the Keychain (`AppStore.swift:1241–1243`,
  `15897–15909`) — cannot cross a process boundary. Delegates are named protocol methods with
  serializable arguments and results; internally the node may still wire subsystems with
  closures, but none of them appear in public API.
- **Chatty synchronous back-and-forth.** A delegate answering per-shard or per-frame would turn
  into an IPC round-trip per shard. Delegate calls are batch-shaped: `capturableSessions()`
  returns the full tick input; `presenceCard()` returns a whole card; credential land calls
  carry complete envelopes. (This matches the existing grain — `tick(sessions:)` at
  `AppStore.swift:16054` already takes the whole batch.)
- **Shared mutable state as API.** No publicly exposed stored properties the app writes;
  configuration is a value handed to `init`, changes go through explicit methods
  (`restartTransports()`), state flows out through `events` / `diagnostics`.
- **Process-lifetime assumptions.** The node persists everything it would need to resume after
  a crash of *either* side (§6): the durable dispatch queue and lock ledger already have this
  property; in-memory correlation maps (chatStarted request IDs) must be reconstructible or
  droppable.

**Eventual daemon boundary sketch.** `hydrangead` links `HydrangeaNode` and exposes it over a
local control endpoint (Unix socket / vsock; `nucleicd`'s `ControlEndpoint.swift` is the seed).
The wire format is the CBOR envelope Hydrangea already owns — the daemon protocol is "the SDK
surface, serialized," not a second vocabulary. The app side becomes a thin
`HydrangeaNodeClient` with the same shape as `HydrangeaNode`, delegate calls flowing back as a
reverse-direction stream (the same pattern `SyncHost` uses for phones today). Because delegates
are batch-shaped and DTO-typed, the client/daemon split is mechanical; the only genuinely new
work at that point is supervision (launchd/systemd), auth on the control socket, and version
skew between app and daemon. That control protocol needs its own compatibility version and
fixtures; §7's peer handshake cannot negotiate a local socket API on its behalf.

## 5. Subsystem migration phases

Each subsystem below states: the concrete files that move, the refactor they need (move-and-
refactor, never rewrite — decision 9's rule generalized), what ships at the end of the phase,
and what Nucleic looks like afterwards. Ordering and dependency edges are summarized in §9.
Unless stated otherwise a "move" lands the files in the named SDK target with tests, while the
monorepo copy is deleted and the app repointed in the same change. **The `Sync/`, `Transfer/`,
`Mirror/` and `Cast/`-continuity subsystems (§5.1–5.6) are the standing exception** (amended
2026-08-12, approved 2026-08-14; range corrected 2026-08-16 — the original text stopped at §5.5
while §5.6 is a phase under the same rule, and Phase 6 shipped it that way): their "move"
*copies* into the SDK target for the parallel period — the
monorepo copy stays live under §8.2's drift policy and is deleted only at the §8.3 flip, which
is where §8.3 step 1 already lists those files. A phase's "Nucleic after" clause therefore
describes the post-flip end state, not that phase's own exit criterion; the phase exits when
the SDK target ships green and the convergence gate holds both copies identical.

### 5.1 Mesh adapters → `HydrangeaMesh`

**Files** (from `Sources/NucleicCore/Sync/`): `PeerClient.swift`, `ConnectionHandler.swift`,
`SyncHost.swift`, `SyncHostBridge.swift`, `PeerDialer.swift`, `MeshRosterMerge.swift`,
`MeshPathMonitor.swift`, `SyncTransport.swift`, plus the mesh halves of
`MeshIntelligence.swift`/`RemoteIntelligence.swift` (the delegated-job plumbing; the AFM
provider stays app-side behind `HydrangeaIntelligenceExecutor`). Implementation found that
split is uneven: `RemoteIntelligence.swift` is *entirely* the app-side AFM/routing half (an
`AppStore` extension) with an empty mesh half, so it stays app-side whole, while
`MeshIntelligenceQueue` (`MeshIntelligence.swift`) is the mesh half and moves whole.
**Refactor.** `SyncHostBridge` moves as the seed of `HydrangeaHostDelegate` (§3.3).
`PeerClient`'s ten `set*Handler` closure installations (`AppStore.swift:15810–15870`) split:
SDK-internal concerns (roster merge, head observation, cast cursors, revert application) get
wired by `HydrangeaNode`; app concerns become delegate calls. `MacPeerDialer`
(`Sources/NucleicCore/Sync/PeerDialer.swift:67`) is already substantially the
platform-conditional dialer the target wants — it is only *instantiated* in `AppStore`, so the
generalization is a matter of finishing its conditionals, not writing one.
**Ships:** `HydrangeaMesh` target with the moved unit tests; app still hand-wires it (facade
comes next), proving the move is behavior-neutral.
**Nucleic after:** `Sources/NucleicCore/Sync/` shrinks to app-specific glue (credential
provider, runner vault, `RunnerPoolClient.swift` — which §5.10 claims at Phase 11);
`AppStore` imports `HydrangeaMesh`.

### 5.2 Identity & pairing (Hydrangea-owned outright)

**Files:** `HostIdentityStore.swift`, `PairedDeviceStore.swift`, `FilePairedDeviceStore.swift`,
`CredentialTombstoneStore.swift` (revocation memory travels with pairing).
**Refactor.** `HostIdentityStore.loadOrCreate()` (`AppStore.swift:14880`) becomes node-internal
at `start()`; the paired-device file relocates under the node data directory with a one-time
import of today's `paired-devices.json` (§6). Pairing approval remains an app UX flow driven
through node API (`node.pairing.approve(...)`), not a parallel store.
**Ships:** identity/pairing wholly inside `HydrangeaMesh`; **Nucleic after:** no identity code,
only pairing UI.

### 5.3 Transports (all four) & TailscaleKit

**Files:** `LANTransport.swift`, `LANBrowser.swift`, `LANAddress.swift` (Darwin-conditional, as
today's `#if canImport(Network)` guards at `AppStore.swift:14936`), `TailnetTransport.swift`,
`RelayListener.swift`, `RelayAccess.swift`, `PushRelayClient.swift`; relay/direct-path framing
is already in the package. TailscaleKit ownership (the xcframework build recipe at
`scripts/build-tailscalekit.sh`, which stages the optional artifact under
`third_party/TailscaleKit`, and its conditional binary target) transfers to this repository.
**Refactor.** The composite-listener bring-up with degrade-to-health-rows and the
commit-point/stop-race handling (`AppStore.swift:14900–15046`) moves into the node's transport
manager essentially verbatim — it is transport policy, not app policy. Settings checkboxes
become `Configuration.transports`; relay membership minting moves behind the node's relay
config.
**Ships:** node-managed transports; **Nucleic after:** Settings writes configuration, renders
health rows from diagnostics.

### 5.4 Transfer → `HydrangeaTransfer`

**Files** (from `Sources/NucleicCore/Transfer/`): `SessionCopy.swift` (type
`SessionHydrangeaCopy`), `SessionTransferCoordinator.swift`, `SessionTransferImporter.swift`,
`TransferChannel.swift`, `TransferClassifier.swift`, `TransferGit.swift`.
*(File list re-anchored 2026-08-15 to the as-built target. `HydrangeaTransfer` ships **12 files**:
the five above that stayed (`SessionCopy.swift`, `SessionTransferCoordinator.swift`,
`SessionTransferImporter.swift`, `TransferChannel.swift`, `TransferClassifier.swift`), plus
`SessionTransferLock.swift` — which **moved out of `Sources/NucleicCore/Persistence/` into
`Sources/NucleicCore/Transfer/`** in the same change — `TransferRepository.swift`, and the five
new engine files `HydrangeaTransferEngine.swift`, `HydrangeaTransferDTOs.swift`,
`HydrangeaTransferPayloadDelegate.swift`, `HydrangeaTransferPersistence.swift` and
`HydrangeaTransferClaimAuthority.swift`. `TransferGit.swift` is the one listed file that did
**not** land here: it is a git helper with no transfer-engine dependency and went to
`hydrangea/Sources/HydrangeaCore/Support/TransferGit.swift`. `TransferChannel.swift` shrank to the
51-line protocol plus `TransferHash`; the concrete channel is `PeerClientTransferChannel` in the
mesh target (`Sources/NucleicCore/Sync/PeerClient.swift:1595`, twin
`hydrangea/Sources/HydrangeaMesh/PeerClient.swift:1596`).)*
**Refactor.** Backend-specific payload enumeration extracts to
`HydrangeaTransferPayloadDelegate` (decision 13); worktree quiescing ("never mid-transfer")
becomes a node-mediated claim so durability and transfer cannot race;
the importer's app-side session-adoption step becomes a delegate callback.
*(Citation re-anchored 2026-08-15 to the post-Phase-4 tree; the pre-implementation value was
`AppStore.swift:16064`. The quiescing site is now `hydrangeaCapturableSessionInputs()`
(`AppStore.swift:17218`), which skips claimed sessions at `:17229`, `:17232` and `:17245`; the
predicate is `sessionIsTransferClaimed(_:)` (`AppStore.swift:2073`) reading the synchronous
main-actor projection `transferClaimSnapshot` (`:2070`), published by `publishTransferClaims(_:)`
(`:18166`). The same predicate now guards every other never-mid-transfer site — `:3804`, `:7177`,
`:8406`, `:9031`, `:12426`, `:18964`, `:19109`, `:19210`, `:19296`, `:19315` and `:19471` — in
place of the deleted `transferringSessions` set.)*
**Ships:** transfer engine in SDK, driven end-to-end from the node; **Nucleic after:** transfer
UI only (progress from `events`).

**Status (executed 2026-08-15).** Phase 4 landed across five commits: `bcdc27b13` (stage W, wire
v2), `9f807813d` (owner's mid-outage checkpoint, in ancestry), `947a2065d` (stage R, DTO refactor +
payload delegate + `AppStore` integration), `7b3c24a6b` (stages C+P, atomic: node-mediated transfer
claim, node engine hosting, and the `HydrangeaTransfer` target) and `12416fac1` (adversarial
verification fixes, including two claim-lifecycle repairs — a claim is no longer released while the
durable transfer journal is still active, and recovery reconciles retained in-memory claims against
the refreshed durable lock set so an orphaned claim cannot outlive its transfer).

Two owner decisions governed the execution:

- **Refactor-in-place-then-copy**, resolving the collision between §5's standing exception (the
  `Transfer/` "move" *copies*, leaving the monorepo copy live) and this phase's refactor mandate.
  A refactor cannot be applied twice independently without drift, so the monorepo was refactored
  first and the package twin copied from it byte-convergent, rather than refactoring both sides or
  copying first and refactoring the copy. The convergence gate (`tools/hydrangea-convergence/`) was
  green throughout and reports **223 PASS, 0 DRIFT, 223 checked (0 missing, 0 unmapped); 12
  documented exclusions** at this commit.
- **A HARD v2 transfer format.** `SessionTransferFormat.version` is `2`
  (`Sources/NucleicProtocol/Sync/TransferMessages.swift:16–18`) and the versioned opaque
  backend-payload item ships as `TransferItemKind.backendPayload` (`:34`) with per-item resume
  cursors (`TransferBackendPayloadResume`, `:151`) — closing the §3.3 REVIEW's closed-enum gap.
  There is **no downgrade path**: a v1 destination rejects a v2 offer cleanly at the format gate
  with `unsupportedFormat`, and the source renders the source-owned upgrade message
  (`TransferRejectReason.unsupportedFormatSourceMessage`, `:91`, used at
  `SessionTransferCoordinator.swift:329`). Frozen-v1 rejection is pinned by
  `Tests/NucleicProtocolTests/WireMessageTests.swift:578–579`.

The engine is **node-hosted under `.replicationProducer`** and rides the existing selector rather
than introducing one — the same ride-the-selector pattern §5.7 established for lock authority.
`HydrangeaNode` owns the `HydrangeaTransferEngine` and its `HydrangeaTransferClaimAuthority`
(`Sources/NucleicCore/Node/HydrangeaNode.swift:136`, twin
`hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift:137`), and `AppStore` dispatches every
transfer entry point on `hydrangeaDurabilityRoute` (assigned from the launch-immutable rollout at
`AppStore.swift:3116–3120`): `.node` under `.replicationProducer`, `.compatibilityService` under
`.legacy`/`.server`/`.client`. The compatibility arm runs **the same engine type** from an
app-owned dependency set (`compatibilityTransferEngine()`, `AppStore.swift:18598`), so the two
routes are byte-equivalent by construction rather than by parallel maintenance; the route branches
are at `AppStore.swift:18843`, `:18854`, `:18863`, `:18873` (inbound offer/chunk/commit/cancel) and
`:19118–19123` (outbound). Because the launch selector is immutable, the two claim authorities can
never overlap.

The transfer claim is the **node-mediated writer/read-lease**: `HydrangeaTransferClaimAuthority`
(`Sources/NucleicCore/Transfer/HydrangeaTransferClaimAuthority.swift:53`, twin
`hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferClaimAuthority.swift:53`) is FIFO and
writer-preferred — durability captures are readers, session moves are writers, and a queued writer
immediately closes admission to later readers for its session, which is what makes "durability and
transfer cannot race" enforceable rather than advisory. Its `HydrangeaTransferClaimSnapshot` is
projected **synchronously** into `AppStore` through `HydrangeaTransferClaimProjection`
(same file, `:6`): the projection must not return until every main-actor guard can observe the
supplied revision, so the app's guards are the safety read and node events are only a redundant
observable mirror. `HydrangeaTransferEngine.start()` bootstraps the authority from the durable
locks before the selected durability producer starts.

Transport: a **permanent, generation-scoped** `HydrangeaNodeTransferTransport`
(`Sources/NucleicCore/Node/Client/HydrangeaClientRuntime.swift:13`, twin
`hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift:15`) binds directly to the
committed node client — installed at the client commit point
(`Node/Client/HydrangeaClientLifecycle.swift:160`) and retired with that generation (`:310`), never
calling through the legacy selector helper. It replaced the compatibility-lease transfer path on
the node route. The lease's four transfer methods
(`Node/Client/HydrangeaClientCompatibilityLease.swift:79–103`) survive only to feed the
compatibility engine's transport closure through `routedPeerOpenTransferIfCapable(_:)`
(`AppStore.swift:17640`). That helper's second arm still names `.replicationProducer` alongside
`.client` (`:17656–17662`), but on `.replicationProducer` the compatibility engine is never
dispatched to at all, so the arm is unreachable there and the node route holds no dependency on the
lease — **selector retirement deletes that adapter cleanly**.
*(Closed 2026-08-18: it did. Retirement deleted `compatibilityTransferEngine()`,
`routedPeerOpenTransferIfCapable(_:)` and the lease's four transfer methods in the same
changepoint; `compatibilityTransferEngine`, `routedPeer` and `routedPeerOpenTransferIfCapable`
return no hits anywhere in `Sources/NucleicCore`, and the lease itself is now
`HydrangeaClientLease` (`Node/Client/HydrangeaClientLease.swift`). The node route is the only
transfer route. See the **Retirement** record in §9.1.)*

Also shipped, as a supervisor-approved addition to the ported surface: **DTO-only recovery facts
plus an idempotent recovery-finalize** for post-relaunch `committedButUnconfirmed` recovery. A
relaunched process holds no lease ID and no detached-controller context, so live-lease release
cannot express the finalize; `TransferSourceRecoveryFacts`
(`Sources/NucleicCore/Transfer/HydrangeaTransferPersistence.swift:55`) is read back from
persistence (`:13`) and projected to `TransferSourceRecoveryFinalize` (`:33`) by
`finalization(confirmedAt:)` (`:83`), which drives
`HydrangeaTransferPayloadDelegate.finalizeRecoveredTransfer(_:)` (`:18` of
`HydrangeaTransferPayloadDelegate.swift`). It is deliberately separate from
`releaseTransferSourceLease(_:)` and safe to call more than once.

**SessionTransferLock's §3.4 obligation is discharged here.** §3.4 lists `SessionTransferLock`
among the shapes that were `Sendable`-only and must gain stable coding keys and fixtures before
being exposed as SDK vocabulary; because the type moved into `HydrangeaTransfer` in this phase, the
obligation landed with it rather than in a separate §3.4 pass. It is now
`Codable, Sendable, Equatable` (`Sources/NucleicCore/Transfer/SessionTransferLock.swift:47`, twin
`hydrangea/Sources/HydrangeaTransfer/SessionTransferLock.swift:47`) with its keys pinned by an
exact-JSON assertion rather than a fixture file —
`HydrangeaTransferDTOCodingTests.sessionTransferLockHasPinnedStableJSONKeys`
(`hydrangea/Tests/HydrangeaTransferTests/HydrangeaTransferDTOCodingTests.swift:10`, monorepo twin
`Tests/NucleicCoreTests/HydrangeaTransferDTOCodingTests.swift`), which round-trips the encoded form
and so fails on any key rename or reordering. The same suite pins
`HydrangeaTransferClaimSnapshot` and the three-state `TransferSourceReleaseOutcome` tags. The
`fixtures/protocol-abi/v1/` corpus remains the wire-ABI guard (§7.3) and is unchanged by this: it
covers the frozen v1 transfer messages, not the SDK-facing DTOs.

### 5.5 Mirroring → `HydrangeaMirror`

**Files:** `Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift`,
`TranscriptSyncCoordinator.swift`. Document-format ownership moves entirely (decision 14): the
mirror file format's reader/writer and versioning live here, and the app consumes typed records.
**Refactor.** The coordinator's fetch closure over `PeerClient`
(`AppStore.swift:17010–17015`) becomes internal node wiring; reconcile triggers
(`reconcileTranscriptSync` on presence change, `AppStore.swift:17048`, + 90 s ticker,
`AppStore.swift:17053–17060`) become node policy.
*(Both citations re-anchored 2026-08-15 from HEAD; the pre-implementation values were
`AppStore.swift:15887–15892` and `:15925–15937` — ~1,100 and ~3,100 lines stale. The sites they
name survive only as the `.compatibilityHook` arm; the node-owned equivalents are
`HydrangeaMirrorPolicy`'s injected `fetch` closure, bound at
`Node/Client/HydrangeaClientLifecycle.swift:206–214` (twin
`hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift:206–214`), and that actor's
own 90 s ticker (`Node/Client/HydrangeaMirrorPolicy.swift:35`, installed by `start()` at `:44`).
The app's second pair of construction sites, added when the node client slice landed, is
`AppStore+HydrangeaNode.swift:402` (coordinator) and `:441` (ticker); both sit inside
`if hydrangeaNodeMirrorOwnership == .compatibilityHook`, as does the presence-driven pass at
`:336`.)*
**Ships:** mirroring inside the node; **Nucleic after:** transcript views read via SDK queries.

**Unified-projection boundary (owner decision 2026-09-03).** Transcript mirroring remains the
canonical event-history path, but it is not a session-list or worker-tree projection. Mac and iOS
render session identity, lineage, liveness, approvals and project membership from the §10 store;
opening a row may then subscribe to or fetch its transcript. A mirrored transcript must never be
used to reconstruct missing parentage, Orchestra grouping or current liveness.

**Disambiguation.** `HydrangeaMirror` in this section means the **transcript** mirror — a peer's
canonical transcript JSONL, replicated verbatim so any Mac can open or re-serve full history
(`TranscriptMirrorStore` / `TranscriptSyncCoordinator`). It is unrelated to the cloud-runner
`HydrangeaSessionMirror` / `hydrangeaMirrors` concept, which keeps its own names and lives in
`HydrangeaContinuity` per §2.2's diagram ("session mirror"):
`hydrangea/Sources/HydrangeaContinuity/HydrangeaSessionMirror.swift:16`, folded by
`refreshHydrangeaMirrors()` (`AppStore.swift:9893`), which is a presence-fold of runner sessions
and was untouched by this phase.

**Status (executed 2026-08-15).** Phase 5 landed across six stage commits — `51213128f` (A, codec
promotion), `287825810` (B, fetch enum to the protocol layer), `bc4c6e6a3` (C, the
`HydrangeaMirror` target), `e3e8fc5f4` (D, node mirror policy, inert), `c9ac47e64` (E, node-owned
mirroring under `.replicationProducer`), `31686cd5d` (F, acceptance tests) — plus `ebd0b03af`
(adversarial verification fixes, two convergent tests pinning that `prioritize` awaits the fetch it
starts and that it skips holders with no direct path).

Four owner decisions governed the execution:

- **The transcript codec promotes to `HydrangeaCore` as convergent copies, behind an injectable
  render-index seam.** `SessionHeader`, `TranscriptWriter`, `TranscriptReader` and
  `SerialQueueExecutor` moved out of the monolithic `Sources/NucleicCore/Transcript.swift` into
  `Sources/NucleicCore/Transcript/` + `hydrangea/Sources/HydrangeaCore/Transcript/` (and
  `HydrangeaCore/Support/SerialQueueExecutor.swift`). `TranscriptHeaderRewriter` deliberately did
  **not** promote — it drives `TranscriptRenderIndex` directly and has zero package consumers, so it
  stayed at `Sources/NucleicCore/Transcript/TranscriptHeaderRewriter.swift`. The writer's app-side
  render index became the `TranscriptRenderIndexPort` / `TranscriptRenderIndexAppending` pair
  (`Transcript/TranscriptWriter.swift:19` and `:8`), defaulting to `nil` — the portable and mirror
  behaviour — with the app opting in through the monorepo-only
  `TranscriptWriter.appOwned(…)` factories (`Transcript/TranscriptWriter+AppRenderIndex.swift:39`,
  `:45`). Byte-format identity across the seam is pinned directly rather than by a golden file:
  `TranscriptTests.appOwnedWriterInstallsRenderIndex`
  (`Tests/NucleicCoreTests/TranscriptTests.swift:307`) ends by asserting the app-owned and
  port-free writers produce identical bytes, and `writerWithoutPortNeverTouchesTheIndexFile`
  (`:338`) pins the one semantic delta with a stale-index sentinel. `HydrangeaMesh`'s
  `SessionHeader` shim narrowed in the same commit as the promotion (69 lines out of
  `HydrangeaMesh/Support/SyncHostBridgeTypes.swift`; `CastTip` and `SessionTransferError` survive
  there), so exactly one `struct SessionHeader` exists per tree and the ambiguity hazard is not
  constructible.
- **The target is named `HydrangeaMirror`, per this document.** `Package.swift:69–71`, depending on
  `HydrangeaProtocol` and `HydrangeaCore`; sources
  `hydrangea/Sources/HydrangeaMirror/TranscriptMirrorStore.swift` and
  `TranscriptSyncCoordinator.swift`, convergent twins of `Sources/NucleicCore/Mirror/`. The name
  collision with the cloud-runner concept is resolved by the Disambiguation paragraph above rather
  than by renaming either side.
- **The store is app-owned and node-borrowed — one filesystem owner, always.** The single
  non-test construction site tree-wide is `AppStore.swift:1428`; nothing in `hydrangea/Sources`
  constructs one. The node receives it by injection
  (`AppStore+HydrangeaNode.swift:74`, `:139` — `nil` unless
  `hydrangeaNodeMirrorOwnership == .nodeOwned`) and `HydrangeaMirrorPolicy` is constructed at all
  only when a store was injected, which is what keeps mirroring inert on the compatibility routes
  and for a standalone SDK embedder. A generation with no store gets no policy, not a rival store.
- **Node ownership rides the existing selector** — the same pattern §5.7 established for lock
  authority and §5.4 for transfer. `hydrangeaNodeMirrorOwnership`
  (`AppStore+HydrangeaNode.swift:54–59`) is `.nodeOwned` under `.replicationProducer` and
  `.compatibilityHook` under `.legacy`/`.server`/`.client`; it is deliberately its own predicate
  rather than a read of client ownership, because mirroring flips with durability one checkpoint
  later than the client does. Under `.replicationProducer` the node owns the coordinator and its
  reconcile policy (`Node/Client/HydrangeaMirrorPolicy.swift`), mirror serving
  (`Node/Server/HydrangeaMirrorServing.swift:14`, `transcriptBatch` `:24`) and the transfer mirror
  source (`Node/Server/HydrangeaNodeTransferMirrorSource.swift:16`). Byte-equivalence with the
  compatibility arm is by construction, not by parallel maintenance: both routes run the same
  `TranscriptSyncCoordinator` type with the same `maxConcurrent: 3`
  (`Mirror/TranscriptSyncCoordinator.swift:72`, passed through at
  `Node/Client/HydrangeaMirrorPolicy.swift:36`), and the LAN/Tailnet-only candidate filter is
  character-identical at its two enforcement sites (`AppStore.swift:17141–17143` and
  `HydrangeaMirrorPolicy.directCandidates`, `:103–107`).

**Exit criterion — zero app tickers under the default route — holds.** `transcriptSyncTicker` has
exactly two installing assignments tree-wide — `AppStore.swift:17053` and
`AppStore+HydrangeaNode.swift:441` — plus three teardown `nil`s (`AppStore.swift:16833`, `:16879`,
`AppStore+HydrangeaNode.swift:365`). The first installer sits in `startPeerClient`
(`AppStore.swift:16901`), reachable only from `AppStore+HydrangeaNode.swift:385` (guarded one line
above at `:384` on `hydrangeaNodeClientOwnership == .compatibilityHook`) and from
`legacyStartSyncServer` (`AppStore.swift:16104`), whose sole caller is the `case .legacy` arm of
`startSyncServer` (`:15916–15917`); the second is inside the
`hydrangeaNodeMirrorOwnership == .compatibilityHook` guard. Under `.replicationProducer` both
predicates are `.nodeOwned` and the legacy arm is unreachable, so the app installs no coordinator
and no ticker on any path. Teardown is symmetric across all three stop paths.

*(Closed 2026-08-18: the exit criterion is now unconditional rather than route-dependent, and the
"Node ownership rides the existing selector" bullet above is historical. Retirement deleted
`hydrangeaNodeMirrorOwnership`, `hydrangeaNodeClientOwnership`, `startPeerClient` and
`legacyStartSyncServer` outright, so no coordinator- or ticker-installing path survives in the app
to be guarded. The eight-name legacy grep of the end-state record below — `legacyStartSyncServer`,
`legacyStopSyncServer`, `legacyStartTailnetNode`, `legacyStopTailnetNode`,
`legacyRespondToMacPairing`, `legacyBeginPairing`, `legacyEndPairing`,
`legacyResetHydrangeaMeshConfig` — returns no hits over `Sources Tests hydrangea/Sources
hydrangea/Tests`; the only surviving occurrences of any of the eight anywhere are the prose
citations in this document.)*

*(**"Decision 14"**, cited in the Files paragraph above, has no referent anywhere in this document —
an editorial defect found by the spec explorer as finding E8 and confirmed unrecoverable during
implementation. It is re-derived and recorded here rather than invented: document-format ownership
did move entirely, in stage A, on exactly the terms the sentence states — the mirror file format's
reader, writer and header type live in the package (`HydrangeaCore/Transcript/`), and the app
consumes typed records through them, keeping only the render-index adornment behind the port seam.
Treat this paragraph as the decision's record; the original referent is not recoverable.)*

### 5.6 Dispatch / parked work / rebalance → `HydrangeaContinuity`

**Files:** the queue is already here (`MeshDispatchQueue.swift`); what moves is the scheduler
around it — presence-card publication (`publishRunnerPresence`, `AppStore.swift:15882`),
`chatStarted`/`projectCreated` correlation (`AppStore.swift:15864–15870`), the dispatch scorer,
parked-queue drain, and rebalance orchestration, plus `Sources/NucleicCore/Cast/`'s mesh
bookkeeping (`MeshGraph.swift`, `MeshMessaging.swift`, `MeshDiagnostics.swift`,
`MeshDebugLog.swift`, `CastPersistence.swift`).
*(Both `AppStore` citations re-anchored 2026-08-16 from the as-built HEAD; the pre-implementation
values were ~4,400 lines stale. Presence publication is `publishRunnerPresence`
(`AppStore.swift:20240`), its immediate `publishRunnerPresenceNow` (`:20258`) and the card builder
`localRunnerPresence` (`:20281`); the correlation maps are `chatStartedWaiters`
(`AppStore.swift:1837`) and `projectCreatedWaiters` (`:1839`), routed at `:17050` and `:17054`.
The scorer did not move and never needed to — `MeshDispatchScorer` was already protocol-layer at
`Sources/NucleicProtocol/Sync/MeshDispatch.swift:14` (twin
`hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch.swift:14`); what moved is the *scheduler*
that calls it. The node-side homes are `HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`,
`HydrangeaNodeDispatch.swift` and `HydrangeaNodeRebalance.swift`.)*
**Refactor.** Capacity, presence, and acceptance policy invert to `HydrangeaDispatchDelegate`
(§3.3); actually starting a chat stays app-side behind the same delegate. The durable queue's
persistence swaps from `MeshDispatchPersisting`-over-GRDB to the node store (§6).
**Ships:** a `HydrangeaContinuityTests` target at last (the seam the README calls out — today's
tests ride `AppStore`); **Nucleic after:** dispatch is `node.dispatch(chat:)` plus delegate
callbacks.

**Project materialization (shipped).** The complete algorithm, vocabulary and invariants are
normative in [HYDRANGEA_MATERIALIZATION.md](../../docs/HYDRANGEA_MATERIALIZATION.md); what this
section states is the node seam. End to end it is **capture → score → journal/apply → durable
receipt**: the producer captures the project's history and root-checkout lanes under one budget and
publishes both heads in a single transaction; the scorer picks a tier; the destination advances a
durable acquisition journal while applying the pinned chains; and registration commits
`.materialized` tenancy that four independent pieces of durable state then keep bound.

The node scorer and durable
queue use the same three tiers for preview and execution: live applied holder, key-capable
materializer, then URL cloner. Materializer eligibility requires projection readiness,
`canMaterializeProjects`, and the pin's exact project/generation pair in
`decryptableProjectKeyGenerations`. Once create may have landed, `assignedHostID`, the stable
acquisition ID, exact pin, and assigned acquisition stay sticky; terminal refusal may exclude and
continue, while ambiguity parks on that assignment. Results are exactly `.held`, `.materialized`,
or `.cloned`; unavailable reasons are `.projectContentPolicyExcluded`,
`.unenrolledWithoutClone`, `.noDurableProjectState`, `.captureBudgetExceeded`,
`.noDecryptingHost`, and `.noFreeHost`. A cloned enrolled project with a complete exact-key pin is
materialized before any cloner; an absent/invalid pin, unavailable key, or budget refusal leaves
only the sanitized clone fallback.

The app delegate owns the destination transaction behind the node seam. It advances the durable
journal through `.staging`, `.objectsVerified`, `.destinationReserved`, `.renamed`, and
`.registered` (with `.failed` terminal, and crash recovery finishing or rolling back those same
phases), replays the pinned root snapshot, registers the Project, and commits `.materialized`
tenancy before the start callback may expose the checkout.

Availability is a **permanent platform-and-runtime predicate**, not a gate: one property,
`AppStore.canMaterializeProjectsHere`, combines a compile-time `#if os(macOS) || os(Linux)` branch
with live runtime conjuncts (no project-key quarantine, no pending material cleanup, no pending
tombstone persistence, no lifecycle gate owners, a constructed node, a durability port, sync
running, durability diagnostics `.running` with a producer generation). Both capability producers —
the Welcome bit and the presence cast — read that one property, so they can never disagree and
they fail closed together. The temporary staged-rollout build gate is deleted from
both trees; Windows is compiled `false`.

Ordinary enrolled cloned projects are self-contained materialization sources, so the destination
never fetches from origin to complete a pin; shallow, partial/promisor, and LFS projects remain
clone-only for non-holders. Rebalance and session transfer remain **holder-only** and are unchanged
by this work.

**Vocabulary boundary (owner decision 2026-09-03).** The continuity queue in this section is the
generic mesh dispatch/park/rebalance queue. It is not the Orchestra worker concurrency queue.
Orchestra supervisors continue to own worker scheduling; they publish generic `.queued` liveness
and Nucleic-owned grouping facets into the §10 projection.

**Status (executed 2026-08-16).** Phase 6 landed across seven stage commits — `6bc364859` (A, pin
`committedButUnconfirmed`-as-moved *before* moving it), `d03c3282c` (B, node dispatch store,
importer and dual-write, inert), `110158eb1` (C, `HydrangeaDispatchDelegate`, `Profile`, and the
required-on-`.full` construction rule), `80cc86671` (D, injected dispatch store with verified
import), `ea8c29839` (E, the node dispatch surface and inbound seam), `1d173a3e3` (F, `Cast/`
bookkeeping to `HydrangeaContinuity`), `93013dbaa` (G, node-owned dispatch scheduling and
presence). Both halves promised above ship: the outbound placement API is
`HydrangeaNode.dispatch(chat:)` (`Dispatch/HydrangeaNodeDispatch.swift:144`, public, parking
durably when no candidate accepts), the inbound seam is the internal
`dispatch(chat:requestID:)` (`:222`), and the app supplies the rest through delegate callbacks.

Three owner decisions governed the execution:

- **The un-acked arm is retired from the *contract*, not from the wire** — a correction to the
  factual premise of the 2026-08-15 decision, approved before drafting. The decision as given
  asked the node to mint a local requestID for an inbound nil-requestID frame, invoke the same
  delegate, and send no reply, "preserving legacy wire behavior exactly." It does not: at HEAD the
  two branches of `ConnectionHandler.swift:569–578` are **two different product features that
  happen to share a frame**, and only one of them is dispatch.

  | | `requestID` present | `requestID` nil |
  |---|---|---|
  | Bridge method | `startChatAcknowledged(_:requestID:)` (`SyncHostBridge.swift:296`) | `startChat(_:)` (`SyncHostBridge.swift:59`) |
  | App conformance | `AppStore.startChatAcknowledged(_:requestID:)` (`AppStore.swift:19747`) | `AppStore.startChat(_:)` (`AppStore.swift:19684`) |
  | Delegate owner | `HydrangeaDispatchDelegate.runDispatchedChat` — **the Phase-6 seam** | `HydrangeaHostControlDelegate.startChat(_:)` (`HydrangeaHostDelegate.swift:145`, monorepo twin `:143`) |
  | Product feature | **mesh dispatch** | **phone / peer-Mac remote-control "start a chat here"** |
  | `MeshDispatchSettings.acceptsDispatch` gate | **yes** (`AppStore.swift:19754`) | **no** |
  | Idempotent per requestID | yes (`recentDispatches`, 600 s TTL) | no |
  | `recordFeedEvent(.dispatched)` | yes (`AppStore.swift:19782`) | no |
  | Unknown project | returns `WireChatStarted(error:)` | **throws** `WireError(.unknownSession)`, which `guardedCall` renders to the phone |
  | Reply frame | `.chatStarted` | none |

  Routing the nil arm into the dispatch delegate would newly subject **phone-initiated** chat
  starts to the "Accept Hydrangea-dispatched chats" toggle (`SettingsView.swift:3348`) — an
  authorization regression — swallow the unknown-project error the phone surfaces today, and emit
  spurious `.dispatched` feed events and idempotency-cache entries for starts that are not
  dispatches. So the branch structure stayed **byte-identical** and only
  `HydrangeaServerBridgeAdapter.startChatAcknowledged`
  (`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:422`, twin `:425`) was
  re-pointed, under `dispatchIsNodeOwned` with a compatibility-bridge fallback. The decision's
  *intent* is preserved intact and more cleanly: `runDispatchedChat(_:requestID:)` takes
  `requestID` as a **required, non-optional `String`** and **always returns a `WireChatStarted`**
  (`HydrangeaDispatchDelegate.swift:9–12`); there is **no minting**, because no frame can reach
  the delegate without a requestID; and `StartChatRequest.requestID` stays `String?` on the wire,
  so no fixture, ABI or negotiation change was needed. Genuinely old dispatching peers keep
  landing on `hostControl.startChat` — exactly today's behavior for them, absent reply frame
  included. The un-acked arm is retired from the **dispatch contract**; it stays on the **wire**
  until Phase 8 (§7.2).
- **`Profile` governs dispatch only.** `HydrangeaNode.Profile` (`.full` / `.phone` / `.headless`,
  `HydrangeaNodeConfiguration.swift:75`) rides `Configuration.profile` (`:90`, defaulting to
  `.full`, decode-defaulting to `.full` for configurations persisted before profiles existed,
  `:129`). `Delegates.dispatch` is declared **optional-typed but required at every construction
  site** (`:156`) — a `.full` node must supply a witness; `.phone` and `.headless` deliberately
  pass nil. The rule is a **construction error**, not a runtime degradation:
  `HydrangeaNode.validate(configuration:delegates:)` throws
  `ConfigurationError.dispatchDelegateRequired` (`:20`) when `profile == .full` and `dispatch == nil`
  (`HydrangeaNode.swift:132–135`), and the public initializer became `throws` to call it (`:120`). Validation is shared rather than duplicated: the app's dependency-injected route
  calls the same `validate` before using the non-throwing internal initializer, so making only the
  public initializer throw could not have validated production. **Profile governs dispatch and
  nothing else** — every other optional delegate keeps its existing fail-closed semantics (nil
  credentials still gossip tombstones, nil intelligence still returns an ID-preserving error, nil
  transfer payloads still advertise no capability), and even the dispatch surface itself retains a
  fail-closed store fallback (`UnavailableMeshDispatchStore`) because a non-`.full` profile may
  still call the public API.
- **The queue's durable home swaps to the node store, behind an importer and a dual-write
  window.** `FileMeshDispatchStore` (`HydrangeaContinuity/FileMeshDispatchStore.swift:45`) owns
  `<durabilityStoreRoot>/hydrangea/dispatch/queue.json` (`:66–68`) — one small JSON envelope
  (`version`, `records`, `deletionTombstones`, `pendingLegacyOperations`, format version 1,
  `:46–54`) replaced atomically on every mutation, which is what makes the store an
  insert/delete set that never updates in place. `MeshDispatchImporter` performs the §6.2 one-time
  import as a **copy, never a move**, idempotent under a marker
  (`HydrangeaImportMarkerStore`) and refusing to mark complete or serve on any row, count or
  byte-fingerprint mismatch (`MeshDispatchImporter.swift:66–74`, `:127`, `:215–220`).
  `DualWriteMeshDispatchStore` (`FileMeshDispatchStore.swift:331`) records the
  primary change and a durable pending legacy-mirror operation together, then clears the pending
  operation only after the GRDB write verifies — the §6.3 zero-data-loss guarantee for the
  rollback window — and `StartupGatedMeshDispatchStore` refuses to serve until the import has been
  verified. The whole chain is assembled once at `AppStore.swift:3129–3141` and reaches the node by
  **injection** through `HydrangeaDispatchDelegate.dispatchStore`, which is what finally killed the
  ambient downcast. The GRDB `mesh_dispatch` table (migration `v28-mesh-dispatch`,
  `GRDBMetadataStore.swift:282–298`) is **unchanged and still readable**, which is the rollback
  arm. *(Clarified 2026-08-18: the "Until selector retirement" bound that opened this sentence was
  wrong and has been removed. The dual-write and the GRDB table are Phase 7's **data**-rollback arm,
  a different mechanism from the selector's code-rollback arms; they survive selector retirement
  untouched — `DualWriteMeshDispatchStore` is still constructed at `AppStore.swift:2996`.)* See
  §6.2 and §6.3, and `docs/HYDRANGEA_QUEUE.md` §5 for the queue-side prose.

**Coverage note.** The app-side compatibility suites — `Tests/NucleicCoreTests/`
`MeshDispatchQueueTests.swift` and `MeshDispatchRebalanceTests.swift` — are **deliberately
retained**, not superseded, even though `HydrangeaNodeTests` now carries convergent twins of every
case. §9's rule is that the compatibility code and the test that pins it die in the same
changepoint: the app rebalancer and legacy drain remain reachable under `.legacy`/`.server`/
`.client`, so deleting their pins now would reopen exactly the coverage gap the phase was staged
to avoid. Retirement is selector-retirement work.

*(Closed 2026-08-18: the code and its pins died in the same changepoint, as the rule requires.
`MeshDispatchQueueTests.swift` was deleted whole alongside the app rebalancer and legacy drain in
`390872e3c`. Of this note's four pinned cases three went with their region —
`parksWhenNoRunnerAndClearsOnProjectDelete`, `neverLandsOnTheDispatchingDeviceItself` and
`MeshDispatchRebalanceTests.committedButUnconfirmedCountsAsMoved` — each carried forward by a
node-side successor that pins the same fact in both trees (`HydrangeaDispatchSeamTests`
`parksWhenNoRunnerAndClearsOnProjectDelete` and `neverLandsOnTheDispatchingDeviceItself`;
`HydrangeaRebalanceTests.committedButUnconfirmedIsMovedWithoutImmediateRetry`), so the coverage gap
the staging was designed to avoid never opened. `MeshDispatchRebalanceTests.swift` survives with the
two cases that pin app-side facts outliving the selector: node-candidate eligibility gates (`:26`)
and session-diagnostics sourcing (`:72`). The route-permutation vocabulary collapsed with it:
`AppStoreHydrangeaNodeLifecycleTests` went 28 → 19 cases — nine deletions of duplicated route
permutations in `390872e3c`, then fourteen renames off the route vocabulary in `05d509572`.)*

*(**Session mirror, out of scope and already home.** §5.5's Disambiguation paragraph says the
cloud-runner `HydrangeaSessionMirror` / `hydrangeaMirrors` concept "was untouched by this phase" of
Phase 5; the same is true of Phase 6, and it is worth stating positively so no later phase re-plans
a move that is already done. It sits at
`hydrangea/Sources/HydrangeaContinuity/HydrangeaSessionMirror.swift:16` exactly where §2.2's target
graph puts it, with a convergent monorepo twin under the gate; only its **fold**,
`refreshHydrangeaMirrors()` (`AppStore.swift:9893`), is still app-side, and it is a presence-fold,
not dispatch. Nothing in this phase touched either. It remains unrelated to §5.5's transcript
`HydrangeaMirror` despite the shared word.)*

*(**Diagnostics divergence, resolved.** `dispatchQueue()`, `removeQueuedDispatch(id:)` and
`sessionDiagnostics()` now exist on the `HydrangeaDiagnostics` actor. The viewer-facing
`AppStore` accessors remain as compatibility entry points, but all three route through that node
facade; queue reads and targeted removal still use the injected node-owned durable store. §3.5
records the as-built surface.)*

### 5.7 Lock wiring (SDK-internal end-to-end)

**Files/behavior:** the engine (`HydrangeaLockManager`/`Ledger`/`Fence`) is already in
`HydrangeaCore`; what moves is the authority wiring — answering peers' acquire/release/would-
block (`AppStore.swift:19018–19104`), remote-authority resolution
(`remoteLockAuthority`, `AppStore.swift:6921`), fence checks
(`hydrangeaLockFenceSatisfied`, `AppStore.swift:7003`), and ledger-advance broadcasting
(`AppStore.swift:16978–16989` — `onHeadAdvanced` `:16981`, `onLockLedgerAdvanced` `:16986`).
*(Citations re-anchored 2026-08-15 to the post-Phase-3 tree; the pre-implementation values were
`:17554–17601`, `:6194`, `:6246` and `:16046`. All four now name the retained
`.compatibilityService` implementations — see the end-state note below.)*
**Refactor.** All of it becomes node-internal message handling; the app's remaining surface is
read-only fold state for UI (`hydrangeaLockFold`) plus lifecycle hints (a session released its
worktree). Orchestra supervisor-held lock ownership (`AppStore.orchestraLockOwner(of:)`,
LOCKING.md §11) rides the typed `lockContexts()` snapshots of §3.3: the lock-context batch includes
the session→supervising-session ownership mapping, so node-internal arbitration resolves supervisor
ownership from data without calling back into the app (owner decision 2026-08-14).
**Status (executed 2026-08-14).** Phase 3 landed. Node-internal lock authority **rode the existing
`hydrangeaDurabilityRoute` selector** rather than introducing one: it activated under
`HydrangeaNodeRollout.replicationProducer` (`AppStore.swift:2994–2999` mapped that value to
`HydrangeaDurabilityRoute.node`), keyed off durability-store ownership, exactly as `hydrangeaHeads`
/ `hydrangeaManifestBlob` / `hydrangeaShardBlob` already branch in `HydrangeaServerBridgeAdapter`
(the lock trio branches beside them at
`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:170–194`). **No new rollout
value and no new feature flag** — `HYDRANGEA_SHARDING` §17.6 forbids putting lock correctness behind
a flag, and conditioning on store ownership is *coherence*, not preference: the lock ledger is a
stream in the durability store and §17.2 permits one writer per chain, so whoever owns the store
must be the one appending. A configuration where the app owns the store and the node appends is not
"the other setting", it is a dual-writer bug (owner decision 2026-08-14).
*(Corrected 2026-08-18 — past tense: `HydrangeaNodeRollout`, its `.replicationProducer` value and
`HydrangeaDurabilityRoute` were all deleted at retirement (§9.1), so nothing at
`AppStore.swift:2994–2999` maps anything today. Node-internal lock authority is now the only
authority, unconditionally. `HydrangeaServerBridgeAdapter` no longer branches on ownership at all:
the durability trio (`:166–174`) and the lock trio (`:180–194`) delegate straight to the node,
with `??` defaults that cover only a deallocated node and are fail-closed.)*

**Ships:** decision 16 done; **Nucleic after:** no lock protocol code. **COMPLETE 2026-08-18** —
the sentence no longer carries the qualifier *reachable on the default route*, because it is now
literally true. The app's lock answering stack (formerly `AppStore.swift:19018–19104`,
`remoteLockSessions`, and the `.compatibilityService` arms of `appendLockLedgerRecord` /
`remoteLockAuthority` / `hydrangeaLockFenceSatisfied`, installed by the route switch at
`AppStore.swift:6165–6195`) was retained byte-equivalent under `.legacy`/`.server`/`.client` as
the rollback path — the displaced-adapter pattern of checkpoint 2c — and was deleted together with
the selector at the scheduled retirement step, executed 2026-08-16 → 2026-08-18 (§9.1). The literal
"no lock protocol code" end state was therefore reached at selector retirement rather than at Phase
3 landing — and it is reached.

The proof is the union of three greps, each returning **no hits** when re-derived at HEAD
2026-08-18:

```text
rg -n 'HydrangeaDurabilityRoute|hydrangeaDurabilityRoute|compatibilityService' \
   Sources hydrangea/Sources
rg -n 'compatibilityHydrangeaService|startCompatibilityHydrangeaProducer|HydrangeaCompatibilityProductionGate' \
   Sources Tests
rg -n 'appendLockLedgerRecord|hydrangeaLockFenceSatisfied|remoteLockSessions' \
   Sources --glob '!Sources/NucleicCore/Node/**'
```

The Node exclusion on the third form is required, not a convenience: unscoped it matches the
node-owned implementations, which are the *point* of Phase 3 rather than a residue of the app
stack. Together the three cover the route type, the compatibility service and its production gate,
and the app-side authority/ledger/fence entry points — no app-side lock protocol code remains to
be reached, on any route, because there are no routes.

### 5.8 Persistence import (§6 in full)

The node takes ownership of its persistence subtree; the importer lifts the GRDB rows,
UserDefaults keys, pairing file and identity/relay secrets the SDK needs, with rollback-period
startup reconciliation (§6.2). Only after a separately approved downgrade floor may Nucleic's
GRDB/defaults/files and the legacy secret accounts stop acting as writable rollback media.

**Status (executed 2026-08-18).** Phase 7 landed across seven stage commits: `cab91cccf1` (7.1,
inert substrate and envelope-v1-compatible marker evolution), `7c8e484cd3` (7.2, strict legacy
adapters), `78938227af` (7.3, selector-less startup runtime and dispatch absorption), `54092db6cd`
(7.4, identity/pairing/relay import), `6bbfe76343` (7.5, attribution/mirror/tombstone/settings gates),
`44132c5421` (7.6, node-owned settings consumers), and **this landing commit** (7.7, the frozen-byte
upgrade→downgrade→upgrade gate and real-GRDB gate).

The as-built coordinator registers exactly eight frozen source IDs and accepts a complete runtime
only when each is `verified`; `unused`, missing and extra rows fail the acceptance evidence. The
gate is inside the node lifecycle rather than an app selector. Every startup freshly reads mutable
legacy state even when marker fingerprints match. Non-secret live mutations durably stage a full
document intent, write and verify the node primary first, write and verify the legacy rollback
medium second, then clear the journal and refresh the marker. If the second leg fails, the call is
not acknowledged; restart reads legacy first and either completes an observed intended write or
lets independently changed legacy state win. Secret rows never enter the journal and both secret
stores must freshly verify. This primary-first ordering is intentional as-built behavior, paired
with legacy-authoritative recovery; rollback is data-level reconciliation and dual-write, never a
resurrected code-path selector.

### 5.9 Cloud services

**Moves:** `cloud/nucleic-edge` (relay Worker), `cloud/nucleic-runner` (runner control plane),
and the runner-container recipes from `containers/nucleic-runner` (+ the runner bits of
`containers/nucleic-sandbox`). These are TypeScript/Wrangler projects and container builds, not
SwiftPM targets — they join the repo as `cloud/` and `containers/` siblings (§2.2).
**Refactor:** none functionally at move time; CI gains their test suites. They move because the
relay protocol and runner lifecycle co-evolve with the wire layer — one repo, one review.
**Nucleic after:** no cloud code; deploy tooling runs from the hydrangea repo.

> REVIEW: These services are already enabled subtree children (`nucleic-edge`,
> `nucleic-runner-control`, and `nucleic-sandbox`). Moving their files under the Hydrangea child
> is therefore a history/projection transition, not an ordinary file move. Phase 10 needs an
> explicit freeze/import/verification point, disabling or narrowing the old projection entries,
> and a decision for the mixed-purpose sandbox tree before either child becomes writable again.
> Resolved in direction by owner decision 2026-08-14: ownership transfers via an explicit
> freeze → import → verification transition that disables or narrows the three existing projection
> entries, preserving child history; the mixed-purpose sandbox split is specified at phase-10
> execution.

### 5.10 `hydrangead` (daemon)

**Files:** `Sources/nucleicd` (`Nucleicd.swift`, `ControlEndpoint.swift`) plus the shared
bring-up in `Sources/NucleicCore/NucleicHeadless.swift`, reborn as the `HydrangeaDaemon`
executable target (§2.1) linking `HydrangeaNode`. The runner personality (mesh `.cloud` kind,
credential vault — `RunnerCredentialVault.swift`, `RunnerPoolClient.swift` — pool heartbeats)
comes along. **Ships:** `hydrangead` binary replacing `nucleicd` in the runner container image;
**Nucleic after:** the monorepo no longer builds a headless host.

> REVIEW: `nucleicd` is not currently a thin mesh daemon: it instantiates the full `AppStore`
> and depends on agent backends, GRDB, worktrees and container orchestration. A
> `HydrangeaNode`-only executable cannot execute dispatched chats while agent execution remains
> a Nucleic non-goal. Before phase 11, choose a concrete boundary: ship a Nucleic runtime adapter
> with the daemon, define reverse RPC to a companion executor, or narrow `hydrangead`'s runner
> promise. Merely moving `Nucleicd.swift` cannot produce the stated binary.
> Resolved in direction by owner decision 2026-08-14: `hydrangead` pairs with a companion Nucleic
> executor over reverse RPC for dispatched-chat execution; agent backends stay app-side, and
> `nucleic-hostd` remains a monorepo executable linking the SDK. The RPC contract is phase-11 work.
> Superseded by owner decision 2026-10-08: there is no companion executor. The SDK gains an
> agent-runtime port with the backends as plugins, so `hydrangead` runs agents with no Nucleic
> process ([HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md) A1–A3, D1).

### 5.11 iOS (phone profile)

No new subsystem moves — the phone consumes the same SDK with `profile: .phone` (§3.2):
replication and lock authority inert, dispatch/observation/mirror-reading active (decision 12).
The work is auditing `HydrangeaMesh` for Darwin-mobile conditionals (background sockets, no
listener duty) and shipping the package into the iOS app in place of its hand-rolled client
copies. **Ships:** one wire implementation on every device.

### 5.12 Windows / `HydrangeaProtocolC`

**Files:** `Sources/NucleicProtocolC` (the C ABI shim that imports both `NucleicProtocol` and
`NucleicRemoteProjection`, and that the Windows host P/Invokes) moves and renames per §2.1;
exported symbol names are ABI-frozen. The `windows/`
app (its own child repo, `nucleic-windows`) repoints its build at this package.
**Ships:** protocol changes land once, here, for every platform including Windows.

> REVIEW: The end-state target graph omits this real dependency. Either move/refactor the
> required `NucleicRemoteProjection` surface into Hydrangea before phase 13, or reduce the C shim
> to protocol-only functions and leave the projection exports elsewhere; it cannot currently be
> represented as `HydrangeaProtocolC` → `HydrangeaProtocol` alone.
> Resolved in direction by owner decision 2026-08-14: the required `NucleicRemoteProjection` surface
> moves into hydrangea before phase 13, rather than slimming `HydrangeaProtocolC` to protocol-only
> exports.

**As-built (pre-Phase-13 positioning, 2026-08-24).** The move landed as a copy under §5's standing
exception, not a move-and-delete: hydrangea gained `HydrangeaRemoteProjection` (all five sources and
all three test suites of the monorepo target — the literal required surface is only
`TranscriptProjectionABI`, but its compile closure pulls in the projector and the remaining two
files are the same pure Foundation+protocol kind, so target identity stayed 1:1 rather than
inventing a partial-target carve-out), the monorepo `NucleicRemoteProjection` target stayed live and
unchanged, `NucleicProtocolC` was not touched, and no consumer repointed imports; Phase 13 remains
gated on Phase 8. The pair is unusual twice over: the monorepo side is the iOS app's
`Views/Transcript` directory (compiled by both the Xcode app and a path-based SwiftPM target with an
explicit `sources:` allowlist — the convergence mapping names the ten sibling SwiftUI cards as
ignores, a list that must stay identical to `Package.swift`'s `exclude:` list), and §8.2's authority
now covers files the iOS app compiles: a transcript-projection fix lands in hydrangea first. All
eight files are Foundation+protocol only, so the Linux suite absorbed the tests unchanged; the
copies differ from their origins by import lines alone, keeping the pair at zero
`PINNED_FILE_DIFFERENCES` (their doc comments retain monorepo names as provenance text). The gate
grew 278 → 286 mapped pairs across 17 groups. Disposition at the flip: this pair survives §8.3 (the
monorepo copy is live iOS app source using the module's internal types) and is deleted at Phase 12,
when the iOS app consumes the package and the moved types go public.

## 6. Persistence design

### 6.1 Node-owned store

`HydrangeaNode.Configuration.durabilityStoreRoot` is the canonical root name. It is the store
directory itself, not Application Support and not a new sibling — `<Application Support>/carbon`
for every install to date, and for all of them until §7.1.2's flip is activated. The node adopts
the old durability bytes in place and adds its documents below one nested `hydrangea/` subtree:

```
<support>/carbon/                         # durabilityStoreRoot, resolved per §7.1.2
  hydrangea/
    identity/paired-devices.json
    credentials/tombstones.json
    dispatch/queue.json
    mirror/session-attribution.json
    mirror/session-mirrors.json
    settings/settings.json
    settings/import-markers.json
    settings/rollback-journal.json        # full non-secret intents only
```

Identity and relay credential bytes remain in the injected platform secret store; the tree carries
only their digests/counts in import markers. Because every new node document is inside the frozen
`carbon/` root, Phase 9's `carbon/` → `hydrangea/store/` work covers the entire durability root,
not only shard storage. §7.1.2 resolves it without relocating anything: the *relative* layout above
is identical under either root, so `HydrangeaPersistencePaths` never learns which one it was handed
and an existing install simply keeps the one it has. Introducing `dataDirectory` again, nesting
`carbon/carbon`, or creating a sibling `<support>/hydrangea` tree that is not the resolved store
root is still a layout regression.

Format: the SDK stays dependency-light and cross-platform, so node metadata uses the same
patterns the package already proves — small JSON/CBOR documents written atomically (the
`FilePairedDeviceStore` pattern) and append-only logs where ordering matters (the lock-ledger
pattern). No database dependency; if query pressure ever demands one, that is a contained swap
behind the existing persistence protocols (`MeshDispatchPersisting`,
`Sources/HydrangeaContinuity/MeshDispatchQueue.swift:35`).

### 6.2 One-time import

What currently lives outside the node's reach, and where it goes at the first `start()` of an
SDK-backed build:

| Source (today) | Content | Destination |
| --- | --- | --- |
| GRDB `mesh_dispatch` table (`Sources/NucleicCore/Persistence/GRDBMetadataStore.swift:288`) | parked dispatch records | `hydrangea/dispatch/queue.json` |
| GRDB `session.covalence_origin_device_id` column (renamed from `carbon_origin_device_id` in schema v30, `GRDBMetadataStore.swift:301–312`) | presence-bearing per-session origin attribution | `hydrangea/mirror/session-attribution.json` |
| UserDefaults `nucleic.covalenceSessionMirror` | session-mirror state | `hydrangea/mirror/session-mirrors.json` |
| UserDefaults `nucleic.carbon.storageMode`, `.diskCapGiB`, `.snapshotSeconds`, `.relayAllowed`, `.paranoidMode` (`HydrangeaStoreViewerWindow.swift:51–71`) | storage policy, cap, cadence, relay and paranoid settings | `hydrangea/settings/settings.json` |
| UserDefaults `nucleic.credentialTombstones` (`CredentialTombstoneStore.swift:15`) | mesh credential-revocation memory | `hydrangea/credentials/tombstones.json` |
| `paired-devices.json` (`AppStore.swift:14885–14887`) | paired-device pins and revocations | `hydrangea/identity/paired-devices.json` |
| secret-store account `com.nucleic.host.identity` with `service: nil` (`HostIdentityStore.swift:9–19`) | long-term Noise device identity | node identity store, copied byte-for-byte |
| secret-store account `com.nucleic.host.relay-credential` (`PushRelayClient.swift:75`) | relay enrollment credential | node transport state, copied byte-for-byte |
| secret-store account `com.nucleic.host.runner-pool-credential` (`RunnerPoolClient.swift:341`) | runner-pool membership and endpoint | **Deferred explicitly to §5.10 / Phase 11**; app-owned and byte-unchanged in Phase 7, with no Phase-7 source ID or marker |

Import rules: **copy, never move** — sources are left intact; **idempotent** — a versioned marker
in `hydrangea/settings/` records the imported schema and per-source fingerprint; **verified** —
the importer counts rows/keys in and records out, and refuses to mark complete on mismatch. The
marker envelope stays at version 1. Every marker retains the Phase-6 fields `source: String`,
`version: Int`, `fingerprint: String`, `recordCount: Int`, and `completedAt: Date`; Phase 7 adds
optional `destinationFingerprint` and `byteCount`. Thus Phase-6 bytes decode under Phase 7, and a
Phase-6 store can load and write the complete eight-marker Phase-7 envelope (unknown fields are
discarded); the following upgrade performs full verification again. Both single-item secret rows
always use `recordCount: 1`. Corrupt or unsupported marker envelopes claim no completion, but the
next verified import atomically repairs them to envelope v1.

The eight source IDs are `grdb.mesh_dispatch.v28`,
`grdb.session.covalence_origin_device_id.v30`,
`userdefaults.nucleic.covalenceSessionMirror.v1`,
`userdefaults.nucleic.carbon.settings.v1`,
`userdefaults.nucleic.credentialTombstones.v1`, `file.paired-devices.v1`,
`secret.com.nucleic.host.identity.v1`, and
`secret.com.nucleic.host.relay-credential.v1`. The GRDB origin column has one structural writer:
ordinary `SessionRow` persistence omits it, while column-only attribution SQL and the two transfer
activation transactions are the intentional writers. The five settings keys are now read through
the verified node snapshot and changed through `HydrangeaNode.applySettings`; their frozen defaults
keys remain rollback ABI, not application read authorities.

During rollback support it is not a one-shot no-op: every startup reconciles each mutable legacy
source before the node begins serving, treating that source as authoritative because a
downgraded build may have changed or deleted records without touching the node store. Once the
downgrade floor ends, unchanged fingerprints make this a no-op and the legacy readers may be
retired by a separately reviewed migration.

### 6.3 Zero-data-loss guarantee (decision 18)

- The shard store, manifests, snapshots (git refs), lock ledger, and escrowed keys are never
  rewritten by this migration at all — adoption in place, byte-identical, spellings frozen
  until §7.
- Because import copies rather than moves, downgrading to a pre-SDK build finds every source and
  every acknowledged Phase-7 mutation in its old location.
- The one genuine window: state *written after* import (a new parked dispatch, a mirror
  update, origin attribution, pairing, identity reset, or setting change) would be invisible to
  a downgraded build. For the rollback-support window, the node **dual-writes every mutable
  imported source** through to its legacy GRDB / defaults / file / secret-store location. For
  non-secrets the full intended document is journaled, the node primary is written and verified,
  the legacy rollback medium is written and verified second, and only then are the intent and
  marker finalized. A failure is not acknowledged; startup reads mutable legacy first and lets an
  independently changed downgraded representation win. Secret writes verify both stores without
  ever journaling secret bytes. Nucleic retains the legacy table and columns for that entire
  window. The write-through is dropped only after the declared downgrade floor, never merely
  because one release elapsed. (Same philosophy as §7's dual-write, applied to local state.)
- Acceptance gate for the phase: an upgrade→downgrade→upgrade round-trip on a seeded install
  loses nothing, exercised by the package/root `HydrangeaPersistenceUpgradeRoundTripTests` against
  a fixture data directory, two independent test secret stores, and the actual complete eight-row
  marker file emitted after Upgrade 1. A Phase-6-shaped store with its old sticky-load-failure
  write path must look up all eight rows and successfully rewrite that file; Phase 7 then reopens
  the stripped envelope and fully verifies Upgrade 2. Darwin's
  `HydrangeaPersistenceGRDBRoundTripTests` runs both GRDB legs against a reopened real database.
  Both upgrade legs compare the imported host-key raw bytes and public-key fingerprint with the
  current legacy source and require zero generator calls. Generating a replacement silently
  unpairs every device.
- Rollback is selector-less. The acceptance instrumentation enumerates the exact eight IDs and
  requires every one `verified` — no `unused`, missing or extra source — before consumers are
  admitted. The Phase-11 runner credential and unrelated `carbon/` bytes are hash/byte sentinels
  and must remain unchanged across the round trip.

## 7. ABI rename-with-migration design

Decision 19: the historical `carbon`/`covalence` spellings are renamed **at repo cutover, with
an automated migration** — and stay byte-frozen until that migration ships. This section designs
that migration. Inventory is the README compatibility table plus
`docs/BRANDING_LAYERS_PLAN.md` (whose GRDB v30 column rename and `covalenceOriginDeviceID`
dual-emit/fallback-decode are the working precedent, BRANDING_LAYERS_PLAN.md:29–33).

### 7.1 Inventory and per-item strategy

| Frozen spelling | New spelling (proposed) | Mechanism |
| --- | --- | --- |
| `nucleic.carbon.enc.v1` / `nucleic.carbon.siv.v1` HKDF info strings | `nucleic.hydrangea.enc.v2` / `.siv.v2` | **Never re-derive for old data.** The authenticated, cleartext sealed-blob version envelope is the prerequisite, and now exists (§7.1.1; legacy unprefixed bytes mean v1): the HKDF schedule is dispatched from that outer version before decrypting. Existing shards stay byte-identical and v1 forever. No mass re-encryption, ever. |
| `nucleic.carbon.projectKey` Keychain service | `nucleic.hydrangea.projectKey` | Enumerate and copy-not-move every project item, then verify byte equality. New reads try new then old and new writes dual-write for the rollback-support window; old items are not time-based garbage collection candidates. |
| `refs/nucleic/carbon/<sessionID>/{wt,idx}` git refs | `refs/nucleic/hydrangea/…` | These live in **users' own repos**, so migration is lazy and per-repo: all updates **and deletions** maintain both refs indefinitely; readers try new then old permanently. This avoids both an unreachable ancient repo and a deleted snapshot being resurrected through a stale fallback ref. |
| `nucleic-carbon-index` scratch index | `nucleic-hydrangea-index` | Ephemeral scratch state — new name on next snapshot; old file ignored and cleaned. Lowest risk. |
| `carbon/` store directory (resolved at `AppStore.swift:3294–3300`) | `hydrangea/store/` (§6.1) | **Never renamed in place.** Existing installs keep `carbon/` forever; only installs with no store yet start at the new path, chosen at launch by `HydrangeaStoreLocation` from what is on disk (§7.1.2). No bytes move, so there is no window in which a rollback finds half a store. |
| `canServeCarbon` / `canMirrorCarbon` capability keys | `canServeHydrangea` / `canMirrorHydrangea` | Additive: read either indefinitely; advertise legacy keys to v1 peers and both keys to v2 peers. |
| `carbon*` wire discriminator family (`fetchCarbonHeads`, `carbonShardData`, `carbonLockAcquire`, …) | `hydrangea*` | Full version negotiation, below. |
| `covalenceOriginDeviceID` (legacy decode `carbonOriginDeviceID`) | `hydrangeaOriginDeviceID` | Repeat the v30 precedent: emit all three keys during rollback support; decode new, then `covalence`, then `carbon` indefinitely. |
| `nucleic.covalenceSessionMirror`; `nucleic.carbon.storageMode`, `.diskCapGiB`, `.snapshotSeconds`, `.relayAllowed`, `.paranoidMode` | node-store settings (§6.2) | Subsumed by the §6 import and dual-write — by cutover these are node-owned, while the defaults keys remain rollback/import sources. |
| GRDB `covalence_origin_device_id` column | *(no rename)* | Also subsumed by §6.2: after import the column is a frozen legacy source in the app's database, not live Hydrangea state. |

The README compatibility table is a summary, not a complete inventory, though it no longer omits
the five `nucleic.carbon.*` settings keys or the `carbon/` directory. This expanded table,
the exact discriminator list below, `docs/BRANDING_LAYERS_PLAN.md`, and the v1 corpus together
form the cutover checklist. The `carbon*` family means every current value: `fetchCarbonHeads`,
`fetchCarbonManifests`, `fetchCarbonShards`, `carbonFetch`, `carbonHeads`, `carbonHead`,
`carbonBlob`, `carbonUnavailable`, `carbonAck`, `carbonLock`, `carbonShardAck`,
`carbonLockAcquire`, `carbonLockRelease`, `carbonHeadAdvanced`,
`carbonManifestData`, `carbonManifestUnavailable`, `carbonShardData`,
`carbonShardUnavailable`, `carbonLockDecision`, and `carbonLockLedgerAdvanced`.

> REVIEW: The current ciphertext is raw `nonce || ciphertext || tag`; `HydrangeaManifest.v` is
> inside that ciphertext, and `HydrangeaShardStore.manifest()` constructs the v1 crypto before
> opening it. Therefore “dispatch on the recorded version” is impossible until the outer marker
> above exists. More importantly, an old binary cannot decrypt a newly produced v2 blob. If old
> peers must remain fully readable, the HKDF literals cannot change; otherwise v2 sealing needs
> a separately negotiated crypto capability/fleet floor and an explicit statement that v1 peers
> cannot consume new v2 state. Wire-discriminator negotiation alone does not solve this.
> Resolved in direction by owner decision 2026-08-14: old peers are not guaranteed permanent
> readability — v2 sealing ships behind a separately negotiated crypto capability/fleet floor, with
> the cleartext outer version marker as a prerequisite; once the floor rises, v1-only peers cannot
> consume new v2 state. The marker/floor design itself remains phase-9 work — designed and
> implemented 2026-08-22, §7.1.1.

> REVIEW: The `carbon/` directory rename is also unresolved. An atomic rename removes the path an
> old build opens, while a compatibility symlink is not a Windows design and one-release support
> contradicts the rollback requirement. Phase 9 must specify a tested cross-platform alias or a
> copy/verified-dual-write scheme before activating this rename; until then, retain `carbon/` as
> the physical store name.
> Resolved by owner decision 2026-08-22: neither, because neither is needed once the directory is
> not renamed at all. Existing installs keep `carbon/` permanently and only new installs use the
> new path, so nothing is aliased, copied or dual-written and the rollback requirement is met by
> the bytes never having moved. §7.1.2; implemented and tested behind an inactive flag, so the
> REVIEW's "tested before activating" bar is met ahead of activation rather than at it.

#### 7.1.1 Sealed-blob version envelope and crypto floor

`HydrangeaCrypto` (`Sources/HydrangeaCore/HydrangeaCrypto.swift`) gains a cleartext, authenticated
eight-byte header. v1 is *defined as unenveloped*, so nothing on disk changes:

```
header  = "HYDRA!" ‖ version(1) ‖ 0x00           // 8 bytes, cleartext, authenticated
nonce   = HMAC-SHA256(K_siv, header ‖ plaintext)[0..<12]
sealed  = AES-256-GCM.seal(plaintext, key: K_enc, nonce: nonce, authenticating: header)
blob    = header ‖ nonce ‖ ciphertext ‖ tag
```

Four properties carry the design:

- **The header is associated data.** Flipping the version byte fails the GCM tag rather than
  silently selecting a different key schedule; there is no version-confusion attack surface.
- **The header is also folded into the nonce PRF**, so determinism (§4.2) holds *per version* and
  the same plaintext under two versions cannot land on one nonce even though the keys differ.
- **`blobID` is unchanged** — SHA-256 over the whole stored blob, header included. Content
  addressing, verify-on-read and quarantine stay entirely version-unaware.
- **An unknown version throws `unsupportedBlobVersion`, not `integrityFailure`.** That is exactly
  what a peer below the floor sees, and conflating it with corruption would make a too-old reader
  quarantine intact blobs and stop claiming them on the mesh.

The v2 schedule is what finally lets the frozen `nucleic.carbon.enc.v1` / `.siv.v1` info strings be
respelled `nucleic.hydrangea.enc.v2` / `.siv.v2`: both schedules are derived up front, and a v1
blob keeps deriving v1 subkeys forever. No shard is ever re-encrypted.

**Reading ships before writing, and must.** An already-shipped binary cannot be taught the envelope
retroactively, so the reader has to be in the field *first* — that is the entire mechanism by which
the floor can ever be allowed to rise, not a rollout convenience. `HydrangeaCryptoFloor.raised` is
`false` today and nothing in the store writes v2; a raise requires **both** that every paired device
has been seen advertising the additive `canOpenSealedV2` capability *and* a deliberate owner action,
because the first condition speaks only for devices seen recently and a Mac shut in a drawer for a
month is precisely the peer this protects. The raise is irreversible in effect: the store is
write-once, so the moment one v2 blob exists, a peer that cannot open it has a permanent hole in
that project's state with no re-seal to undo it.

Accepted ambiguity: a v1 blob begins with an HMAC-derived nonce and could in principle start with
the magic. Misparsing needs all six magic bytes, a recognized version byte and a zero reserved
byte — ~2^-56 — and the consequence is a failed tag, which `HydrangeaShardStore` already treats as
a corrupt holder copy and quarantines. It cannot produce wrong plaintext.

#### 7.1.2 Store directory: resolve, never rename

The store root is the one inventory item where every migration mechanism in this section fails.
An atomic rename removes the path an installed build opens. A symlink is not a Windows design.
Copy-then-dual-write is defensible for a settings file and indefensible here: this tree holds shard
blobs under a user-set `diskCapGiB`, so the copy can be tens of gigabytes and the dual-write window
doubles a budget the user chose.

So the store is not migrated. `HydrangeaStoreLocation`
(`Sources/HydrangeaNode/Persistence/HydrangeaStoreLocation.swift`) resolves the root at launch:

```
<Application Support>/carbon/             # every install that predates the flip — kept forever
<Application Support>/hydrangea/store/    # installs created after it
```

Resolution is a pure function of the disk, so it is stable across launches with no sidecar marker
to keep in sync: prefer the new root if it holds state, else the legacy root if it does, else the
new root (a fresh install). "Holds state" means a project directory (`<root>/<projectUUID>/`) or
the node-document subtree (`<root>/hydrangea/`) — *not* mere existence, since an empty `carbon/` is
what a build creates on first launch and counting it would pin every fresh install to the legacy
path forever. Both roots populated can only mean a new-path install that an older build was rolled
back onto; the new root wins, since the asking build owns the longer history, and the abandoned
store is surfaced as a diagnostic rather than deleted or merged.

The layout *below* the root is identical in both, including the nested `hydrangea/` document
subtree — the doubled name at the new path is the price of the two roots being freely
interchangeable, which keeps `HydrangeaPersistencePaths` a pure function of the root and makes a
store relocatable by plain directory copy.

**The cost, stated plainly:** an old build launched against a *new-path* install finds no store and
starts empty. Accepted, because it applies only to installs created after the flip — which by
definition have no pre-flip history to lose — whereas moving existing stores would put every
long-lived install at risk to spare the new ones. The store is replicated, so such a device
re-syncs from the mesh rather than losing state.

`newInstallPathActivated` is `false` until the flip (§7.4 step 5). With it down the resolver
returns the `carbon/` path unconditionally, so this is behavior-neutral in the field while both
modes are proven by tests.

### 7.2 Wire version negotiation

`SyncProtocol.version` (carried in `HandshakePreamble`, `Hello`, and `Welcome` —
`Sources/NucleicProtocol/Sync/Handshake.swift:17` and `Sync/WireMessages.swift:44,412`) bumps to
**2**, meaning "speaks `hydrangea*` discriminators." Before that bump, the host's strict
equality checks in `Sources/NucleicCore/Sync/ConnectionHandler.swift:209–210,256–257` must become
supported-version negotiation: a v2 host accepts 1 and 2, while a v2 client that the old host
rejects reconnects with v1. The selected version is fixed before application messages flow.

The unified-projection additions in §10 are **additive capability changes, not a third dialect**.
New optional fields use `decodeIfPresent`/`encodeIfPresent`; new message tags are sent only after
their capability is observed. The `.queued` value is the exception because the deployed enum
decoder is strict: a publisher down-converts it to `.running` unless the connection's
`Hello.clientCaps.canServeUnifiedProjection` is true. The same semantic bit appears in `Hello`
and `Welcome`, following the asymmetric fleet-advertisement precedent at
`Sources/NucleicProtocol/Sync/WireMessages.swift:307–333`.

**Amendment (2026-08-22): the old host's rejection is not observable, so the redial cannot key
off it.** This paragraph originally said the client "receives the old host's v2 rejection." It
does not. The deployed host throws `WireError(code: .protocolVersion)` from inside its own
`handshake()`, *before* the Noise session exists — so `run()`'s `sendIfPossible(.error(error))`
has nothing to seal the frame with, sends nothing, and closes. All the dialing side ever sees is
the channel finishing mid-handshake, which its Noise loop surfaces as a locally synthesized
`WireError(code: .unauthorized, message: "handshake closed")`. There is no decodable
`.protocolVersion` frame anywhere in the fleet this step exists to interoperate with.

The implemented trigger is therefore *stage-based*: `SyncClient.shouldRetryAtLegacyVersion()` is
set when the connection dies before a secure session was established while the client was
offering better than v1 (an explicit `.protocolVersion` error also sets it, for a host new enough
to seal one). The dialer — `PeerClient`, on both the pairing and the IK-reconnect leg, since
`SyncClient` receives its channel by injection and cannot redial itself — then dials that same
endpoint once more at `SyncProtocol.legacyVersion`. This is deliberately broader than a version
check: an unknown-device or revoked-pin rejection dies in the same stage and is indistinguishable
from a version rejection, so those endpoints pay one extra dial. They were already failing, and
the existing reconnect backoff bounds the cost. It is dormant until step 3 raises
`PeerClient.Config.outboundProtocolVersion` above v1, which is the fleet gate's knob. This supersedes the version-stays-1 claims recorded elsewhere, each of which now
carries a pointer back here: `docs/MESH_TRANSFER.md`'s locked invariant 2,
`docs/HYDRANGEA_QUEUE.md`'s status blockquote, `docs/BRANDING_LAYERS_PLAN.md`'s wire-Codable-key
step, and `docs/SYNC_PROTOCOL.md` §9's strict-mismatch rule. Per connection, after hello exchange:

- **Encode:** to a v1 peer, emit `carbon*` spellings; to a v2 peer, emit `hydrangea*`. (The
  envelope encoder takes the negotiated dialect — one table, two spellings.)
- **Decode:** accept both dialects unconditionally, regardless of negotiated version,
  indefinitely.

The sub-protocol versions (`TranscriptSyncMessages.swift:19`, `TransferMessages.swift:17`)
follow the same pattern if their payloads carry renamed keys; field-additive changes stay
version-1 per the v30 precedent.

**Handoff from Phase 6 — two decisions this bump inherits (recorded 2026-08-16).** Phase 6 retired
the un-acked chat-start arm from the *dispatch contract* but deliberately left it on the wire
(§5.6), which parks two questions on the v2 bump because both are wire-breaking and this is the
one place a wire break is already being paid for:

- **(a) Make `StartChatRequest.requestID` required.** It is `String?` today only because v1 peers
  may omit it. Once v2 is the floor for dispatching peers, the field can become a non-optional
  `String` — the delegate contract already treats it as one — and the `if let requestID` at
  `ConnectionHandler.swift:571` collapses. Decoding a v1 frame keeps needing the optional, so the
  concrete change is a v2-dialect required field with the v1 decode path supplying the absence,
  not a blanket type flip. Doing this earlier than the bump would break v1 dispatchers; doing it
  later means a second wire break for one field.
- **(b) Decide whether remote-control start keeps sharing the frame.** The nil-requestID branch is
  the phone's "start a chat here" feature, not dispatch — a different bridge method, a different
  delegate, a different authorization gate, and no reply frame (see §5.6's comparison table). If
  (a) lands, the two features can no longer be distinguished by the presence of a field, so the
  branch needs its own verb (`startChatDirect`, replying with a real result the phone can render
  instead of today's silent `guardedCall`) or an explicit mode discriminator on the shared frame.
  Deciding (a) without (b) would silently route phone starts into the dispatch path and reopen
  exactly the authorization regression §5.6 rejected, so **they must be decided together.**

**Resolution (owner decision, 2026-08-22): required id + a dedicated verb — (a) and (b) both
taken.** The pair was decided together, as §5.6 required, and is implemented.

- **(a) is dialect-scoped, and lives on the *encode* side.** `StartChatRequest.requestID` keeps its
  `String?` type — a v1 peer's id-less frame must still decode, and the field keeps its shape for
  the monorepo twins — but the v2 encoder refuses to emit `startChat` without one
  (`requireStartChatRequestID`, `MessageEnvelope.swift`, throwing `EncodingError.invalidValue`).
  Encode is where the dialect is known: `Encoder.hydrangeaWireDialect` is already plumbed, and
  there is no decoder-side dialect at all. `ConnectionHandler` re-checks on receipt and answers a
  v2 id-less `startChat` with `WireError(.malformed)` — defense in depth against a peer that does
  not enforce its own encoder, not a path our client can take (an encode throw inside
  `SyncClient.send` is a silent drop, so the frame never leaves).
- **(b) is a dedicated verb, `ClientMsg.startChatDirect`.** Remote control gets its own tag rather
  than a mode discriminator, so the two features stop being told apart by the absence of a field.
  It is answered with the existing `HostMsg.chatStarted(WireChatStarted)` — no new host case, one
  new client case in the ABI corpus — carrying the created `sessionID` or a human-readable failure,
  which is the "real result the phone can render" this decision asked for, in place of the silent
  `guardedCall`. It runs the **control** path (`SyncHostBridge.startChatDirect(_:requestID:)`,
  defaulted to `startChat` with its throw mapped into the outcome), so no dispatch-accept gate, no
  idempotency ledger, and no `.dispatched` feed event — the authorization regression §5.6 rejected
  cannot reappear. `AppStore` overrides the default to return the real session id, via a shared
  `remoteStartChat` helper that both verbs run.
- **The verb is additive and capability-gated, not dialect-gated.** `WireCapabilities
  .canStartChatDirect` (omitted ⇒ false) is what a client checks before sending; an older host
  throws on the unknown tag, exactly as `canRouteIntelligence` is gated. So the rendered outcome
  ships *before* the Phase 8 cutover and does not wait on it: iOS `RemoteStore.startChat(in:)`
  sends the direct verb to the owning connection when it advertises the flag and correlates the
  reply through the same `chatStartedWaiters` mesh dispatch uses, falling back to the legacy frame
  otherwise.
- **The nil arm does not collapse — it becomes v1-only.** §7.2(a) as originally written expected
  `if let requestID` at `ConnectionHandler.swift:571` to disappear. It cannot: v1 peers keep
  sending id-less `startChat`, and that is still their remote-control start. The branch therefore
  became three-way — acknowledged dispatch, the **v1-only** legacy remote start, and a v2
  malformed-frame rejection — so the structure at `ConnectionHandler.swift:569–578` is no longer
  byte-identical to Phase 6. Its acknowledged arm is unchanged and still node-re-pointed.

What remains wire-breaking and unshipped is only the *emit* flip: until step 3 raises
`PeerClient.Config.outboundProtocolVersion`, production connections negotiate v1, where an id-less
`startChat` still encodes and still starts a chat.

### 7.3 Fixture corpus v2

`fixtures/protocol-abi/v2` is generated for the `hydrangea*` dialect. **The 234-file v1 corpus is
retained, byte-frozen, and still enforced** — it now pins the legacy-decode (and
legacy-encode-to-v1-peer) path, which is exactly the path a regression would split the mesh
through. Under this design v1 decode is permanent, so v1 fixtures are permanent too.

§10 follows the same fixture discipline in both convergent trees. Nil `SessionSummary`,
`WireProject`, `MeshPeer` and `SessionSnapshot` additions leave all existing v1 fixture bytes
unchanged. `appRequest` and `appEvent` add one `.json` and one `.cbor.hex` fixture per message per dialect per
tree (16 new files total); each additional message case follows the same four-files-per-corpus,
eight-files-across-twins rule. Capability keys encode unconditionally, so the v1 and v2 `welcome`
fixtures in both corpora change — 8 files. The mirrored client capability changes **4** `hello`
files, not 8: the v1 `hello` representative pins `clientCaps == nil` and only the v2 one constructs
`WireClientCapabilities` (`Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:248`), and that
nil pin is retained. A v1 hello *with* client capabilities is a round-trip vector in
`ProtocolProjectionVectorTests`, not a discriminator fixture. No existing non-handshake fixture is
regenerated merely to reorder keys.

### 7.4 Ordering relative to the repo flip

1. **Pre-cutover (any time):** ship accept/decode-both, v2→v1 reconnect, v2 fixtures, cleartext
   crypto-version parsing, and dormant dual-read/dual-write code to the fleet, still emitting
   and writing v1. This is compatibility machinery, not the rename itself.
2. **Cutover gate:** prove every release channel that may participate can decode both dialects;
   require all eight §6 source IDs verified; pass the frozen envelope-v1 Phase-6-write/Phase-7-read
   gate and upgrade→downgrade→upgrade for files, real GRDB, UserDefaults and secret-store data,
   including host-key fingerprint preservation on both upgrade legs.
   - *Eight §6 sources* — **verified 2026-10-09:** every round-trip suite asserts exactly the eight
     frozen IDs `verified` (no `unused`/missing/extra), and `HydrangeaPersistenceGateSourceFailureTests`
     proves per source that one unverifiable source keeps `serverPrerequisites` closed with zero
     host-key generation, then a retry verifies all eight (Linux SDK + Darwin twins green).
   - *Envelope-v1 Phase-6-write/Phase-7-read gate* — **verified 2026-10-09; the one gap found is fixed 2026-10-09:**
     all eight rows are checked field for field and six corrupt/unsupported envelopes are repaired by
     the next verified import (`HydrangeaPersistenceGateEnvelopeV1Tests`). The gap was that with the
     marker file lost *and* a downgrade having deleted a parked dispatch, `MeshDispatchImporter`'s
     first-import path could not converge and the node failed closed. **Fixed 2026-10-09:** with no
     readable marker the first-import path now reconciles legacy-authoritatively (§6.2), removing
     node-only rows before the exact check and repairing the envelope;
     `lostEnvelopeAfterDowngradeDeletionConverges` now asserts for real (no `withKnownIssue`).
   - *Upgrade→downgrade→upgrade* — **verified 2026-10-09:** Linux over real `UserDefaults`, real files
     and the 0600 file secret store (`HydrangeaPersistenceGateRealMediaRoundTripTests`, three upgrade
     legs, downgrade played by the old binary's own stores); Darwin over a reopened real GRDB database
     with in-memory, independent real-Keychain and aliased real-Keychain secret media
     (`HydrangeaPersistenceGRDBRoundTripTests`).
   - *Host-key fingerprints* — **verified 2026-10-09:** on every upgrade leg of both suites the imported
     bytes equal the current legacy source, the fingerprint is preserved, generator calls are zero, and
     the runner-pool credential and unrelated `carbon/` bytes are unchanged.
   - *Settle the §7.2 requestID/start-verb pair* — **settled (verified 2026-10-08):** the owner
     decision recorded in §7.2's resolution block is final and implemented. The v2 encoder rejects
     `startChat` and `startChatDirect` without a request ID (`requireStartChatRequestID`,
     `MessageEnvelope.swift:823,828,1315`), `ClientMsg.startChatDirect` carries remote-control
     starts and is answered by `HostMsg.chatStarted`, and both verbs and the reply have fixtures in
     both dialects' corpora. Nothing in §7.2 remains open.
   - *Finalize fixture corpus v2* — **finalized (2026-10-08):** `v2` is frozen under v1's rules
     at 264 files (76 client + 56 host pairs, one per `ClientMsg`/`HostMsg` discriminator;
     `HostMsg.unknown` excluded), byte-identical between `fixtures/protocol-abi/v2` and
     `hydrangea/fixtures/protocol-abi/v2`. `ProtocolABIFixtureTests` (both trees) additionally
     pins the tree shape and the total, and `fixtures/protocol-abi/README.md` states the freeze.
3. **Repo + ABI cutover (§8):** in the same release, flip imports; activate negotiated v2
   discriminator emit; begin verified Keychain and git-ref dual-write; use the new scratch name;
   and keep the §6 selector-less node/legacy data dual-writes and legacy-authoritative recovery
   active. V1 connections continue emitting v1;
   capability keys are dual-advertised and origin keys triple-emitted. Each activation has an
   independent kill switch.
   - *Status (2026-10-10): **complete.*** The fleet gate was confirmed from the Mesh Viewer on the
     canary channel (decode gate pass 2/2 including the iPhone, crypto floor pass 1/1, retained
     restore roots pass 1/1, unknown channel 0) and all four `HydrangeaCutoverSwitch` defaults
     flipped to **on**: negotiated v2 emit and the safe local dual-writes are active, and an
     explicit off-word stays each device's kill switch. `defaultOutboundVersion` is unchanged (v1).
     The two-Mac upgrade/downgrade/upgrade drill (runbook §8.4) remains an owner validation on the
     first build carrying the flip.
   - *Earlier status (2026-10-09): structural cutover done, switches off.* Executed on its branch per
     [HYDRANGEA_CUTOVER_RUNBOOK.md](HYDRANGEA_CUTOVER_RUNBOOK.md), split by owner decision: the repo
     half landed (monorepo copies deleted, root package path-depends on `hydrangea/`, imports flipped,
     convergence gate reduced to the projection and ABI-corpus twins), while every activation ships
     dark behind `HydrangeaCutoverSwitch` (`NUCLEIC_HYDRANGEA_{V2_EMIT,KEYCHAIN_DUAL_WRITE,
     REF_DUAL_WRITE,SCRATCH_INDEX}` / `nucleic.hydrangea.*`, read once per launch) with
     `defaultEnabled == false`: `defaultOutboundVersion` stays v1 and the three local statics resolve
     to false, so wire and store bytes are unchanged. The activation itself is flipping those
     defaults after the fleet gate; an explicit off-word stays each device's kill switch.
4. **Post-cutover verification:** continue all dual-writes and rollback tests; do not retire old
   names or decoders on a calendar.
5. **Blocked remainder:** activate the store-directory and v2-sealing renames only after the two
   §7.1 reviews are resolved — both now are (§7.1.1, §7.1.2), so what remains is the activation
   itself: raise `HydrangeaCryptoFloor` once every paired device advertises `canOpenSealedV2`, and
   set `HydrangeaStoreLocation.newInstallPathActivated`. The original `carbon/` bytes and v1 key
   schedule remain available throughout rollback support — permanently, in the directory's case,
   since existing installs are never moved off it.

**Pre-cutover status (executed 2026-08-22, activation deliberately not started).** The first
compatibility-only slice of step 1 is now present. `SyncProtocol.version` reports the highest
supported dialect (2), while `defaultOutboundVersion`, pairing payloads, and Bonjour discovery
remain pinned to v1. Hosts accept v1 or v2 and bind the selected dialect before application frames;
clients can explicitly select either dialect. Envelope and capability decoders accept both names
unconditionally, while per-session encoders emit `carbon*`/legacy capability keys for v1 and
`hydrangea*` plus dual capability keys for v2. The permanent 234-file v1 corpus is byte-unchanged,
and a parallel 234-file v2 corpus pins the dormant dialect. An explicit v2 host/client handshake
and message exchange passes end to end.

**Redial slice (executed 2026-08-22).** Step 1's "v2→v1 reconnect" now exists, on the corrected
trigger recorded as the §7.2 amendment: `SyncClient.shouldRetryAtLegacyVersion()` reports a
pre-session handshake death while offering better than v1, and `PeerClient` re-dials that endpoint
once at `SyncProtocol.legacyVersion` on both the pairing and the IK-reconnect leg.
`HandshakePreamble`'s `protocolVersion` default moved from `SyncProtocol.version` to
`defaultOutboundVersion`, so no future direct constructor can put v2 on the wire by omission. The
new `PeerClient.Config.outboundProtocolVersion` (defaulted to `defaultOutboundVersion`) is the
single knob step 3's fleet gate raises; nothing in production reads a different value yet, so the
redial is dormant machinery. `PeerClientTests` covers both directions: a v2-emitting client pairs
*and* reconnects through a host that admits only v1, and a v1-emitting client never spends the
extra dial.

This is not the Phase 8 cutover. Before v2 becomes the outbound default, step 1 still requires the
release-channel fleet gate and the independently reviewed crypto-marker/local dual-read/dual-write
machinery and kill switches. Until those land, ordinary production connections continue to emit v1.

**§7.2 start-verb slice (executed 2026-08-22).** The coupled `StartChatRequest` decisions are
resolved and implemented (see the resolution block in §7.2): `requestID` is required on v2 encode,
`ClientMsg.startChatDirect` carries remote-control starts and answers with `HostMsg.chatStarted`,
and `WireCapabilities.canStartChatDirect` gates it. Both dialects' ABI corpora carry the new case.
The v1 arm is untouched, so this slice ships ahead of the cutover rather than as part of it.

**§7.1 resolution slice (executed 2026-08-22, commit `b9a7e0e17`).** Both §7.1 REVIEWs are now
closed *by code*, which is what completes step 1's "cleartext crypto-version parsing" clause and
leaves step 5 holding nothing but two flag flips. `HydrangeaCrypto` carries the eight-byte envelope
and its dual v1/v2 key schedules; `seal` still defaults to `.v1`, so the frozen vectors are
byte-identical and nothing on disk changed. `HydrangeaStoreLocation` resolves the store root at
launch, and `AppStore` and `HydrangeaPersistenceCoordinator.live` both route through it instead of
naming `carbon` directly. `HydrangeaCryptoFloor.raised` and
`HydrangeaStoreLocation.newInstallPathActivated` are both `false`, so every field behavior is
unchanged; both sides of each are covered by tests (17 new across the two suites) and the
convergence gate is clean at 278 files.

**Local dual-read/dual-write slice (executed 2026-08-24, activation deliberately not started).**
Step 1's three local spelling migrations now ship dark behind independent compile-time switches.
`HydrangeaProjectKeyServiceMigration` can enumerate the frozen `nucleic.carbon.projectKey` service,
copy each account into the current service without removing the source, verify both services
byte-for-byte, and write legacy-first to both; the Security adapter remains Darwin-only while the
coordinator and its failure paths are proven on Linux through an injected store. Recovery prefers
the current service only for accounts whose copy has passed byte-verification, and every
prepare/recover/escrow span is serialized under a per-account operation lock — the adversarial
review found a stale preparation snapshot able to race an escrow and overwrite an advanced legacy
item, so enumeration now discovers account names only and legacy is re-read under that lock; a
failed read against the current service clears the account's verified mark and leaves it
legacy-only. `HydrangeaSnapshotter` can transactionally maintain or delete both carbon- and
hydrangea-spelled anchor refs and can select `nucleic-hydrangea-index` while cleaning the obsolete
scratch file, but its resolver is deliberately *legacy-authoritative* rather than
current-then-legacy: the same review showed a current-first read could resurrect a snapshot that a
kill-switch-down window had staled or deleted, so the carbon ref wins when present, a
hydrangea-only ref is treated as untrusted residue and resolves to nil, and a code comment marks
the future carbon-ref retirement as the point where new-then-old ordering becomes correct. This
matches step 3's "legacy-authoritative recovery active".
`HydrangeaProjectKeyServiceMigration.newServiceActivated`,
`HydrangeaSnapshotRefMigration.dualMaintenanceActivated`, and
`HydrangeaScratchIndexMigration.newNameActivated` are all `false`, so production still touches
exactly the v1 Keychain items, refs, and scratch filename, and the dormant behavior is
byte-identical to before; the post-flip behavior is covered through explicit activation overrides.
The Linux suite went from 826 to 851 tests across 100 suites, the convergence gate is 278 PASS / 0
DRIFT, and both ABI corpora are byte-unchanged. No production path currently reads anchor refs, and
`dropAnchorRefs` still has no production archive caller; this slice completes the compatibility
machinery without introducing either new field behavior. If the ref switch is lowered after an
activated trial, hydrangea-spelled refs may remain as inert GC anchors and reconverge on the next
activated touch. With this slice, every code clause of step 1 carries an executed record, leaving
the release-channel fleet decode gate as the only outstanding step-1/step-2 item before step 3's
emit flip.

**Fleet-gate instrumentation slice (executed 2026-08-25).** Step 2's release-channel fleet gate and
step 5's floor raise are now measurable rather than merely specified, without either being
activated. Hosts advertise `WireCapabilities.canOpenSealedV2` (omitted ⇒ `false`), keyed by the
existing `HydrangeaCryptoFloor.capabilityKey` constant, which until now had no reader and no
writer. The bit also rides `WireClientCapabilities`, because a mesh connection is asymmetric — the
dialer sends `Hello`, the receiver answers `Welcome` — so a Mac that is only ever dialed could
otherwise never attest its dialer, and the gap would land on precisely the long-offline device
§7.1.1 protects. **Amendment to §7.2: capabilities now also carry a decode ceiling.** §7.4 step 2
asks that every participating release channel can decode both dialects, but nothing on the wire
reported decode ability: `HandshakePreamble` emits `defaultOutboundVersion` by design, and
`Hello`/`Welcome` carry the *selected* version — all pinned at 1 until step 3, so "highest offered
dialect" would read 1 for every device forever. Both capability structs therefore also carry
`maxDecodableWireDialect` (`SyncProtocol.version`; omitted ⇒ 1, the correct reading for every
deployed peer). It reports the ceiling and does not raise the offer;
`PeerClient.Config.outboundProtocolVersion` remains step 3's sole knob. Both observations are
recorded durably per paired device (`PairedDevice.wireObservation`), alongside the peer's release
channel and last negotiated dialect; the `canOpenSealedV2` timestamp is sticky — §7.1.1 says "has
been seen advertising" — and a device that later stops advertising is reported as *regressed*
rather than silently erased, with a single recency-guarded merge rule serving both ingestion sides.
`HydrangeaServerDiagnostics` gains a typed `HydrangeaFleetGateSummary` answering the two gates
separately as coverage counts naming unattested devices — crypto-floor readiness over
shard-holding devices, decode readiness over every paired device, per release channel — and a gate
passes only with no unattested *and* no regressed device. Per-channel rows are read through a
three-state `Gate.Status` instead: a channel carrying only phones has no crypto floor to clear, so
it reports `notApplicable` rather than a standing failure nobody can act on. The summary is
necessary but not sufficient: it enumerates paired devices only; §7.1.1's deliberate owner action
is unchanged. The node capability overlay advertises `canOpenSealedV2` truthfully itself
(`HydrangeaServerBridgeAdapter.replacingNodeCapabilities` forces it `true`, since `HydrangeaNode`
links the v2 opener), so an embedder cannot flap a capable host into `regressed` by forgetting a
literal — `AppStore`'s bridge now carries a comment where that literal would have gone; the
memberwise default stays `false` because protocol-only clients (the phone) genuinely cannot open
sealed v2. Nothing reads either field as a gate; `HydrangeaCryptoFloor.raised` and the emit default
are unchanged. Both ABI corpora regenerate for the two unconditionally-emitted keys —
`v{1,2}/host/welcome.*` and `v2/client/hello.*`, six files per tree — per the §7.2 start-verb
slice's additive-evolution precedent; `v1/client/hello.*` carries no capability blob and is
unchanged.

**Archive retirement slice (executed 2026-08-25, owner decision 2026-08-24).** Both closing
statements of the previous slice held only until this one. `dropAnchorRefs` now has production
callers; and while no production path yet *resolves* an anchor ref — `anchorCommit` is still
test-only — the capture path now depends on the anchor commits themselves, probing them by SHA.
Session archive, session delete, and project delete retire a session's durability state — `AppStore`
→ `HydrangeaNode.retireDurabilitySession` → `HydrangeaService.retireSession` → `dropAnchorRefs` —
deleting the hidden anchor refs and scratch index so the repo's own `git gc` can reclaim snapshot
objects; with ref dual-maintenance down that deletes the carbon spelling, and both spellings in one
transaction once step 3 activates it. This is deliberate new field behavior shipped without a
switch: the §7.4 switches gate ABI spellings, and nothing here renames anything; no user-visible
state is destroyed, because `HydrangeaRestore` replays every chain from the shard store and reads
no anchor ref. The retire is best-effort and fire-and-forget (archive never awaits git), idempotent,
a no-op for never-snapshotted sessions, skipped while a transfer writer holds the session, and
countermanded by an archive-generation token when an unarchive lands before the queued work runs;
an archived-worktree-sweep catch-up retires every archived session (regardless of completion state)
once per launch, backfilling archives that predate this slice and collecting every skip path —
disabled only when worktree cleanup is set to Never. Production now depends on the previous anchor
commits still existing: `snapshotWorktree` probes them with `cat-file -e` and restarts the chain
(`parentManifest` nil, one non-thin pack) when they are gone, because a post-gc unarchive would
otherwise fail every tick and be swallowed as `.clean` forever. A capture racing a retire is
bounded by a per-session retire epoch, baselined at produce entry and re-checked before the anchor
write, after it (with a compensating delete — sound because the epoch bump precedes the delete),
and between manifest store and head announcement; three narrow tails that full closure would need
per-session produce/retire mutual exclusion to remove are documented in-code as accepted residue,
including that an orphaned manifest persists as unreferenced store data (the package has no
production GC pass today). Anchor-ref names are now guarded — a two-rule character/casing whitelist
making every accepted ID's case-fold class a singleton (canonical uppercase UUIDs, the only shape
production mints, pass unchanged) — and the activated transaction uses NUL-terminated
`update-ref --stdin -z`, closing a newline-injection hole the dual-write slice's machinery carried
while dormant. The same slice repaired a defect that slice shipped: its escrow-seam closure was not
`@Sendable`, breaking the macOS build under `canImport(Security)` where Linux-only verification
never compiled it.

**Shard-store garbage-collection slice, stage 1 (executed 2026-08-25; activation staged,
owner-gated).** The previous slice's closing note — that an orphaned manifest persists because the
package has no production GC pass — is what this one answers. The store's test-only
`collectGarbage`, whose bucket-based K-retention deleted `parentManifest` ancestors that
`HydrangeaRestore` and replication still walk (an expectation its own unit test pinned, asserting
the four oldest of a twelve-deep chain gone at K = 8), is replaced by a graph-based, fail-closed
collector with a production scheduler. Reachability marks from every `heads.json` head through
transitive `parentManifest` closures to shards, with every reachable shard's content verified
against its `blobID` before any deletion is planned; an unreadable or undecryptable manifest, one
sealed for another project, an incomplete or hash-failing head closure, an unreadable `heads.json`,
or any enumeration error blocks the entire project pass with a typed `HydrangeaGCOutcome` and
`blockedReason` and zero deletions, and a missing project key skips it the same way — the old
skip-and-sweep escalation of one corrupt manifest into data loss (`else { continue }`, then sweep
everything unmarked) is gone. `HydrangeaNode` schedules at most one due project per ten-second
durability turn, hourly per project, first attempt five minutes after start with device-stable
FNV-1a jitter over a five-minute window, rotating a cursor past busy projects so none starves the
rest, stopped and drained with the other production operations. Per-project activity leases
(`withProjectActivity`, a counted lease read synchronously on the store actor) held across every
complete multi-call store operation — the three snapshot captures, both restores, lock-ledger
append and fold, chain sync, lock-fence application — keep the collector off in-flight work;
`sweepMinAge` stays 48 h as an mtime AGE floor only, and the previously never-reclaimed quarantine
directory is swept after 14 days with its own counters. Deletion failures are counted and sampled,
and a manifest whose deletion fails protects its shards for the pass; manifests sweep before
shards; usage caches invalidate on deletion. Typed per-project reports and a
`HydrangeaGarbageCollectionDiagnostics` snapshot ride the diagnostics API alongside
`durabilitySnapshot()`. Activation is a launch-snapshotted internal mode
(`HydrangeaGarbageCollectionActivation.shippingMode`, snapshotted into
`HydrangeaNodeServerDependencies`) shipping compile-time `reportOnly` — the planner runs and
reports but deletes nothing; `orphanOnly` (which would reclaim the archive-retirement race's
unreferenced manifests past the floor) and `full` await deliberate owner activation, and `full`
additionally blocks before planning on a deferred follow-up slice carrying the retained-restore-root
head vocabulary, decode capability, and periodic self-contained producer checkpoints that make
K-pruning safe fleet-wide — no wire, ABI, or corpus byte changed in this slice. Archived sessions'
reachable chains are never collected, superseding [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md)
§7.3's archive-grace deletion rule. Review hardened the write side too: `advanceHead` now loads
heads strictly (only genuine absence reads as empty; a transient read failure can no longer
authorize persisting a truncated map that silently erases durable roots) and publishes the heads
cache only after persistence succeeds.

**Shard-store garbage-collection slice, stage 2a (executed 2026-08-25, hardened 2026-08-26;
deletion still unactivated).** Stage 1 blocked `.full` before planning on a deferred slice carrying
"the retained-restore-root head vocabulary, decode capability, and periodic self-contained producer
checkpoints". This is that slice — all three — without the K-pruning they exist to make safe, which
stays Stage 2b.

**Vocabulary.** `HydrangeaHead` gains `retention: HydrangeaHeadRetention?`: a self-versioned (`v`)
assertion carrying `HydrangeaRetainedRestoreRoot`s, each a `manifestID` with its
`(ownerGeneration, snapshotSeq)` and the `successorCheckpointManifestID` that severed it. `nil` —
and equally a `v` this build cannot read — is **unknown** and licenses no deletion anywhere; the
explicit `HydrangeaHeadRetention(retainedRestoreRoots: [])` is the known-empty claim, and only that
reading can ever authorize collecting. A `nil` retention encodes to no key at all, so a head
written today is byte-identical to the heads the corpora already pin and **no head fixture
changed**. Both capability structs gain an additive `canRestoreHydrangeaRetainedRootsV1` (omitted ⇒
`false`, encoded unconditionally, on `Welcome` and on `Hello` for the asymmetry reason the
fleet-gate slice records); six fixture files per tree regenerate for the unconditional key per that
slice's additive precedent (`ba58d2fe5`), and the two trees' corpora stay byte-identical. It gates
no verb — it gates *deletion*, so it is stated truthfully rather than optimistically: the
memberwise default is `false` (a protocol-only client links no restore path at all), and only the
node overlay `replacingNodeCapabilities` and the Mac/cloud `PeerClient` force it `true`.
`PeerWireObservation` records it as the same sticky/live pair as `canOpenSealedV2`, ingested on
both the inbound `Hello` and the outbound `Welcome` through the one merge rule, and
`HydrangeaFleetGateSummary` answers a third gate, `retainedRestoreRoots`, over every paired device
that is not a known iPhone — a denylist, deliberately broader than `cryptoFloor`'s
`kind.canOwnSessions` allowlist, because a mirror that holds shards without owning sessions is
exactly the device whose deletions would hurt, and an allowlist would report a vacuous pass.

**The shadow ledger.** `retention-roots.json` sits beside `heads.json`: the same v1-versioned
plaintext bookkeeping, ids and seqs only, never content. It exists because a head is *state* and
can be replaced by a writer that never heard of retention, while what this member promised to keep
must not be subtractable by such a writer. Roots are `active`, `retirementEligible`, `retired` (the
only state whose closure is not a GC root), or `legacyPreserved`, with a sticky per-stream
`legacyWriterGap`. The reader is strict — per-stream key and per-stream root uniqueness, no empty
root, no foreign project, no unknown `v`, and file-not-found the *only* absence — and every
mutation runs through one choke point, `commitRetentionTransaction`, writing ledger, then
`heads.json`, then caches, so a crash can only over-retain. Pages are worktree-stream-only on
purpose: `history`, `nativeTranscript` and lock heads stay retention-`nil` and un-paged, so
shrink-rebase debris remains Stage-1-collectable and the gap flag keeps meaning what it says.
Adoption is lazy and conservative — `ensureRetentionLedger` runs a strict full audit
(content-address, decrypt, decode, project match, complete head closures) and pins the maximal
disconnected `worktreeSnapshot` tips `.legacyPreserved` **permanently**, since nothing local can
distinguish "deliberately severed" from "lost". The owner accepted the cost: pre-adoption worktree
residue, including the archive-retirement race's orphans, is retained forever, while post-adoption
residue stays `orphanOnly`-reclaimable. Any audit failure writes no ledger at all — an incomplete
ledger under-retains forever, no ledger only means the next pass tries again. Old-writer detection
is a stamp comparison: a bare head still matching the recorded
`(manifestID, ownerGeneration, snapshotSeq)` merely lost the field in a round-trip and is
rehydrated from `advertisedRoots` — positive evidence only, an empty page never rehydrating into an
explicit empty claim — while a bare head *newer* than the stamp raises the sticky `legacyWriterGap`
and freezes that stream's roots.

**Checkpoints, live and unflagged.** The producer now cuts a parentless `worktreeSnapshot` manifest
on a count-based cadence, `HydrangeaSnapshotter.checkpointSegmentDepth = 32` manifests — counted,
never wall-clock, and the walk that measures it is bounded by the cadence itself. Three triggers:
`forceInitial` for a chain whose head carries no recognised assertion, deliberately firing even on
a clean worktree because a quiet session would otherwise leave its chain unknown indefinitely, and
one-shot because the head it writes is recognised; `periodic` at the cadence; and the anchors-lost
restart the archive-retirement slice already forced, which now goes through the retention
transaction rather than a bare advance. A checkpoint is parentless but still *thin* against
`branchTip`, so it is self-contained within the worktree stream conditional on the history stream
that ships the tip — never a repository-standalone pack. The head must declare the head it severs:
`advanceHeadWithRetention` rejects `severedRootUndeclared` and `retentionRootUnknown` (a root with
no provenance in the page, in the displaced head's own assertion, or as that head), and after the
transaction the stream's `advertisedRoots` is exactly the head's declared set — the head is what
gossip carries, so the two cannot be allowed to disagree. Omission by a later retention-bearing
head moves a root to `.retirementEligible` ("the policy that pinned it has expired", not
"collectable"); redeclaration promotes it back. A produce pass that cannot read or adopt the ledger
writes **no head at all**, `HydrangeaService` absorbing the throw as an ordinary no-op tick with
backoff and deliberately not as `recordActivity`.

**Sync and restore.** On a capable receiver the order is root closures, then root shards, then the
head: adopting a head republishes its claim, so a member that cannot make one good stays on its
previous head — which it can still serve — and records a typed `RetainedRootBlock`
(`rootUnavailable`, `rootShardsUnavailable`, `rootAwaitingDirectLink`, `malformedRoot`) rather than
looking silently stale. Legacy `nil`-retention heads sync byte-for-byte as before, and a mirror
pins what it adopted through the plain `advanceHead` fold. `HydrangeaRestore.restorePoints`
discovers what a member can still get back: current head first, then `K = 8`
(`defaultRestorePointLimit`) over this generation's routine points only — archived-generation and
`legacyPreserved` roots are exempt from the bound, `.retired` is excluded, and an unreadable ledger
throws rather than answering short, because a short list is indistinguishable from lost history.
Discovery and restore both read through the strict read-only accessor `readRetentionLedger` and
mutate nothing. Restoring an explicitly older target applies the current *and* retained history
closures as bases first, fails closed over the target's own closure before the first pack lands,
and drops incomplete *retained* closures best-effort — an optional base we cannot supply must not
refuse a restore that may never need it. Both `restorePoints` and `retainedRootBlocks()` are staged
SDK seams with no production caller yet.

**What review forced.** Three adversarial lenses and one executed end-to-end reproduction. The
`advanceHead` `try?` split: an adoption failure now propagates for a head carrying a recognised
assertion — no head is safer than a durable claim with no ledger — while the swallow survives only
for an already-unreadable ledger and for retention-`nil` legacy heads, which must never stall
replication. Defense in depth behind it, for a state correct transactions make impossible: an
absent ledger coexisting with a retention-bearing head blocks the pass as
`blockedRetentionLedgerMissing` instead of reading as a Stage-1 deletion licence. Two typed
outcomes joined it — `blockedRetentionLedgerUnreadable` (a root set that cannot be read is unknown,
never empty) and `blockedIncompleteRetainedRoot` (a declared root whose graph this store can no
longer complete is exactly the loss the ledger prevents, so the pass stops rather than reclaim
around the hole). The reproduction found a permanent wedge: a peer head declaring one root twice
would have written a file our own strict reader rejects, blocking that project forever; the fold
now keeps the first copy, raises the gap, and gossips only the readable subset. `evict` clears the
ledger cache alongside the heads cache.

**Posture.** `.full` is still blocked unconditionally before planning,
`HydrangeaGarbageCollectionActivation.shippingMode` is still `.reportOnly`, and **zero deletions
are possible in the shipped configuration** — everything above changes what a future deleting mode
would be allowed to touch, not what this build touches. The Linux suites are green in both trees
(380 tests / 37 suites for the monorepo `NucleicHydrangeaTests`, 206 / 10 for the child
`HydrangeaCoreTests` at the last full run) and the convergence gate is 286 PASS / 0 DRIFT; the
Darwin build and test pass is still outstanding, exactly as it was when the fleet-gate slice
landed.

Stage 2b inherits three constraints from this slice. Its deferred full-mode planner must recognise
retention by the **store's** rule (`recognisedRetention`) and never by the coordinator's
`prefetchRetention` predicate, which deliberately answers nil for an explicit known-empty claim —
that is a licence, not an absence, and reading it as one would collect precisely what a member
promised to keep. Retirement (`.retirementEligible` → `.retired`) must be re-derived *structurally*
at plan time, from checkpoint-segment coverage of K, rather than trusted from the recorded state:
an omission caused by staleness or a generation handover is not distinguishable from a deliberate
withdrawal, and the under-claim would read as consent. And the ex-replica rule stays blocked
pending authoritative replica-set membership.

**Shard-store garbage-collection slice, stage 2b (executed 2026-08-26; deletion still
unactivated).** Stage 2a closed by naming three constraints on the deferred full-mode planner. This
slice is that planner, and answers all three. `.full` no longer blocks unconditionally before
planning — it blocks unless *authorized*, and the authorization is a typed, per-pass capability
rather than a build-time promise.

**The capability.** `HydrangeaGCFullModePolicy` is one pass's licence: not durable state, not a
setting, snapshotted from a fleet view and discarded when the pass returns. It is deliberately
*complete* — the planner infers no missing field, so a caller that cannot answer every one of them
must not construct it at all. It pins `retainedRootFormatVersion` to
`HydrangeaHeadRetention.version` (a policy quoting another vocabulary describes roots whose states
this build cannot read as it means them); it carries `fleetSnapshotAt`, refused past the named
`fullModePolicyMaxAge` of 15 minutes, because a carried capability is a verdict about a fleet that
has since moved; a `rosterDigest` that the *store* recomputes from `applicableDeviceIDs` through
the one shared `HydrangeaGCFullModePolicy.rosterDigest(for:)` recipe, which owns sorting and
deduplication so no caller can fork it; a non-empty `applicableDeviceIDs`, since an empty roster
authorizes on behalf of nobody, which reads identically to authorizing on behalf of everybody; the
`localDeviceID` whose heads this member may shorten; a project lifecycle and a complete per-session
lifecycle batch, in which an unlisted session is `unknown` and never `active`; and K. Node-side it
is built *only* when the retained-restore-roots fleet gate genuinely passes — zero unattested,
zero regressed, over a non-empty denominator — and only inside `withProducingRuntime`'s closure,
immediately before the actor-isolated pass, so no intervening await can carry a snapshot across a
lifecycle or runtime change. The roster is not a restatement of the gate's rule but a
device-by-device interrogation of `HydrangeaFleetGateSummary` itself, and the authorization
declines outright if roster size and gate denominator ever disagree: the denominator is a
deliberate *denylist* (only known iPhones are out, so an unfamiliar device kind stays in), and a
local copy of that rule is exactly how it would quietly become an allowlist. The runtime protocol
spells `fullModePolicy` as a required argument rather than a defaulted one, because a conformer
that omitted it would downgrade an authorized pass to an unauthorized one with nothing failing;
only the public `HydrangeaService` seam defaults it, and forwards verbatim — it decides nothing, so
a nil policy reaches the store's refusal instead of being downgraded at the seam. The lifecycle
vocabulary is mirrored rather than shared (the store file is compiled into a package with no node
dependency) and crosses by raw value with an explicit `?? .unknown`, so a lifecycle a future build
adds retires nothing rather than reading as active.

**The three constraints.** Store-rule recognition is now structurally enforced rather than merely
promised: `prefetchRetention` is `private` to `HydrangeaSyncCoordinator`, so the planner cannot
reach the predicate that answers nil for an explicit known-empty claim, and calls
`recognisedRetention` everywhere. Retirement is re-derived structurally, at plan time, from
checkpoint-segment coverage of K, with the recorded `.retirementEligible` state carrying no weight
of its own: `segmentManifestCount` walks a segment tip back along `parentManifest` to the parentless
checkpoint that opened it, capped by the coverage still owed so every walk is bounded by K rather
than by the age of the chain, and head and boundary walks share **one** visited set per stream so a
manifest cannot be counted toward K twice. The live segment's own manifests count — §7.3 rule 1
bounds manifests per chain, not checkpoints — so a stream already holding K needs no boundary root
at all; otherwise boundary segments are taken newest-first until K is covered, and only what is left
over retires. And the ex-replica rule stays blocked: `projectUnretained` under `.full` is an input
to a typed refusal, never to a plan, because the caller is asserting a fact no source in this build
can confirm.

**The floor, and who may lower it.** Everything before the planner is the unconditional reachability
floor that runs in every mode: nothing reachable from a current head or a non-retired ledger root is
ever a candidate, and only a root transitioning to `.retired` lowers that. Retirement is
author-only. A head another device authored is never retired and never rewritten — rewriting a
peer-folded head at the same tuple would fork the head bytes across the fleet — so a mirror
continues to mark and never to withdraw. Roots stay permanent for the pass when they are
`legacyPreserved`, when they belong to an owner generation the current head has left behind (another
device's history, which a local bound has no standing to shorten), when the stream carries the
sticky `legacyWriterGap`, when the session is not known-active, when the stream is not a current
worktree stream, or when the head's assertion is unrecognised.

**The transaction.** Retirement is persisted before a single candidate is computed, and
`commitRetentionTransaction` is now direction-aware. Additive paths keep Stage 2a's ledger-first
order; the retirement path reverses it, withdrawing the head assertion first and marking the ledger
records `.retired` second, so that a tear on *either* path can only over-retain and self-heals on
the next pass. Caches publish only after both writes land and are dropped after any failure. A
failed transaction stops the pass as `blockedRetentionMetadata` / `retentionTransitionFailed` rather
than computing candidates against a licence that never reached disk; when it succeeds, the marks are
rebuilt from the post-transaction roots, which are a strict subset of closures already verified
complete, so no new gap can appear. The withdrawal is a same-tuple local rewrite, so it reaches
mirrors only on the owner's next real advance — `advanceHead`'s strictly-higher
`(ownerGeneration, snapshotSeq)` rule is unchanged, and until then every mirror keeps pinning what
it adopted. Manifests still sweep before shards, deletion failures still protect their shards for
the pass, and the 48 h / 14 d age floors are untouched.

**What a pass says about itself.** A new `blockedRetentionMetadata` outcome covers every policy the
build cannot act on as written, distinct from `blockedRetentionCapability`, which now means only
that no policy was supplied. `HydrangeaGCFullModeDetail` rides `.full` reports (additive; nil for
every other mode) with a `ready` / `partiallyBlocked` / `blocked*` status — the global gates
(`blockedFleetCapability`, `blockedHeadVocabulary`, `blockedCheckpointCoverage`, `blockedLifecycle`,
`blockedReplicaState`, and a failed transaction's `blockedRetentionLedger`) distinguished from
per-stream blockers that only partially stop a pass — plus counts of head roots, marked and
permanent roots, segments examined, K-protected manifests, and the slice of the eligible set
attributable to retirement rather than to the orphan floor. Seven refusal codes join
`HydrangeaGCBlockedReason`, including `retentionFleetRosterDigestMismatch` and
`retentionFleetSnapshotStale`. Because these vocabularies cross a diagnostics boundary that older
and newer builds both read, `HydrangeaGCOutcome`, `HydrangeaGCBlockedReason.Code` and
`HydrangeaGCFullModeDetail.Status` all decode leniently to a `.unknown` case instead of failing the
whole snapshot, and `HydrangeaGarbageCollectionDiagnostics` gains an additive `lastFullModePolicy`:
whether a policy was constructible at all, the fleet view and roster digest it quoted, and — named,
not counted — the unattested and regressed devices holding the gate back, which is the only question
an owner can act on while a report can say merely that the pass was unauthorized.

**Restore points realigned.** `HydrangeaRestore.restorePoints` now enumerates the live segment's
manifests, not just its head, and walks each retained boundary root's segment the same way the
planner counts it — so discovery and retention measure the same unit and a full pass can never
collapse the list below K. `defaultRestorePointLimit` is no longer an independent literal but
`HydrangeaRetention.defaultSnapshotManifestsPerChain`, the single shipped K that policy construction
also reads; archived-generation and `legacyPreserved` roots remain exempt from the bound, the
current head remains at index 0 even for a zero limit, and the strict ledger read still mutates
nothing.

**Posture.** `HydrangeaGarbageCollectionActivation.shippingMode` is still compile-time
`.reportOnly`, and `reportOnly` and `orphanOnly` ignore the policy entirely — their candidate sets
are Stage 2a's, byte for byte — so **zero deletions remain possible in the shipped configuration**.
What changed is that `.full` is now implementable and fleet-gated rather than unconditionally
blocked: activating it consists of flipping that one constant, after which the runtime supplies a
policy only while the retained-restore-roots gate holds and the store refuses every pass it does
not, which remains a deliberate owner action and not a rollout. Two adversarial review rounds drove
the hardenings — a deletion-safety pass (author-only retirement, the direction-aware transaction,
the shared visited set, the roster/gate disagreement decline) and a conformance pass (the required
protocol argument, the raw-value lifecycle fallback, lenient `.unknown` decoding). The Linux suites
are green in both trees (407 tests / 38 suites for the monorepo `NucleicHydrangeaTests`, 1058 / 106
for the child package's full run) and the convergence gate is 286 PASS / 0 DRIFT at landing. The
consolidated Darwin pass (macOS 27.0, Xcode 27.0, Swift 6.4, run on the host toolchain) is green
and covered Stage 2a plus this slice: a clean full monorepo `--build-tests` compile
including the Darwin-only `NucleicCoreTests` target, 786 tests across the
`NucleicHydrangeaTests` + `NucleicProtocolTests` filters, 69 tests across the Darwin-only mesh
suites (`SyncHostTests` / `PeerClientTests` / `FilePairedDeviceStoreTests`, with this slice's
capability tests executing under the Apple SDK for the first time), and the child package's full
1054-test run — 1,909 Darwin tests, zero failures, zero compile errors; the `578d54295` class of
Linux-invisible mac break did not recur.

> **Owner activation (2026-08-26).** The shipping mode flips `.reportOnly` → `.orphanOnly` for
> newly constructed nodes, so each project can reclaim orphaned manifests from the
> archive-retirement race and other unreachable content past the 48 h sweep / 14 d quarantine
> floors. Declared/pinned roots and head closures remain impossible to reclaim; `.full` still
> needs the fleet gate and a further owner flip. Recompilation with `.reportOnly` remains the
> rollback.

### 7.5 Rollback stance

Every activation is individually reversible: decode-both stays, old Keychain entries and old
refs still exist, legacy stores remain writable, and v1 emit can be re-forced by config. There
is no calendar-based garbage collection of old Keychain entries, refs, decoders, or fixture
corpus. Removing any rollback artifact requires a separately reviewed support-policy decision
and proof that it cannot orphan an old install or user repository; it is outside this plan.

### 7.6 Risk register

| Risk | Worst case | Mitigation |
| --- | --- | --- |
| Crypto-string mishandling | **Orphaned sealed shards** — no key can ever open them | Old shards never re-derive (version-dispatched strings); migration never rewrites shard bytes; restore tests run against a v1-sealed fixture store. |
| Discriminator skew | **Mesh split** — old and new peers stop decoding each other | Negotiated emit + unconditional decode-both; corpus v1 *and* v2 enforced in CI; step 3 ships behind a kill switch. |
| Long-offline device returns after the window | It cannot rejoin the mesh | Hosts accept version 1 indefinitely and the connection stays on v1 emit; decode-old is permanent. |
| Ancient user repo restored years later | Snapshot refs unresolvable | Old-ref read fallback is permanent, not windowed. |
| Rollback after local renames | Store/keys "missing" on the old build | Copy-not-move and verified dual-write for Keychain and every imported source; the store-directory rollback design is resolved and landed as resolve-never-rename (existing installs keep `carbon/` permanently); only deliberate activation of `HydrangeaStoreLocation.newInstallPathActivated` remains. |
| Corpus regeneration "fixing" a failing test | Evidence of a breaking change erased | v1 corpus immutable by policy (README already states this); v2 additions reviewed against v1 diffs. |
| Pinned old builds (MDM/canary floors) | Cutover gate never passes | Floor measured per release channel; the gate waits on the slowest supported channel, not calendar time. That per-channel measurement is now instrumented rather than manual: `HydrangeaFleetGateSummary` groups the per-device wire observations by release channel (§7.4, fleet-gate instrumentation slice). |

## 8. Repo rollout

### 8.1 Projection entry

The `hydrangea/` prefix becomes a child of the existing bidirectional, history-preserving
subtree machinery (`tools/subtree-sync/` — outbound child publication is fast-forward-only;
child `dev` returns through the sole bot-owned `sync/inbound/<child>` PR and that PR is
merge-commit-only, never squash/rebase). Proposed registry entry:

```toml
# Phase 0: hydrangea/ is the package's end-state prefix (extracted 2026-08-12).
# Supersedes the never-enabled "hydrangea-protocol" entry (prefix
# packages/NucleicProtocol), which should be deleted in the same change.
[[children]]
name = "hydrangea"
prefix = "hydrangea"
enabled = true
branches = ["dev", "main"]
visibility_policy = "private"
build_cmd = "swift test --disable-automatic-resolution"
ssh_key_secret = "HYDRANGEA_BOT_SSH_KEY"
pat_secret = "HYDRANGEA_BOT_PAT"
scan_policy = "pre-publish"
```

Note the stale `hydrangea-protocol` entry at `tools/subtree-sync/projections.toml:150`
(disabled, prefix `packages/NucleicProtocol`): the extraction landed at `hydrangea/` instead,
so that entry is superseded and removed — one child, one prefix.

**Child CI:** `swift test --disable-automatic-resolution` on Linux and macOS runners (the
package's headline property is that both are green); Windows added when `HydrangeaProtocolC`
moves (§5.12); the cloud services' `npm test` suites added at §5.9. Private repo initially —
visibility revisited only after the licensing decision the README leaves open.

### 8.2 Parallel-period drift policy

While the monorepo still holds live copies (`Sources/NucleicProtocol`, `NucleicTailnet`,
`NucleicCore/Hydrangea`, `NucleicCore/Cast`, and — from Phase 1 (§5.1) — `NucleicCore/Sync`),
two copies of moved code exist. Policy — recommended and assumed by the rest of this document:

- **`hydrangea/` is authoritative for moved code, immediately.** Fixes and features to moved
  code land in `hydrangea/` first (via either repo — the projection is bidirectional), then
  port to the monorepo copy.
- **Monorepo copies are frozen except for synced ports.** No independent evolution: a change
  appearing only in a monorepo copy is a review error. The port is mechanical (§2.1's
  normalizer applies the module-rename map in reverse).
- **Normalized full-tree diff is the convergence gate:** CI applies §2.1's inverse rename map
  and requires the shared source/test trees to match. The ABI corpus independently catches wire
  drift only for its covered fixtures; it cannot prove source convergence or adapter parity.

The `Sync/` copy is partial by design (amended 2026-08-12, approved 2026-08-14): four files
deliberately did **not** move and remain app-side singletons, outside the drift policy above —
`RemoteIntelligence.swift` (§5.1), `CredentialProvider.swift`, `RunnerCredentialVault.swift`
and `RunnerPoolClient.swift` (the latter three claimed by §5.10 at Phase 11). The convergence
gate at `tools/hydrangea-convergence/` encodes that file-level mapping and enforces it, so
"which side owns this file" is checked by CI rather than remembered.

Phase 7 does not narrow that carve-out: the runner-pool account remains a byte-pinned sentinel with
no persistence source ID until Phase 11. The gate now maps 275 shared source/test/fixture pairs —
including the complete round-trip source twin and both raw marker-fixture twins — with 10
documented exclusions. Fixture pairs compare raw bytes; the normalizer never rewrites their JSON.

`Sources/NucleicProtocol` has a second, narrower carve-out on the same principle (recorded
2026-08-22): `PullRequestHandoff.swift` and `PullRequestReview.swift`, plus their two suites in
`Tests/NucleicProtocolTests`, are app-domain pull-request types that live in `NucleicProtocol` only
because the iOS remote links that module and renders its own cards — the reason `ExitPlanMode` and
`PlanReview` are there too. None of it is mesh code, so it does not move to Hydrangea and is named
as a monorepo-side scope ignore rather than left unmapped. Naming them is what keeps any *other*
new file in that directory failing the gate.

This keeps the parallel period safe but not free — every moved-code change is applied twice.
That cost is the schedule pressure for §5's phases: each phase permanently shrinks the
double-maintenance surface.

*Note (2026-10-09):* the parallel period ended at the Phase 8 cutover (structural half, on its
branch) for every pair except the projection (Phase 12) and the ABI corpus (Phase 13); the reduced
`tools/hydrangea-convergence/check.py` guards only those.

### 8.3 The flip

When §5.1–5.7 are complete (the app consumes `HydrangeaNode` for mesh, durability, locks,
transfer, mirror, dispatch):

1. Monorepo deletes `Sources/NucleicProtocol`, `Sources/NucleicTailnet`,
   `Sources/NucleicCore/Hydrangea`, `Sources/NucleicCore/Cast`, the moved `Sync/`, `Transfer/`,
   `Mirror/` files, and `Tests/NucleicProtocolTests` + `Tests/NucleicHydrangeaTests`.
   `NucleicRemoteProjection` is deliberately **not** in that list: its monorepo copy is live iOS
   app source under `ios/NucleicRemote/.../Views/Transcript` using the module's internal types, so
   it survives this flip and is deleted at Phase 12 instead (§5.12 as-built).
2. The app consumes the package as a SwiftPM **path dependency on `hydrangea/`** — the projected
   prefix stays the single source of truth, cross-cutting changes stay atomic in the monorepo,
   and the projection keeps carrying them to the child. Switching to an external URL/tag
   dependency is a later, optional step for when co-development slows.
3. The ~190 monorepo files importing `NucleicProtocol` are rewritten to `HydrangeaProtocol` by
   the §2.1 script in the same commit.
4. After §7.4's cutover gate passes, negotiated v2 discriminator emit is activated in this same
   release together with §7.4's safe local dual-writes; v1 connections and all legacy decoders
   remain supported.
5. The projection continues unchanged — `hydrangea/` remains the child prefix for docs and any
   code still co-developed; the *copies* are what disappear.

After the flip the monorepo cannot silently fork Hydrangea: there is nothing left to fork.

## 9. Phasing summary & risks

Every phase ends shippable (decision 3): monorepo app green, package tests green, product
releasable. Dependencies run downward unless noted.

| # | Phase | Ships | Depends on |
| --- | --- | --- | --- |
| 0 | Target rename (§2.1) + projection entry (§8.1) | Renamed package, 432 tests green; child repo live and syncing | — |
| 1 | Mesh adapters, identity/pairing, transports move (§5.1–5.3) | `HydrangeaMesh` target; app hand-wires it (proves behavior-neutral move) | 0 |
| 2 | `HydrangeaNode` facade v1 (§3; checkpoints §9.1) | App replaces `startSyncServer`/`startPeerClient`/producer wiring with `node.start()` | 1 |
| 3 | Lock wiring internal (§5.7) | Lock protocol code leaves the app | 2 |
| 4 | Transfer engine (§5.4) | `HydrangeaTransfer`; payload delegate | 2 |
| 5 | Mirroring (§5.5) | `HydrangeaMirror`; format ownership | 2 |
| 6 | Dispatch/parked/rebalance scheduler (§5.6) | `HydrangeaContinuityTests` exists; dispatch via delegates | 2 |
| 7 | Persistence import (§5.8, §6) | Eight verified node-owned sources under `durabilityStoreRoot`; frozen envelope-v1 and real-GRDB upgrade→downgrade→upgrade gates | 2 (uses 3–6 stores as they land) |
| 8 | **Repo + ABI cutover** (§7.4, §8.3) | Copies deleted; app path-depends on `hydrangea/`; negotiated v2 emit and safe local dual-writes activate. **Complete 2026-10-10.** Structural cutover done 2026-10-09 (copies deleted, path dependency, imports flipped; HydrangeaTestSupport (test-only product) added at cutover); after the fleet gate was confirmed 2026-10-10 the four activations' runtime switches default **on** (explicit off-word = per-device kill switch) | 3–7 + cutover gate |
| 9 | Blocked ABI remainder (§7.1) | Store-path and v2-sealing renames after their safety designs are approved. Designs approved and landed 2026-08-22 (§7.1.1, §7.1.2) with both activations off; what remains is raising `HydrangeaCryptoFloor` and `HydrangeaStoreLocation.newInstallPathActivated` | 8 |
| 10 | Cloud services move (§5.9) | `cloud/` in child; deploys from hydrangea repo | 8 |
| 11 | `hydrangead` (§5.10) | Daemon binary replaces `nucleicd` in runner image | 8 (wants 10) |
| 12 | iOS phone profile (§5.11) | Phone consumes the SDK | 8 |
| 13 | Windows / `HydrangeaProtocolC` (§5.12) | C ABI target in package | 8 |

Phases 3–7 are parallelizable after 2; the facade is the critical path. Phases 10–13 are
independent of each other.

**Unified-projection delivery track (approved 2026-09-03).** The extraction phase numbers above
remain historical and unchanged. The new, ordered projection Phases 1–7 run as the separate
roadmap in §10.14: protocol/store, product fold, owner publisher/router, Mac cutover, iOS cutover,
mixed-version enforcement, then one-release legacy cleanup. It is one long-lived branch and one
PR through Phase 6; retiring the *authoring and reading* of dual-emitted fields after the release
cycle is a separate follow-up PR. Their v1 encode/decode and golden fixtures are permanent, per the
frozen-corpus rule in §7.3.

Phase 7's naming reconciliation is now explicit: `durabilityStoreRoot` means the store directory
the launch resolver hands back (§7.1.2) — `<support>/carbon` on every install to date — while the
new persistence documents live below its `hydrangea/` child. The runner-pool credential remains in
Phase 11 with the runner personality; Phase 7 neither imports it nor treats it as an optional
ninth gate.

**Evacuation and resuscitation (scheduled 2026-09-26; not started).** Both belong to this SDK.
[AGENT_EVACUATION.md](../../docs/AGENT_EVACUATION.md) moves every session off a host that is
leaving; [AGENT_RESUSCITATION.md](../../docs/AGENT_RESUSCITATION.md) recovers the sessions of a
host that died. Evacuation's sweep, trigger policy and run record live in a new
`HydrangeaNode/Evacuation/` directory beside `Dispatch/`, and the app supplies session facts
through an optional `HydrangeaEvacuationDelegate`. The capability is keyed by that delegate, not by
`Profile`, which governs dispatch only (§5.6). Resuscitation's `ResuscitationMonitor` and
`SessionResuscitator` also live in the node, and its owner-generation fence persists through a
port the node defines and the app implements, like `HydrangeaTransferPersistence`. Neither feature
is an extraction phase in the table above. Each has its own phasing
([AGENT_EVACUATION §4](../../docs/AGENT_EVACUATION.md#4-phasing),
[AGENT_RESUSCITATION §10](../../docs/AGENT_RESUSCITATION.md#10-phasing-ordered-work-queue)), and
until Phase 8 each new node file needs an app twin. Phases 11–13 set their reach on each platform.
Developers rehearse both with drills
([AGENT_EVACUATION R19](../../docs/AGENT_EVACUATION.md#r19-drills-rehearsing-emergencies)). The
seam is an optional `drills` field on `HydrangeaNode.Configuration`, nil by default, so a node does
nothing drill-related unless its host opts in; Nucleic opts in only in `dev`-channel builds. The
simulated condition source, the fault points and an owner-only control endpoint live in
`HydrangeaNode/Drills/`. `hydrangea-drill`, the command-line tool that drives that endpoint, will
be the package's first developer executable, beside the planned `hydrangead` (Phase 11).

> REVIEW: Phase 2 is still too large to be a credible single shippable change: it simultaneously
> replaces server lifecycle, ten client handlers, replication wiring and the producer, all with
> new actor isolation. Split it into releasable compatibility checkpoints (node-owned server;
> node-owned client/correlation; replication/producer) with the old adapter path retained until
> each checkpoint passes app-level start/stop/race tests. The public end state remains one
> `HydrangeaNode`; this is implementation staging, not a second facade.
> Resolved by §9.1 (2026-08-12, approved 2026-08-14).

### 9.1 Phase 2 checkpoints

Phase 2 remains one public `HydrangeaNode`, delivered through three internal compatibility
checkpoints. From 2a onward the app constructs that node; there is no server-only or producer-only
facade. During the migration an app-internal, launch-snapshotted `HydrangeaNodeRollout` selector had
four cumulative values — `.legacy`, `.server`, `.client`, `.replicationProducer` — persisted at
`nucleic.hydrangea.nodeCheckpoint`, with `NUCLEIC_HYDRANGEA_NODE_CHECKPOINT` as the test/canary
override. *(Corrected 2026-08-18 — past tense throughout this paragraph. The selector, all four
values, the defaults key and the environment override were deleted at retirement; see the
**Retirement** record immediately below. Nothing in either tree reads any of them.)* A value
selected one complete ownership boundary for the process lifetime; independent booleans and live
switching were forbidden because they permit two owners of a listener, client or ticker. This
selector and the temporary adapter hooks were never SDK API. Each new value shipped dark beside the
immediately preceding value, became the default only after its gate below passed, and could be
reverted by selecting that preceding value and restarting; the displaced adapter was deleted only
after the checkpoint was accepted. After 2c, the selector and all three adapter paths disappear and
`node.start()` / `node.stop()` are unconditional — executed exactly so, as recorded next.

**Retirement (executed 2026-08-16 → 2026-08-18).** The scheduled cleanup ran, in fourteen commits
from `390872e3c` to `52bb6ec91` (stage 1: `390872e3c`, `d6340a016`, `42d10b47a`, `df67d247e`,
`acf48d9dd`, `c169a1ab1`, `cbd356c4b`, `bdf7363e4`, `774bbee8d`; stage 2: `09fff7c8e`, `f4a65e23f`,
`05d509572`, `a6678ad02`; adversarial-verification fixes, comment-only: `52bb6ec91`).

- **Gone whole.** The `HydrangeaNodeRollout` selector and all four of its values —
  `.legacy`, `.server`, `.client`, `.replicationProducer`; the derived `HydrangeaDurabilityRoute`
  switch (`.compatibilityService` / `.node`) and every predicate that read it; the defaults key
  `nucleic.hydrangea.nodeCheckpoint` and the environment override
  `NUCLEIC_HYDRANGEA_NODE_CHECKPOINT`; and `Tests/NucleicCoreTests/HydrangeaNodeRolloutTests.swift`.
- **Every phase's displaced adapters are deleted**, not merely made unreachable: 2a's
  `legacyStartSyncServer` / `legacyStopSyncServer` and their legacy bring-up and teardown bodies;
  2b's app-owned `peerClient` / `startPeerClient` / `stopPeerClient` and the app-side waiter maps;
  2c's `compatibilityHydrangeaService` and `HydrangeaCompatibilityProductionGate`; Phase 3's app
  lock-answering stack (§5.7); Phase 4's `compatibilityTransferEngine()` and
  `routedPeerOpenTransferIfCapable(_:)` (§5.4); Phase 5's app-installed `TranscriptSyncCoordinator`,
  `transcriptSyncTicker` and the mirror-ownership predicate (§5.5); Phase 6's app rebalancer and
  legacy dispatch drain (§5.6). The package's ownership-predicate vocabulary
  (`clientOwnership` / `durabilityOwnership` / `mirrorOwnership` / `compatibilityHook`) went with
  them, and the selector's `compatibility*`-prefixed symbol names were renamed away in `f4a65e23f`
  — the compatibility lease is now **`HydrangeaClientLease`**
  (`Node/Client/HydrangeaClientLease.swift`, both trees). No symbol in either tree still carries
  that prefix — forms 2, 3, 7 and the first A6 form are what prove it. The `compatibility` matches
  that do survive a case-insensitive sweep of `Sources`/`Tests` in both trees are prose in unrelated
  contexts (wire back-compatibility comments, a Unicode `precomposedStringWithCompatibilityMapping`
  call, a deprecated credential-delegate forwarding note) plus three identifiers with no rollout
  lineage: `parsesMultiBucketResponseWhenCompatibilityViewIsAbsent`,
  `compatibilityRequiresTheSameRenderingInputs` and that Unicode API.
- **`node.start()` / `node.stop()` are unconditional.** `startSyncServer`
  (`AppStore.swift:15653–15659`) prepares the dispatch store, builds the node, restarts transports,
  `await node.start()`, then folds the diagnostics snapshot — no switch, no arms. `stopSyncServer`
  (`:16323–16327`) guards only on `hydrangeaNode` being non-`nil`, then `await hydrangeaNode.stop()`
  and folds. That is the whole of the §9.1 end state, in nine lines of code.
- **Persisted values are inert; no migration was written and none is needed.** An unrestricted
  repo-wide sweep (`rg -uu`, all file types, `.git` and `.build` excluded) for
  `nucleic\.hydrangea\.nodeCheckpoint` and `NUCLEIC_HYDRANGEA_NODE_CHECKPOINT` returns **zero code
  hits in either tree** — the only surviving occurrences anywhere are the prose of this section. A
  stale defaults value written during the canary, or an exported environment variable still sitting
  in someone's shell, is therefore **read by nothing**: dead bytes in the user domain, not a latent
  alternate route. Nothing needs to be unset, cleared or migrated on upgrade.
- **Rollback is `git revert` of the retirement commits — say it plainly: there is no runtime
  rollback.** No environment variable, no defaults key, no selector value, no dark arm to
  re-enable, no restart that changes behaviour. Reverting the fourteen-commit range above is the
  entire procedure, and it is a code change plus a rebuild and redeploy. This is the deliberate end
  of the displaced-adapter pattern, not an oversight in it. *(Phase 7's GRDB `mesh_dispatch`
  **data**-rollback arm is a different mechanism and is untouched: the table is still readable and
  `DualWriteMeshDispatchStore` is still constructed (`AppStore.swift:3309`). See §6.3 and
  `docs/HYDRANGEA_QUEUE.md` §5.)*
- **Convergence at the end state.** `tools/hydrangea-convergence/check.py` reports
  `SUMMARY 274 PASS, 0 DRIFT, 274 checked (0 missing, 0 unmapped); 10 documented exclusions` —
  the §8 twinning invariant held across the entire retirement, and `check.py` itself was
  byte-unchanged across it, since `cbd356c4b`. *(Both figures are the 2026-08-18 end state and are
  left as the record of it. Later slices added twins and bumped the manifest counts with them:
  278 at `b9a7e0e17`.)*

**End-state grep record.** These are the forms that constitute the proof, **as amended during
implementation**; they, and not the blueprint's originals, are the record. Every one was re-derived
from HEAD on 2026-08-18 and returns **no hits**:

```text
 1  rg -n 'HydrangeaNodeRollout|hydrangeaNodeRollout|nodeCheckpoint|NUCLEIC_HYDRANGEA_NODE_CHECKPOINT' \
       Sources Tests hydrangea/Sources hydrangea/Tests
 2  rg -n 'HydrangeaDurabilityRoute|hydrangeaDurabilityRoute|compatibilityService' Sources hydrangea/Sources
 3  rg -n 'compatibilityHydrangeaService|startCompatibilityHydrangeaProducer|HydrangeaCompatibilityProductionGate' \
       Sources Tests
 4  rg -n 'func hydrangeaLock(WouldBlock|Acquire|Release)|remoteLockSessions|RemoteLockSession' \
       Sources/NucleicCore/AppStore.swift Sources/NucleicCore/AppStore+HydrangeaNode.swift
 5  rg -n 'peerClient|startPeerClient|legacyStartSyncServer|legacyStopSyncServer' \
       Sources/NucleicCore/AppStore.swift
 6  rg -n '_?compatibilityTransferEngine|routedPeerOpenTransferIfCapable|routedPeer' Sources/NucleicCore
 7  rg -n 'clientOwnership|durabilityOwnership|mirrorOwnership|durabilityIsNodeOwned|compatibilityHook' \
       Sources hydrangea/Sources
 8  rg -n 'chatStartedWaiters|projectCreatedWaiters|compatibilityDispatchChatToMesh|compatibilityRetryQueuedMeshDispatches' \
       Sources --glob '!Sources/NucleicCore/Node/**'
 9  rg -n 'sweepHydrangeaRebalance|rebalanceHydrangeaSession|hydrangeaRebalanceCooldown' \
       Sources/NucleicCore --glob '!Sources/NucleicCore/Node/**'
10  rg -n 'HydrangeaNode2aMigrationHook|nodeServerWillStop' Sources Tests hydrangea/Sources hydrangea/Tests
A6  rg -n 'compatibilityService|compatibilityHydrangeaService' Sources Tests hydrangea/Sources hydrangea/Tests
A6  rg -n 'appendLockLedgerRecord|hydrangeaLockFenceSatisfied|remoteLockSessions' \
       Sources --glob '!Sources/NucleicCore/Node/**'
A4  rg -n 'legacyStartSyncServer|legacyStopSyncServer|legacyStartTailnetNode|legacyStopTailnetNode|legacyRespondToMacPairing|legacyBeginPairing|legacyEndPairing|legacyResetHydrangeaMeshConfig' \
       Sources Tests hydrangea/Sources hydrangea/Tests
```

Four amendments are load-bearing and are recorded here so a later reader does not "restore" the
originals and conclude the retirement is incomplete:

- **Forms 8, 9 and the second A6 form must be Node-scoped** (`--glob '!Sources/NucleicCore/Node/**'`).
  Unscoped they match the node-owned implementations of exactly the behaviour the phases moved into
  the node — the *goal*, not a residue of the app arms — and so return hits at a correct end state.
- **Form 5 must stay scoped to `AppStore.swift`.** Its `peerClient` term is an app-property name
  that is also an ordinary local identifier for the unrelated mesh `PeerClient` transport. Widened
  to `Sources Tests hydrangea` it returns some two dozen hits in `Sync/PeerClient.swift`,
  `CastSyncTests.swift` and `PeerTransferChannelTests.swift` (and their convergent twins), none of
  them the retired app-owned property. The retired property is proven gone by form 5 as scoped.
- **A4's original `\blegacy[A-Z]\w*` prefix form is over-broad and is superseded** by the
  eight-name form above. The prefix form returns roughly 100 hits across some fifteen unrelated,
  pre-existing identifiers (`legacyDialect`, `legacyImage`, `legacyShell`, `legacyByID`,
  `legacyLock`, `legacyDispatchStore` and nine more) that have nothing to do with the rollout. The
  eight names above are the four 2a bring-up/teardown methods and the four legacy pairing and
  mesh-config methods that the prefix form was reaching for; they return no hits at all, and the
  only surviving occurrences of any of them anywhere are the prose citations in this document.
- **Path scoping.** The blueprint wrote the A4 and A6 forms over `NucleicApp/`, `nucleicd/` and
  `nucleic-hostd/` as if they were top-level directories. They are not — they live under `Sources/`,
  and the originals fail with `No such file or directory` rather than proving anything. The forms
  above are re-scoped to `Sources Tests hydrangea/Sources hydrangea/Tests`.

**Two open engineering notes for a selector-less world**, left by the adversarial verification and
recorded here because neither is retirement work: (1) **RESOLVED 2026-08-18:** the six
`SyncHostBridge` hydrangea defaults were deleted and every conformer now supplies explicit live or
inert witnesses, so dropping the app's node-backed implementations is a compile-time failure; and
(2) **RESOLVED 2026-08-18:** the Orchestra
`AppStoreTests.supervisorRow*` pair (`supervisorRowSignalsAttentionWhileItsWorkerIsBlocked()`,
which hung deterministically, and `supervisorRowRollsUpEveryWorkerAttentionState()`, which failed)
was a pre-existing defect unrelated to this work — introduced 2026-08-07 by merge `76b8cd06d5` —
and was repaired, test-only, by `e865fbe81e`: the hang was a self-deadlocking
`awaitOpenSessionSettled` on a gate the test itself held shut, replaced by a transcript-readiness
wait; the failure was a fixture ending on a clean `.completed` outcome, which production
deliberately stamps Done and short-circuits past disposition classification, replaced by
`.maxTurns`. Re-verified 2026-08-25: the suite completes without wedging (~82–86 s, three
consecutive runs).

**2a — node-owned server.**

- **Takes over.** The node absorbs the launch edge that currently calls `startSyncServer`
  (`Sources/NucleicCore/AppStore.swift:14887`); identity and paired-store load, `SyncHost`
  construction, listener selection, relay/tailnet/LAN parallel bring-up, failure collection,
  abandon/retry loop and the server commit point (`AppStore.swift:14897–15071,
  15073–15080`); and the server-owned halves of stop — in-flight cancellation and pairing
  rejection, then host/listener/transport teardown (`AppStore.swift:15756–15761,
  15784–15804`). Inbound confirmation, pairing-window lifetime and paired-device refresh become
  node API/delegate traffic rather than direct store access (`AppStore.swift:16189–16210,
  16231–16283, 16314–16319`). The existing call to
  `startPeerClient` at `AppStore.swift:15072` is the deliberate boundary: after a successful node
  server commit, a temporary migration hook starts the unchanged app adapter for 2b.
- **App afterwards.** `AppStore` still constructs and installs the peer client, owns its presence
  tasks and correlations, binds replication, constructs `HydrangeaService`, and drives the
  producer. Pairing presentation/approval remains app UX through `HydrangeaHostDelegate`; it no
  longer owns identity, the paired-device file or listener state. Transport status is folded from
  node diagnostics rather than written directly.
- **Compatibility path.** `.server` selects the node server plus the temporary post-commit client
  hook; `.legacy` runs the retained `startSyncServer` / `stopSyncServer` adapter end-to-end. The
  hook is migration-only, module-internal and DTO/actor-shaped — it is not a closure added to the
  public `Configuration` or `Delegates` surface forbidden by §4.
- **Gate.** App-level lifecycle tests run both values and require: (a) start→stop→start while a
  tailnet login or `host.start` is suspended leaves exactly one committed host/listener set, honors
  the stop at both commit checks and re-reads methods changed mid-start; (b) one child-listener
  failure degrades to its health row while healthy children keep the node running, whereas no
  viable listener leaves it off with `lastError`; and (c) pairing mid-restart fails the old pending
  confirmation closed, clears its QR, ignores a stale approval, reloads the durable paired-device
  store and permits a fresh pairing on the new host generation.

**Ships:** node-owned identity, pairing, `SyncHost`, listeners and transport diagnostics with the
app still releasable on the legacy peer-client/replication/producer adapters.

**2b — node-owned client and correlation.**

- **Takes over.** Against the node's committed host generation, the node builds `PeerClient` and
  LAN discovery, installs roster, runner-credential, credential, intelligence, cast, revert,
  `chatStarted` and `projectCreated` handlers, starts the client and publishes it only after the
  post-start race guard (`AppStore.swift:15811–15915`). It replaces `peerPresenceTask` with its
  typed peer event stream and owns the address/path lifecycle (`AppStore.swift:15946–15961,
  15971–16028`) and matching client-side stop slices (`AppStore.swift:15762–15763,
  15775–15783`). Outbound join and revoke/leave reconciliation move with the client
  (`AppStore.swift:16211–16229, 16286–16312`). Request-ID state and outcome delivery move with it:
  today's waiter maps (`AppStore.swift:1592–1595`), outcome handlers
  (`AppStore.swift:18700–18708`) and timed send/wait paths (`AppStore.swift:18721–18757`) become
  node-internal correlation; app work is reached through the named §3.3 delegates and events.
- **App afterwards.** The app still supplies credential, intelligence, dispatch and host delegate
  answers and folds peer events into UI state; the per-presence app work currently embedded at
  `AppStore.swift:15949–15959` becomes a temporary event consumer. It owns transcript mirroring
  and its periodic trigger (`AppStore.swift:15916–15926, 15962–15969`), the Hydrangea replication
  binding/head observer
  (`AppStore.swift:15927–15945`), both reconciliation triggers (`AppStore.swift:15959, 15968`),
  `HydrangeaService` construction and the producer. Peer lock-authority answering also remains on
  `SyncHostBridge` until phase 3.
- **Compatibility path.** `.client` selects node-owned server + client; `.server` retains the
  checkpoint-2a node server but routes its post-commit hook through the old `startPeerClient`
  adapter. Rolling back therefore changes one cumulative selector, never server and client flags
  independently, and never changes ownership in a running generation.
- **Gate.** App-level tests require: (a) start→stop→start with suspension in handler installation
  or `client.start()` never publishes a half-installed or orphan client, and a late presence stream
  cannot repopulate state after stop; (b) pairing a peer Mac mid-restart either completes wholly on
  the old generation or fails `.meshOffline`, never mutates the new generation's store, and the
  reconnected peer appears once; and (c) a `chatStarted` or `projectCreated` reply racing stop,
  timeout and restart resumes at most its matching request, while a late old-generation reply
  cannot satisfy a reused/new-generation waiter.

**Ships:** node-owned dialer, peer lifecycle, handler installation, presence stream and request-ID
correlation, with replication, durability production and subsystem delegates still app-backed.

**2c — node-owned replication and producer.**

**Status (amended 2026-08-14, approved 2026-08-14).** Executed 2026-08-14: the checkpoint landed
with its gate below green, the compiled ceiling rose to `.replicationProducer`, and the default was
promoted `.server` → `.client` — the post-gate promotion checkpoint 2b earned. `.replicationProducer`
ships dark beside `.client` pending acceptance of its own gate; rollback remains a selector change
plus restart, and both displaced adapters stay until that acceptance.
Accepted by owner 2026-08-14: the checkpoint-2c gate is accepted and its cleanup is authorized and
scheduled as the next work item — promoting the default `.client` → `.replicationProducer`, deleting
both displaced adapters, and retiring the rollout selector so that `node.start()` / `node.stop()`
become unconditional. Step 1 of that cleanup landed 2026-08-14: the un-overridden default is now
`.replicationProducer`, so it is the shipped path rather than a dark one; deleting both displaced
adapters and retiring the selector remain the scheduled later step, and an explicitly persisted
`.client` / `.server` (environment or defaults) remains the rollback.

- **Takes over.** The node constructs the durability service and its escrow/recovery/owner-device
  dependencies (`AppStore.swift:1336–1353`); activates the peer transport and head observer
  (`AppStore.swift:16783–16801`), owns the presence/periodic reconcile edges
  (`AppStore.swift:16815, 16824`) and their reconcile/head-push/transport-class helpers
  (`AppStore.swift:17071–17097`), and deactivates that transport with the client generation
  (`AppStore.swift:16601–16603, 16647–16649`). It also installs both head-advance broadcasts and the
  single ten-second ticker (`AppStore.swift:16928–16958`) and serves heads/manifests/shards without
  an app bridge (`AppStore.swift:18807–18822`). The ambient closure wiring remains private inside the
  node; only the batch-shaped durability delegate crosses the §4 facade.
- **App afterwards.** `AppStore` implements `HydrangeaDurabilityDataSource` by mapping live,
  non-terminal, non-archived, non-transferring controllers and projects
  (`AppStore.swift:16981–17037`, conformed at `AppStore+HydrangeaNode.swift:417–425`), then consumes
  node events/diagnostics; it no longer owns a replication transport, observer or ticker.
  Transcript mirroring remains until phase 5. Lock
  authority is explicitly not smuggled into this checkpoint: the app still answers would-block,
  acquire and release, including remote-session authorization (`AppStore.swift:18828–18914`),
  until phase 3 moves that policy with its typed lock-context/worktree hooks.
- **Compatibility path.** `.replicationProducer` selects the complete node; `.client` leaves the
  node-owned server/client in place but retains `AppStore`'s `compatibilityHydrangeaService`,
  replication and producer adapter. The two paths use separate process-lifetime service instances
  selected before startup — never dual producers or dual head observers — and rollback is `.client` plus restart.
  The remaining direct-`peerClient` compatibility audit shipped with 2c rather than later because
  promoting the default to `.client` made every one of those paths default-reachable: `proxyArbitrate`
  is the exemplar — its wire lock acquire (`AppStore.swift:7383`) must reach the node's client
  through the routed helper (`AppStore.swift:17163`) or it dials a client the app no longer owns.
- **Reconcile-edge split** (amended 2026-08-14, approved 2026-08-14). The two edges the app
  installs with the peer client — the presence loop and the 90-second ticker — each drive *two*
  reconciles: `reconcileTranscriptSync` (transcript mirroring, a phase-5 property that stays
  app-side) and `reconcileHydrangeaSync` (durability, node-owned at this checkpoint)
  (`AppStore.swift:16814–16815, 16823–16824`). 2c therefore splits each edge rather than moving it
  wholesale: under `.replicationProducer` the app still installs its transcript coordinator and
  90-second transcript ticker, and only the Hydrangea half becomes the node's own reconcile. 2b's
  "both reconciliation triggers" names that same pair before the split.
- **Displaced adapters** (amended 2026-08-14, approved 2026-08-14). 2c displaces *two* adapters,
  not one: the legacy replication block inside `startPeerClient` (`AppStore.swift:16783–16801`) and
  the checkpoint-2b compatibility-lease slice through which app-owned callers still reach the
  node's client (`Sources/NucleicCore/Node/Client/HydrangeaClientCompatibilityLease.swift:7–203`,
  routed at `AppStore.swift:17099–17287`). Per the preamble's rule both survive until 2c is
  accepted, then are deleted together. A third temporary hook exists in the same spirit and is
  *not* displaced by 2c: an internal durability compatibility port
  (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:215–245`) through which
  app-side callers operate on the node-owned store. It is module-internal and operation-shaped,
  exposes neither the runtime nor the store, is not SDK API, and **narrows with phase 3** — its
  three lock operations (`appendLockEvent`, `remoteLockAuthority`, `lockFenceSatisfied`) are
  deleted when lock wiring becomes node-internal, leaving `producerIsRunning`,
  `produceSessionHistoryNow` and `produceBaseHistoryNow` for the app's §17.4 stage-1 head
  production at the landing site. It **disappears with §5.8**, when the landing site itself moves
  behind the daemon boundary. *(Corrected 2026-08-15: this bullet previously said the port
  "disappears with phase 3". Phase 3 executed and deleted exactly the three lock operations; the
  three durability operations survive, because `landedRequiredHeads(for:)`
  (`AppStore.swift:7023`) is §17.4 stage-1 publication input produced at the landing site, and the
  landing site is app-side merge-queue policy that §5.7 does not move.)*
- **Gate.** App-level tests require: (a) start→stop→start creates one ticker, one head observer and
  one replication transport, a transport restart deactivates replication without stopping the
  mandatory local producer, and full `node.stop()` cancels both; (b) a peer reconnect during a
  suspended producer tick cannot send through the retired client — the tick commits once, its head
  is announced once on the new generation, and reconcile uses only the new peer transport; and
  (c) stop racing head fetch/observer delivery drains or drops old-generation work, while a
  subsequent local-only tick still snapshots the complete delegate batch and never captures a
  transferring session.

**Ships:** `AppStore` replaces server, client/correlation, replication and producer orchestration
with one `HydrangeaNode`; only typed delegates, event folding and the phase-3–7 app seams remain.

**Ordering and unlocked work.** Server precedes client because the client shares the server's
identity/store and uses the just-committed `SyncHost` as its stop-race generation token
(`AppStore.swift:15806–15813`). Client precedes replication because `PeerTransport` and the head
observer capture that exact client (`AppStore.swift:16783–16801`); reversing them would preserve
the ambient cross-owner closures §4 forbids. Producer lands with replication because its two
advance callbacks broadcast over the same peer generation and stop intentionally detaches
replication while local production continues
(`AppStore.swift:16601–16603, 16647–16649, 16928–16958`).

The split refines the phase table's broad “depends on 2” edges. Phase 3 (locks) and phase 4
(transfer) may start after 2b exposes node-owned messaging, but ship after 2c because ledger/head
fences and the transfer-vs-durability claim require the node-owned service/ticker. Phase 5
(mirroring) needs only 2b's client and presence lifecycle and may start and ship then. Phase 6
(continuity) likewise needs 2b's request-ID correlation and dispatch delegates, so it may start and
ship before 2c behind its existing persistence adapter. Phase 7 can begin its identity/pairing
import slice after 2a, but its full node-data-directory release still waits for 2c and consumes the
phase-3–6 stores as they land. Thus 2b, not the end of 2c, releases mirroring and continuity from
the facade critical path; the public end state and phase numbers do not change.

**Top risks** (beyond §7.6's ABI register):

- **Facade big-bang.** Phase 2 replaces the most intricate wiring in `AppStore` (start/stop
  races, commit points, single-flight guards — `AppStore.swift:14864–15046` is *subtle*).
  Mitigation: the node adopts that code, not a reimplementation; the races stay covered by the
  moved logic and the existing app-level tests run against the node-backed app before the old
  path is deleted.
- **Double maintenance drags** (§8.2). Every month of parallel period costs duplicate ports.
  Mitigation: phase ordering front-loads the biggest copies; drift policy is mechanical.
- **Test seams.** Continuity/dispatch tests currently ride `AppStore` + GRDB + git fixtures
  (README "Seams"). Phase 6 must build the delegate-based test harness before deleting the
  app-side coverage, or dispatch regressions go dark.
- **iOS divergence.** The phone's existing client code may have quietly forked behavior;
  phase 12 needs a wire-conformance pass against the corpus, not just a compile.

### Open questions for the owner

1. §3.6's API-shape choices: delegate struct vs. per-subsystem injection; split host delegate
   by scope; one event stream vs. per-topic; error taxonomy.
   Resolved 2026-08-14: recorded in §3.6 (as-built shape ratified; host-delegate scope split
   scheduled near-term; error taxonomy decided with the daemon control protocol).
2. Crypto migration (§7.1): does “old peers remain readable” prohibit producing v2-sealed blobs?
   If not, define the separate crypto capability/fleet floor and cleartext blob envelope before
   choosing new HKDF spellings.
   Resolved 2026-08-14: recorded in §7.1's crypto REVIEW (negotiated crypto capability/fleet floor
   with the cleartext version marker as prerequisite). Designed and implemented 2026-08-22: §7.1.1,
   `HydrangeaCrypto.BlobVersion` and `HydrangeaCryptoFloor`, reader shipped with the writer gated.
3. Daemon execution (§5.10): does `hydrangead` carry a Nucleic runtime adapter, reverse-RPC to a
   companion executor, or stop promising runner execution? Likewise, does `nucleic-hostd` move
   or remain a monorepo executable linking the SDK?
   Resolved 2026-08-14: recorded in §5.10's REVIEW (reverse RPC to a companion Nucleic executor;
   `nucleic-hostd` stays a monorepo executable linking the SDK).
4. Windows (§5.12): move the `NucleicRemoteProjection` dependency, or split its exports from
   `HydrangeaProtocolC`? Cloud (§5.9): how is ownership transferred from the three existing
   subtree children without losing their independent history?
   Resolved 2026-08-14: recorded in §5.12's REVIEW (move the projection surface before phase 13)
   and §5.9's REVIEW (explicit freeze → import → verification transition).
5. Transfer/locks (§3.3): approve the extensible backend-payload format and the proposed
   lock-context/worktree-preparation calls before their phases. Licensing (README) separately
   gates any future visibility change of the child repo (§8.1).
   Resolved 2026-08-14: the transfer/lock halves are recorded in §3.3's two REVIEWs (versioned
   opaque backend-payload item; `lockContexts()`/`prepareWorktreesForLockGrant(_:)` approved as
   sketched). The licensing sentence **stays OPEN** — the child repo's visibility remains gated on
   a separate licensing decision, and it is the only remaining open item in this list.

## 10. Unified projection layering

> **Status (2026-09-03): APPROVED PHASE-0 DESIGN; implementation has not started.** This section is
> normative for the local/peer UI-parity work. It was derived from the six reports under
> `docs/parity-audit/raw/`; current-code anchors were rechecked against this worktree. No Swift
> implementation is part of Phase 0.

> **Owner decision (2026-09-03) — one projection for every origin.** A locally owned session does
> not receive a privileged UI model. Its owner publishes the same wire DTOs into the same
> host-qualified store used for a peer, under the local Mac's real host id. Local is a loopback
> transport choice, not a nullable ownership state.

### 10.1 The six layers

Data moves in one direction. **Layer 1, Hydrangea**, defines generic wire additions, the
schema-blind `HydrangeaProjectionStore` (rows) and `HydrangeaSessionContentStore` (open-session
content), and opaque extension carriers. **Layer 2, `NucleicProjection`**, decodes Nucleic facets
and folds store rows *and content state* into UI-facing projects, sessions, worker trees,
approvals, rollups and open sessions. **Layer 3, `NucleicCore` on Mac**, remains the authority: it
authors summaries/facets, serves commands, feeds local loopback and peer events into both stores,
and implements the product app-message delegate. **Layer 4, `NucleicApp`**, renders only Layer-2
output and sends intents through one owner router. **Layer 5, iOS**, links Layers 1 and 2, feeds
the same stores from `HostConnection`, and renders the same rows plus mobile-specific layout.
**Layer 6, enforcement**, rejects product vocabulary in Hydrangea and origin branches in the UI.

> **Design-author correction (2026-09-04) — the local feed is unconditional.** Layer 3's broadcast
> helper (`AppStore.broadcast(_:)`) always applies the event to this Mac's own projection and
> content stores, and only its peer fan-out depends on a sync server being attached — so no caller
> may skip constructing a DTO because no phone is connected, which would blind the loopback along
> with the wire.

> **Design-author correction (2026-09-03) — the fold has two generic inputs, not one.** An earlier
> draft said Layer 2 folds “store rows plus four viewer overlays,” which cannot produce a chat
> pane: the row store holds no transcript, readiness, tool summaries, revert epoch, live stall,
> activity or token tally, and the detail UI needs all of them
> (`Sources/NucleicCore/AppStore.swift:898–909`, `:16032–16045`). Rather than smuggle a
> controller back into Layer 4, Layer 1 gains a second, equally schema-blind store for
> **open-session content** (§10.8.1). “Layer 4 renders only Layer-2 output” is retained verbatim;
> what widened is Layer 2's input, which is now `(rowSnapshot, contentSnapshot, overlays)` and is
> still a pure function of them. `UX_MACOS.md`'s “scoped transcript stream” is that content store's
> feed, not an escape hatch.

The boundary is deliberately asymmetric: Hydrangea may derive a generic parent/child tree and a
per-project pool, but it cannot derive “Orchestra,” “autoship,” “nvrsion,” a card action, or a
Nucleic badge. Nucleic may interpret its own facet namespaces but cannot reach back into an
owner-only `SessionController` to complete a view. The current split fails both rules: remote wire
summaries lose lineage in `SessionSummary.init(wire:hostID:)`
(`Sources/NucleicCore/AppStore.swift:411–430`), while UI helpers read the local `summaries` pool
(`Sources/NucleicCore/AppStore.swift:11065–11190`).

> **Owner decision (2026-09-03) — older hosts are hard-blocked per host.** A connected peer that
> does not advertise `canServeUnifiedProjection` contributes no project or session rows. Its only
> sidebar representation is “Update Nucleic on <Mac>.” The same rule applies on iOS; partial,
> plausibly-correct rendering is forbidden.

> **Design-author correction (2026-09-03) — readiness is two capabilities, and it gates movement
> too.** `canServeUnifiedProjection` is a Hydrangea bit and by construction promises no Nucleic
> namespace (§10.7), so a host could advertise it truthfully and still omit `com.nucleic.session`
> and `com.nucleic.project` — a partial modern row, which §10.1 forbids. A second, product-owned
> capability `com.nucleic.projection/v1` is therefore advertised inside the peer facet map, and
> **Nucleic admits a host's rows only when both are present**. Absent on a v1-dialect peer
> resolves to the update row, never to a half-populated project list. The gate is also applied to
> *movement*, not only rendering: `transferDestinations()`
> (`Sources/NucleicCore/AppStore.swift:20055–20061`) and `meshDispatchPossible(for:)`
> (`Sources/NucleicCore/AppStore.swift:21442–21455`) currently require only connection, ownership
> kind and the transfer/dispatch bit, so a session could be moved to an old host and vanish behind
> the render block. Both candidate sets add the same two-part readiness test (§10.12).

### 10.2 Generic descriptor additions

All added stored properties are optional so a nil-bearing value is omitted and every existing
non-handshake v1 fixture remains byte-identical. A host that advertises
`canServeUnifiedProjection` must populate every value it knows; “optional on the wire” is a rolling
upgrade rule, not permission for a new host to omit required projection facts.

```swift
// HydrangeaProtocol/Sync/WireMessages.swift
public struct SessionSummary: Sendable, Codable, Equatable {
    // existing fields unchanged
    public let workerParentSessionID: SessionID?
    public let workerRootSessionID: SessionID?
    public let dependencyParentSessionID: SessionID?
    public let worktreePath: String?
    public let createdAt: Date?
    public let parentRef: String?
    public let appFacets: [String: JSONValue]?

    private enum CodingKeys: String, CodingKey {
        // existing keys unchanged
        case workerParentSessionID = "workerParentSessionID"
        case workerRootSessionID = "workerRootSessionID"
        case dependencyParentSessionID = "dependencyParentSessionID"
        case worktreePath = "worktreePath"
        case createdAt = "createdAt"
        case parentRef = "parentRef"
        case appFacets = "appFacets"
    }
}

// HydrangeaProtocol/Sync/Dashboard.swift
public struct WireProject: Sendable, Codable, Equatable, Identifiable {
    // existing fields unchanged
    public let rootPath: String?
    public let appFacets: [String: JSONValue]?

    private enum CodingKeys: String, CodingKey {
        // existing keys unchanged
        case rootPath = "rootPath"
        case appFacets = "appFacets"
    }
}

// HydrangeaNode/HydrangeaNodeClient.swift
public struct MeshPeer: Sendable, Codable, Equatable, Identifiable {
    // existing fields unchanged
    public let appFacets: [String: JSONValue]?

    private enum CodingKeys: String, CodingKey {
        // existing keys unchanged
        case appFacets = "appFacets"
    }
}

// HydrangeaMesh/PeerClient.swift (live, non-Codable connection state)
extension PeerClient {
    public struct PeerPresence: Sendable, Equatable, Identifiable {
        // existing fields unchanged
        public var appFacets: [String: JSONValue]?
    }
}
```

Every initializer gives these parameters a default of `nil`. Decoders use `decodeIfPresent`.
Encoders use `encodeIfPresent`; where encoding is synthesized, optional nil retains that behavior.
`SessionSummary`'s hand decoder and explicit coding-key list are the compatibility-sensitive sites
at `Sources/NucleicProtocol/Sync/WireMessages.swift:827–872`; `WireProject` already defaults
additive fields in its hand decoder at `Sources/NucleicProtocol/Sync/Dashboard.swift:107–127`.
`PeerPresence` carries the same map internally after decoding `MeshPeer`; it is not a second wire
schema and has no `CodingKeys`. The current shapes are `MeshPeer` at
`hydrangea/Sources/HydrangeaNode/HydrangeaNodeClient.swift:7–62` and `PeerPresence` at
`hydrangea/Sources/HydrangeaMesh/PeerClient.swift:212–283`; every construction/copy path forwards
the optional map unchanged.

**Two ancestries, two carriers.** An earlier draft carried one `parentSessionID`/`rootSessionID`
pair and derived the Workers tree from it. That is wrong in this codebase: `Session.parentSessionID`
is *worktree/lock* ancestry — set for ordinary nested forks and nil for nvrsion sessions — while
`spawnedBySessionID`/`rootSpawnedBySessionID` are explicitly the distinct *Orchestra worker*
ancestry (`Sources/NucleicCore/Session.swift:70–87`). Worker creation assigns them independently:
`parentSessionID` is inherited from the donated worktree while `spawnedBySessionID` is the
supervisor (`Sources/NucleicCore/AppStore.swift:11379–11395`), so a direct worker of a top-level
chat commonly has `parentSessionID == nil` and `spawnedBySessionID == supervisor`. Folding them
together would hide workers under the wrong row and orphan nvrsion forks.

The wire therefore carries both, under names that cannot be mistaken for each other:

- `workerParentSessionID` / `workerRootSessionID` publish `spawnedBySessionID` /
  `rootSpawnedBySessionID`. **All** Workers nesting, supervisor rollups, top-level-row suppression
  and tree approvals derive from this pair and no other.
- `dependencyParentSessionID` publishes `Session.parentSessionID` — the LOCKING §5 dependency/
  cascade edge. It feeds the dependency tree view and lock attribution only.

The existing `parentSessionID` **name is not reused for spawn ancestry** at any layer. Lineage
conventions are exact and apply to the worker pair: a worker-tree root has
`workerParentSessionID == nil` and `workerRootSessionID == sessionID`; every descendant names its
direct spawner and the same root. `dependencyParentSessionID` is nil at a project branch and has
no denormalized root on the wire (`rootRef` already names the lock domain). A capable publisher
never rewrites either root to the viewer's open row. `worktreePath` and `WireProject.rootPath`
are paths on the **owning host** and may genuinely be nil only for a worktree-less session or a
project kind with no filesystem root. `createdAt` is the real creation instant; legacy nil falls
back to `updatedAt` only for display ordering. `parentRef` is the ref the session branched from and
completes the existing ship-destination derivation without publishing a product-named base branch.

> **Design-author decision (2026-09-03) — roots name themselves.** `workerRootSessionID` equals
> the root's own id rather than nil. This makes partial mirrors and cycle repair deterministic: nil
> means “legacy/unknown,” not both “root” and “unknown.”

> **Design-author decision (2026-09-03, revised) — spawn ancestry and dependency ancestry are
> separate wire fields.** Three optional lineage fields ship, not two. Every projection surface
> that says “tree,” “worker,” “supervisor” or “descendant” means the `worker*` pair; every surface
> that says “dependency,” “cascade” or “lock domain” means `dependencyParentSessionID` plus the
> existing `parentRef`/`rootRef`. A reviewer or implementer who sees a bare `parentSessionID` in a
> projection context should treat it as a bug.

### 10.3 Queued is `SessionStatus`, not `TurnDisposition`

```swift
public enum SessionStatus: String, Sendable, Codable {
    // existing cases unchanged
    case queued = "queued"
}
```

`.queued` means **created and prepared, but parked on a host-side concurrency slot before its turn
starts**. It is current liveness, so it belongs beside `.provisioning` and `.running` in
`SessionStatus` (`Sources/NucleicProtocol/CoreIdentifiers.swift:256–303`). `TurnDisposition`
describes how the most recent turn ended and is cleared when a new turn begins
(`Sources/NucleicProtocol/CoreIdentifiers.swift:308–318` and
`Sources/NucleicCore/SessionController.swift:1841`); using it for a never-started queued worker
would make the previous turn describe the present state. Today Nucleic instead keeps a local-only
`orchestraQueuedWorkers` set and stamps queued workers `.running`
(`Sources/NucleicCore/AppStore.swift:11574`, `:11381`, `:11951`), which is the drift.
The owner stamps `SessionStatus.queued` into every published summary for a prepared or parked
worker, including a re-bound worker whose stored status still describes its previous settled turn.

Compatibility is per connection. `canServeUnifiedProjection` is mirrored into
`WireClientCapabilities`; a host emits `.queued` only when that `Hello` bit is true and otherwise
encodes the same summary with `.running`. This is required because the shipped raw-value decoder is
strict; the existing transfer comment calls out that adding a status can break iPhones
(`Sources/NucleicCore/Session.swift:159–164`). New exhaustive switches treat queued as in-flight:
`isTerminal == false`, `hasTurnInFlight == true`, display name “Queued,” no attention signal.

**Where the down-conversion happens is part of the contract.** There is no such seam today:
`AppStore` emits one shared `HostBroadcast.sessionUpdated`
(`Sources/NucleicCore/AppStore.swift:15501–15510`), each `ConnectionHandler` forwards
`sessionUpdated` and `sessionList` unchanged
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:1082–1085`), and `send` applies only the wire
dialect (`Sources/NucleicCore/Sync/ConnectionHandler.swift:1261–1265`). Left as-is, one queued
worker would be broadcast verbatim to a strict old iPhone and fail its decode.

The design adds a **connection-local outbound summary mapper**:

- `ConnectionHandler` records the client's `canServeUnifiedProjection` bit at handshake, beside
  `grantedScope` and `wireDialect`, as a stored `servesUnifiedProjection: Bool`.
- Immediately before sealing, and after dialect selection, every outbound summary passes through
  one `downConvert(_ summary: SessionSummary) -> SessionSummary`. When the bit is false it rewrites
  `.queued` to `.running` and leaves every other field untouched; when true it is the identity.
- It is applied at **all three carriers**, which is the whole reason it lives at the connection and
  not at the broadcast: `sessionList` (both the `listSessions` reply and the deletion push),
  `snapshot.summary`, and `sessionUpdated`. A mapper that covers only the live update still ships a
  queued row in the cold snapshot.
- Tests assert per-connection behavior with a capable and an incapable client attached to the same
  host simultaneously, across all three carriers, and that no other field differs between the two
  encodings of the same source summary.

The enum choice itself is unaffected: queued remains non-terminal and in-flight, so it never makes
`isTurnDone` or `isQuiescent` true.

> **Design-author decision (2026-09-03) — one bidirectional semantic bit.** The owner-approved
> `canServeUnifiedProjection` spelling appears in both `WireCapabilities` and
> `WireClientCapabilities`. The Welcome direction hard-blocks an old host; the Hello direction
> protects an old strict client from `.queued`. It is one negotiated feature, not two product
> capabilities.

### 10.4 Generic owner verbs

```swift
public enum ClientMsg: Sendable, Equatable {
    case interrupt(SessionID, reason: String?)
    case skipToolCall(SessionID, toolCallID: String)
    case revert(SessionID, toSeq: UInt64)
    case stopBackgroundWatches(SessionID)
    case releaseLocks(SessionID)
}

public struct WireCapabilities: Sendable, Codable, Equatable {
    public let canSkipToolCall: Bool
    public let canRevertSession: Bool
    public let canStopBackgroundWatches: Bool
    public let canReleaseLocks: Bool
}
```

The envelope tags are exactly `"skipToolCall"`, `"revert"`,
`"stopBackgroundWatches"`, and `"releaseLocks"`. `EnvelopeKey` adds
`toolCallID = "toolCallID"` and `toSeq = "toSeq"`; all four use the existing
`sessionID = "sessionID"`, and interrupt reuses the existing `reason = "reason"` key. Decoding
requires the session id and each named non-optional payload, while interrupt uses
`decodeIfPresent(String.self, forKey: .reason)`. Encoding writes required payloads and uses
`encodeIfPresent` for reason, so the legacy interrupt frame is unchanged.

The four booleans default false on decode and in memberwise construction and encode
unconditionally, each gating only its named verb. All require control scope and target the session
on the receiving owner. `skipToolCall` includes the active tool-call id because
`SessionController.skipToolCall(_:)` currently receives a concrete `ToolCall`
(`Sources/NucleicCore/SessionController.swift:2560–2565`); the host resolves that id against the
active session and no-ops or returns `unknownSession`/`malformed` if stale. `revert` uses the
canonical transcript `UInt64` sequence expected by `SessionController.revert(toSeq:)`
(`Sources/NucleicCore/SessionController.swift:2326–2344`). `stopBackgroundWatches` stops every
armed watch for the session, matching `SessionController.stopBackgroundWatches()`
(`Sources/NucleicCore/SessionController.swift:2573–2584`). `releaseLocks` releases that session's
effective holder scope; it never accepts viewer-supplied filesystem paths.

`interrupt` is not a new case semantically. Its encoder omits `reason` when nil, keeping the old
frame byte-identical; its decoder accepts the legacy session-id-only shape. An older host ignores
the additive reason and still interrupts. The reason is owner-authored into the transcript before
the interrupt when understood.

> **Owner decision (2026-09-03) — capability, not origin, gates an action.** UI affordances for
> these verbs depend on the four bits. They never test whether the owner is local. Existing
> `integrate`, remote input attachments, `revertEpoch` and `transcriptReverted` remain in place;
> they are already generic protocol support and are not duplicated.

### 10.5 Tree approvals

```swift
public struct SessionSnapshot: Sendable, Codable, Equatable {
    // existing fields unchanged
    public let treePendingApprovals: [ApprovalRequest]?

    private enum CodingKeys: String, CodingKey {
        // existing keys unchanged
        case treePendingApprovals = "treePendingApprovals"
    }
}

public struct WireCapabilities: Sendable, Codable, Equatable {
    public let canServeTreeApprovals: Bool
}

public struct WireClientCapabilities: Sendable, Codable, Equatable {
    public let canServeTreeApprovals: Bool
}
```

The legacy `pendingApprovals` field remains **own-session only**. On a cold subscription, when
both ends advertise the tree bit, `treePendingApprovals` is non-nil and contains every unresolved
request whose `ApprovalRequest.sessionID` is the subscribed session or one of its descendants in
the owner's current **worker** graph (`workerParentSessionID`/`workerRootSessionID`, §10.2). It is
sorted oldest-first by `createdAt`, with `ApprovalID.rawValue` as the deterministic tie-breaker. An
empty capable snapshot encodes `[]`, not nil; nil means the carrier was not negotiated. Decode is
`decodeIfPresent`, encode is `encodeIfPresent`.

**Matching is host-side.** An earlier draft proposed relaxing only the receiving-side `PeerClient`
filter. That cannot work: a frame the host never sent cannot be recovered by a client, and the host
sends `approvalRequested` only on an exact subscription match
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:1078–1079`). Cold negotiation was likewise
unimplementable through the stated interface — `SyncHostBridge.snapshot(_:sinceSeq:)` takes no
client capability (`Sources/NucleicCore/Sync/SyncHostBridge.swift:40`), `ConnectionHandler` calls
it without one (`Sources/NucleicCore/Sync/ConnectionHandler.swift:483–487`), and the snapshot it
builds carries that one session's approvals
(`Sources/NucleicCore/AppStore.swift:20498–20505`). The design therefore changes the host:

- `SyncHostBridge` gains `func snapshot(_ id: SessionID, sinceSeq: UInt64?, includeDescendantApprovals: Bool) async -> SessionSnapshot?`,
  defaulted to `false` so existing/minimal/test bridges keep compiling, plus
  `func descendantSessions(of id: SessionID) async -> [SessionID]` (default `[]`) as the
  authoritative worker-descendant predicate. Only the owner knows the live graph; no client
  re-derives it to decide delivery.
- `SyncHostBridge` also gains `func pendingApprovals(for id: SessionID) async -> [ApprovalRequest]`
  — the descendant fan-out's own accessor, so assembling a tree snapshot does not take a full cold
  `snapshot` (transcript tail, tool summaries, cursor) per descendant merely to read its approval
  list. It is defaulted to `await snapshot(id, sinceSeq: nil)?.pendingApprovals ?? []`, so a legacy
  or test bridge keeps compiling with identical content at the old cost; a host that can read its
  approval table directly overrides it. The node's server adapter forwards it to the delegate.
- `ConnectionHandler` records the client's `canServeTreeApprovals` bit at handshake and passes it
  as `includeDescendantApprovals`. When false, `treePendingApprovals` is nil and the frame is
  byte-identical to today's.
- The live fan-out builds the `WorkerSessionTree` **once per broadcast**, not once per
  subscription: asking the bridge for each subscribed ancestor's descendants rebuilt the tree from
  the whole session list every time, so a viewer with N open sessions paid N list walks per
  approval. `WorkerSessionTree.init` also uniques on session id (last wins) — its input is a wire
  list from a peer, not a local invariant, and a duplicated id must not trap the host.
- For live requests it sends **one frame per connection** when *any* of that connection's
  subscriptions matches — exact session, or an ancestor of `req.sessionID` per
  `descendantSessions(of:)` — and never one frame per matching subscription. Fail closed to exact
  equality when lineage is unknown.
- `PeerClient` then upserts the received request into **every** local subscription bucket it
  matches (`Sources/NucleicCore/Sync/PeerClient.swift:1536–1539`), so a viewer holding both the
  supervisor and the worker subscription open sees it under both without a duplicate frame. Layer 2
  deduplicates by approval id before presenting. `approvalResolved` remains device-wide and retires
  the id from every bucket (`Sources/NucleicCore/Sync/PeerClient.swift:1540–1543`).
- The mandatory test is exactly that shape: one connection subscribed to a supervisor *and* one of
  its workers simultaneously, asserting one frame, both buckets populated, one presented approval,
  and clean retirement.

The answer does not acquire a supervisor carrier. `ApprovalRequest.sessionID` already names the
actual worker (`Sources/NucleicProtocol/Approval.swift:28–59`), so
`approvalRespond(request.id, decision)` routes to that owner session. A tree snapshot is
replacement state for this subscription; a live request upserts by approval id and a resolution
deletes by id.

**The host's responder path must not consult viewer UI state.** `ConnectionHandler` obtains the
authenticated responder label and calls `bridge.respondToApproval`
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:492–496`), but `AppStore.respondToApproval`
first checks `openHostID` and, if this Mac merely has a peer-owned chat open, forwards the answer
to that peer before searching its own controllers
(`Sources/NucleicCore/AppStore.swift:20975–20982`). An inbound answer could therefore be relayed to
a third Mac and re-attributed to this one, losing the original device in `decidedBy`. The design
splits the two roles:

- an **owner-only resolver** — the `SyncHostBridge` conformance — never reads `openHostID`,
  searches only locally owned pending approvals by id, preserves the authenticated responder label
  end to end, and throws `WireError(.alreadyResolved)` when the id is not held locally;
- the existing **viewer router** keeps the peer-forwarding branch and remains the entry point for
  this Mac's own UI only.

First-responder-wins is then a property of the owner resolver alone, and a tree answer from a
supervisor projection reaches the worker's real owner with the real responder recorded.

> **Owner decision (2026-09-03) — tree approvals are owner-authored.** The subscribed supervisor's
> snapshot and live stream include descendant requests behind one capability. A viewer does not
> subscribe to every worker transcript merely to make the supervisor usable.

> **Design resolution (2026-09-03) — carry requests, derive rollups.** The audit reports appeared
> to disagree: report 02 proposed presented approvals in the snapshot, while report 05 observed
> that viewers can compute counts. Counts, worker status and supervisor attention are derived from
> rows; the full `ApprovalRequest` bodies are carried because a count cannot render risk/input or
> route an answer. `treePendingApprovals` is generic source data; `presentedApprovals` is the
> Layer-2 Nucleic fold and is not put on the wire.

### 10.6 Opaque facets and app messages

`appFacets` is exactly one optional map on `SessionSummary`, `WireProject`, and `MeshPeer` (and the
app's corresponding `PeerPresence`). Keys are lower-case reverse-DNS namespaces matching
`^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+$`; values are the
existing lenient `JSONValue`. A namespace owns its entire value. Hydrangea:

- preserves unknown namespaces and unknown nested keys through decode, storage and re-encode;
- includes the complete map in `Equatable`/change detection, so a facet-only update advances the
  projection revision and emits a store change;
- treats absent and nil as no facets, omits nil when encoding, and does not rewrite `{}` to nil;
- imposes the ordinary encrypted-frame size limit but no product schema or version policy; and
- treats the map as complete for that DTO. A newer summary replaces the prior map wholesale; it
  never merges namespaces or nested objects.

Nucleic owns `com.nucleic.session` and `com.nucleic.project`; `com.nucleic.peer` is reserved but
has no Phase-0 schema. Third-party embedders use domains they control. A bare key such as
`orchestra` is malformed and is dropped with a diagnostic, not promoted into SDK vocabulary.

> **Design-author decision (2026-09-03) — namespaces are lower-case reverse DNS.** Namespace
> ownership is at the whole map value, not per nested key. Phase 0 fixes the two active Nucleic
> facet names above, reserves the peer name, and rejects malformed bare keys at the generic edge.

```swift
public enum ClientMsg: Sendable, Equatable {
    case appRequest(namespace: String, body: JSONValue)
}

public enum HostMsg: Sendable, Equatable {
    case appEvent(namespace: String, body: JSONValue)
}

public struct HydrangeaAppMessage: Sendable, Equatable {
    public let namespace: String
    public let body: JSONValue
}

public struct HydrangeaAppMessagePeer: Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let grantedScope: DeviceScope
}

public protocol HydrangeaAppMessageDelegate: Sendable {
    func handleAppRequest(
        _ message: HydrangeaAppMessage,
        from peer: HydrangeaAppMessagePeer
    ) async throws

    func appEvents(
        for peer: HydrangeaAppMessagePeer
    ) -> AsyncStream<HydrangeaAppMessage>
}

public struct HydrangeaNode.Delegates: Sendable {
    // existing slots unchanged
    public var appMessages: (any HydrangeaAppMessageDelegate)?
}

public struct WireCapabilities: Sendable, Codable, Equatable {
    public let canRouteAppMessages: Bool
}

public struct WireClientCapabilities: Sendable, Codable, Equatable {
    public let canRouteAppMessages: Bool
}
```

The envelope tags are exactly `"appRequest"` and `"appEvent"`. `EnvelopeKey` adds
`namespace = "namespace"` and `body = "body"`; both decoders require both values and both
encoders write both values. There is no nil/empty-body shorthand: `.null` is a valid explicit
`JSONValue` body. The capability fields use those exact `CodingKeys` spellings and the ordinary
absent/false, unconditional-encode convention in §10.7.

`ConnectionHandler` accepts `appRequest` only after authentication, control-scope authorization,
both app-message bits, namespace validation, and presence of the delegate. It then forwards the
two values **unopened**. It does not switch on namespace, inspect object keys, manufacture an
acknowledgement, or persist the body. During connection setup it consumes the delegate's per-peer
event stream and encodes each item as `HostMsg.appEvent`; cancelling the connection cancels that
task. The client forwards an accepted event to the app listener unopened. A delegate error becomes
the ordinary sanitized `WireError`; app-level correlation and detailed failure live inside the
body.

> **Design-author decision (2026-09-03) — app requests require control scope.** Every approved
> Phase-0 Nucleic app command mutates product state or asks the owner to create an artifact. The
> generic envelope therefore uses control scope as its floor; a future read-only namespace must
> use an existing typed read verb or obtain an explicit scope design rather than weakening the
> whole envelope.

### 10.7 Capability and ABI ledger

The complete new capability surface is:

```swift
// Welcome: absent decodes false; encoder writes every key.
public struct WireCapabilities: Sendable, Codable, Equatable {
    public let canSkipToolCall: Bool
    public let canRevertSession: Bool
    public let canStopBackgroundWatches: Bool
    public let canReleaseLocks: Bool
    public let canServeTreeApprovals: Bool
    public let canRouteAppMessages: Bool
    public let canServeUnifiedProjection: Bool
    public let canMaterializeProjects: Bool
}

// Hello: same absent/false and unconditional-encode rule for negotiated receive features.
public struct WireClientCapabilities: Sendable, Codable, Equatable {
    public let canServeTreeApprovals: Bool
    public let canRouteAppMessages: Bool
    public let canServeUnifiedProjection: Bool
    public let canReadHydrangeaWriterHeads: Bool
}
```

The `CodingKeys` spellings are exactly the property names. The four verbs have four bits; tree
approvals, app messages, and the unified core each have one semantic bit mirrored into Hello only
where receive-side safety/routing requires it. `canServeUnifiedProjection` covers generic lineage,
root/path/time/ref data, `.queued`, opaque facets and the projection-store contract. It does not
promise any Nucleic namespace or command.

`WireCapabilities.canMaterializeProjects` is Welcome-only and decode-defaults to false. It is the
host's receive-direction promise for writer-discriminated project heads and the complete project
materialization transaction; there is no separate writer-head bit. The matching
`RunnerPresence.canMaterializeProjects` is derived from the same predicate and is omitted unless
true. Presence also carries normalized, de-duplicated, sorted
`decryptableProjectKeyGenerations` — `[HydrangeaDecryptableProjectKey { projectUUID, generation }]`,
the exact key inventory a materializer is judged against; it is omitted when empty and claims only
generations already recoverable from custody (advertisement never creates a key). Neither of those
belongs in Hello.

The predicate behind both is permanent, not staged: `AppStore.canMaterializeProjectsHere`, a
compile-time `#if os(macOS) || os(Linux)` branch plus live runtime conjuncts.
**There is no temporary build gate** — the slice-1 staged-rollout gate is deleted from
both trees — and **Windows is `false`**. Linux runners advertise the bit whenever their runtime is
ready; there is no flag left to flip.

`WireClientCapabilities.canReadHydrangeaWriterHeads` is the Hello-side counterpart and likewise
decode-defaults to false: it says this *client* can receive more than one writer-discriminated
project-content head for a bare stream key. It exists because the host runs a **writer-release
proxy gate**: a client that has not advertised it is served a head view projected down to its own
uniquely-proven lane — on both the full-state reply and the `hydrangeaHeadAdvanced` push arm, the
latter re-derived from the local store snapshot and suppressed when it does not survive the
projection. That filter is sound only because its input is the local store's canonical snapshot,
which holds at most one head per `(streamKey, writerDeviceID)`.

Encoding rules: the Welcome/Hello structs encode every key unconditionally and absent decodes
false; the **presence** fields are **true-only/omitted-when-empty**, so an old peer's card stays
byte-identical. **No materialization progress `HostMsg` was added** — no wire verb reports capture
or apply progress, and the phase vocabulary plus local diagnostics is the whole observable surface
(`HydrangeaMaterializationProgressWire` is the named follow-up,
[HYDRANGEA_MATERIALIZATION.md §11](../../docs/HYDRANGEA_MATERIALIZATION.md#11-deferred-work)).

Capture-budget exhaustion is deliberately **not** another capability, wire enum, DTO field, or
scorer input. It is a local AppStore durability-port outcome: it may suppress a materialization
pin for that dispatch and let a sanitized clone URL remain the only fallback, while preserving the
ABI and the existing presence contract.

**Because it promises no namespace, it cannot by itself satisfy §10.1's hard-block invariant.** A
host may advertise it truthfully and omit `com.nucleic.session`/`com.nucleic.project`, leaving
every Nucleic field unknown once dual emit ends — a partial modern row. Readiness is therefore
two-part, and the product half lives in the product's own carrier rather than in `WireCapabilities`
(which Hydrangea owns and the purity gate protects):

| Half | Carrier | Meaning |
| --- | --- | --- |
| Generic | `WireCapabilities.canServeUnifiedProjection` | Hydrangea lineage/liveness/facet/store contract |
| Product | `com.nucleic.projection` in the peer facet map (`MeshPeer.appFacets`), value `{ "version": 1, "sessionFacet": 1, "projectFacet": 1 }` | this host authors the Nucleic facet schemas at those versions |

`NucleicProjection` admits a host's projects and sessions only when the generic bit is true **and**
the product facet advertises a `sessionFacet`/`projectFacet` version this build understands.
Anything else — including a v1-dialect peer with no facet map at all — resolves to the
update-required row. This keeps Hydrangea free of the product name (the string lives in
`NucleicProjection`, not in `hydrangea/Sources`) while making the invariant enforceable.

`SessionSummary`, `WireProject`, `MeshPeer` and `SessionSnapshot` optional additions change no
existing fixture when nil. `.queued` and non-nil descriptor/tree/facet values get explicit new
variant vectors; they never rewrite the representative old vectors.

The arithmetic must respect how the corpus is actually shaped. The discriminator directories hold
**exactly one pair per wire tag**: filenames come solely from `ProtocolJSON.tag(of:)` and the
directory's contents are compared as a set, so a second value of an existing tag would overwrite
the first and fail one of the two comparisons
(`Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:68–101`). A reason-bearing `interrupt`
is therefore *not* a new file, and `.queued` is nested data inside `sessionUpdated`, not a
discriminator at all. Fixture impact is exact:

| Change | Existing vectors changed | New discriminator vectors |
| --- | --- | ---: |
| Optional DTO fields, nil facets/tree carrier, nil interrupt reason | none | none |
| Four new generic ClientMsg verbs | none | 4 tags × v1/v2 × `.json`/`.cbor.hex` × 2 trees = **32** |
| `appRequest` + `appEvent` | none | 2 tags × v1/v2 × 2 encodings × 2 trees = **16** |
| Reason-bearing interrupt | none — the v1/v2 representative keeps `reason: nil` | none (separate suite) |
| `.queued` summary | none — legacy capable=false output stays `.running` | none (separate suite) |
| Seven Welcome capability keys | v1/v2 `host/welcome.{json,cbor.hex}` in both trees = **8 changed** | none |
| Three mirrored Hello capability keys | v2 only: `client/hello.{json,cbor.hex}` in both trees = **4 changed** | none |

**48 new discriminator files**, 12 changed. Hello counts four, not eight, because the v1
representative pins `clientCaps == nil` and only v2 constructs `WireClientCapabilities`
(`Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:248–256`); that nil pin is deliberately
retained rather than replaced. Welcome counts eight because both dialects construct
`WireCapabilities` (`:348–351`).

Everything the discriminator corpus cannot express — reason-bearing interrupt, `.queued` summaries,
non-nil descriptor/facet/tree carriers, and a v1 Hello *with* client capabilities — goes into a
separate named golden/round-trip suite (`ProtocolProjectionVectorTests`) outside the pinned
directories, where multiple values of one tag are legal. The corpus and codec topology are pinned
by `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift` and its Hydrangea twin (there is no
`ProtocolABITests.swift`); do not regenerate unrelated frames. Host unknown tags remain lenient,
while client unknown tags throw, so capability checks precede every new ClientMsg send.

### 10.8 `HydrangeaProjectionStore`

Add a library target and product named `HydrangeaProjectionStore` immediately after
`HydrangeaProtocol` in `hydrangea/Package.swift`, at
`hydrangea/Sources/HydrangeaProjectionStore/`, depending only on `HydrangeaProtocol` and
Foundation. Its monorepo twin is `Sources/HydrangeaProjectionStore/`, with the same target name and
only `NucleicProtocol` as a dependency. It must not import SwiftUI, AppKit/UIKit,
`HydrangeaNode`, `HydrangeaCore`, `NucleicCore`, GRDB, or product code.

There is no `tools/hydrangea-convergence/manifest.json`; the manifest is executable Python, so the
additions are named concretely:

- a `PROJECTION_STORE_FILES` tuple and a `PROJECTION_STORE_TEST_FILES` tuple beside the existing
  file-group tuples (`tools/hydrangea-convergence/check.py:333–348`);
- `PROJECTION_STORE_RENAMES = PROTOCOL_RENAMES` — only `HydrangeaProtocol` → `NucleicProtocol`, as
  the existing remote-projection mapping does (`check.py:349–371`);
- two `TreeMapping` entries in `TREE_MAPPINGS` (`check.py:386+`), “projection store sources”
  (`hydrangea/Sources/HydrangeaProjectionStore` ↔ `Sources/HydrangeaProjectionStore`) and
  “projection store tests”, with the same target name in both trees; and
- their expected group counts in `EXPECTED_GROUP_COUNTS`, which `validate_manifest` enforces
  (`check.py:1564–1575`).

Root-package placement is likewise not satisfied by declaring the target next to the projection
template. The target must be inserted into `crossPlatformTargets` (`Package.swift:468+`) and its
`.library` product into `coreProducts` (`Package.swift:294+`); a target absent from those arrays is
not built by any platform list. The same applies to `NucleicProjection` in §10.10.

The schema-blind API is:

```swift
public typealias HydrangeaProjectionHostID = String

public struct HydrangeaProjectionConnectionID: Hashable, Sendable, Codable {
    public let rawValue: UUID
}

public enum HydrangeaProjectionConnectivity: Sendable, Equatable {
    case connecting
    case connected(transport: SyncTransportHint)
    case disconnected
}

public enum HydrangeaProjectionAvailability: Sendable, Equatable {
    case ready
    case requiresUpdate(hostLabel: String)
}

/// Built from `workerParentSessionID`/`workerRootSessionID` only (§10.2).
public struct HydrangeaProjectionTree: Sendable, Equatable {
    public let parentBySession: [SessionID: SessionID]
    public let childrenBySession: [SessionID: [SessionID]]
    public let rootBySession: [SessionID: SessionID]
}

/// Built from `dependencyParentSessionID` only. Never merged with the worker tree.
public struct HydrangeaDependencyTree: Sendable, Equatable {
    public let parentBySession: [SessionID: SessionID]
    public let childrenBySession: [SessionID: [SessionID]]
}

public struct HydrangeaHostProjection: Sendable, Equatable, Identifiable {
    public let id: HydrangeaProjectionHostID
    public let hostLabel: String
    public let capabilities: WireCapabilities?
    public let projects: [WireProject]
    public let sessions: [SessionSummary]
    public let dashboard: DashboardSnapshot?
    public let approvalsBySubscription: [SessionID: [ApprovalRequest]]
    public let peerFacets: [String: JSONValue]?
    public let connectivity: HydrangeaProjectionConnectivity
    public let availability: HydrangeaProjectionAvailability
    public let revision: UInt64
    public let tree: HydrangeaProjectionTree
    public let dependencyTree: HydrangeaDependencyTree
    public let sessionsByProject: [ProjectID: [SessionSummary]]
}

public struct HydrangeaProjectionSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let hosts: [HydrangeaHostProjection]
}

public enum HydrangeaProjectionChange: Sendable, Equatable {
    case replaced(HydrangeaProjectionSnapshot)
}

public actor HydrangeaProjectionStore {
    /// A stream of this store's changes, minted per call.
    public nonisolated func changes() -> AsyncStream<HydrangeaProjectionChange>

    @discardableResult
    public func connect(
        hostID: HydrangeaProjectionHostID,
        hostLabel: String,
        capabilities: WireCapabilities,
        connectivity: HydrangeaProjectionConnectivity
    ) -> HydrangeaProjectionConnectionID

    public func replaceProjects(
        _ projects: [WireProject],
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func replaceSessions(
        _ sessions: [SessionSummary],
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func upsertSession(
        _ session: SessionSummary,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func setDashboard(
        _ dashboard: DashboardSnapshot?,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func replaceApprovals(
        _ approvals: [ApprovalRequest],
        for subscription: SessionID,
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func upsertApproval(
        _ approval: ApprovalRequest,
        for subscription: SessionID,
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func resolveApproval(
        _ approvalID: ApprovalID,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func setPeerFacets(
        _ facets: [String: JSONValue]?,
        for hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func disconnect(
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    )

    public func snapshot() -> HydrangeaProjectionSnapshot
}
```

`sessionList` calls `replaceSessions`: it is authoritative wholesale state, including deletions.
`sessionUpdated` calls `upsertSession`: it replaces one `(hostID, sessionID)` row and cannot delete
siblings. Dashboard/project lists are likewise wholesale for their host. Duplicate raw session ids
on different hosts never collide. Inputs are canonicalized to stable host/project/session order
before publication so equivalent arrival orders produce equal snapshots.

A cold `SessionSnapshot` calls `replaceApprovals` for its subscribed session, using
`treePendingApprovals` when negotiated and legacy `pendingApprovals` otherwise. A live
`approvalRequested` calls `upsertApproval` for every subscription to which `PeerClient` delivered
it; `approvalResolved` removes that id from every subscription set on the host. The store keeps
these generic request bodies rather than a Nucleic presented model, and the Layer-2 fold
deduplicates an id visible through more than one open ancestor before joining it to worker rows.

**`changes()` is per-subscriber, not a single shared stream.** A stored
`nonisolated let changes: AsyncStream` hands every caller iterators over *one* stream, so two
viewer surfaces iterating it race for each element and each sees an arbitrary subset — the sidebar
would silently miss the replacement the chat pane consumed. `changes()` instead mints a stream and
registers its continuation before returning (synchronously, so nothing published in between is
lost), and drops it again in `onTermination`. Buffering stays `.bufferingNewest(1)` *per
subscriber*: each element is a whole replacement snapshot, so a slow subscriber wants the latest,
not a backlog. The registry is a lock-guarded box rather than actor state, because registration
must not take an actor hop and `deinit` — which cannot touch isolated state — still has to finish
every live subscriber.

`connect` creates a fresh opaque connection id, clears payload left by an earlier connection, and
increments both the host revision and global revision. Every public mutation must present that id;
late work from a disconnected/replaced generation is ignored. `disconnect` clears capabilities,
projects, sessions, dashboard, approval sets and facets, records `.disconnected`, rebuilds empty
derivations and increments revisions. The host identity/label row may remain so connection UI can
say what went away; it contributes no sidebar projects/sessions. Revisions are store-local
monotonically increasing counters, never compared to a remote seq and never reset on reconnect.
An Equatable no-op — including an identical opaque facet map — does not increment.

On `connect`, if `canServeUnifiedProjection == false`, availability becomes `.requiresUpdate`,
all payload mutation methods discard content, and the derivations stay empty. This is the generic
hard-block state. Hydrangea supplies the host label but no product copy or URL.

Worker-tree derivation uses only `workerParentSessionID` and `workerRootSessionID`; dependency-tree
derivation uses only `dependencyParentSessionID`. The two are built independently and never merged
— a session may be a worker-tree child and a dependency-tree root, or the reverse. Missing parents
become roots for navigation while preserving the advertised root id; self-parenting and cycles are
cut at the lexicographically lowest `SessionID.rawValue` and emit diagnostics. Sibling order is
`createdAt ?? updatedAt`, then id. `sessionsByProject` groups by the wire project id and uses the
same order. No queued rollup, worker batch, approval presentation, badge or product name is
computed here.

> **Owner decision (2026-09-03) — schema-blind, cross-platform and twinned.** The store is a
> protocol-only Hydrangea module linked by macOS and iOS. It holds per-host capabilities, projects,
> sessions, facets, dashboard, connectivity and revision; session lists replace, updates upsert,
> disconnects clear, and generic derivation stops at tree/project pools/hard-block state.

> **Design-author decision (2026-09-03) — stale generations are rejected explicitly.** The
> public connection token is required on every write. A plain `hostID` cannot distinguish a late
> event from the old socket after a rapid reconnect and would let cleared rows reappear.

> **Design-author decision (2026-09-03) — approval subscriptions live in the generic store.**
> Full approval requests are owner-authored projection input, not viewer overlays. Keeping their
> snapshot/upsert/resolve state beside the host rows makes the pure Layer-2 fold and
> snapshot-versus-incremental equivalence test well-defined without giving Hydrangea a presented
> approval model.

#### 10.8.1 `HydrangeaSessionContentStore` — the second generic input

The row store deliberately holds no transcript. A chat pane needs one, plus readiness, tool
summaries, revert epoch, live stall and the raw material for activity/token lines — none of which
is derivable from `SessionSummary`
(`Sources/NucleicCore/AppStore.swift:898–909`, `:16032–16045`,
`:11084–11089`, `:11201–11206`). Rather than let Layer 4 reach back into a `SessionController`,
Layer 1 gains a second actor in the same module, equally schema-blind, keyed the same way:

```swift
public struct HydrangeaSessionContentKey: Hashable, Sendable {
    public let hostID: HydrangeaProjectionHostID
    public let sessionID: SessionID
}

public struct HydrangeaSessionContent: Sendable, Equatable {
    public let events: [AgentEvent]          // ordered by seq, deduplicated
    public let cursor: UInt64
    public let revertEpoch: UInt64
    public let toolSummaries: [String: String]
    public let historyReady: Bool            // authoritative initial history installed
    public let version: UInt64               // increments only on real content change
}

public enum HydrangeaSessionContentChange: Sendable, Equatable {
    case updated(HydrangeaSessionContentKey, HydrangeaSessionContent)
    case cleared(HydrangeaSessionContentKey)
}

public struct HydrangeaSessionContentEvent: Sendable, Equatable {
    public let sequence: UInt64
    public let change: HydrangeaSessionContentChange
}

public actor HydrangeaSessionContentStore {
    public static let defaultBufferDepth = 64

    /// A stream of this store's changes, minted per call and bounded per subscriber.
    public nonisolated func changes(
        bufferDepth: Int = HydrangeaSessionContentStore.defaultBufferDepth
    ) -> AsyncStream<HydrangeaSessionContentEvent>

    public func applySnapshot(_ snapshot: SessionSnapshot, for key: HydrangeaSessionContentKey,
                              connection: HydrangeaProjectionConnectionID)
    public func appendEvents(_ events: [AgentEvent], for key: HydrangeaSessionContentKey,
                             connection: HydrangeaProjectionConnectionID)
    public func applyToolSummaries(_ summaries: [String: String], for key: HydrangeaSessionContentKey,
                                   connection: HydrangeaProjectionConnectionID)
    public func applyRevert(toEpoch epoch: UInt64, cursor: UInt64,
                            for key: HydrangeaSessionContentKey,
                            connection: HydrangeaProjectionConnectionID)
    public func close(_ key: HydrangeaSessionContentKey)
    public func content(for key: HydrangeaSessionContentKey) -> HydrangeaSessionContent?
    public func snapshot() -> [HydrangeaSessionContentKey: HydrangeaSessionContent]
}
```

Three properties are load-bearing:

1. **Incremental, never refolding.** `appendEvents` merges by `seq` and touches nothing else; a
   wholesale *row* replacement (`sessionList`) does not invalidate content. The existing
   snapshot-merge behavior — keep mirror-seeded history, append only events past the cursor
   (`Sources/NucleicCore/AppStore.swift:16032–16041`) — and the existing render-index/version cache
   are preserved as-is. Refolding a complete transcript on every store replacement is explicitly
   forbidden.
2. **Bounded residency.** Content exists only for keys the viewer has opened; `close` clears one
   and `disconnect` clears every key for that host. The store is not a mirror.
3. **Origin-neutral.** A local session's content arrives through the loopback leg and a peer's
   through `PeerClient`/`HostConnection`. Layer 4 cannot tell which.
4. **Lossy but detectably so.** `changes()` is per-subscriber for the same reason as the row
   store's, but its buffer holds `bufferDepth` elements rather than one, because a content change
   is a delta and the newest alone is not the state. A bounded buffer still drops under a burst,
   so every emitted element carries a **store-wide** change sequence: it starts at 1, increases by
   exactly one per published element, and is stamped in one place, so a gap in what a subscriber
   receives means precisely "my buffer dropped something" and never "the store skipped a number".
   The sequence is store-wide rather than per key on purpose — what a dropped element costs is
   knowing that *something* changed, not which key it was, and a per-key counter would leave a
   subscriber that lost an element for a key it has since closed unable to tell a real gap from an
   irrelevant one.

   **The reconciliation obligation is the consumer's.** A consumer that observes the sequence
   advance by more than one must reconcile rather than carry on: `snapshot()` returns the current
   content for every open key and `openKeys()` names them, so a key absent from the snapshot was
   closed or cleared while the consumer was behind. The store does not replay; it guarantees only
   that the sequence makes the loss visible.

Retired connection generations are **bounded per host**. Refusing late work from a dead generation
needs a memory of which generations died, and remembering every one lets a flapping link grow the
store without limit. The store keeps the most recent `retiredConnectionMemory` (8) ids per host,
oldest evicted first. One is not enough: with generations `c1 → c2 → c3`, remembering only `c2`
makes late work from `c1` look like an *unseen* — therefore newer — generation, which retires `c3`
and clears the host, resurrecting exactly the stale transcript the token exists to refuse.

Live stalls arrive as the existing `AgentEvent` stall carrier, so they need no new state. Lock
waits and deadlocks come from the mesh lock-ledger fold (§10.12), not from here. Worker activity
and token tallies are transcript-derived and are folded in Layer 2 from this content
(`Sources/NucleicCore/AppStore.swift:11084–11089`, `:11201–11206`); they are not session-row
fields and are not published as such.

Acceptance is quantitative, because “it renders” is not the risk — cadence is:

- a 20 000-event transcript opens, appends 500 streamed events, and reverts, with per-append work
  proportional to the appended batch and **not** to transcript length;
- an unrelated `sessionList` replacement while that pane is open performs no transcript work at
  all; and
- steady-state streaming produces no more UI-visible fold output per second than the current
  implementation, measured on the same large-session fixture before and after.

### 10.9 Hydrangea purity gate

Add a CI lint over Swift identifiers and string literals under `hydrangea/Sources` (comments do
not count) for the case-insensitive stems:

```
nvrsion  autoship  autoShip  shipBranch  orchestra  nucleicControlled  isNucleicControlled
routedLevel  routedPurpose  knowledgeGraph  obsidian  misroute  buildRun
pullRequestSuggestion  contextSwitch
```

`shipBranch`, `routedLevel` and `routedPurpose` are in the stem list because the previous draft
allowlisted two of them without scanning for any of them — an allowlist entry for a stem the scan
never emits is dead configuration.

New hits always fail. But the allowlist cannot be “only the five migrated row fields and the
Orchestra sentinel,” because executable Hydrangea source already contains more product vocabulary
than that, and the scan above catches all of it:

- autoship event fields and the literal note prefix
  (`hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift:434–439`, `:529–535`);
- the `setSessionAutoShip` / `setSessionShipBranch` wire cases
  (`hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift:60–61`);
- their host-delegate verbs
  (`hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift:92–94`);
- Orchestra display/schema fields beyond the effort sentinel
  (`hydrangea/Sources/HydrangeaProtocol/Sync/IntelligenceCatalog.swift:88–93`); and
- lock/transfer types spelling `isNucleicControlled` and `nvrsionActive`.

So the gate is defined by a **generated baseline, classified item by item**, not by an aspirational
short list. Phase 1 generates the complete identifier/literal hit set under `hydrangea/Sources` and
assigns every hit exactly one disposition, with no unclassified remainder:

| Disposition | Meaning | Expiry |
| --- | --- | --- |
| `MIGRATE` | active product semantics that move behind `com.nucleic.*` — the autoship/ship-branch verbs and delegate methods become app-namespace commands (§10.11), the Orchestra catalog fields become owner-supplied generic display data | must be empty at the end of Phase 3 |
| `DUAL-EMIT` | a pre-existing row field written in both forms for one release: session `autoShip`, `routedLevel`, `routedPurpose`; project `isNucleicControlled`, `nvrsionActive`; the Orchestra effort sentinel | removed by the Phase 7 follow-up |
| `ABI-PERMANENT` | the **codec and storage surface of any frozen v1 field** — its stored property, memberwise parameter and assignment, `CodingKeys` case, decode and encode, and any status-only copy helper that must reproduce the field list verbatim. Not limited to the dual-emit six: a v1 key cannot be renamed at all, whatever its interpretation elsewhere is classified as | permanent, pinned per path+symbol |

The two dispositions divide a frozen field, they do not compete for it. `shipBranch` is the worked
example: its storage/codec rows in `hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift`
are `ABI-PERMANENT`, because a v1 wire key is bytes on the wire and renaming it breaks every
shipped peer; its *interpretation* — the mesh delegate verb, the host bridge method, the node
delegate forward — stays `MIGRATE`, because that is the part that moves behind `com.nucleic.*`.
`SessionSummary.withStatus(_:)` is `ABI-PERMANENT` for the same reason: it exists so the transport
stops open-coding a 38-field copy, and carrying every frozen field by name is the whole point of
it. `MIGRATE`'s "must be empty" target therefore governs interpretation sites only; the
`ABI-PERMANENT` codec rows are expected to remain forever and fail if they disappear.

Entries are path+symbol-specific. No directory glob, comment-only occurrence, or new source may be
added, and `NucleicProjection` itself is never allowlisted. The lint fails on a stale `MIGRATE` or
`DUAL-EMIT` entry so removal cannot silently become permanent; an `ABI-PERMANENT` entry is instead
required to remain and fails if it disappears without a protocol-version break. The end state is a
**non-empty** allowlist containing only `ABI-PERMANENT` rows — the earlier “allowlist becomes
empty” goal was unreachable and is withdrawn.

Two additional tests make the boundary provable rather than declared: `SyncHostBridge` and
`HydrangeaHostDelegate` expose no product verb (asserted against the method-name set, so a
re-added `setSessionAutoShip` fails), and no `hydrangea/Sources` symbol outside the pinned
`ABI-PERMANENT` set matches the stem list.

Before the gate becomes required, product interpretation now in
`HydrangeaRemoteProjection/TranscriptProjection.swift` — including the hard-coded Nucleic worker
tool names at `hydrangea/Sources/HydrangeaRemoteProjection/TranscriptProjection.swift:110–128` —
moves to `NucleicProjection` or becomes injected generic data. Product-named transfer/lock modes
become generic shared-trunk/control facts. At the end of the compatibility cycle the separate
cleanup PR removes the allowlisted legacy spellings and the empty allowlist; it does not weaken the
scan.

> **Owner decision (2026-09-03) — purity is enforced.** Facets and app-message bodies may contain
> arbitrary opaque JSON at runtime, but Nucleic product identifiers may not be compiled into
> Hydrangea source. The allowlist expires with the dual-emit removal follow-up.

> **Design-author decision (2026-09-03) — comments are excluded, literals are not.** Documentation
> may explain the boundary without breaking CI; a hard-coded product discriminator or namespace in
> executable SDK source still fails even if it is not a Swift identifier.

### 10.10 `NucleicProjection`: product schemas and fold

Add a cross-platform library target/product named `NucleicProjection`, with sources at
`Sources/NucleicProjection/` and dependencies **only** on `NucleicProtocol` and
`HydrangeaProjectionStore`. Declare it alongside the pure `NucleicRemoteProjection` target
template at `Package.swift:108–138`, outside Darwin-only target arrays. It must never import
`NucleicCore`, SwiftUI, AppKit/UIKit, GRDB, a backend, git, or filesystem services. The Mac app
links it. The iOS `NucleicRemote` target adds both `HydrangeaProjectionStore` and
`NucleicProjection` to its synchronized source/package dependencies and Link Binary With
Libraries build phase; the existing project currently links only `NucleicProtocol` and
`NucleicTailnet` (`ios/NucleicRemote/NucleicRemote.xcodeproj/project.pbxproj:96–97,157–158`).

Nucleic reserves two facet namespaces and decodes them with these v1 shapes:

```swift
public struct NucleicSessionFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let orchestra: Bool?
    public let orchestraBatch: NucleicOrchestraBatchFacet?
    public let orchestraSequence: NucleicOrchestraSequenceFacet?
    public let autoShip: Bool?
    public let routedLevel: Int?
    public let routedPurpose: String?
    public let autoShipFailed: Bool?
    public let autoShipConflict: Bool?
    public let lastEventWasAutoship: Bool?
    public let contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public let projectMisroute: NucleicProjectMisrouteFacet?
    public let autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?
}

public struct NucleicContextSwitchOfferFacet: Sendable, Codable, Equatable {
    public let offerID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?
}

public struct NucleicProjectMisrouteFacet: Sendable, Codable, Equatable {
    public let alertID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?
}

public struct NucleicAutoshipPRSuggestionFacet: Sendable, Codable, Equatable {
    public let suggestionID: String
    public let branch: String?
    public let title: String?
}

public struct NucleicOrchestraBatchFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?
}

public struct NucleicOrchestraSequenceFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?
    public let step: Int
    public let count: Int
    public let dependsOnWorkerID: SessionID?
}

public struct NucleicProjectFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let isNucleicControlled: Bool?
    public let nvrsionActive: Bool?
    public let nvrsionTrunk: NucleicNvrsionTrunkFacet?
    public let knowledgeGraphAvailable: Bool?
    public let buildRun: NucleicBuildRunFacet?
    public let autoShipBranch: String?
}

public struct NucleicNvrsionTrunkFacet: Sendable, Codable, Equatable {
    public let branch: String
    public let baseBranch: String
    public let hasPendingChanges: Bool
    public let integrationFailure: String?
}

public struct NucleicBuildRunFacet: Sendable, Codable, Equatable {
    public let buildAvailable: Bool
    public let runAvailable: Bool
}
```

The keys are exactly the property names; `version` is required and is `1` for these schemas. The
publisher encodes these structs as `JSONValue` at `com.nucleic.session` and
`com.nucleic.project`. Decoding is **decode-if-present discipline**: an absent namespace produces
no facet; a malformed required field produces no facet plus a diagnostic; a newer `version`
decodes known keys and ignores unknown keys rather than rejecting the row; every optional member
defaults nil. Nested Orchestra placement mirrors the app-owned structures at
`Sources/NucleicCore/Backend.swift:406–491`. Explicit `orchestra` replaces inference from the
effort sentinel. `autoShip`, `routedLevel` and `routedPurpose` migrate from the current
`SessionSummary` fields (`Sources/NucleicProtocol/Sync/WireMessages.swift:740–756`);
`isNucleicControlled` and `nvrsionActive` migrate from `WireProject`
(`Sources/NucleicProtocol/Sync/Dashboard.swift:75–84`). The three composer-card facets exist
because the corresponding commands in §10.11 have no state to act on otherwise: today
`openContextSwitchOffer`, `openProjectMisroute` and `openAutoshipPRSuggestion` are computed only
when `openHostID == nil` (`Sources/NucleicCore/AppStore.swift:829–831`, `:940–943`, `:7433–7445`),
so publishing the command without publishing the card leaves a peer viewer with an action and no
trigger. Each facet carries the owner-minted id the command echoes back, so a dismissal cannot
race a newly published card.
The fold returns facet diagnostics with the host, row key, namespace and failure reason so malformed
owner payloads remain observable without rejecting unrelated rows.

`NucleicProjection` is a new SwiftPM target and product, so it must be inserted into the hoisted
`crossPlatformTargets` array (`Package.swift:468+`) and its `.library` into `coreProducts`
(`Package.swift:294+`) — appending inside the `Package(...)` call is what the hoisting in §10.8
exists to prevent.

The pure fold API is:

```swift
public struct NucleicProjectionSessionKey: Hashable, Sendable, Codable {
    public let hostID: String
    public let sessionID: SessionID
}

public struct NucleicProjectionProjectKey: Hashable, Sendable, Codable {
    public let hostID: String
    public let projectID: ProjectID
}

public struct NucleicViewerSessionOverlay: Sendable, Equatable {
    public let unseenCompletion: Bool
    public let completionAcknowledgedAt: Date?
    public let keywords: [String]
    public let answeredApprovalIDs: Set<ApprovalID>
}

public struct NucleicViewerOverlays: Sendable, Equatable {
    public let sessions: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]
}

public enum NucleicWorkerRunState: Sendable, Equatable {
    case queued, running, monitoring, blocked, done, failed
}

public struct NucleicProjectionEngine: Sendable {
    public init()

    /// Rows, lineage, liveness and facets. Cheap; folded on every store change.
    public func fold(
        store: HydrangeaProjectionSnapshot,
        overlays: NucleicViewerOverlays
    ) -> NucleicUIProjection

    /// Detail content for the keys the UI currently has open. Folded separately so a
    /// list-wide row change does no transcript work (§10.8.1).
    public func foldContent(
        _ content: HydrangeaSessionContentSnapshot,
        row: NucleicSessionRowProjection,
        overlay: NucleicViewerSessionOverlay?
    ) -> NucleicSessionContentProjection
}

public struct NucleicUIProjection: Sendable, Equatable {
    public let hosts: [NucleicHostProjection]
    public let projects: [NucleicProjectProjection]
    public let sessionRows: [NucleicSessionRowProjection]
    public let workerTrees: [NucleicProjectionSessionKey: NucleicWorkerTreeProjection]
    public let supervisorRollups: [NucleicProjectionSessionKey: NucleicSupervisorRollup]
    public let presentedApprovals: [NucleicPresentedApproval]
    public let openSessions: [NucleicProjectionSessionKey: NucleicOpenSessionProjection]
}
```

The named output types are value models, not service handles. `NucleicHostProjection` exposes
ready/update-required/connectivity. `NucleicProjectProjection` contains the wire project plus its
decoded project facet and capability-derived affordances. `NucleicSessionRowProjection` contains
one host-qualified wire row, decoded facet, attention/badge/subtitle state and its project key.
`NucleicWorkerTreeProjection` emits each sequence or batch group at the position of its first member,
matching `WorkerPanelGroup.arrange`, while preserving created-time order for ungrouped workers.
Rollup scope matches `workerSummaries`: a root includes its whole spawn tree, while an intermediate
node includes only its direct children. `NucleicSupervisorRollup` derives counts/tokens/attention and the
run states `.queued`, `.running`, `.monitoring`, `.blocked`, `.done`, `.failed` from rows,
disposition and approvals. Monitoring remains
`TurnDisposition.waitingBackground`, not queued. `NucleicPresentedApproval` joins a carried tree
request to its worker and supervisor rows, then removes ids in the viewer overlay's answered set.
`NucleicOpenSessionProjection` contains all display data and owner-routable affordances for one
key; it contains no controller or local `Project`. `NucleicSessionContentProjection` is the
detail-pane half — rendered transcript items, tool summaries, revert epoch, readiness and the
composer's enablement — and is produced only by `foldContent`, so it is recomputed when that
session's content changes rather than when any row in the mesh changes.

Viewer-only state is never published by the owner. It is keyed by the full `(hostID, sessionID)`
key, so a transfer tombstone and a live row cannot share unseen/keyword/approval state. The four
overlay fields are exactly `unseenCompletion`, `completionAcknowledgedAt`, `keywords`, and
`answeredApprovalIDs`; fold output is a pure function of store snapshot plus overlays.

> **Owner decision (2026-09-03) — product projection is a separate cross-platform module.**
> Nucleic owns facet schemas, worker grouping/run-state semantics, supervisor rollups, approval
> presentation, open-session projection, product commands and viewer overlays. The module depends
> on protocol plus the Hydrangea store only and is linked by both apps.

> **Design-author decision (2026-09-03) — absent facet is unknown, not false.** Optional booleans
> preserve the distinction between a legacy dual-emit fallback and an explicit false. During the
> compatibility cycle the fold reads facet first, legacy field second, then uses the conservative
> default; after removal it reads facet only.

### 10.11 Nucleic app-command schema and owner router

The envelope namespace is `com.nucleic.command`. Its body is one of these versioned shapes:

```swift
public struct NucleicAppRequest: Sendable, Codable, Equatable {
    public let version: Int                 // 1
    public let requestID: String
    public let command: NucleicAppCommand
}

public enum NucleicAppCommand: Sendable, Codable, Equatable {
    case acknowledgeAutoShipAlarm(session: NucleicProjectionSessionKey)
    case promoteTrunk(project: NucleicProjectionProjectKey)
    case promoteSession(session: NucleicProjectionSessionKey)
    case openPullRequest(session: NucleicProjectionSessionKey)
    case buildRun(project: NucleicProjectionProjectKey, kind: NucleicBuildRunKind)
    case autoshipPRSuggestion(
        session: NucleicProjectionSessionKey,
        suggestionID: String,
        action: NucleicAutoshipPRSuggestionAction)
    case contextSwitch(
        session: NucleicProjectionSessionKey,
        offerID: String,
        action: NucleicContextSwitchAction)
    case projectMisroute(
        session: NucleicProjectionSessionKey,
        alertID: String,
        action: NucleicProjectMisrouteAction)
    case note(session: NucleicProjectionSessionKey, text: String, icon: String?)
    case export(session: NucleicProjectionSessionKey)
    case diagnosticReport(session: NucleicProjectionSessionKey)
}

// Each of these commands echoes the owner-minted card ID from its corresponding facet (§10.10);
// the owner validates that ID against the currently presented card and answers a stale ID with a
// failed event.

public enum NucleicBuildRunKind: String, Sendable, Codable { case build, run }
public enum NucleicAutoshipPRSuggestionAction: String, Sendable, Codable {
    case openPullRequest, dismiss, doNotSuggestAgain
}
public enum NucleicContextSwitchAction: String, Sendable, Codable {
    case accept, dismiss, doNotSuggestAgain
}
public enum NucleicProjectMisrouteAction: String, Sendable, Codable {
    case restartInSuggestedProject, dismiss, doNotSuggestAgain
}

public struct NucleicAppEvent: Sendable, Codable, Equatable {
    public let version: Int                 // 1
    public let requestID: String?
    public let event: NucleicAppEventKind
}

public enum NucleicAppEventKind: Sendable, Codable, Equatable {
    case accepted
    case completed(message: String?, artifact: NucleicAppArtifact?)
    case failed(message: String)
    case projectionInvalidated
}

public struct NucleicAppArtifact: Sendable, Codable, Equatable {
    public let artifactID: String           // opaque, owner-minted, single-use
    public let name: String                 // display only
    public let kind: String
    public let byteCount: Int64?
    public let expiresAt: Date?
}
```

Enums use an explicit adjacent-tag representation (`type` plus `payload`), never synthesized enum
coding, so tags are stable and unknown tags can be rejected as an app-level failed event without
breaking Hydrangea decode. The event uses the same envelope namespace.

Artifact bytes never ride this envelope, but a name alone is not a retrieval mechanism: `export`
and `diagnosticReport` exist precisely to hand the operator a file, and a viewer that receives only
`name` and `kind` has nothing to open. So `artifactID` is an opaque owner-minted handle, and the
app-command layer defines exactly one authenticated retrieval path for it — a chunked fetch on the
same authenticated connection that issued the request, addressed by `artifactID`, authorized by the
same scope as the originating command, resolvable only by the owner that minted it, and single-use
with an owner-side expiry. It is not a filesystem path and not a URL the viewer constructs. Until
that path is implemented, `export` and `diagnosticReport` are an **explicit owner-only exception**
recorded in `docs/UI_PARITY_AUDIT.md`, rendered on a peer as disabled with the owning Mac named —
they are not shipped as a command that reports `completed` and delivers nothing.

Layer 3 exposes one router to the app. The router is addressed by a destination, not by a session
key, because three of the commands above act on a project and one acts on the host:

```swift
public enum NucleicOwnerCommand: Sendable, Equatable {
    case generic(NucleicGenericSessionCommand)
    case app(NucleicAppCommand)
}

public enum NucleicCommandDestination: Sendable, Equatable, Hashable {
    case host(hostID: String)
    case project(NucleicProjectionProjectKey)
    case session(NucleicProjectionSessionKey)

    public var hostID: String { get }
}

public protocol NucleicOwnerRouting: Sendable {
    func route(
        _ command: NucleicOwnerCommand,
        to destination: NucleicCommandDestination
    ) async throws
}
```

> **Design-author correction (2026-09-03) — the router takes a destination, not a session key.**
> The earlier `route(_:to: NucleicProjectionSessionKey)` could not express `promoteTrunk` or
> `buildRun`, which carry a `NucleicProjectionProjectKey`; calling them would have required
> inventing a placeholder session id, which is exactly the nullable-ownership pattern §10.1
> forbids. `NucleicCommandDestination` also gives every command a well-defined `hostID` for the
> capability check, including future host-scoped commands with neither key. Generic session verbs
> are still rejected at compile time by their payload type, and the router asserts that the
> command's own payload key equals `destination`.

The router verifies that command payload keys agree with the destination. For the local host it invokes the
same owner bridge methods `ConnectionHandler` would invoke; for a peer it emits the matching typed
`ClientMsg` or `appRequest`. It owns capability checks, request correlation, optimistic state and
error text. The UI never branches on transport/origin. This generalizes the proven
`sendToOpenSessionOwner` seam at `Sources/NucleicCore/AppStore.swift:13277–13302` rather than
duplicating it per control.

> **Owner decision (2026-09-03) — one owner router.** Local commands are in-process bridge calls;
> peer commands use the wire. Both enter through the same host-qualified API, and UI actions do not
> know which route was selected.

> **Design-author decision (2026-09-03) — correlated events, not a generic response union.**
> `requestID` lives inside the Nucleic body because Hydrangea must not prescribe app RPC semantics.
> `accepted/completed/failed` gives cards and artifact-producing actions a stable product result;
> `projectionInvalidated` asks clients to await/fetch ordinary projection state instead of
> duplicating rows in app events.

### 10.12 Mac publication, dual emit and UI enforcement

The owner publishes every local project/session by constructing `WireProject` and
`SessionSummary`, including Nucleic facets, then feeding the encoded/decoded DTOs to the local
`HydrangeaProjectionStore` under the Mac's real host id. Peer `sessionList`, `sessionUpdated`,
dashboard and presence events enter the same store. There is no shortcut that initializes a
different local row type. Worker lifecycle transitions — spawn, queued, turn start, approval,
monitoring, resume, completion, failure and cancellation — publish a summary update after the
single owner mutation; §5.1's monitoring semantics remain authoritative and §5.2 specifies their
projection publication.

For exactly one shipped release cycle, the owner writes the new facets **and** the migrated legacy
fields: session `autoShip`, `routedLevel`, `routedPurpose`; project `isNucleicControlled`,
`nvrsionActive`; and the legacy Orchestra effort/catalog sentinel. The new facet is authoritative.
New viewers read facet first and fall back to legacy only when the namespace/member is absent. Old
viewers see legacy. The explicit `orchestra` facet is always authored for a capable host, even
false, so no new viewer infers the sentinel. Auto-ship alarm/placement fields new to facets have no
legacy wire twin.

The clock is release-based, not date-based. Phase 6 ships the dual form. After that release has
completed its supported upgrade window, a separate follow-up PR stops *authoring* the legacy fields
and stops *reading* them for UI semantics. It is not folded into the long-lived implementation PR
and does not happen early because telemetry “looks quiet.”

> **Design-author correction (2026-09-03) — cleanup stops writing, it does not delete the shim.**
> An earlier draft said the follow-up PR removes “legacy encode/decode, fixtures, model fields and
> the purity allowlist.” That contradicts the frozen-corpus promise this same design rests on:
> §7 and `fixtures/protocol-abi/README.md` pin v1 vectors as permanently frozen exact bytes, and
> `autoShip`, `routedLevel`, `routedPurpose`, `isNucleicControlled` and `nvrsionActive` are
> non-optional stored properties that v1 always encodes
> (`Sources/NucleicProtocol/Sync/WireMessages.swift:740–756`,
> `Sources/NucleicProtocol/Sync/Dashboard.swift:75–84`). Deleting the properties changes v1 bytes,
> which is exactly the break the corpus exists to prevent. So the three artifacts are separated:
>
> | Artifact | Phase 7 action |
> | --- | --- |
> | v1 coding keys, decode paths, encoders, defaulted property storage | **retained indefinitely**; removed only by a deliberate protocol-version break that retires v1 |
> | v1 golden fixtures for those messages | **retained indefinitely**; they are the frozen corpus |
> | owner authoring of the legacy values, and viewer fallback that reads them | removed in Phase 7 — the owner writes the facet only, the fold reads the facet only |
>
> The properties survive as compatibility shims carrying a fixed conservative default (the same
> value a v1 host would have sent for a session with no product opinion), so v1 output stays
> byte-identical while nothing in the product consults them. The purity gate therefore keeps a
> narrow, permanent `ABI-PERMANENT` class for exactly those path+symbol pairs (§10.9); its
> `MIGRATE` and `DUAL-EMIT` classes are what must be empty.

Layer 4 receives no local-only `AppStore` collections or controller/project lookup. Make those
members internal to `NucleicCore` or expose them only to owner adapters, so importing
`NucleicProjection` is the UI's only projection path. Add a CI lint over `Sources/NucleicApp`
rejecting `openHostID`, `hostID == nil`, `isRemote`, and `isRemoteProject` outside the checked-in
PRODUCT allowlist in `docs/UI_PARITY_AUDIT.md`. Capability and owner-router decisions use projected
affordances/keys, not raw origin tests. The mesh-wide lock-ledger fold at
`Sources/NucleicCore/AppStore.swift:10451–10487` becomes the source for projected
`deadlockedSessions` and `sessionsWaitingForAccess`; local `LockManager` sets are not UI input.

Mesh dispatch and transfer target selection are gated on the same two-part readiness as the
projection itself (§10.7), not on connectivity alone. `transferDestinations()`
(`Sources/NucleicCore/AppStore.swift:20055–20061`) and `meshDispatchPossible(for:)`
(`:21442–21455`) filter peers to those advertising both `WireCapabilities.canServeUnifiedProjection`
and the `com.nucleic.projection` facet at a version this build understands. A peer that is reachable
but not projection-ready is shown in the update-required state rather than offered as a destination,
so a dispatch cannot land on a host whose replies the viewer could not fold.

> **Owner decision (2026-09-03) — one-release dual emit, then a separate cleanup.** The
> compatibility fields are authored for one release cycle, while the facet is immediately
> authoritative. Retiring their *authoring and reading* is a follow-up PR after the single
> long-lived implementation PR; their wire representation is permanent.

> **Owner decision (2026-09-03) — origin branches are mechanically policed.** Local-only core
> members become inaccessible to the UI module, and CI rejects host-vs-remote conditionals outside
> the curated PRODUCT allowlist.

### 10.13 Platform switches and verification

Every closed enum addition must update both convergent trees and every platform switch. The
implementation checklist is deliberately exhaustive:

1. `SessionStatus`: transition helpers, `isTerminal`, `hasTurnInFlight`, display names, Mac theme
   and labels, worker-state fold, iOS status label/attention sort, Live Activity mapping,
   persistence fallback and diagnostics.
2. `ClientMsg`: enum, `MessageEnvelope` encoder/decoder, `ProtocolJSON` tag, `EnvelopeKey`,
   `ConnectionHandler`, `SyncClient` event/command surfaces, smoke fixtures and all test fake
   bridges in monorepo and package twins.
3. `HostMsg`: enum, both codecs/tag maps, `SyncClient.Event`, its message loop, `PeerClient`, iOS
   `HostConnection`, iOS store/event reducer, demo-host switches and test fakes.
4. Capabilities: properties, initializer defaults, coding keys, explicit decode/encode,
   host/client construction overlays, MeshPeer/PeerPresence copy paths, iOS models, C ABI only if
   exposed, and hello/welcome fixtures in v1/v2 and both trees.
5. Descriptor fields and tree approvals: initializers, coding keys/decoders, summary publishers,
   change comparison, store reducer, iOS cache, transfer/copy constructors and fixture pins. All
   **three** lineage fields — `workerParentSessionID`, `workerRootSessionID` and
   `dependencyParentSessionID` — are separate switch/copy obligations; a copy path that carries two
   of the three silently merges the worker tree with the dependency tree (§10.2).
6. The content store: `HydrangeaSessionContentStore` reducers for snapshot/append/tool-summary/
   revert/close, its eviction policy, the `foldContent` seam, and both convergent twins (§10.8.1).
7. Owner-side approval resolution: the owner-only resolver and the viewer router are distinct
   entry points (§10.5); a new approval kind must be added to both, and a test must show the
   resolver never consults `openHostID`.

Linux verification owns HydrangeaProtocol codec/ABI tests, store actor tests, tree/cycle/orphan
tests, capability defaults, schema opacity/purity lint, convergence, and pure NucleicProjection
fold tests. Darwin verification owns owner publication, app-message delegate/router,
SessionController verb behavior, mesh lock fold, the Mac app module boundary and SwiftUI snapshot/
interaction tests. iOS verification owns target linking, every enum switch, multi-host reducer,
Workers navigation, descendant approval response, update-required state, background/reconnect and
simulator UI snapshots. Phase 0 runs none of these builds.

Two integration gates are mandatory:

- **Two-store loopback end to end.** One owner bridge publishes the same summaries/facets through
  the wire codec to Store A as local loopback and Store B as a peer. After canonical host-id
  substitution appropriate to each viewer, `NucleicProjectionEngine.fold` produces equal project,
  session, worker, approval and affordance projections. Commands from each viewer reach the same
  owner implementation through different router legs and produce equal subsequent projections.
- **Snapshot/incremental equivalence.** For every generated sequence of session/dashboard/list,
  update, approval request/resolution, disconnect/reconnect and facet-only changes, folding a fresh
  wholesale snapshot equals folding the same final state reached incrementally. Run with events
  permuted within protocol-legal ordering and with duplicate deliveries.

Additional required tests cover: nil-field v1 byte identity; explicit hello/welcome fixture diffs;
queued down-conversion to old clients; each verb withheld independently; app body round-trip with
unknown nested JSON; tree-approval snapshot/live parity and first-responder resolution; facet-only
revision increments; stale-generation rejection; host-qualified id collisions; hard-block rows;
facet-first legacy fallback; the UI lint allowlist; and purity allowlist expiry.

> **Owner decision (2026-09-03) — iOS consumes the projection.** iOS links both cross-platform
> modules, feeds the store from `HostConnection`, hides worker sessions from the ordinary list,
> renders supervisor rollups and worker approvals, adds a Workers screen, and shows the same
> per-host update notice as Mac.

### 10.14 Ordered implementation sequence

This is one long-lived branch and one PR through Phase 6. Do not land an intermediate phase that
makes local sessions use a different model again.

| Phase | Work | Acceptance |
| --- | --- | --- |
| **1 — generic protocol + store** | Add the three lineage fields, `.queued`, verbs/capabilities, tree approvals, opaque facets/envelopes, delegate slot, and both twins of `HydrangeaProjectionStore` **and** `HydrangeaSessionContentStore`. Generate the classified purity baseline. | Linux protocol/store suites pass; v1 nil fixtures are byte-identical; the intended hello/welcome diffs, **48 new** discriminator vectors (12 changed) and 8 queued-summary variants are reviewed; convergence, `Package.swift` array placement and queued down-conversion pass; a 20 000-event content-store append is proportional to the batch, not the transcript; the purity baseline has no unclassified hit. |
| **2 — Nucleic projection** | Add cross-platform `NucleicProjection`, v1 facet/command schemas, `fold`/`foldContent` and viewer overlays. Move existing product transcript interpretation needed by the purity gate. | Linux fold tests cover all worker states/grouping, approvals, malformed/newer facets, the three card facets and host-id collisions; snapshot/incremental equivalence passes; a row-only change performs zero transcript work; dependency audit proves no `NucleicCore`/UI import. |
| **3 — owner publication + routing** | Mac authors facets, implements app-message delegate and four generic verbs, splits the owner-only approval resolver from the viewer router, re-derives locks from the mesh ledger, introduces the destination-addressed router, and feeds local loopback plus peer events to both stores. Begin dual emit. | Darwin owner/router tests pass; two-store loopback E2E passes; local and peer command legs hit the same owner semantics; project- and session-destination commands both route; the resolver never reads `openHostID` and preserves the authenticated responder label; the purity `MIGRATE` class is empty. |
| **4 — macOS cutover** | Convert sidebar, project/session detail, Workers/Orchestra panels, composer cards, menus and sheets to `NucleicProjection`; delete origin guards and hide local-only core state from `NucleicApp`. | The 162-site checklist has no open DRIFT/IMPLICIT DRIFT; UI lint passes; peer workers are nested and excluded from top-level rows; remote supervisor shows WorkersWorkingBar and descendant approvals; steady-state detail-pane cadence is no worse than the pre-migration baseline; PRODUCT/physical exceptions match the audited allowlist only. |
| **5 — iOS cutover** | Link both modules, replace the switch-active remote model with the host-qualified store, add Workers, rollups/worker approvals and hard-block notice. | iOS builds and simulator snapshots pass; all exhaustive switches compile; workers are hidden from ordinary sessions; a worker approval can be answered from its supervisor; mixed connected hosts remain independent. |
| **6 — fleet/mixed-version gate** | Exercise old/new Mac and iOS pairs, reconnect races, capability withholding, two-part readiness, update-required UX, lints and all cross-platform integration tests. Ship the one long-lived PR with dual emit. | Old clients never receive `.queued` or new verbs; a capable and an incapable client on one host are served correctly at the same time; a peer advertising only one half of readiness is update-required and is offered by neither `transferDestinations()` nor `meshDispatchPossible(for:)`; old hosts contribute exactly one update row; Linux, Darwin and iOS suites plus convergence, purity and UI lints are green. |
| **7 — one-release cleanup (separate PR)** | After one full supported release cycle, stop authoring the migrated legacy fields/sentinels and stop reading them in the fold. Retain their v1 encode/decode, defaulted storage and golden fixtures permanently. | Supported-version release gate is approved; facet-only new↔new and explicit update-required new↔old tests pass; the purity `DUAL-EMIT` class is empty while the pinned `ABI-PERMANENT` class is intact; v1 golden fixtures are still byte-identical; no UI or fold path reads a retired product field. |

The migration does not broaden physical access. Opening a worktree in Terminal or Finder, copying
its owner-local path, and configuring/opening an Obsidian vault are disabled for a peer-owned
project and name the owning Mac. Their path values may be displayed/relativized as projection data,
but the viewer must not pretend its filesystem can open them. These are the only parity exceptions
whose limitation is physical ownership rather than capability/scope/product policy; the exact
sites are tracked in `docs/UI_PARITY_AUDIT.md`.

> **Owner decision (2026-09-03) — explicit physical-owner exception.** Remote filesystem actions
> render a disabled explanation naming the owner. They are not hidden, silently no-op, or routed to
> the viewer's filesystem.

> **Owner decision (2026-09-03) — delivery shape.** Phases 1–6 live on one long-lived branch and
> ship as a single PR. Phase 7 is a separate follow-up after one release cycle.

### 10.15 Deferred review notes

The 2026-09-03 adversarial review of this section raised eleven findings, all rated BLOCKER, HIGH
or MEDIUM. Every one was re-verified against this worktree and applied in place above; none was
rated LOW, so nothing was deferred on the grounds of being non-local or ambiguous. Two follow-on
items are recorded here because they are real work that this section deliberately does not
specify, rather than corrections it declined:

- **The artifact fetch wire shape is named but not drawn.** §10.11 fixes the requirement — an
  opaque `artifactID` retrieved over the same authenticated connection, owner-resolvable, single-
  use, expiring — and fixes the fallback if it is not built (export/diagnostic report becomes an
  explicit owner-only parity exception). The framing, chunk size and backpressure rules belong with
  the transfer surface in `docs/MESH_TRANSFER.md` and are settled when Phase 3 lands, not here.
- **The purity baseline is generated, not transcribed.** §10.9 fixes the classification scheme and
  the disposition each class carries, but the concrete path+symbol rows are the output of running
  the scan in Phase 1. Writing today's guess at that list into the design would create a second
  source of truth that drifts against `hydrangea/Sources` on the first unrelated commit.

### 10.16 Review findings rejected

None. All eleven findings were checked against the cited code before being applied, and each
citation held:

| # | Claim spot-checked | Verified at |
| --- | --- | --- |
| 1 | worktree ancestry and spawn ancestry are distinct fields | `Sources/NucleicCore/Session.swift:70–87`, `Sources/NucleicCore/AppStore.swift:11379–11395` |
| 2 | host sends approvals only for an exact subscription; `snapshot` takes no capability | `Sources/NucleicCore/Sync/ConnectionHandler.swift:1078`, `:483`, `Sources/NucleicCore/Sync/SyncHostBridge.swift:40` |
| 3 | `respondToApproval` consults viewer state before local ownership | `Sources/NucleicCore/AppStore.swift:20975` |
| 4 | the row store holds no transcript/readiness/tally; cards are local-only | `Sources/NucleicCore/AppStore.swift:898–909`, `:16032–16045`, `:829–831` |
| 5 | transfer and dispatch gate on connectivity, not projection readiness | `Sources/NucleicCore/AppStore.swift:20055–20061`, `:21442–21455` |
| 6 | v1 corpus is permanently frozen; the migrated fields are non-optional | `fixtures/protocol-abi/README.md:9`, `Sources/NucleicProtocol/Sync/WireMessages.swift:751` |
| 7 | product vocabulary already exists in executable Hydrangea source | `hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift:60–61`, `hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift:92–94` |
| 8 | Build/Run is project-scoped; export returns contents the viewer writes | `Sources/NucleicApp/ProjectView.swift:95`, `Sources/NucleicApp/SessionDetailView.swift:4393` |
| 9 | one shared broadcast, forwarded unchanged; `send` applies only the dialect | `Sources/NucleicCore/AppStore.swift:15501`, `Sources/NucleicCore/Sync/ConnectionHandler.swift:1082`, `:1261` |
| 10 | one fixture pair per discriminator tag; v1 Hello pins `clientCaps == nil` | `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:68`, `:248` |
| 11 | the convergence manifest is executable Python, not JSON | `tools/hydrangea-convergence/check.py:333`, `:386`, `:1564` |

## 11. Platform

*(Added 2026-10-08, owner-approved.)* Hydrangea grows past the SDK this document migrates: it gains
an agent-runtime port with the backends as plugins, the container and VM engines, cross-host
workspace leases, a shell-to-kernel trace model, warm-standby failover, step-boundary live moves
and a `hydrangead` that runs agents on its own. The phases above stay as written; the platform work
starts after Phase 8, which it promotes to the first blocker so that nothing new is twinned. The
decisions, tracks, milestones and risks live in
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md), which is the tracker; this section only
records that it exists and what it supersedes here (§1's "not absorbing the app" non-goal for
agent execution, containers/VMs and tracing, and §5.10's companion-executor resolution).

*2026-10-16 (D1, Linux transport).* The node now serves the mesh on Linux:

- **Transport.** `HydrangeaMesh` adds `NIOLANListener` and `NIOLANChannel` (SwiftNIO). They are
  used wherever Network.framework is absent and behind the same `SyncListener`, `FrameChannel` and
  `PeerDialer` seams the Darwin path uses. The wire is unchanged: the same framing, Noise keys and
  frames (handshake, Welcome, sync, lane and live-view), and no corpus changed.
- **Discovery.** Bonjour (`LANBrowser`, `WideAreaDiscovery`, the `_nucleic._tcp` advertisement,
  `.bonjour` dials) and `MeshPathMonitor` stay Darwin-only. A Linux node is reached through the
  addresses it publishes, and finds peers through their stored addresses and rendezvous.
- **Configuration.** `TransportSelection.lanListener` (additive) sets the bind address, a strict
  port, and the hosts to publish.
- **Durability.** Durability also constructs on Linux now: a self-contained receiver custody may
  release its own startup latch. See
  [HYDRANGEA_HYDRANGEAD_D1_PLAN.md](HYDRANGEA_HYDRANGEAD_D1_PLAN.md) §4, findings 8 and 10.
