# Hydrangea Architecture & SDK/API Optimization Handoff

Status: **SCHEDULED, 2026-12-08** (proposed 2026-12-07; tracker section "Track O: architecture optimisation" in [`HYDRANGEA_PLATFORM_PLAN.md`](HYDRANGEA_PLATFORM_PLAN.md); the body below is the original text, and the corrections, the owner's decisions and the location of the dispatch plan are in the last section, "Intake of 2026-12-08").
Audited read-only against HEAD `5b4b32144` across all 33 Swift targets in `hydrangea/` (745 production files / 287,144 LOC; 686 test files / 255,977 LOC), `hydrangea/os/` (3,841 LOC), `hydrangea/shell/` (5,307 LOC), `Sources/NucleicCore/` + `Sources/NucleicApp/` integration, and all specifications in `hydrangea/docs/`.

Purpose: Give a long-running orchestrator agent a self-contained, file-and-line-grounded architectural review, target design blueprint, owner-decision gate table, and phased work-package catalog (`OPT-0.*` through `OPT-3.*`) ready to integrate directly into [`HYDRANGEA_PLATFORM_PLAN.md`](HYDRANGEA_PLATFORM_PLAN.md) without re-scouting.

---

## 1. Orchestrator Intake Protocol

When integrating this handoff into the active roadmap:

1. **Triage by Gate Class before dispatching workers:**
   * **`Autonomous (No Owner Gate)`**: Pure bug fixes, internal hot-path performance fixes, actor/file decompositions, internal storage/I/O optimizations, and wire-compatible transport fixes that add zero public SDK declarations and break zero ABI fixtures. Dispatch immediately in **Phase 0** and **Phase 1**.
   * **`Owner-Gated (OD-1 … OD-12)`**: Any change adding or modifying `public` SDK APIs, wire capabilities/envelopes, protocol versions, or repository/licensing splits (per project conventions `OwnerCapabilityGating` and `PackageAccessKeepsHelpersOutOfTheSDK`). Batch the relevant `OD-*` rows from [§4 Owner Decision Register](#4-owner-decision-register) into a single structured owner-decision ask *before* dispatching Phase 2 / Phase 3 waves, while executing all `Autonomous` items in parallel.
2. **Respect every compatibility & safety invariant in [§10 Non-Negotiable Invariants](#10-non-negotiable-invariants):**
   * Never rename frozen on-disk/on-wire literals listed in [`../README.md`](../README.md) (`nucleic.carbon.*`, `refs/nucleic/carbon/*`, `canServeCarbon`, `carbon*` v1 tags, `<Application Support>/carbon/`, etc.).
   * Any wire addition follows `HYDRANGEA_RUNNER.md §11.4` additive rules + ABI corpus fixtures; never break v1/v2 frozen corpora.
   * Run heavy Linux builds/tests in a scratch container with `--scratch-path hydrangea/.build/<dir>` on the worktree mount (container root disk is ~8 GB); run Darwin targets and app builds in a macOS VM (and suspend/stop the VM immediately when idle); verify static musl `nucleicd` and iOS compilation on every cross-cutting wave.
3. **Avoid treating symptoms while these work packages are open:**
   * Do **not** add more custom JSON caching/splicing to `HydrangeaShardStore`, new `can*` booleans to `WireCapabilities` (unless owner-approved), new `Delegates` post-init `var` slots on `HydrangeaNode`, new ad-hoc guest/grant checks outside a centralized policy helper, or new `package`-only duplicates across `HydrangeaCore` and `NucleicCore`. Route new work into the target patterns below.

---

## 2. Quantitative Baseline & Systemic Root Causes

### 2.1 Codebase Baseline Snapshot (HEAD `5b4b32144`)

| Area / Target | Files | Prod LOC | Primary Architectural / Performance Pressure |
|---|---:|---:|---|
| `HydrangeaNode` | 121 | 53,511 | Single `actor HydrangeaNode` holds **124 stored properties**, **121 public methods across 22 files**, **17+ public Error types**, **60 `@unchecked Sendable` types**, ~15 manual reentrancy fences. `Convergence/HydrangeaNodeLanes.swift` alone is **10,370 LOC**. |
| `HydrangeaCore` | 54 | 51,293 | `HydrangeaShardStore.swift` (**8,755 LOC**), `@MainActor HydrangeaService.swift` (**4,988 LOC**), `HostGitHardening.swift` + `HostGitProfile.swift` + `GitRunner.swift` (**10,528 LOC**), `HydrangeaSnapshotter.swift` (3,547 LOC), `HydrangeaSyncCoordinator.swift` (2,582 LOC). |
| `HydrangeaProtocol` | 118 | 35,825 | Triple-tree CBOR encoder, copying decoder, asymmetric `Data` encoding, 83 `ClientMsg` + 62 `HostMsg` flat enum cases, 52 `WireCapabilities` + 28 `WireClientCapabilities` bools, UI/product types (`ActivityScale`, `StreakState`, `"nucleic_review_plan"`). |
| `HydrangeaMesh` | 36 | 18,900 | `ConnectionHandler.swift` (4,419 LOC) + `PeerClient.swift` (4,271 LOC) + `SyncHost.swift` (1,522 LOC); monolithic stream HoL blocking; serial fan-out; N× full-file roster persists. |
| `HydrangeaWorkspacesDarwin` | 35 | 16,328 | `VZWorkspaceEngine` monolith (**12,958 LOC** across 25 files, incl. 7,786 LOC Vision-OCR/MDM `MacOSBase/`); dead `HydrangeaCore` dep; vsock sleep-polling & `usleep`. |
| `HydrangeaWorkspaces` | 74 | 12,739 | Mixes 6 layers (model, container manager, gate, leases, VM specs, ES pump); `WorkspaceHost` god-protocol (7 `associatedtype`s, 42 methods); `CoreGraphics`/`ImageIO` leak. |
| `HydrangeaConvergence` | 19 | 12,610 | `LaneReplica.swift` (5,082 LOC), `LaneCapturer`/`LanePublisher` (2,892 LOC); separate chunk cache from `HydrangeaShardStore`; full `chunkHomes` rebuild per edit. |
| `HydrangeaVault` (+ `Tools`/`Conformance`/`PSL`) | 31 | 21,704 | Depends on `HydrangeaMesh` solely for `EnumerableSecretStore`; forces internal `HydrangeaVaultTools`; core APIs (`VaultBroker`, `VaultExecutorRegistry`) all `package`-private; hardcoded `"nucleic.*"` X2 shortcut; piggybacks on `CredentialKind("vault-entry/")`. |
| `HydrangeaRuntime` + `PluginKit` + 4 Plugins + `ToolServer` | 109 | 27,171 | `PluginKit` lacks shared `ToolGatePipeline`/`WorkspaceRunSession`/`WarmProcessPool`; 400–600 LOC duplicated per plugin with live drift; per-request `URLSession` in `ClaudeTokenProxy`; per-tool `python3`/`node` spawns. |
| `HydrangeadCore` + `Control` + `hydrangead` | 41 | 12,393 | Plugin registration hardcoded in 5 files; per-turn container wipe on UDS unlink; long-poll `sessionEvents` disconnect task leak; no server-push streaming or JSON-lines mode. |
| `Sources/NucleicCore` + `NucleicApp` glue | 25+ | 10,223+ | `AppStore+HydrangeaNode.swift` (**3,287 LOC**) bypasses public `HydrangeaNode` via 25-arg `serverDependencies:`; `NucleicCore` imports 20 `Hydrangea*` modules; 19,682 LOC of agent/runtime adapters still app-side; 21,716 LOC of duplicated `HostGit*` code. |

### 2.2 Seven Systemic Root Causes

1. **Whole-file JSON metadata + loose file-per-shard + disabled `.full` GC:** Shipping GC is locked to `.orphanOnly`, so checkpoints every 32 snapshots grow `heads.json`/`retention-roots.json` unboundedly (production telemetry: **70,000 roots / 15.4 MB per head**, 13–19 MB JSON files, **117 GB / 292,342 loose manifests** in one project). Roughly **13.4k LOC** of custom JSON splicing, binary GC graph caches, temp-owner sidecars, and deferred directory walks exist solely to survive this storage model.
2. **Single monolithic Noise stream + triple-tree CBOR + missing `TCP_NODELAY` + asymmetric `Data` encoding:** Client→Host binary frames encode `Data` as CBOR integer arrays (**1.9× wire bloat + ~48× heap blowup**, doubled on Bridged Direct). Bulk 2–4 MiB traffic shares one sequential-nonce stream with 100 ms B6 failover heartbeats while Darwin LAN runs with Nagle enabled and `MultipathFrameChannel` only ACKs every 32 frames.
3. **Facade & actor consolidation inversions:** `HydrangeaNode` accumulated 124 properties and 17 delegate slots (plus 4 hidden `as?` downcasts and closures/live objects violating [`HYDRANGEA_SDK_DESIGN.md`](HYDRANGEA_SDK_DESIGN.md) §4), `HydrangeaService` still executes durability work on `@MainActor`, and `AppStore` bypasses the facade via raw `SyncHostBridge`/`HydrangeaNodeMigrationHook` leases — making Stage 2 (`hydrangead-control/v2`) a 44-day structural rewrite instead of a thin IPC layer.
4. **Seven overlapping replication pipelines:** Durability Shards, Live Lanes (B5/B9/C5), Transfer 2PC, Transcript Mirrors, Track S Shared State, Credential Mesh, and a sibling C3 Trace Store independently chunk, encrypt, cache, and transfer overlapping bytes.
5. **Host-UID virtiofs sharing of `.git` and session metadata:** Sharing host-owned `.git` admin directories and the sessions root read-write into host-UID containers caused Track H to explode past **135+ eng-days** and **29.2k LOC** of userspace git emulation (duplicated between `HydrangeaCore` and `NucleicCore` with 13 declared divergences), disabled `core.fsmonitor`/`index.threads`/`splitIndex` globally, and still required OS confinement in landing 1b.
6. **Fragmented procedural authorization:** Security is enforced across **8 overlapping, non-composing engines** and **495+ check sites** (coarse `DeviceScope`, `GuestGrant`, 80 boolean capability flags, `clients.json`, Vault tables X/B/V, Gateway OAuth/Mandates/`GatewayStartPermit`, `HydrangeaApprovalBroker`, tainted profiles), causing repeated multi-round critic defects, negative-polarity hacks (`confirm.exempt`), and spec-vs-code contradictions.
7. **Unfinished plugin-kit extraction & hot-path runtime waste:** Duplicated plugin orchestration caused live stage-order drift, explicit-decision cache bypasses, dropped extensions on resume, and dead Linux container loss-detection; meanwhile `ClaudeTokenProxy` creates a fresh `URLSession` per LLM call and `hydrangeaos_gate.c` executes `kmalloc(4096)` + `d_path()` + 2–3 global spinlocks on every `open()`.

---

## 3. Target System Architecture Blueprint

### 3.1 Target Module Dependency DAG

```mermaid
flowchart BT
    Base["HydrangeaFoundation\n(IDs, SecretStore, PeerPrincipal,\nConcurrency/Timeout, CBOR/Noise)"]
    Wire["HydrangeaProtocol\n(Wire DTOs, RPC/Stream Envelope,\nFeatureSet Capabilities, Policy)"]
    Net["HydrangeaTransport\n(NW/NIO TCP + QUIC, Relay,\nControlSocketServer)"]
    Mesh["HydrangeaMesh\n(PeerSession, Router, Roster,\nHappy-Eyeballs Dialer)"]
    Store["HydrangeaStorage\n(SQLite WAL + Unified Chunk/Blob Store,\nCrypto, GC, LockLedger, Safety/Git)"]
    Conv["HydrangeaConvergence\n(LaneServer, LaneFollower, Mirrors,\nStagingAdoption, DeltaTransfer)"]
    Vault["HydrangeaVault\n(Entries, Broker, Replicator,\nHostTools — NO Mesh dep)"]
    WSModel["HydrangeaWorkspaceModel\n(Pure Foundation types + Protocols)"]
    WSEngines["HydrangeaWorkspaces{Darwin,Linux,Windows}\n+ HydrangeaWorkspacesMacOSBase (separate)"]
    Runtime["HydrangeaRuntime + PluginKit\n(AgentBackend, ToolGatePipeline,\nMCPServerCore/ToolServer, Plugins)"]
    Node["HydrangeaNodeClient Protocol\n(In-Process HydrangeaNode Sub-Actors\n↔ Out-of-Process HydrangeadClient)"]
    Apps["hydrangead / NucleicApp / 3rd-Party Hosts"]

    Wire --> Base
    Net --> Base
    Mesh --> Wire & Net
    Store --> Wire
    Conv --> Store & Wire
    Vault --> Wire & Base
    WSModel --> Wire
    WSEngines --> WSModel
    Runtime --> Wire & WSModel & Net
    Node --> Mesh & Store & Conv & Vault & WSModel
    Apps --> Node & Runtime & WSEngines
```

Key dependency cleanups enforced by this graph:
* **Severed:** `HydrangeaVault → HydrangeaMesh` (delete internal `HydrangeaVaultTools`), `HydrangeaToolServer → HydrangeaPluginKit`, `HydrangeaWorkspacesDarwin → {HydrangeaCore, HydrangeaRuntime, NIOPosix}`, `HydrangeaPluginGrok → HydrangeaPluginACP`, `HydrangeaWorkspaces → {CoreGraphics, ImageIO}`, `HydrangeaNodeTests → {HydrangeadCore, HydrangeadControl}`.
* **Retired / Consolidated:** `NucleicRemoteProjection` (cut over to `HydrangeaRemoteProjection`), `HydrangeaTailnet` / `TailscaleKit`, `Joannis/swift-nio-ssl` fork (once upstream Windows PR #567 merges).
* **Split out of proprietary `hydrangea/` (F6):** `hydrangeaos-kernel` (GPL-2.0 `hydrangeaos_gate` + kernel build scripts) and `HydrangeaPublicSuffixData` (MPL-2.0 SwiftPM package).

### 3.2 Target `HydrangeaNodeClient` Facade & Stage-2 Parity Surface

Both in-process `HydrangeaNode` and out-of-process Stage-2 `HydrangeadNodeClient` conform to **one** protocol-backed, sub-service facade so consumers (including `AppStore` and tests) never code against concrete node actors or internal leases:

```swift
public protocol HydrangeaNodeClient: Sendable {
    var mesh: any HydrangeaMeshService { get }             // peers, pairing, presence, roster
    var durability: any HydrangeaDurabilityService { get } // heads, restore, GC, eviction, locks
    var continuity: any HydrangeaContinuityService { get } // dispatch, transfer, evacuation, standby
    var lanes: any HydrangeaLanesService { get }           // convergence, mirrors, parked edits
    var leases: any HydrangeaWorkspaceLeaseService { get } // cross-host workspace leases
    var vault: any HydrangeaVaultService { get }           // entries, fill broker, executors
    var trace: any HydrangeaTraceService { get }           // trace ingest, query, redo summary
    var diagnostics: any HydrangeaDiagnosticsService { get } // strictly read-only typed snapshots & logs

    func start() async throws(HydrangeaError)
    func stop() async
    func reconfigure(_ patch: NodeRuntimePatch) async throws(HydrangeaError)

    /// Bounded multi-subscriber topic stream (matching HydrangeaProjectionStore.changes())
    func events(topics: Set<NodeEventTopic>, buffering: EventBuffering) -> AsyncStream<NodeEvent>
}
```

* **Internal decomposition:** Replace `HydrangeaNode`'s 124 stored properties with focused internal actors (`MeshCoordinator`, `DurabilityCoordinator`, `ContinuityCoordinator`, `LaneServer`, `LaneFollower`, `LaneMirrorManager`, `LaneStagingAdoption`, `LaneLeaseCoordinator`, `LeaseCoordinator`, `VaultCoordinator`) orchestrated by a slim lifecycle shell.
* **Construction ergonomics:** Replace the 19-field `Configuration` + 17-field `Delegates` + 4 hidden `as?` downcasts + 25-arg `serverDependencies:` with grouped `Codable` sub-configs (`IdentityConfig`, `TransportConfig`, `ContinuityConfig`, `StorageConfig`) and explicit capability registration on `HydrangeaNodeBuilder`.
* **Strict §4 DTO boundary:** Zero closures (`leasePresenceProbe`, `nativePlacement`) and zero live handles (`treeChangeSource`, `sleepAssertionPort`, `dispatchStore`, `vaultSecretStore`, `SyncHostBridge`) crossing public delegates — making Stage 2 `hydrangead-control/v2` a mechanical CBOR/UDS transport over the exact same protocol.

### 3.3 Target Security & Principal Model (`PeerPrincipal` + `AuthorizationPolicy`)

```swift
public struct PeerPrincipal: Sendable, Equatable {
    public let deviceID: DeviceID
    public let peerKind: PeerKind
    public let trust: Trust              // .member(scope) | .guest(VerifiedGuestPolicy)
    public let features: FeatureSet      // versioned feature groups, replacing 80 individual bools
    public let connectionEpoch: UInt64   // bumped on revocation/grant change -> atomic disconnect
}
```

* Threaded from `ConnectionHandler` through `SyncAppMessagePeer`, `SyncHostBridge`, live-view routers, and `HydrangeaNode` (eliminating per-message async `committedPin` lookups and TOCTOU windows).
* One centralized `AuthorizationPolicy.evaluate(principal:action:resource:)` table governs RPC verbs, broadcasts, cast channels, live-view namespaces, and vault actions.
* **Unforgeable human confirmation:** Replace bare `VaultApprovalPort` closures with `HumanApprovalAuthority` vending a module-sealed `HumanConfirmedPermit` (impossible to construct from cached/auto decisions), unified with `GatewayStartPermit` under one `SignedActionPermit` + `SpentPermitStore`.
* **Structural taint:** `SessionProvenance.taint: TaintOrigin?` enforces container-only execution, disables host/VM/`linux_container`/host-git escapes, and propagates across Orchestra supervisor/child derivation centrally.

### 3.4 Target Storage & Replication Consolidation (7 Pipelines → 3)

| Current (7 Overlapping Pipelines) | Target (3 Clean Primitives) |
|---|---|
| 1. `HydrangeaShardStore` loose files + 13–19 MB JSON metadata + `.gc-graph-cache` + `.shard-maintenance` + `HydrangeaPersistenceCoordinator` 10–12 I/O dual-writes<br>7. Sibling C3 `hydrangea-trace` store | **1. Unified SQLite WAL Metadata + Content-Addressed Chunk/Blob Store:** All metadata (`heads`, `retention_roots`, `manifests`, GC graph edges, `writer_epochs`, `holding_ledger`, `usage_accounts`, `lock_ledger`, node persistence tables, trace segment index) in SQLite WAL; immutable encrypted chunks/blobs on disk shared across snapshots, live lanes, and traces; `.full` rolling-K retention retirement enabled. |
| 2. Live Lanes (B5/B9/C5) with separate `LaneChunkCache`<br>3. Transfer 2PC (`git bundle create` from scratch)<br>4. `HydrangeaMirror` 90 s transcript pull loop | **2. Unified Streaming Lane & Delta Transfer Engine:** Live lanes write into the shared chunk store; `HydrangeaTransfer` sends only deltas (refs/commits + ops past `laneCursor`) whenever destination holds a warm B6 standby or B9 mirror; `TranscriptMirrorStore` is fed by live lane push with pull only on sequence gap. |
| 5. Track S (2 copy-pasted 2 s polling views)<br>6. Credential Mesh (+ piggybacked `vault-entry/`) | **3. Event-Driven Typed State & Dedicated Vault Sync:** One event-driven `org.hydrangea.shared.values` view (zero 2 s polling) + a dedicated bidirectional authenticated Vault sync/fill stream with separated metadata & secret storage and full AEAD AAD authentication. |

---

## 4. Owner Decision Register

Items below require owner approval under `OwnerCapabilityGating`, `PackageAccessKeepsHelpersOutOfTheSDK`, or licensing policy before implementation of their gated waves. **All `Autonomous` items in Phase 0 and Phase 1 can proceed immediately without waiting on these decisions.**

| ID | Topic | Recommended Decision | Unblocks |
|---|---|---|---|
| **OD-1** | **F6 Copyleft Break-Out & `projections.toml`** | Extract GPL-2.0 `hydrangea/os/kernel/hydrangeaos_gate/` (+ kernel build scripts) into public `hydrangeaos-kernel` repo; extract MPL-2.0 `HydrangeaPublicSuffixData` into a standalone public SwiftPM package; fix `hydrangea/os/LICENSE`; flip `projections.toml` `visibility_policy` for `hydrashell`/`hydrangeaos`/`nucleic-brush`/`containerization` to `"private"`. | `OPT-0.12`, any child-repo or external binary release |
| **OD-2** | **Client→Host Byte-String Capability** | Add `canReceiveByteStrings` to `WireCapabilities` (matching existing `WireClientCapabilities.canReceiveByteStrings`), or wrap `BridgeData.bytes` and `TransferChunk.data` in `CBORByteString`, and enable `.dataAsByteString` on `SyncClient.send`. | `OPT-0.1` (eliminates 1.9× wire bloat & 48× heap blowup on all Client→Host binary traffic) |
| **OD-3** | **Batched Non-Waiting Implicit Lock RPC** | Add additive `tryAcquire: Bool` + multi-path batch support to `HydrangeaLockRequest` (gated by capability bit / feature tag), plus optional `FetchManifestChain` batch ancestor walk RPC. | `OPT-1.5`, `OPT-1.3` |
| **OD-4** | **Gateway G1 TLS Strategy (Drop ClientHello Pre-Parser)** | Ship G1 with **DNS-01 only** (zero custom internet-exposed TLS ClientHello parser on port 443) until native ALPN inspection lands in upstream `apple/swift-nio-ssl`, and drop the `Joannis/swift-nio-ssl` fork once Windows PR #567 merges. | `OPT-2.7`, eliminates port-443 parser-differential attack surface & 4 SwiftPM conflict warnings |
| **OD-5** | **Guest Vault Fill Spec vs. Code Contradiction** | Reconcile [`HYDRANGEA_PLATFORM_PLAN.md`](HYDRANGEA_PLATFORM_PLAN.md#L2262) (guests with `credentials.receive` allowed on `org.hydrangea.vault.fill`) vs [`HydrangeaNode+VaultFill.swift`](../Sources/HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift#L18-L19) (all guests hard-refused; `.control` required). **Recommended:** keep guests hard-refused directly on `org.hydrangea.vault.fill` and route connector fills strictly through the Mac-hosted broker forwarding path (Gateway D5). | `OPT-2.3`, Vault V4 & Gateway G8 |
| **OD-6** | **Public Vault SDK Surface & Dedicated Vault Sync** | Promote `VaultBroker`, `VaultExecutorRegistry`, `VaultFillPayloadCoding`, `VaultHostTools`, host-extensible `VaultBrowserAllowlist` (incl. Chrome), and `HydrangeaNode.vault` to `public`; replace hardcoded `"nucleic.*"` X2 auto-admission with host-injected `trustedExecutorClasses`; separate vault metadata from secret blobs and migrate off `CredentialKind("vault-entry/")` to a dedicated bidirectional authenticated stream. | `OPT-2.3`, third-party Vault executors |
| **OD-7** | **`HydrangeaNodeClient` Protocol Facade & Delegate Cleanup** | Approve refactoring `HydrangeaNode` into a protocol-backed sub-service facade (`HydrangeaNodeClient`), unified `HydrangeaError`, typed diagnostics enums, multi-subscriber bounded `events(topics:)`, split `HydrangeaHostControlDelegate` (moving Nucleic's `autoShip`/`shipBranch` to opaque facets), and removing closures/live objects from public delegates **before** freezing `hydrangead-control/v2`. | `OPT-2.4`, Track T Stage 2 (T10–T15) |
| **OD-8** | **Open `BackendID`, Plugin Factory & `RunSpec` Cleanup** | Change `BackendID` to an open `RawRepresentable` string struct (wire-compatible string encoding); change `LinkedAgentPlugin.Factory` to `(BackendID, SessionID, PluginRuntimeContext) -> any AgentBackend`; move Nucleic's 7 `allow*VM*`/`allowHostExec` flags out of `RunSpec` into `RunExtensions`; add `.defer`/`.updateInput` to `PreToolUseDecision` and open `AgentStepCheckpoint.Boundary`. | `OPT-2.5` |
| **OD-9** | **Shared SDK System-Safety Module (Track H Unification)** | Export one shared `HostGitHardening` / `DescriptorFileOpen` / `SpawnSignalMask` surface from `HydrangeaCore` (or `@_spi(NucleicInternal)` / `HydrangeaSystemSafety`) so `NucleicCore` deletes its 21.7k-LOC divergent duplicate and `HYDRANGEA_HOSTGIT_PROFILE_ROOT` env smuggling. | `OPT-2.6`, Track H landing 1b / H2 |
| **OD-10** | **SQLite WAL Metadata Store & `.full` GC Activation** | Approve SQLite WAL as the authoritative metadata/index store for `HydrangeaShardStore` and fresh `hydrangead` nodes (with zero-data-loss one-time import from `heads.json`/`retention-roots.json`, keeping opt-in legacy compatibility only for downgradable macOS channels) and flipping `.full` rolling-K retention retirement on once fleet floor passes. | `OPT-1.2` |
| **OD-11** | **QUIC Transport & Protocol v3 RPC/Stream Envelope + Tailnet Removal** | Approve migrating LAN/Direct/Lease mesh transport to QUIC (`NWProtocolQUIC` + NIO-QUIC, retiring `RUDPFrameChannel`, `MultipathFrameChannel`, and `HydrangeaTailnet`/`TailscaleKit`), introducing Protocol v3 multiplexed RPC/Stream envelope + `FeatureSet` capability negotiation + `ClientMsg.unknown`, and retiring v1/`carbon*` dual-emit on fleet-floor clearance. | `OPT-3.1`, `OPT-3.2` |
| **OD-12** | **Hydrangea-Native API Agent Loop & `HydrangeadControl` Push/JSONL** | Approve (a) adding bidirectional server-push streaming + opt-in JSON-lines/schema mode on `HydrangeadControl` v1.1/v2, and (b) promoting `HydrangeaPluginClaude/Translation/`'s Anthropic/OpenAI/xAI codecs into an optional Hydrangea-native API agent loop backend (for deterministic checkpoints and resilience against upstream CLI regressions). | `OPT-3.4`, `OPT-3.5` |

---

## 5. Phase 0: Immediate High-ROI Bug, Perf & Licensing Stops

All items below except `OPT-0.1` (half gated by `OD-2`), `OPT-0.10` (shared validator is internal), and `OPT-0.12` (`OD-1`) are **wire-compatible and immediately dispatchable**.

### `OPT-0.1` — Fix Asymmetric `Data` CBOR Encoding, `TCP_NODELAY`, `Multipath` ACK Starvation & `UDPSocket` Polling
* **Track Integration:** Prerequisite to **B4/B6** (sub-second LAN failover drills), **B5/B9** (lane bandwidth), and **Bridged Direct**.
* **Gate Class:** Mostly `Autonomous` (`canReceiveByteStrings` on `WireCapabilities` is `OD-2`; wrapping `BridgeData.bytes` and fixing `TCP_NODELAY`/`Multipath`/`UDPSocket`/`FrameAccumulator`/`RelayWebSocket`/`NoiseError` are `Autonomous`).
* **Defects & Anchors:**
  1. Missing `tcp.noDelay = true` on Darwin LAN: `hydrangea/Sources/HydrangeaMesh/LANTransport.swift:200-206`, `PeerDialer.swift:166-173` (40–200 ms Nagle stalls breaking B6 `p99 <= 5 ms`).
  2. `SyncClient.send` (`hydrangea/Sources/HydrangeaProtocol/Sync/SyncClient.swift:270`) never passes `encoderOptions: .dataAsByteString` or `maxFrameSize` and has no `OutboundByteBudget`. Every Client→Host `TransferChunk` (`TransferMessages.swift:908,954`) and `BridgeData` (`BridgeMessages.swift:114`) inflates 1.9× wire / 48× RAM (twice on Bridged Direct).
  3. `MultipathFrameChannel.handleDirectFrame` (`Direct/MultipathFrameChannel.swift:505-513`) only ACKs when `directInboundSinceAck >= 32` (no byte threshold, no timer) → 1–31 idle frames fail back after 15 s; 5 × 2 MiB shards blow `retransmitCap = 8 MiB` (`:174,216`) mid-transfer.
  4. `UDPSocket.receive` (`Direct/UDPSocket.swift:187-202`) busy-sleeps 50 ms on `Task.sleep`; `RUDPFrameChannel.timerTick` (`Direct/RUDPFrameChannel.swift:175-202`) unconditionally re-blasts all 256 unacked packets every 200 ms with no per-packet timestamps/RTO + 1:1 ACK storm.
  5. `FrameAccumulator.push` (`CBOR/WireFraming.swift:34-48`) does O(N²) `buffer.removeSubrange` per frame; `HydrangeaHeadsAssembly.add` (`PeerClient.swift:1573,3863-3865`) re-encodes every decoded page back into CBOR to count bytes; `ConnectionHandler.sendHydrangeaHeads` (`:1774-1942`) encodes 4× and `sendUnsolicited` (`:2643-2691`) encodes 3×; `ConnectionHandler.kindName` (`:3207`) and `WireRefusalLog.caseName` (`DisplayContentBounding.swift:422`) call `Mirror(reflecting:)` on hot paths.
  6. Linux `RelayWebSocket` (`RelayTransport.swift:575-588,681-690`) never checks pongs and lacks a `maxFrameSize` cap on `.continuation` fragments (OOM vector); `SyncClient.messageLoop` (`SyncClient.swift:546-554`) ignores `NoiseError.decryptFailed` instead of tearing down; `MeshRosterMerge.apply` (`MeshRosterMerge.swift:212-219`) triggers N serial double-write+readback `FilePairedDeviceStore.persist()` calls (`FilePairedDeviceStore.swift:237-262`) even on `lastSeenAt`-only bumps.
* **Implementation Spec:** Set `tcp.noDelay = true`; add 256 KiB byte threshold + 200 ms delayed-ACK timer to `MultipathFrameChannel`; convert `UDPSocket` to `DispatchSourceRead`/`kqueue`/`epoll` and add per-packet RTO + delayed ACK to `RUDPFrameChannel`; add head-offset + compaction floor to `FrameAccumulator`; pass `plaintext.count` to `HydrangeaHeadsAssembly.add`; cache encoded bytes in `ConnectionHandler` and replace `Mirror` with `ProtocolJSON.tag(of:)`; cap Linux WS continuation buffers + check pongs; tear down `SyncClient` on `SecureSession.isAuthenticationFailure`; batch/debounce `FilePairedDeviceStore` writes inside `MeshRosterMerge.apply`; enable `.dataAsByteString` + `maxFrameSize` on `SyncClient.send` once `OD-2` clears.
* **Exit Criteria:** `HydrangeaProtocolTests` + `HydrangeaMeshTests` green on Linux & Darwin; new regression tests covering 1-frame idle + 10 MiB shard multipath direct stability, `NoiseError` client teardown, Linux WS oversized continuation rejection, and LAN ping p99 < 2 ms in loopback/LAN benchmark.

### `OPT-0.2` — Fix Permanent Environment-Taint Bug in `HydrangeaTraceSummarizer`
* **Track Integration:** **B7** (Redo Policy) & **C3** (Trace).
* **Gate Class:** `Autonomous`.
* **Anchor:** `hydrangea/Sources/HydrangeaTrace/HydrangeaTraceSummarizer.swift:123-140, 172`.
* **Defect:** `coverageByEnvironment` accumulates every environment ever seen in a session with no detach/step scoping; one `host_exec` or macOS VM call in Turn 0 permanently downgrades coverage to `shellOnly` for every future step, making B7 answer `.ask` forever.
* **Implementation Spec:** Scope `coverageByEnvironment` to environments actually active during the target `(turn, step)` slice (track explicit environment detach/active-set transitions or intersect only environments referenced by slice events plus the session's current primary workspace).
* **Exit Criteria:** `HydrangeaTraceTests` proves a Turn 0 `host_exec` does **not** taint a Turn 1 pure containerized step; B7 redo drill passes.

### `OPT-0.3` — Fix `hydrangeaos_gate.c` Stack-Recursion Crash & Read-Path Short-Circuit
* **Track Integration:** **C3 / hydrangeaOS Kernel Gate**.
* **Gate Class:** `Autonomous`.
* **Anchor:** `hydrangea/os/kernel/hydrangeaos_gate/hydrangeaos_gate.c:259-370, 476-502, 576-591, 746`.
* **Defects:** (1) `hg_events_read` (`:746`) recursively calls `return hg_events_read(...)` after `wait_event_interruptible` (kernel stack overflow hazard); (2) `hg_file_open` allocates `kmalloc(4096)` + `d_path()` + 2–3 global `hg_lock` acquisitions on *every* read-only open even when zero read rules exist; (3) `hg_socket_connect` (`:576-591`) formats all IPv4/IPv6 sockets as `tcp4`/`tcp6` without checking `sock->type`.
* **Implementation Spec:** Replace recursion at `:746` with a `goto retry` loop; split `hg_nr_read_rules` vs `hg_nr_write_rules` counters and immediately return `0` in `hg_file_open` for read-only opens when `atomic_read(&hg_nr_read_rules) == 0`; inspect `sock->type` to emit `udp4`/`udp6` vs `tcp4`/`tcp6`; raise `HG_RING_CAP` from `2048` to `16384` (full RCU rewrite follows in `OPT-1.6`).
* **Exit Criteria:** QEMU kernel gate tests (`hydrangea/os/tests/`) pass with new tests for concurrent readers, UDP socket labeling, and zero `kmalloc` on read opens when no read rules exist.

### `OPT-0.4` — Pool Upstream `URLSession` / HTTP Client in `ClaudeTokenProxy`
* **Track Integration:** **A2** / **Vault E1** / **Model Routing Latency**.
* **Gate Class:** `Autonomous`.
* **Anchor:** `hydrangea/Plugins/HydrangeaPluginClaude/ClaudeTokenProxy.swift:1655-1671`, `Translation/TranslatingUpstream.swift:392-396`, `Sources/NucleicCore/Claude/ApprovalServerRegistry.swift:36,44,355`.
* **Defect:** `StreamingUpstreamTask.response(for:)` instantiates `URLSession(configuration: .ephemeral, ...)` on **every single model call**, forcing a fresh TCP+TLS handshake per step, zero HTTP/2 multiplexing, `Accept-Encoding: identity` (`:1096`), and 32 MiB full-body buffering on Linux. Also `ApprovalServerRegistry.swift` gates NIO container token proxies behind `#if canImport(Network)` instead of `canImport(Network) || os(Linux)`.
* **Implementation Spec:** Maintain a long-lived pooled upstream `URLSession` (with delegate router keyed by `taskIdentifier`) or NIO `HTTPClient` per proxy actor with proper teardown on `shutdown()`; fix `#if canImport(Network) || os(Linux)` in `ApprovalServerRegistry.swift`.
* **Exit Criteria:** `HydrangeaPluginClaudeTests` verifies TCP connection reuse across consecutive proxy requests on both Darwin and Linux, and zero leaked `URLSession` tasks on cancel/shutdown.

### `OPT-0.5` — Fix `HydrangeadContainerExecProvider` Per-Turn Container Destruction & Linux Plugin Attach
* **Track Integration:** **D1 / D2** (`hydrangead` rung 2).
* **Gate Class:** `Autonomous`.
* **Anchors:** `hydrangea/Sources/HydrangeaToolServer/Server/ToolEndpointServer.swift:182-185,352`, `hydrangea/Sources/HydrangeadCore/Workspaces/HydrangeadContainerExecProvider.swift:85-112,174-198`, all 5 plugins' `#if os(macOS)` guards (`ClaudeCodeBackend.swift:572,1040,1803,1834`, `CodexAppServerBackend.swift:94,537,896,1066`, `CodexExecBackend.swift:67,309,503,527`, `GrokBuildBackend.swift:68,267,528,559`, `ACPBackend.swift:97,298,606,641`).
* **Defects:** (1) Releasing a turn's tool lease unlinks `<container>.sock`, causing the next turn's new inode to trigger `HydrangeadContainerExecProvider` to stop & recreate the entire `crun` container on every turn; (2) `#if os(macOS)` disables `workspaces.attachRun` in all 5 plugins on Linux, making `HydrangeadContainerExecProvider`'s loss-polling dead code; (3) `ToolEndpointServer.swift:352` and `MCPApprovalServer.swift:2125` force `Connection: close` on every SSE `tools/call`; (4) `ControlSocketServer.eventLoopGroup` (`HydrangeaPluginKit/Endpoint/ControlSocketServer.swift:32`) hardcodes 2 NIO threads globally.
* **Implementation Spec:** Bind container UDS listeners to container lifetime (not single-turn lease lifetime); remove `#if os(macOS)` around `workspaces.attachRun`/loss delivery in all 5 plugins; keep HTTP keep-alive for non-blocking `tools/call`; scale `ControlSocketServer.eventLoopGroup` to `min(System.coreCount, 4)`.
* **Exit Criteria:** `HydrangeadCoreTests` proves multi-turn sessions reuse the same container without restart and receive container-loss notifications on Linux.

### `OPT-0.6` — Fix Nucleic's 4 Broken `resumeRun` Overrides (Data-Loss Bug on Resume)
* **Track Integration:** **A2** follow-up.
* **Gate Class:** `Autonomous`.
* **Anchors:** `Sources/NucleicCore/Codex/CodexBackends+Nucleic.swift:46-74,147-175`, `Sources/NucleicCore/ACP/ACPBackend+Nucleic.swift:44-72`, `Sources/NucleicCore/Grok/GrokBuildBackend+Nucleic.swift:40-64`.
* **Defect:** Manual field-by-field legacy `RunSpec(...)` initializers silently drop `knowledge`, `obsidian`, `obsidianEvents`, `pullRequestReview`, and (for Codex/ACP) `monitorEventSink` on every resumed turn, even though `plainResumeRun` already forwards `extensions: resume.extensions`.
* **Implementation Spec:** Delete the 4 manual `resumeRun` overrides and delegate to `plainResumeRun`, preserving all 16 `NucleicRunExtensions`.
* **Exit Criteria:** Unit tests in `NucleicCoreTests` assert all 16 `RunExtensions` survive `resumeRun` across Claude, Codex (both), Grok, and ACP.

### `OPT-0.7` — Fix C5 Workspace Lease Stdin Storm, Deferred Admission Inversion & Remote Routing Bugs
* **Track Integration:** **C5** (Workspace Leases) & **M5**.
* **Gate Class:** `Autonomous`.
* **Anchors:** `HydrangeaNode/Lease/HydrangeaLeaseBorrower.swift:289-304,356-366,816-840`, `HydrangeaNode/Lease/HydrangeaLeaseGrantor.swift:813-816`, `HydrangeaWorkspaceRuntime/WorkspaceLeaseServer.swift:108-115,142-172`, `HydrangeaWorkspaceRuntime/WorkspaceExecAdapter.swift:132,140,241,247`, `HydrangeaWorkspaces/Lease/LeaseExecRing.swift:116`, `HydrangeaWorkspacesLinux/{MicroVM/MicroVMContainerEngine.swift:166-170,HostKernel/HostKernelContainerEngine.swift:133-138}`.
* **Defects:** (1) `grantorHoldsStdin` re-sends ALL unacked `sentStdin` (up to 16 MiB) on every 5 s heartbeat and every `noteForwardApplied`; (2) `LeaseExecRing.acknowledge` does O(N) `Data.removeFirst`; (3) `WorkspaceLeaseServer.acquire` returns synthetic hold before verifying capacity (breaking grantor failover); (4) `WorkspaceExecAdapter` routes `probeControlPlane`/`requestRecovery`/`diagnoseAbnormalExit` to the **local** provider instead of remote; (5) cancellation races in `ensureChannel` and both Linux engines (`defer { starting[name] = nil }` in caller instead of inside task); (6) `LiveViewMux` caps lease frames to 25.6 KiB / 6.4 KiB (~4 MB/s LAN / ~256 KB/s relay).
* **Implementation Spec:** Retransmit `sentStdin` only on reconnect/resume or when `age > max(2 * rtt, 500ms)`; convert `LeaseExecRing` to a circular head-index buffer; reserve admission capacity synchronously in `WorkspaceLeaseServer.acquire`; route `WorkspaceExecAdapter` lifecycle calls via `providerForWorkspace` with a bounded released-lease tombstone map; move `defer` cleanup inside `Task` in `ensureChannel`, `MicroVMContainerEngine`, and `HostKernelContainerEngine`; add immediate-flush + higher append cap / window (1 MiB LAN / 256 KiB relay, window 32) for SDK namespace `org.hydrangea.workspace.lease`.
* **Exit Criteria:** `HydrangeaNodeTests` + `HydrangeaWorkspaceRuntimeTests` + `HydrangeaWorkspacesLinuxTests` pass with regression tests for zero duplicate stdin on normal heartbeats, capacity-refusal failover, remote `diagnoseAbnormalExit`, and cancel-during-start concurrency.

### `OPT-0.8` — Fix `HydrangeadControl` Concurrency/DoS Hazards & `HydrangeadHostLauncher`
* **Track Integration:** **D1 / Track T (T1–T4)**.
* **Gate Class:** `Autonomous`.
* **Anchors:** `HydrangeadCore/Control/HydrangeadControlEndpoint.swift:133-136,948-997`, `HydrangeadControlListener.swift:120,215,230`, `HydrangeadControl/ControlClient.swift:348,362`, `HydrangeadCore/Workspaces/HydrangeadHostLauncher.swift:99-118,171,248-267`, `HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift:203-246`.
* **Defects:** (1) `sessionEvents` long-poll does NOT cancel on client disconnect (leaks task + long-poll slot for 60 s); (2) `admitConnection` spawns an unbounded detached OS thread per unauthorized peer (`lingerThenClose` local DoS); (3) `ControlClient.exchange` runs blocking POSIX `send()` on Swift's cooperative thread pool; (4) `HydrangeadHostLauncher` scans lines O(N²) via `firstIndex(of: 0x0A)` instead of `LineSplitter` and fails Darwin `PATH` resolution; (5) `HydrangeadProcessSupervision` ignores `tree: true` and busy-polls at 10 ms.
* **Implementation Spec:** Register `sessionEvents` with `cancelsOnClose: true`; handle refuse+close asynchronously on a single timer/event loop without per-refusal threads; move `ControlClient` writes off cooperative threads onto a dedicated writer queue/NIO channel; switch `HydrangeadHostLauncher` to `LineSplitter` + `PATH` lookup; delegate `HydrangeadProcessSupervision.terminate` to `ProcessHandle.terminate`/`terminateTree`.
* **Exit Criteria:** `HydrangeadControlTests` + `HydrangeadCoreTests` verify instant disconnect cancellation of `sessionEvents`, bounded thread count under 1,000 unauthorized connects, and tree termination.

### `OPT-0.9` — Fix Claude A4/A5 Checkpoint Path-Traversal & Integrity Validation
* **Track Integration:** **A4 / A5 / B2** (must land before enabling `stepBoundaries` flags).
* **Gate Class:** `Autonomous`.
* **Anchors:** `hydrangea/Plugins/HydrangeaPluginClaude/ClaudeStepBoundary.swift:267-336`, `hydrangea/Plugins/HydrangeaPluginCodex/CodexStepBoundary.swift:147-151,235-261`.
* **Defects:** Unlike Codex, `ClaudeStepBoundary.localTranscriptPath` performs zero path-traversal validation on peer-supplied `checkpoint.native.relativePath`; `resumePlan` never checks `byteLength` or `sha256`; `hasDeferMarker` uses raw substring match instead of JSON parsing.
* **Implementation Spec:** Extract one shared strict path validator into `HydrangeaPluginKit` used by both Claude and Codex; enforce `byteLength` + `sha256` verification in `ClaudeStepBoundary.resumePlan`; decode JSON fields in `hasDeferMarker`.
* **Exit Criteria:** `HydrangeaPluginClaudeTests` rejects `../` traversal, truncated/tampered transcripts, and spoofed marker substrings.

### `OPT-0.10` — Finish Phase 13 Cutover (`HydrangeaRemoteProjection`) & Fix NIO Manifest Symmetry
* **Track Integration:** **SDK Phase 13 cleanup**.
* **Gate Class:** `Autonomous`.
* **Anchors:** `Package.swift:107-137`, `hydrangea/Package.swift:40-68,160-162,312-314,438-439,527`.
* **Implementation Spec:** Point root `Package.swift` targets (`NucleicCore`, `NucleicApp`, Windows DLL, Linux contract tests) to `hydrangea("HydrangeaRemoteProjection")` and delete the duplicate `NucleicRemoteProjection` target; add `.when(platforms: [.macOS, .linux, .windows])` to `swift-nio` dependencies in `HydrangeaPluginKit`, `HydrangeaToolServer`, and `HydrangeaPluginClaudeTests` so SwiftPM package-wide narrowing never drifts; fix `HydrangeaWorkspacesMDM` `_CryptoExtras` condition.
* **Exit Criteria:** Full Linux + Darwin + iOS builds green; `tools/hydrangea-convergence/check.py` updated to retire the duplicate projection group.

### `OPT-0.11` — Fix CI Blind Spots (Static Musl, iOS Build, `Package.resolved` Lockstep)
* **Track Integration:** **Build & CI Hygiene** (prevents silent 2-month regressions like musl `nucleicd` breaking from 09-18 to 11-24).
* **Gate Class:** `Autonomous`.
* **Implementation Spec:** Add required CI checks for (a) static musl `nucleicd` build, (b) iOS scheme compile (+ minimal iOS projection/protocol test target), (c) `Package.resolved` parity check between root and `hydrangea/`, and (d) extend `tools/hydrangea-purity/check.py` to scan `HydrangeaVault` and `HydrangeaMesh` for new brand leaks.
* **Exit Criteria:** CI fails closed on musl/iOS breakages or new brand leaks.

### `OPT-0.12` — Execute F6 Copyleft Break-Out & Licensing Hygiene
* **Track Integration:** **Track F (F6)** — gates all external visibility / child-repo sync.
* **Gate Class:** `Owner-Gated: OD-1`.
* **Anchors:** `hydrangea/os/kernel/hydrangeaos_gate/hydrangeaos_gate.c`, `hydrangea/os/LICENSE`, `hydrangea/Sources/HydrangeaPublicSuffixData/`, `tools/subtree-sync/projections.toml:14-115`.
* **Implementation Spec:** Extract `hydrangeaos_gate` + kernel build scripts to standalone public `hydrangeaos-kernel` repo; extract `HydrangeaPublicSuffixData` (MPL-2.0) to standalone public SwiftPM package; update `hydrangea/os/LICENSE` and generate Debian/Cargo license inventory; set `visibility_policy = "private"` for proprietary projections in `projections.toml`.
* **Exit Criteria:** Zero GPL/LGPL/MPL source files remain inside proprietary `hydrangea/`; `hydrangea/` builds cleanly against the external `HydrangeaPublicSuffixData` package.

---

## 6. Phase 1: Storage, Sync, Wire & Tracing Hot-Path Overhaul

### `OPT-1.1` — Zero-Copy Streaming CBOR + Single-Copy Noise Framing + Priority/Backpressure Mesh
* **Track Integration:** **B4/B6** (sub-second LAN failover), **B5/B9** (lane throughput), **Bridged Direct**.
* **Gate Class:** `Autonomous` (wire format stays 100% byte-identical to frozen v1/v2 corpora!).
* **Anchors:** `HydrangeaProtocol/CBOR/{CBOREncoder.swift,CBORDecoder.swift,CBORValue.swift,WireFraming.swift}`, `HydrangeaProtocol/JSONValue.swift:18-36`, `HydrangeaProtocol/Noise/NoisePrimitives.swift:36-52`, `HydrangeaMesh/{ConnectionHandler.swift:1058-1075,2969-3010,SyncHost.swift:1086-1328,PeerClient.swift:1030-1063,2472-2523}`, `HydrangeaNode/Resuscitation/HydrangeaPathQualification.swift:211-268`.
* **Implementation Spec:**
  1. Replace `CBOREncoder`'s 3-pass `Node → CBORValue → [UInt8] → Data` tree with a single-buffer streaming CBOR writer (pre-sorted canonical key tables for fixed `CodingKeys`; direct `Data` byte-string append without `[UInt8]` copies).
  2. Replace `CBORDecoder`'s `Array(data)` + per-integer `take()` allocations with a slice-based zero-copy parser; rewrite `JSONValue.init(from:)` to dispatch directly on CBOR major type (zero `try?` `DecodingError` throws).
  3. Stack-allocate the 12-byte Noise nonce in `CipherState` and write `length(4) || ciphertext || tag(16)` directly into one NIO `ByteBuffer` / `Data` (5–7 copies → 1 copy).
  4. Insert a pre-seal priority scheduler (`Lane 0`: heartbeats/approvals/locks; `Lane 1`: interactive events/input; `Lane 2`: live lanes; `Lane 3`: bulk shards/transfers/bridge) with `OutboundByteBudget` admission *before* `session.seal()`, bounded inbound `AsyncStream` + NIO `autoRead` / NW receive pacing, and concurrent bounded dispatch tasks in `ConnectionHandler` so slow git/diff/disk handlers never block `.ping → .pong` or `.approvalRespond`.
  5. Fan out `SyncHost` broadcasts concurrently (bounded `TaskGroup`), switch `PeerClient.manage` to Happy-Eyeballs staggered dialing, unify NIO onto `MultiThreadedEventLoopGroup.singleton`, and replace `HydrangeaPathQualifier`'s per-100 ms 600-element sort with an incremental ring/histogram.
* **Exit Criteria:** All 288 v1+v2 ABI corpus fixtures pass byte-for-byte; benchmark suite shows ≥3× CBOR encode/decode speedup, ≥5× fewer heap allocations on 1 MiB frames, and <2 ms p99 ping latency under concurrent 2 MiB shard transfer.

### `OPT-1.2` — SQLite WAL Metadata Store, `.full` Retention Retirement & Headless Persistence Fast Path
* **Track Integration:** **Durability / ShardStore / Track D (D2) / Track T Stage 2**.
* **Gate Class:** `Owner-Gated: OD-10` (fresh headless persistence cleanup + parallel startup gates in `HydrangeaPersistenceCoordinator` can start immediately as `Autonomous`).
* **Anchors:** `HydrangeaCore/{HydrangeaShardStore.swift:62-250,5236-5341,6025-7207,8094-8096; HydrangeaShardStoreGC.swift; HydrangeaShardStoreGCGraphCache.swift; HydrangeaShardTempMaintenance.swift; HydrangeaDurableFileWriter.swift:264-339}`, `HydrangeaNode/Persistence/{HydrangeaPersistenceCoordinator.swift:228-276,1167-1183; HydrangeaRootedPersistence.swift:29-58}`.
* **Implementation Spec:**
  1. Introduce a per-store SQLite WAL metadata DB (`hydrangea-meta.sqlite`) storing `heads`, `retention_roots`, `manifests` (metadata + parent/shard graph edges), `writer_epochs`, `holding_ledger`, `usage_accounts`, `compaction_judgements`, `lock_ledger`, and `HydrangeaPersistenceCoordinator`'s 8 node tables. One-time zero-data-loss importer reads existing `heads.json`/`retention-roots.json` + existing node JSON files on upgrade and verifies row counts/digests before flipping the SQLite commit marker.
  2. Write immutable content-addressed shard blobs without per-blob double `F_FULLFSYNC` — issue the durability barrier once at the SQLite WAL head commit (unreferenced blobs lost on power cut are harmless by content-addressing).
  3. Enable `.full` rolling-K retention retirement once the fleet attestation floor clears, bounding root lists to O(1) instead of 70,000 entries.
  4. Give `HydrangeaPersistenceRuntime.live(root:)` (fresh `hydrangead` and post-rollback macOS installs) a direct single-store path without `legacy/` file duplication, dummy `UserDefaults`, or `DualWriteVerifiedSecretStore` writing secrets twice to the same store; parallelize the 8 startup gates where legacy import is still active.
  5. Delete ~13.4k LOC of obsolete workarounds (`EncodedJSONArray` splicer, `.gc-graph-cache-v1.bin`, `.shard-maintenance/owners/`, deferred usage-walk delta replay).
* **Exit Criteria:** Zero-data-loss migration tests across Canary-scale synthetic fixtures (70k roots / 50k manifests); `reconcile.prereqs` startup drops from ~23 s to <50 ms; single-row persistence write drops from 10–12 fsyncs to 1 WAL commit (<1 ms); GC pass on 300k manifests completes in <1 s and <50 MB RAM.

### `OPT-1.3` — Move `HydrangeaService` off `@MainActor`, Offload `HydrangeaShardStore` I/O & Fix `HydrangeaSyncCoordinator`
* **Track Integration:** **Durability / Main-Thread Performance / B6**.
* **Gate Class:** `Autonomous` (`FetchManifestChain` batch RPC is `OD-3`).
* **Anchors:** `HydrangeaCore/{HydrangeaService.swift:132-133,4442-4484; HydrangeaShardStore.swift:81,301-304,5236-5253; HydrangeaSyncCoordinator.swift:1529-1687; HydrangeaCrypto.swift:150,173; HydrangeaSnapshotter.swift:408-412,1006-1017}`, `HydrangeaMesh/PeerClient.swift:1630-1665`, `HydrangeaMirror/TranscriptMirrorStore.swift:216-224`.
* **Implementation Spec:**
  1. Convert `HydrangeaService` from `@MainActor` to a dedicated `actor`.
  2. Keep `HydrangeaShardStore` for metadata coordination while executing file reads/writes, FastCDC, and AES-GCM/SHA-256 on concurrent I/O executors.
  3. In `HydrangeaSyncCoordinator.holdShards`, replace both `store.shard(id:)` full-disk SHA-256 reads with `store.hasShard(id:)` (trusting verified-on-write `putShard` and verify-on-read at restore/serve).
  4. Stream incoming shards directly to disk per received frame in `PeerClient.fetchHydrangeaBlobBatch` / `HydrangeaSyncCoordinator` (cap in-flight bytes at 16–32 MiB instead of buffering 256–512 MiB in RAM).
  5. In `HydrangeaCrypto.seal`, use incremental `HMAC.update` (deleting `header + plaintext` copy) and pass precomputed `blobID` into `putShard` (checking `fileExists` first); in `HydrangeaCrypto.open`, avoid copying when `blob.startIndex == 0`.
  6. Stream `packObjects` via `HydrangeaPayload.shard(fileURL:)` in `snapshotWorktree` and `captureStableRootCheckout`; seek from EOF in `TranscriptMirrorStore.tailSeq` instead of reading whole files.
* **Exit Criteria:** Main thread zero-block profile during producer ticks + GC; sync RAM peak ≤ 32 MiB during 512 MiB catch-up; 2× fewer disk reads during shard replication.

### `OPT-1.4` — Eliminate `GitRunner` Thread Storms, Double Root Re-Hash & Read-Plumbing Spawns
* **Track Integration:** **Durability / B5 / B9 / Track H**.
* **Gate Class:** `Autonomous`.
* **Anchors:** `HydrangeaCore/Support/{GitRunner.swift:46-47,697-718,2073-2185,2464-2499; HostGitHardening.swift:133-164}`, `HydrangeaCore/HydrangeaSnapshotter.swift:687-718,846-1043,3458-3475`, `HydrangeaTransfer/TransferRepository.swift:139-143`, `HydrangeaConvergence/{LaneCapturer.swift:652-872,1000-1041; LaneOpLog.swift:34,105,140; LaneChunkCache.swift:22-30,71; ProjectConvergenceFollower.swift:484-500}`.
* **Implementation Spec:**
  1. Replace `GitRunner`'s 3 dedicated OS `Foundation.Thread`s per git child with `DispatchIO`/`DispatchSourceRead` + `DispatchSourceProcess` (Darwin) and a shared `epoll`/`pidfd` loop (Linux).
  2. Replace `TransferRepository.destinationFacts`'s N serial `git cat-file -e` spawns with one `git cat-file --batch-check`.
  3. Extract `160000` gitlink paths directly from already-parsed `.git/index` bytes (`HydrangeaStagedTree.readIndex`) instead of spawning 256 MiB `git ls-files -z -s` in `GeneratedOutputGuard.stageAll` and `ProjectConvergenceFollower.addAll`.
  4. Replace `captureStableRootCheckout`'s **39–41 spawns + 2× no-cache full-repo `.freshValidation` `git add -A` passes** with stat-cached capture + lightweight mtime/inode/HEAD/index stability check; evaluate a read-only native Git object/ref/index reader (Swift/libgit2) for read-only plumbing (`rev-parse`, `cat-file`, `for-each-ref`, `merge-base`, `ls-files`) to bypass H3's `core.fsmonitor=false` + 173-arg spawn overhead.
  5. Fix `LaneCapturer` (incremental `chunkHomes` updates, share read results between `changedPaths()` and `capture()`, stream files > 4 MiB in `load()` instead of 256 MiB RAM load), switch `LaneOpLog` to a ring buffer, and add 2-hex fanout + O(1) LRU to `LaneChunkCache`.
* **Exit Criteria:** Changed root capture spawns drop ≥75% and wall time drops ≥5× on 50k-file repos; zero OS thread spikes during concurrent git bursts; `HydrangeaCoreTests` + `HydrangeaConvergenceTests` green.

### `OPT-1.5` — Fix Implicit Lock Fsync Storms & Authority Handover Safety
* **Track Integration:** **Locking / B1 / B5**.
* **Gate Class:** `Owner-Gated: OD-3` (batch `tryAcquire` wire flag; skipping remote `updateOnGrant` is `Autonomous`).
* **Anchors:** `HydrangeaNode/Convergence/HydrangeaNodeImplicitLockPort.swift:32-56,88-118`, `HydrangeaNode/Lock/{HydrangeaLockAuthority.swift:78-94,117-144; HydrangeaLockAuthorityWire.swift:39,67-71,159; HydrangeaLockAuthorityHandover.swift:56-73,214-251}`.
* **Implementation Spec:** Add batched non-waiting `tryAcquire(paths:)` to `HydrangeaLockRequest` so denied implicit locks never append `.queued` + `.released` (ending the **12 `F_FULLFSYNC`s + 2 RTTs per denied file every 2 s** storm); skip authority-side `updateOnGrant`/`lockContexts()`/`prepareWorktreesForLockGrant` when `sessionIsRemote`; cache `lockContexts()` with generation invalidation; add a monotonic handover epoch/lease fence to prevent concurrent split-brain `authorityChanged(gen+1)` during transient partitions.
* **Exit Criteria:** Implicit-lock contention test verifies 0 disk writes and 1 batched RPC on denied paths; handover partition drill verifies fail-closed single authority.

### `OPT-1.6` — RCU Kernel Gate, Incremental `BindExecSubject`, Async Trace Seal/Compact & Shell/VM I/O
* **Track Integration:** **C1 / C3 / hydrangeaOS / hydrashell**.
* **Gate Class:** `Autonomous`.
* **Anchors:** `hydrangea/os/kernel/hydrangeaos_gate/hydrangeaos_gate.c`, `HydrangeaWorkspaces/Gate/HydrangeaGateCoordinator.swift:247-259,323-424`, `HydrangeaWorkspaces/Trace/WorkspaceTraceSink.swift:106-134`, `HydrangeaNode/Trace/{HydrangeaNodeTrace.swift:181-254,345; HydrangeaTraceProducer.swift:252-272,388-521}`, `HydrangeaTrace/{HydrangeaTraceSummarizer.swift:145-155,243-293; HydrangeaTraceCorrelator.swift:44-46,224-232}`, `hydrangea/shell/{hydrashell/src/main.rs:56-67; hydrashell-observe/src/journal.rs:109-139,199-250; hydrangeaos-init/src/main.rs:158}`, `HydrangeaWorkspacesDarwin/VM/{MacVMAgentClient.swift:209-238; MacVMExecChannel.swift:147-295}`, `HydrangeaWorkspacesLinux/{HostKernel/HostKernelContainerEngine.swift:213-214,270-274; MicroVM/HybridVsock.swift:54-65,116-133; MicroVM/MicroVMContainerEngine.swift:312,538}`.
* **Implementation Spec:**
  1. **Kernel Gate (`hydrangeaos_gate.c` + `vminitd`):** Convert `hg_subjects`/`hg_rules`/`hg_roots` to RCU read paths (zero spinlocks on LSM hooks) with a packed path arena (replacing `char path[4096]` per rule); add `ktime_ns`, `ppid`, `file_permission`, and `sb_umount`; replace `HydrangeaGateCoordinator.willStartExec`'s full-table `SetGatePolicy` push with incremental `BindExecSubject`.
  2. **Trace pipeline:** Coalesce `fileWrite` at ingest; snapshot and run `HydrangeaTraceProducer.seal()` and `compact()` asynchronously per session off the ingest loop (removing double `encodedLine()` in `compact()`); batch `WorkspaceTraceSink` drain; rewrite `stepIndex` to O(N); prune `HydrangeaTraceStepClock` on turn end; replace O(N) eviction scans in `ResolverJoin`/`BindingTable` with ring/LRU.
  3. **`hydrashell` & `hydrangeaos-init`:** Pass parsed AST from `try_parse` into `brush_shell` (eliminate double-parse); make `journal.rs` lock-free append + unlink-on-retire rotation; replace `hydrangeaos-init`'s 100 ms `waitpid` sleep loop with `sigwaitinfo`/`signalfd`; launch `/usr/sbin/hydrangeaos-init` directly as PID 1 on `hydrangeaOS` images (no `/bin/sh -c` spawning `hydrashell`).
  4. **macOS VM & Linux containers:** Replace `MacVMAgentClient`/`MacVMExecChannel` sleep-polling and `usleep` with `DispatchSource`/NIO + `ProcessLineFramer` + proper write serialization + teardown lock fix + `hasByteStreams = true`; switch `HostKernelContainerEngine` rootfs cloning from `cp -a` to `overlayfs`; move `MicroVMContainerEngine` clone off cooperative pool + wire active balloon loop; replace `HybridVsock`'s thread-per-port with single `epoll`/NIO loop.
* **Exit Criteria:** `hydrashell` `overhead.py` < 3% overhead *with journaling enabled*; `hydrangeaos-init` 0 idle wakeups/sec; trace ingest maintains zero `.ingestOverflow` during a 50k-file build with concurrent compaction; `MacVMExecChannel` binary round-trip test passes byte-exact with <2 ms RPC latency.

---

## 7. Phase 2: SDK/API Ergonomics & Unified Security (Pre-Stage-2 Gate)

Complete Phase 2 **before** freezing `hydrangead-control/v2` (Track T Stage 2) and ahead of Vault V4 / Tenancy T5b / Gateway G4 so those tracks build on clean, unified primitives instead of expanding legacy workarounds.

### `OPT-2.1` — Clean Module Dependency Graph & Split God Targets
* **Track Integration:** **SDK Hygiene / C1 Completion / Track V**.
* **Gate Class:** Mostly `Autonomous` (new public module boundaries if exported require `OD-6`/`OD-7`).
* **Implementation Spec:**
  1. Move `SecretStore` / `EnumerableSecretStore` / `SecretStoreFailure` out of `HydrangeaMesh` into `HydrangeaProtocol` (or `HydrangeaFoundation`); drop `HydrangeaMesh` from `HydrangeaVault`; fold `HydrangeaVaultTools` into `HydrangeaVault`; replace `DeviceIdentity.hostID(ofStaticKey:)` SHA-256 hack in `VaultLocalState.swift:72` with `SHA256.hash`.
  2. Extract `ControlSocketServer` out of `HydrangeaPluginKit` so `HydrangeaToolServer` drops `HydrangeaPluginKit`.
  3. Strip dead `HydrangeaCore`, 2-helper `HydrangeaRuntime`, and 1-line `NIOPosix` from `HydrangeaWorkspacesDarwin`; move `CoreGraphics`/`ImageIO` helpers out of `HydrangeaWorkspaces/VM/Engine/MacVMSurface.swift` into `HydrangeaWorkspacesDarwin`; move `GrokToolNames` into `HydrangeaPluginKit` (removing `Grok → ACP`).
  4. Split `WorkspaceHost` (`HydrangeaWorkspaces/Host/WorkspaceHost.swift`) into composable protocols (`WorkspaceHostCore` with 0 `associatedtype`s, `WorkspaceControlSurface`, `MacOSBaseImageHost`); split `HydrangeaWorkspaces` (74 files) into `HydrangeaWorkspaceModel` + runtime/lease/gate modules; carve `MacOSBase/` (7,786 LOC) out of `VZWorkspaceEngine` into `HydrangeaWorkspacesMacOSBase`; move `WslcContainerEngine` into `HydrangeaWorkspacesWindows`.
  5. Decompose `HydrangeaNodeLanes.swift` (10,370 LOC) into 5 focused internal actors (`LaneServer`, `LaneFollower`, `LaneMirrorManager`, `LaneStagingAdoption`, `LaneLeaseCoordinator`).
* **Exit Criteria:** `swift package show-dependencies` matches §3.1 DAG; zero `CoreGraphics`/`ImageIO` imports in `HydrangeaWorkspaces`; zero files > 2,500 LOC in `HydrangeaNode/Convergence/`.

### `OPT-2.2` — Unified `PeerPrincipal`, `AuthorizationPolicy`, Unforgeable `HumanConfirmedPermit` & Structural Taint
* **Track Integration:** **Track T (T5a/T5b) / Track V (V4) / Track G (G4)**.
* **Gate Class:** `Owner-Gated: OD-5, OD-7` (internal refactor of `ConnectionHandler`/`SyncAppMessagePeer` is `Autonomous`).
* **Anchors:** `HydrangeaMesh/{ConnectionHandler.swift:1554-1692,3473-3877; GuestServingPolicy.swift; MeshRosterFilter.swift}`, `HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift:27-39`, `HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift:355-362`, `HydrangeaVault/VaultBroker.swift:131`, `HydrangeaVaultTools/VaultApprovalAdapter.swift:8-68`.
* **Implementation Spec:**
  1. Thread immutable `PeerPrincipal` (`deviceID`, `peerKind`, `trust`, `features`, `connectionEpoch`) end-to-end across `SyncAppMessagePeer`, `SyncHostBridge`, live views, and `HydrangeaNode`; delete per-message async `committedPin` re-lookups.
  2. Consolidate scattered authorization switches into one `AuthorizationPolicy.evaluate(principal:action:resource:)` table; replace negative-polarity `confirm.exempt` with structured `GuestPolicy` where older UIs preserve unknown policy fields read-only.
  3. Replace bare `VaultApprovalPort` closure with `HumanApprovalAuthority` returning module-sealed `HumanConfirmedPermit`; add native `withTaskCancellationHandler` support to `HydrangeaApprovalBroker.waitForDecision` (deleting `VaultApprovalAdapter`'s 40×50 ms polling loop); unify `GatewayStartPermit` + Vault per-use approvals onto one `SignedActionPermit` + `SpentPermitStore`.
  4. Attach `taint: TaintOrigin?` structurally to `SessionProvenance`/`RunSpec`, enforcing container-only + no host/VM/`linux_container`/host-git escapes + supervisor taint propagation centrally.
* **Exit Criteria:** Single centralized authorization test matrix covers all 8 prior layers; zero `committedPin` calls inside live-view message handlers; cancellation of pending vault approval completes in <5 ms with 0 polling.

### `OPT-2.3` — Public Vault SDK Surface & Dedicated Bidirectional Vault Sync
* **Track Integration:** **Track V (V4–V8) / Track G (G8)**.
* **Gate Class:** `Owner-Gated: OD-5, OD-6`.
* **Anchors:** `HydrangeaVault/{VaultBroker.swift,VaultExecutorRegistry.swift:48-49,181-185,VaultFillChecks.swift:21,430-450,VaultEntryStore.swift:51-104,VaultLocalState.swift:15-64,VaultReplicator.swift}`, `HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift:18-19,170,195,248,355-362`, `HydrangeaVaultExecutorConformance/HydrangeaVaultExecutorConformance.swift:86,221-223`.
* **Implementation Spec:**
  1. Promote `VaultBroker`, `VaultExecutorRegistry`, `VaultFillPayloadCoding`, `VaultHostTools`, `VaultConformanceScriptable`, host-extensible `VaultBrowserAllowlist` (adding Chrome), and `HydrangeaNode.vault` to `public`; replace hardcoded `"nucleic.macos-guest-ax"`/`"nucleic.linux-guest-atspi"` X2 auto-admission with host-injected `trustedExecutorClasses`; make `fill-element-changed` conformance fail loudly instead of silently reporting `passed: true` when unscripted.
  2. Separate non-secret vault metadata (label, bindings, grant, limits, clock, digest) from secret blobs (fixing R13 so `credentials_list` never decrypts secrets); migrate vault replication off `CredentialKind("vault-entry/")` onto a dedicated bidirectional authenticated sync/fill channel authenticating `entryID + version + clock + updatedAt` in AEAD AAD (fixing R9 and enabling Mac hosts to fill into `hydrangead` executors that dialed them); reconcile guest fill admission per `OD-5`.
  3. Push executor inventory updates rather than querying `listExecutors` per fill, and calibrate B5's 2 s attest RTT cap for WAN/relay hops (relying on single-use nonce + executor pre-fill re-attestation).
* **Exit Criteria:** External test package importing only `HydrangeaVault` + `HydrangeaVaultExecutorConformance` (no `@testable`, no `package`) registers an executor, runs the full conformance suite with zero skipped passes, and completes a bidirectional Mac↔`hydrangead` fill.

### `OPT-2.4` — Refactor `HydrangeaNode` to `HydrangeaNodeClient` Protocol Facade & Retire `AppStore` Bypass
* **Track Integration:** **Prerequisite to Track T Stage 2 (T10–T15)** — slashes Stage 2 risk and replaces 3,287 LOC of `AppStore+HydrangeaNode.swift` glue.
* **Gate Class:** `Owner-Gated: OD-7`.
* **Anchors:** `HydrangeaNode/{HydrangeaNode.swift:57-350,582-653,730-772; HydrangeaNodeConfiguration.swift:122-406; HydrangeaNodeDiagnostics.swift:880-884,1526-1710; HydrangeaHostDelegate.swift:105-264; HydrangeaConvergenceHostDelegate.swift:250-408; HydrangeaCredentialDelegate.swift:70-184; Server/HydrangeaServerLifecycle.swift:178-264}`, `Sources/NucleicCore/AppStore+HydrangeaNode.swift`.
* **Implementation Spec:**
  1. Split `HydrangeaNode`'s 124 properties into sub-actors behind the slim `HydrangeaNodeClient` protocol (§3.2) + `HydrangeaNodeBuilder` with grouped `Codable` sub-configs (eliminating post-init `var` mutation and all 4 hidden `as?` downcasts).
  2. Replace single-consumer unbounded `HydrangeaNode.events` with bounded multi-subscriber `events(topics:buffering:)` (deleting `HydrangeadDaemon.startNodeEventDrain`, `viewChanges`, and duplicate pairing delivery); add per-host delta emission to `HydrangeaProjectionStore`.
  3. Replace prose-string `offReason`/`lastTeardownReason` with typed enums; unify the 17+ public error types into `HydrangeaError`; remove mutators from `HydrangeaDiagnostics`; remove `startDetachingServerCommitFollowUp()` once main-actor work is off `start()`.
  4. Split `HydrangeaHostControlDelegate` (32 methods) into core session control vs optional project/git/preferences protocols (moving `setSessionAutoShip`/`setSessionShipBranch` to opaque facets); extract Track S shared settings out of `HydrangeaConvergenceHostDelegate`; retire deprecated unauthenticated overloads on `HydrangeaCredentialDelegate`.
  5. Remove every closure and live object handle from public delegates (`nativePlacement`, `treeChangeSource`, `sleepAssertionPort`, `dispatchStore`, `vaultSecretStore`, `leasePresenceProbe`, `HydrangeaLiveViewProducer`) and retire `AppStore`'s raw `SyncHostBridge` / `HydrangeaNodeMigrationHook` / `HydrangeaNodeServerLease` bypass so `AppStore` uses the public `HydrangeaNodeClient` API exclusively.
* **Exit Criteria:** `AppStore` runs on public `HydrangeaNodeClient` with zero `serverDependencies:` bypass; `HydrangeadNodeControl` drops from 23 throwing stubs to 0; `HydrangeaNodeTests` public-API test coverage rises from 4/175 to >80%.

### `OPT-2.5` — Build Real `HydrangeaPluginKit` Engine & Extensible Plugin Contracts
* **Track Integration:** **A2 / A3 / D1 / D2 / T7**.
* **Gate Class:** `Owner-Gated: OD-8` (internal `ToolGatePipeline`/`WorkspaceRunSession`/`WarmProcessPool` extraction is `Autonomous`).
* **Anchors:** `HydrangeaRuntime/{Backend/AgentBackend.swift,Specs/RunSpec.swift,Host/HydrangeaRuntimeHost.swift,Host/ToolEndpoint.swift,Host/WorkspaceExec.swift,Host/BackendHostFactory.swift}`, `HydrangeaPluginKit/{Backend/AgentBackendHost.swift,Backend/AgentHostPolicy.swift,Plugin/AgentPluginRegistry.swift,Steps/StepResumeError.swift}`, `HydrangeaToolServer/Server/{ToolEndpointServer.swift:407-448,MCPServerCore.swift}`, `HydrangeadCore/{Plugins/HydrangeadPluginRegistry.swift,Runtime/HydrangeadRunLeaseFactory.swift,Runtime/HydrangeadCredentialLaunch.swift}`.
* **Implementation Spec:**
  1. Implement `HydrangeaPluginKit`'s shared `ToolGatePipeline` (single tested 8-stage gate fixing stage-order drift, Codex/ACP explicit-decision cache bypass, dead `risk` checks, and dual `editGate`/`arbitrateEdit`), `WorkspaceRunSession`, `WarmProcessPool` (synthesized `Equatable` keys including `sandbox`/`approvalPolicy`/`extensions`), `StderrTail`, `SpawnAttempt` watchdog (out of `HydrangeaPluginClaude`), and mandatory `AgentEventPort`.
  2. Collapse `AgentBackendHost` + `AgentHostPolicy` + `*HostData` into one coherent `PluginRuntimeContext`; retire `AgentLeaseAdoption` (A3); deduplicate `HydrangeaToolEndpointPort`'s lease-vs-session methods and unify `ToolEndpointServer` onto `MCPServerCore`; move Nucleic's 7 `allow*VM*`/`allowHostExec` fields out of `RunSpec` into `RunExtensions` (restoring `extensions: RunExtensions = .init()`); add `approvalPolicy`/`sandbox`/`extraEnv`/`extraArgs` to `ResumeSpec`.
  3. Open `BackendID` as a `RawRepresentable` string struct; change `LinkedAgentPlugin.Factory` to `(BackendID, SessionID, PluginRuntimeContext) -> any AgentBackend` (deleting `unboundSession` + per-session registry cloning); declare `credentialKind`/`envKeys` on `AgentPluginManifest` so `HydrangeadCore` deletes all 5 hardcoded plugin switches (including `HydrangeadRunLeaseFactory`); call `credentials.agentEnvironment` directly inside plugins (deleting `HydrangeadCredentialLaunch`'s 165-LOC wrappers).
  4. Add `.defer`/`.updateInput` to `HydrangeaRuntime.PreToolUseDecision` and serve `/claude-pre-tool-use` on `ToolEndpointServer` (unlocking Claude A4/A5 on `hydrangead`), wire `approvals.outstandingRequests()` into `AgentStepCheckpoint.pendingApprovals`, open `AgentStepCheckpoint.Boundary`, and replace Grok's per-tool `python3` / Codex's per-tool `node` hooks with native HTTP hooks or a tiny <1 ms static UDS hook shim.
  5. Purge remaining Nucleic leaks (`"nucleic_review_plan"` from `HydrangeaProtocol/PlanReview.swift`, macOS UI wording from `TranslatingUpstream.swift:168`, provider-specific cases from `StepResumeError`).
* **Exit Criteria:** Total plugin LOC cut ~40–50%; zero duplicated gate/prewarm/stderr implementations; `HydrangeadCore` has zero hardcoded `BackendID` switches; a mock 6th plugin with a custom `BackendID` registers and runs end-to-end without editing any SDK file.

### `OPT-2.6` — Unify Track H Safety Primitives & Close Virtiofs Metadata Root Cause
* **Track Integration:** **Track H (landing 1b, H2, rest of H1)**.
* **Gate Class:** `Owner-Gated: OD-9` (H2 session-root isolation & landing 1b OS confinement are already owner-approved).
* **Anchors:** `HydrangeaCore/Support/{HostGitHardening.swift,HostGitProfile.swift}`, `HydrangeaCore/Transcript/TranscriptFileOpen.swift`, `Sources/NucleicCore/Git/HostGit*.swift`, `Sources/NucleicCore/Storage/SessionFileOpen.swift`, `HYDRANGEA_HOST_GIT_HARDENING_PLAN.md:3546-3654`.
* **Implementation Spec:** Prioritize H2 (stop mounting the sessions root into shared Control containers; prefer per-session containers) and landing 1b OS confinement (`sandbox-exec`/Landlock + separating host-owned `.git`/admin metadata outside agent-writable mounts); unify `HostGitHardening`, `DescriptorFileOpen` (`TranscriptFileOpen` + `SessionFileOpen`), and `SpawnSignalMask` into one shared SDK safety module, deleting the ~7.5k+ duplicate LOC, 13 behavioral divergences, and `HYDRANGEA_HOSTGIT_PROFILE_ROOT` env smuggling.
* **Exit Criteria:** Zero duplicate `HostGit*`/`FileOpen`/`SpawnSignalMask` implementations; Linux glibc + musl + Darwin builds all green.

### `OPT-2.7` — Gateway G1 Without Custom TLS ClientHello Pre-Parser
* **Track Integration:** **Track G (G1)** & **Dependency Hygiene**.
* **Gate Class:** `Owner-Gated: OD-4`.
* **Anchors:** `HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md:304-312`, `docs/spikes/GATEWAY_G0_RESULTS.md:322-339`, `hydrangea/Package.swift:748-750`.
* **Implementation Spec:** Ship G1 with DNS-01 only (no hand-rolled Swift NIO TLS ClientHello parser on public port 443); track upstream `apple/swift-nio-ssl` Windows PR #567 + native `SSL_CTX_set_select_certificate_cb` ALPN callback to re-enable TLS-ALPN-01 safely and retire the `Joannis/swift-nio-ssl` fork; fuzz the actual Swift NIO + BoringSSL stack in G9 (not Go `crypto/tls`).
* **Exit Criteria:** G1 passes TLS 1.3 + `tlsfuzzer` against the real Swift NIO + BoringSSL binary with zero custom TLS record parsing.

---

## 8. Phase 3: Platform Consolidation & Next-Gen Transport

### `OPT-3.1` — QUIC Mesh & Lease Transport + Tailnet Retirement
* **Track Integration:** **B4/B6**, **C5**, **Bridged Direct**, **Tailscale Phase-Out** (owner decision 2026-11-11).
* **Gate Class:** `Owner-Gated: OD-11`.
* **Implementation Spec:**
  1. Introduce QUIC (`NWProtocolQUIC` on Apple, NIO-QUIC on Linux/Windows) authenticated to `DeviceIdentity` for LAN, Direct, and C5 Workspace Leases — assigning dedicated streams to heartbeats/control, approvals/locks, live lanes, workspace lease stdio, and bulk shards (zero HoL blocking, native SACK/congestion control, connection migration, eliminating Bridged Direct triple-encryption and `LiveViewMux`'s 25.6 KiB lease ceiling).
  2. Retire `RUDPFrameChannel`, `MultipathFrameChannel`, `HydrangeaTailnet`, `TailnetTransport.swift`, `FDFrameChannel.swift`, and `TailscaleKit.xcframework` manifest logic (preserving `.tailnet` raw string tolerance on persisted decode).
  3. Collapse the remaining 4 TCP `FrameChannel`s to 2 (one NW, one NIO on `.singleton`).
* **Exit Criteria:** B6 LAN failover achieves <500 ms end-to-end under simultaneous 50 MB/s shard/lane transfer; C5 LAN lease throughput exceeds 100 MB/s (up from ~4 MB/s); ~4,000+ LOC of custom transport code deleted.

### `OPT-3.2` — Protocol v3 Multiplexed RPC/Stream Envelope & v1/`carbon*` Retirement
* **Track Integration:** **SDK §7.4 Step 5 / Protocol Evolution**.
* **Gate Class:** `Owner-Gated: OD-11`.
* **Implementation Spec:** Introduce a unified RPC + Stream envelope (`request(id, verb, payload)`, `response(id, result)`, `cancel(id)`, `stream*`), make `ClientMsg` tolerate `.unknown(String)`, replace 80 individual `can*` booleans with versioned `FeatureSet` negotiation, eliminate string-matched errors (`fetchDiff` `noDiffMessage`), and execute §7.4 step 5 retirement of v1/`carbon*` dual-emit once fleet decode telemetry clears.
* **Exit Criteria:** Adding a new wire verb requires ≤2 files instead of 9; zero ad-hoc correlation waiter maps in `PeerClient`.

### `OPT-3.3` — Consolidate the 7 Replication Pipelines to 3
* **Track Integration:** **B5 / B6 / B9 / Track S**.
* **Gate Class:** `Autonomous` (Track S single view was already designed in `HYDRANGEA_SHARED_STATE_S_PLAN.md §3`).
* **Implementation Spec:**
  1. Share one content-addressed chunk store between `HydrangeaShardStore` and `HydrangeaConvergence` (retiring the separate `LaneChunkCache` and eliminating 2× chunking/encrypting/shipping).
  2. Add delta transfer over warm B6/B9 lanes in `HydrangeaTransfer` (skipping `git bundle create` + full transcript transfer when the destination lane is already caught up).
  3. Fold `HydrangeaMirror` into the live transcript stream (pull only as gap catch-up).
  4. Merge copy-pasted `HydrangeaProjectSettingsView` (350 LOC) and `HydrangeaSharedPreferencesView` (313 LOC) into one event-driven `org.hydrangea.shared.values` view (eliminating 2 s polling).
* **Exit Criteria:** Zero duplicate chunking/encryption between snapshots and live lanes; warm-standby transfer sends <5% bytes of cold bundle transfer; zero 2 s Track S polling timers.

### `OPT-3.4` — `HydrangeadControl` Bidirectional Push Streaming & Multi-Language JSONL/Schema Mode
* **Track Integration:** **Track T Stage 2 (`hydrangead-control/v2`) & External SDK Adoption**.
* **Gate Class:** `Owner-Gated: OD-12`.
* **Implementation Spec:** Add multiplexed server-push `event` frames and bidirectional daemon→client delegate RPC frames over the existing peercred UDS (retiring 60 s long-poll loops), collapse paired `sessions`/`sessionsQuery` verbs into single optional-query verbs, and provide an opt-in peercred JSON-lines / HTTP+SSE mode + generated JSON Schema / CDDL for non-Swift clients.
* **Exit Criteria:** Reference Python/TypeScript client integrates against `hydrangead` in <100 LOC; `AppStore` Stage-2 projection fold meets the ≤5 ms budget via per-host `meshDelta` pushes.

### `OPT-3.5` — Optional Hydrangea-Native API Agent Loop Backend
* **Track Integration:** **Track A (A4/A5 resilience & F4 fallback insurance)**.
* **Gate Class:** `Owner-Gated: OD-12`.
* **Implementation Spec:** Promote the Anthropic Messages / OpenAI Responses / xAI streaming and tool-accumulator codecs already maintained in `HydrangeaPluginClaude/Translation/` into an optional `HydrangeaPluginNativeLoop` backend (selectable directly or as automatic fallback when vendor CLI updates break A4/A5 hooks): persistent in-process tool dispatch, zero per-turn CLI spawn, zero `python3`/`node` hook subprocesses, deterministic checkpoints with full `pendingApprovals`, and instant mid-turn cancel/move.
* **Exit Criteria:** Mid-turn live move between two Macs completes with deterministic checkpoint restore and zero CLI version coupling.

### `OPT-3.6` — C6 Custom VM / Process Checkpointing Readiness Seams
* **Track Integration:** **Track C (C6)**.
* **Gate Class:** `Autonomous` (internal seams ahead of C6 implementation).
* **Implementation Spec:** Make `hydrangeaos_gate` subject bindings re-keyable by logical cgroup path (`exec-<execID>`) rather than ephemeral `cgroup_id` inodes; add a reconnectable in-guest stdio/control-bridge ring in `hydrangeaos-init`/`vminitd`; wire `vm.snapshot`/`vm.restore` into `CloudHypervisorAPIClient`; add `.checkpointed`/`.migrated` transitions to `WorkspaceLease` and flush/seal `HydrangeaNodeTrace` segments inside the checkpoint barrier.
* **Exit Criteria:** Prototype Linux microVM checkpoint/restore preserves open exec stdio, kernel gate enforcement, and gap-free trace continuity across restore.

---

## 9. Recommended Dependency DAG & Wave Placement in `HYDRANGEA_PLATFORM_PLAN.md`

```mermaid
flowchart LR
    P0["Phase 0 (OPT-0.1..0.11)\nImmediate Bug/Perf Stops"]
    OD["Owner Batch Ask\n(OD-1..OD-12)"]
    F6["OPT-0.12 (F6 Licensing)"]
    P1["Phase 1 (OPT-1.1..1.6)\nZero-Copy CBOR, SQLite WAL,\nOff-MainActor, RCU Gate, Shell/VM"]
    P2["Phase 2 (OPT-2.1..2.7)\nClean DAG, PeerPrincipal, Public Vault,\nHydrangeaNodeClient, PluginKit, Track H"]
    S2["Existing Roadmap:\nV4, T5b, G1-G4, Stage 2 (T10-T15)"]
    P3["Phase 3 (OPT-3.1..3.6)\nQUIC + Proto v3, 7→3 Pipelines,\nControl Push/JSONL, Native Loop, C6"]

    P0 --> P1
    OD --> F6
    OD --> P1
    P1 --> P2
    OD --> P2
    P2 --> S2
    S2 --> P3
```

**Why this sequencing cuts total conversion time instead of inflating it:**
* Landing **Phase 0 + Phase 1** ahead of B6/B9 two-Mac acceptance drills removes the exact LAN Nagle, HoL blocking, multipath failback, permanent trace-taint, and main-thread starvation defects that otherwise cause endless soak rounds.
* Landing **Phase 2** ahead of **T5b, V4, G1–G4, and Stage 2 (T10–T15)** eliminates building `hydrangead-control/v2` over leaked `AppStore` closures/objects, avoids writing a throwaway TLS ClientHello parser in G1, prevents more multi-round critic churn across scattered auth checks, and stops maintaining 29k LOC of duplicated Track H code.
* **Phase 3** runs cleanly after Stage 2 stabilizes, consolidating transports (QUIC), replication pipelines (7→3), and long-term extensibility (native API loop + C6).

---

## 10. Non-Negotiable Invariants & Validation Checklist

Every worker dispatched from this handoff MUST preserve:

1. **Frozen Compatibility Strings ([`../README.md`](../README.md)):** Never rename `nucleic.carbon.enc.v1`, `nucleic.carbon.siv.v1`, `nucleic.carbon.projectKey`, `refs/nucleic/carbon/<id>/{wt,idx}`, `nucleic-carbon-index`, `canServeCarbon`/`canMirrorCarbon`, v1 `carbon*` wire tags, `covalenceOriginDeviceID`, `nucleic.covalenceSessionMirror`, `nucleic.carbon.*` settings keys, or `<Application Support>/carbon/` without fleet-floor dual-read/dual-write gating (`HYDRANGEA_SDK_DESIGN.md §7`).
2. **Zero-Data-Loss In-Place Upgrades:** Every SQLite WAL or persistence migration must be idempotent, verify digests/row counts before committing the cutover marker, and leave rollback safety intact until verified.
3. **Wire & ABI Hygiene:** Run `HydrangeaProtocolTests` ABI fixture suites across both v1 and v2 corpora on every wire/codec edit; never mutate frozen v1 fixtures.
4. **Build & Test Discipline:**
   * Linux SDK builds/tests: run inside a scratch `linux_container` with `--scratch-path hydrangea/.build/<dir>` (never `/tmp` and never in the session container).
   * Static musl `nucleicd` build + iOS build + `tools/hydrangea-purity/check.py` + `tools/hydrangea-convergence/check.py` must stay green.
   * Darwin targets (`HydrangeaWorkspacesDarwin`, `NucleicCore`, `NucleicApp`) and two-Mac continuity drills run in a macOS VM (suspended/stopped immediately once idle) or CI.
   * Restore `Package.resolved` if Linux SwiftPM drops Darwin-only pins (Sparkle) before committing (`F3RepoConsolidation`).

---

## Intake of 2026-12-08

The orchestrator's intake re-checked every package against `dev` at `387602c2c` (release 0.10.32, build 1053). **All 31 packages are OPEN**: nothing of them landed since the audit at `5b4b32144`. The text above is not edited; read it with the corrections below. Schedule and status: tracker section "Track O" in [`HYDRANGEA_PLATFORM_PLAN.md`](HYDRANGEA_PLATFORM_PLAN.md).

### Corrections found

1. The 265,723-line removal of 2026-12-08 (`39997877e2`) is a test diet (14,257 tests down to 3,319), not OPT-0.12; F6 is untouched, and the exit criteria that lean on existing suites now prove less (each fix adds its own test, X-1).
2. `NoisePrimitives.swift` grew by 21 lines after line 144 (`4155da24cb`, X25519 low-order check); OPT-1.1's nonce anchor `:36-52` still holds.
3. Anchors that are wrong: `BridgeMessages.swift` is in `HydrangeaProtocol/Sync/Direct/`; `ControlSocketServer.swift` is in `hydrangea/Plugins/HydrangeaPluginKit/Endpoint/`; `HydrangeaDurableFileWriter.swift` is in `HydrangeaCore/Support/`; `HydrangeaNodeImplicitLockPort.swift` does not exist (it is `HydrangeaNode/Convergence/HydrangeaImplicitLockPort.swift`); `HydrangeaLockAuthorityHandover.swift` is in `HydrangeaNode/Evacuation/`; `SessionFileOpen.swift` is in `Sources/NucleicCore/` (no `Storage/`); "`HydrangeadProcessSupervision`" is `HydrangeadRuntimeHost.terminate` (`Runtime/HydrangeadRuntimeHost.swift:223`).
4. The kernel tests are in `hydrangea/os/kernel/test/` (`gate_test.c`, `run-qemu.sh`, `vminitd-gate/`), not `hydrangea/os/tests/`.
5. Small shifts: `SyncClient.send` is at `:265` (not `:270`); the heads re-encode is `PeerClient.swift:3864-3866`.
6. OPT-0.1: wrapping `BridgeData.bytes` is not Autonomous (a public type and the frozen `bridgeData` fixtures), so the whole of 0.1.2 is OD-2; the missing `noDelay` is right for the Darwin Network path only, the NIO paths already set `.tcp_nodelay`.
7. OPT-0.1: `WireRefusalLog.caseName` is on the refusal path only, not hot; `ConnectionHandler.kindName` is.
8. OPT-0.1: per-packet RTO for `RUDPFrameChannel` (0.1.4b) spends days on a file OPT-3.1 deletes; it is left out unless OD-11 is rejected.
9. OPT-0.2: what the handoff calls a bug is the code's stated rule (every environment attached by the slice's end); the wire has no detach event, so the fix is a safety rule for B7 (X-8), not a mechanical bug fix.
10. OPT-0.3: the `kmalloc` happens only for processes registered in a session, not on every open; the UDP relabel is not kernel-only (five Swift parsers and a public wire enum), so it is OPT-0.3.3 under X-2.
11. OPT-0.4: `Accept-Encoding: identity` is deliberate and commented; the `ApprovalServerRegistry` `#if canImport(Network)` is the vault plan's "Linux not scheduled" row ES4, a product decision (X-3, split out as OPT-0.4b).
12. OPT-0.5.3: the SSE response has no length, so `Connection: close` frames its end; keep-alive needs chunked framing in `ControlSocketResponseWriter` (unverified), so the item is "investigate first".
13. OPT-0.6: "data-loss bug" is overstated (tools vanish from resumed turns, no data is lost); the deleted pins show the subset was deliberate at the extension-bag move, but fresh runs set all five for every backend, so it is a real inconsistency.
14. OPT-0.7.5: the `defer`-in-caller cancellation race is much narrower than stated (unstructured tasks are not cancelled with the caller); a test must show it.
15. OPT-0.8.1: `cancelsOnClose: true` alone does nothing, because the `sessionEvents` wait does not honour cancellation; that wait is fixed first.
16. OPT-0.9: the app already filters the peer's Claude path on transfer (`AppStore+Transfer.swift:242-252`); the gap is in the SDK (`hydrangead`, third-party hosts), the exposure is a read, and `hasDeferMarker` already parses the marker line as JSON (only the result test is a substring).
17. OPT-0.10: `NucleicCore` and `NucleicApp` do not use `NucleicRemoteProjection` (only `NucleicProtocolC` and its tests), and the iOS app compiles the same files from `ios/`, so the twin check in `check.py` stays for that copy.
18. OPT-0.11: work lands locally, not through pull requests, so a required CI check gates nothing (hence the local portability check, X-5); `Package.resolved` parity fails today on 14 pins; the purity checker already scans `HydrangeaVault` and `HydrangeaMesh`, and only the brand word is not gated there.
19. OPT-1.3 item 1 is not Autonomous: `HydrangeaService` is a public `@MainActor` class with public `@MainActor` callbacks (X-7).
20. OPT-1.4's libgit2 is a GPL-2.0-with-exception dependency (a licence decision); OPT-1.5's handover fence is a wire field (OD-3); OPT-1.6's new kernel events and incremental `BindExecSubject` change the kernel and guest ABI (X-6).
21. OPT-2.1 is mostly gated, not "mostly Autonomous" (it moves public types across modules); OPT-3.3 and OPT-3.6 are not Autonomous (on-disk format, wire, guest protocol).
22. The build rules (sections 1 and 10): Darwin builds also run through the host shell on the build Mac, and macOS VMs are now acceptable (owner, 2026-12-08); "`--scratch-path` on the worktree mount" cannot hold for the kernel build (the tree does not build on virtiofs): use an ext4 loop image whose file lives under `hydrangea/.build/`.
23. Section 9: "Phase 2 before G1 to G4" is too strong (G1 needs only OD-4), and "OD to Phase 1" overstates it (only 1.2, parts of 1.3 and 1.5 and the ABI parts of 1.6 need an owner answer).
24. The handoff's host-git item (OPT-2.6, "host-owned `.git` admin metadata outside agent-writable mounts") re-opens design A or something stronger than A, which the owner closed on 2026-11-27 (design B); it is not adopted (design A: "B stands; study later").
25. The "21.7k LOC of duplicated `HostGit*` code" is the size of all 15 app files; the two sides are two implementations of one specification, not one copy twice, and about half of the app's lines are app-only features; nothing can be deleted as a copy, so one implementation per family moves into the shared module (host git plan H3-D274, H3-D275).

Not verified by the intake: the handoff's statistics (124 stored properties, 121 public methods, 60 `@unchecked Sendable` types, 495+ check sites, 13.4k LOC of JSON workarounds, the production telemetry, the per-target LOC table), except the figures the intake re-measured (for example `HydrangeaNodeLanes.swift` 10,370 lines, `HydrangeaShardStore.swift` 8,755, `ConnectionHandler.swift` 4,419; the 288 fixtures are 144 message kinds in two dialects, 83 client and 61 host kinds).

### Gate classes as corrected

The handoff's rule stands, with two classes it implies and did not name: the on-disk format of a shipped store, and a guest-image or kernel ABI. Not Autonomous, contrary to the handoff:

| Package | Class | Why |
|---|---|---|
| OPT-0.1.2 | OD-2 (the whole of it) | `BridgeData` is public; frozen fixtures; a new announcement bit |
| OPT-0.1.4b | Autonomous, deferred | OPT-3.1 deletes the file |
| OPT-0.2 | ruling X-8 | a safety rule for B7's re-run |
| OPT-0.3.3 | X-2 | securityfs record format; public `Family` enum |
| OPT-0.4b (from 0.4.3) | X-3 | product decision (vault row ES4) |
| OPT-0.7.6 | split: append cap Autonomous; window of 32 is X-4 | public `LiveViewLimits.windowRange` |
| OPT-0.11 | split: local checks Autonomous; a pushed workflow is outward; parity needs a pin decision | X-5 |
| OPT-1.2 item 4 | OD-10, DATA LOSS class | on-disk layout of a fresh `hydrangead` |
| OPT-1.3 item 1 | X-7 (with OD-7) | public `@MainActor` class and callbacks |
| OPT-1.4 item 4 | stat-cached capture: DATA LOSS class; libgit2: owner (licence) | |
| OPT-1.5 | OD-3, including the handover fence | additive wire fields |
| OPT-1.6 (1) | X-6 | new kernel events and incremental `BindExecSubject` change the guest ABI |
| OPT-2.1 | mostly OD-6 and OD-7 | moves public types |
| OPT-3.3, OPT-3.6 | OD-10 / OD-11 and X-6 | on-disk format of the chunk store, wire, guest ABI |

### The owner's decisions of 2026-12-08

| Decision | The owner's choice | Consequence |
|---|---|---|
| The handoff | "You are the long-running orchestrator in question." | this session integrates and executes it following section 1 |
| Build rules | "macOS VMs are now acceptable, update rules." | Darwin builds and tests may run in a macOS VM (freed when idle) or through the host shell on the build Mac |
| OD-9 | "Approve, plan it first", then "Approve as proposed" | leaf target `HydrangeaHostSafety`, one SPI group, an approved-list file and a build check; 37 declarations and 36 type names; each round's member list goes to the owner first |
| Host-git order | "Sandbox in shared module, now" | the confinement core is built once in the shared module, beside Phase 0: U0, U1, SB1, SB2, SB4, SB3, SB5, then U2 to U8 beside and after H2; no new environment keys |
| Design A | "B stands; study later" | "host-owned `.git` admin metadata outside agent-writable mounts" is not adopted now; a 2-day study follows H2 |
| X-1 | "New small tests only" | each fix adds its own before/after test; removed tests may be read, not restored |
| OD-2 | "Add the capability flag" | hosts announce that they read compact bytes; senders switch (OPT-0.1d) |
| X-8 | "Only what the step used" | OPT-0.2 counts environments that produced events in the step, the step's own tool target and the chat's main container; accepted risk named in the re-run card |
| X-2 | "Add udp4/udp6" | trace format and kernel label (OPT-0.3.3); reaches users with the next kernel image the owner publishes |
| OD-1 | "Break out now" | `hydrangeaos-kernel` repository, suffix data to a public Swift package, licence file fixed, four disabled projections marked private (OPT-0.12); the owner creates the two public repositories |
| X-5 | "Local portability check" | run at every landing point; version alignment (14 pins) is a later step (OPT-0.11) |
| OD-3 | "Add both, behind a capability" | try-once batched lock request and handover fence (OPT-1.5, OPT-1.3's batched walk) |
| OD-10 | "Approve both" | SQLite index with verified one-time import; full clean-up once every device runs a new enough build; legacy files kept for channels that can downgrade (OPT-1.2) |
| X-7 | not decided | the owner asked for a deeper explanation; an exploration is running |

Still to be asked: X-4 (now, small); before Phase 2 or 3: X-3, X-6, OD-5, OD-4, OD-6, OD-7, OD-8, OD-11, OD-12. State on 2026-12-08: the build Mac has 21 GiB of free disk and no Phase 0 build starts before space is found.

### Where the dispatch plan lives

Durable notes, in `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/`: `opt-intake-plan.md` (status of every package, gate classes, the owner ask, the Phase 0 table, waves and landing points L1 to L3, the RULES block and the package briefs for Phase 0, Phase 1 in outline, placement in the roadmap) and `opt-2.6-plan.md` (the host-git track under OPT-2.6: the shared module, the declaration list, rounds U0 to U8 beside SB1 to SB5, the owner's questions). The tracker's Track O section and the decisions H3-D273 to H3-D277 in `HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` are the committed record; the handoff's body above is unchanged.

### Results of wave A of Phase 0 (2026-12-09)

Six packages are committed on the session branch (not yet on `dev`): OPT-0.6 `1956d91d3`, OPT-0.1c `0fde5b4bc`, OPT-0.1a `ad25fa67d`, OPT-0.3 (items 1, 2 and 4) `729e61694`, OPT-0.9 `d65ad2c87`, OPT-0.8 `526f9b5b6`. The tracker's Track O section holds each package's row (what was done, how it was checked, what was not run), the follow-ups, the failures that were already there, and the list of what waits for the owner. What the work found that bears on this document:

1. **OPT-0.1a, the exit criterion "LAN bulk p99 under 2 ms" is not met.** The bulk scenario measured 7 to 11 ms before and after the change: a ping waits behind up to 2 MiB queued on the same stream, which `noDelay` does not shorten, and loopback cannot show the Nagle and delayed-ACK stall at all. The multipath ACK and the `UDPSocket` wake are measured improvements (first ACK after 202 ms where it never came; wake 0.13 ms against 44 ms). The criterion needs another measurement or another definition (the owner's list in the tracker).
2. **OPT-0.3, "no allocation on read opens without read rules" cannot be asserted by a test.** The shipped kernel config has no slab statistics, tracing or fault injection. It is shown by inspection (the read-only open returns before the subject walk, the `kmalloc` and both locks) and by behaviour tests. The ring of 16384 records is 5 MiB and does not fit `kcalloc` (4 MiB at most; the gate would have disabled itself at boot), so the allocation is `kvcalloc`. The kernel gate was run under QEMU TCG on aarch64 only. Item 3 of OPT-0.3 (UDP labelled as UDP) is the separate package OPT-0.3.3 (X-2).
3. **OPT-0.9's length and digest check** follows a prefix rule, not an exact-size rule: a saved session file at least as long as the stated length passes and only its first `byteLength` bytes are hashed, because transcripts grow after a checkpoint. A path whose first folder is a link to a place outside the session home is refused (a ruling, also on the owner's list). No new public error case was added: the existing `rolloutMismatch` is reused with a neutral text, and a properly named case is a follow-up that needs the owner.
4. **OPT-0.8, "`cancelsOnClose: true` alone does nothing"** (correction 15) was confirmed and acted on: the wait itself honours cancellation. The package's tree termination does not call the SDK's `terminateTree` (a raw `kill` with no exited or reaped guard, found by review 2); it signals descendants only after their process start time is re-read and matches.
5. **OPT-0.6** is as corrected (correction 13): tools were missing from resumed turns, no data was lost; four helpers were fixed and each new test fails with the fix reverted.
6. **Not run for any wave A package:** the musl static build and any Windows build. **Failures that were already on the unmodified head** (six `HydrangeaCoreTests` tests on macOS; a whole-suite Linux run with 177 issues) are named in the tracker; a diagnosis is in progress and its result is not known at the time of writing.
7. **Wrong anchors found again:** the kernel gate's test folder is `hydrangea/os/kernel/test/` (correction 4); `hydrangea/os/kernel/test/run-qemu.sh` counts a boot that panics midway as passed and is not executable (follow-up 3-3).

The owner's decisions of 2026-12-08, round 4, which the table above does not hold: **X-7** "Keep now, convert with the redesign" (OPT-1.3 item 1: key handling and heads sorting leave the main thread behind the unchanged interface now; the full conversion is part of OPT-2.4) and **X-4** "Internal sizes only" (OPT-0.7 raises the lease buffer and the piece size; the window stays 8; no public change). The table's row "X-7, not decided" is therefore superseded, and the question "Still to be asked: X-4" is answered. The host-git sandbox answers (B-4, the scratch layout, hard links) are decisions H3-D279 to H3-D281 of `HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`.

### Results of wave B of Phase 0 (2026-12-10)

Five of the six packages of wave B and the first round of OPT-2.6 are committed on the session branch (not yet on `dev`): OPT-0.1b `4a1d916ee`, OPT-0.5 `46e588bc0`, OPT-2.6 round U0 `ab768dcd2`, OPT-0.4 `c5bf48ff8`, OPT-0.2 with its follow-on OPT-0.2b `8e030953b`, OPT-0.7 `6a45836af`. OPT-0.3.3 (the UDP labels) was not started and moves to the next wave. The landing check of the head `6a45836af` on macOS is **GREEN** (the hydrangea package, then the app; one test failure in the first `HydrangeaMeshTests` run did not reproduce in 40 repeats and is not attributed to the branch). The tracker's Track O section holds each package's row, the defects found in existing code, the public and wire changes, the known limits, the follow-up packages and the list of what waits for the owner. What the work found that bears on this document:

1. **OPT-0.1b: "one encode per message" is met only for clients without byte strings.** A client that negotiated byte strings gets 2 encodes (down from up to 3), because the connect cap is charged at the size encoded with no options; charging it at the sealed size would change which pushes the cap defers. Item 2 (the heads receiver) was not done: the wire size is not the re-encoded size, so using it changes the bound's verdict at the margin. The brief's `tag(of:wireDialect:)` for `kindName` would have renamed 11 labels on v1 connections and was not used (`kindName` and `verbName` use a v2 tag and one mapping). Measured: `FrameAccumulator.push` of 1 MiB of 64-byte frames went from about 0.94 s to 0.010 s. Two owner questions follow from this (tracker).
2. **OPT-0.2: the rule could not work as written.** The node built every agent event with a placeholder environment, and the public observation carried no target, so the rule "the step's own tool target" could never fire in production. The owner chose "Add the target, then land" (one source-compatible public addition) and "Mark new traces, keep old rule for old". Even so, nothing is visible yet: no production declaration carries the agent marker (the feed has no caller), agent shell events are filed under another identity than the container's, a Linux VM declares under a macOS-VM identity, and step boundaries are off by default. The follow-up package 'trace identity of the session container' is the prerequisite. The handoff's "track explicit environment detach" does not exist on the wire (already in the intake's list).
3. **OPT-0.4: the Darwin behaviour differs from the handoff's picture.** One proxy serves every session leased on a container, so one pooled session carries different credentials (each request sets its own header). On macOS an upstream authentication challenge made the system re-send the request (and hang a streamed POST until its timeout); this was a defect of the old code and is fixed (the challenge is relayed once, with an empty body). Pooling adds one failure mode: a request on a reused connection that the server drops as it arrives fails with a 502 and is not retried. **Not measured:** the TLS handshake saving (a 30 ms emulated setup: about 35 ms before, 2 to 5 ms after; 20 requests, 20 connections before and 1 after).
4. **OPT-0.5: "keep HTTP keep-alive for non-blocking `tools/call`" was already true;** the SSE responses were what closed the connection, and item 4 ("investigate first") turned out to be doable: Claude Code reuses the connection. The handoff's "bind listeners to container lifetime" had no owner in the code (the listener's server and the container provider are separate modules), so it is an opt-in retain and release by the provider. A keep-alive chunk written after a response's end aborts the process (NIO's fatal error); that race is reachable on `dev` and the guard fixes it. **Not tested:** Codex and Grok connection reuse with keep-alive SSE. Background processes of one turn now live into the next turn of the same session.
5. **OPT-0.7: the handoff is wrong about the cost on Linux.** `Data.removeFirst` on a uniquely held buffer is not a full copy there; the real O(N) cost was the output pump's copy of the whole ring on every append and acknowledgement (0.10 s against 0.0008 s with 8 MiB buffered). **A data-loss defect in existing code** was found: an end-of-input marker across a gap closed stdin early. Item 3 (the capacity reservation) has **no production effect**: the protocol is `package` and the app's providers are in another package. The stdout throughput measurement was replaced by isolated measurements of the ring and the pump. The stdin loss rule needed three fix rounds because the tests delivered re-sends instantly; the in-order, rate-limited link model and a 432-combination table found the rest. The rule now fails visibly instead of repairing a writer more than 16 MiB ahead of a refused chunk (above about 1.1 to 1.4 MiB/s), which is a stated regression; the cure is back-pressure, which changes a public contract and needs the owner.
6. **OPT-2.6 round U0:** `SpawnSignalMask` existed twice with identical code and now lives once, in the new module `HydrangeaHostSafety` behind the SPI group `HostSafety`; the package's own files also need the SPI import; the surface check `check.py --surface` is built (see the hardening plan, H3-D285 to H3-D292, and limits 199 to 204). No golden capture was needed for U0.
7. **Public and wire changes of the wave:** one defaulted public value on `HydrangeaTraceObservation.agent`; three new values in the trace events' existing environment field (`unresolved`, `own`, `untied`); a safety meaning for the existing `agentPid` field; a new library product `HydrangeaHostSafety`; larger lease append frames; client-visible tool-server HTTP changes (a refused token's 401 body, keep-alive SSE). No capability name, protocol version or ABI fixture changed. The full list is in the tracker.
8. **Not run for any wave B package:** the app's whole suite, a Linux build of the head, Windows and iOS builds. The static musl `nucleicd` was built from `1e0d84f47`, which predates OPT-0.4, OPT-0.2 and OPT-0.7. The owner's decisions of 2026-12-10 (strict link rule "Keep it strict"; LAN p99 "Measure on the real LAN"; "Add the target, then land"; "Mark new traces, keep old rule for old"; disk "Pause heavy builds", later "Resume, one at a time") are in the tracker's table.
9. **Working rules that changed:** one heavy job at a time on the Mac while the disk is short, with a floor of 40 GiB checked on the host; other sessions' VM clones caused the shortage and local snapshots hold deleted clones until thinned; a Linux container build also writes about 20 GiB; and for later briefs, protocol code is tested against a transport model with an in-order queue, a rate and controllable loss, never against instant delivery.

### Results of wave C of Phase 0 (2026-12-11)

The packages of wave C and the second round of OPT-2.6 (round U1) are committed on the session branch (not yet on `dev`): the surface-check gaps `6568e3d6a`, OPT-0.10 `dfcf288fb`, OPT-0.1d `7287dab9c`, OPT-0.3.3 `064fd0eee`, the capacity protocol's adoption (OPT-0.7, item 3) `8a47ff493`, OPT-0.11 `058ead44d`, OPT-2.6 round U1 `cefcb26f7` and the shared tool files `ad654466d`. **OPT-0.12 (the licence break-out) is not started:** it waits for the two public repositories that the owner is to create; every other package of Phase 0 is committed. The joint verification on macOS (all 30 hydrangea test targets, the app's filtered suites, the iOS compile) is green apart from one load-sensitive timing failure that passed 3 of 3 alone. Landing point L3 asks for the portability check green: its four light steps passed in a Linux container and its iOS step passed on the Mac with the final script; **the static musl step was not run with the final script**, and a separate static musl build of the final head was in progress when this section was written (its result is not recorded here). The tracker's Track O section holds each package's row, the owner's decisions of the day, the defects found in existing code, the public and wire changes, the known limits, the follow-up packages and the list of what waits for the owner. What the work found that bears on this document:

1. **OPT-0.1d: the handoff's "send compact bytes" needed a capability key and, on the way, found a defect.** The host's welcome carries one new optional key, `canReceiveByteStrings` (omitted when false; `public package(set) var` on `WireCapabilities`); a client that sees it seals with byte strings, and before the welcome it sends only the hello. One 2 MiB `TransferChunk` shrinks from 3,998,379 to 2,097,339 plaintext bytes and its encode from 319.8 ms to 0.31 ms (Linux, debug). Review found that a message whose integer-array encoding exceeded the frame cap was sealed anyway and made the receiver drop the connection (the app's 12 MiB attachment budget reaches it); it is now refused before sealing. The first version had also added a public initializer parameter; it was dropped, so the surface grows by one key.
2. **OPT-0.3.3: the label is the smaller part.** The kernel gate now labels a connect on a UDP or UDP-Lite socket `udp4` or `udp6`; `HydrangeaTraceNetworkConnect.Family` gains the two cases (an old reader keeps them as unknown values). The gate never denies a connect and its rules match file paths only, so this is not a change of enforcement. **The review found what the label does not touch:** the gate hooks `connect` only, so an unconnected `sendto` or `sendmsg` is invisible while a gate-active container declares network coverage, and a step whose only network effect is such a send reads as no network reach observed. Covering it needs a send hook or dropping the claim; it goes to the owner with the trace identity package. The kernel reported two bytes of uninitialised kernel stack for a connect with a too-short address; that is fixed. The kernel is tested under QEMU only (77 passed, 0 failed), and the fixed kernel reaches users with the next image, after readers are updated.
3. **OPT-0.10: "one projection target" meant deleting the root package's copy.** `NucleicRemoteProjection` and its three duplicate tests are gone (the tests were identical to the package's apart from one import line); the NIO platform conditions of three package targets now match the others; the convergence check has 582 checks, not 585. The handoff's claim that the app's targets use the root copy was wrong (as the intake said). Two code comments that still named the removed target are corrected; the other stale mentions are in the tracker's follow-ups.
4. **The capacity reservation (OPT-0.7, item 3) has one adopter now.** The owner chose "VM provider only, via SPI": the protocol is an SPI declaration (four approved rows) and the macOS VM provider adopts it. The review's worry that a Mac full of reclaimable chats would now refuse a lease was overstated: the borrower already drops grantors that publish no free slot. Known limits: eviction and queueing count as no room, a booting guest is counted twice for a moment, reservations are invisible to the app's own VM tools, and the advertised free-slot count ignores reservations.
5. **OPT-0.11: a local portability check exists.** `make check-portability` runs the static Linux build (opt-in for the SDK download), the iPhone compile, the purity, surface and convergence checks and a report-only comparison of the two `Package.resolved` files (14 version differences and 3 root-only pins). The brand gate now covers the mesh and vault targets: 84 rows are marked to migrate in all, and 32 of the 70 new rows stay permanent because the product's name is part of something that a peer, the operating system or stored data depends on (the Bonjour service type, two vault executor class identifiers, the ActivityKit attributes type, the keychain access group, and 28 stored or documented names); that list, with file and line, is a note for the break-out (OD-1 / OPT-0.12) in the tracker's known limits.
6. **OPT-2.6 round U1: the app and the package now open files through one implementation.** `DescriptorFileOpen` lives in `HydrangeaHostSafety` with group B's seventeen declarations and the members the owner approved ("Approve the recommended set"); the old types are typealiases; no call site was rewritten. The golden capture of the old behaviour (410 rows on Linux, 438 on Darwin) is reproduced. A read with a limit of `Int.max` crashed the app and no longer does. **One visible difference, accepted by the owner ("Accept the new text"):** the default error text and `NSError` domain of the app's file-open failure now name the module, and a restoring extension that worked on Linux had no effect on macOS. Two lessons for later rounds: a moved Swift error type changes its domain and default text, and members of an extension of an SPI type declared in another module are themselves SPI of the extending module (so package extensions live in the type's own module). The Windows branch of the module was carried over and **has not been compiled by anyone in this work**; two builds that no CI runs compile it.
7. **Public and wire changes of the wave:** `public package(set) var canReceiveByteStrings: Bool` on `WireCapabilities` (one optional key in the welcome); `case udp4, udp6` on `HydrangeaTraceNetworkConnect.Family`; `WorkspaceCapacityReserving` is `@_spi(HostSafety) public` in `HydrangeaWorkspaceRuntime`; in `HydrangeaHostSafety` the `DescriptorFileOpen` declarations (rows B3a, B6a to B6e and the Windows row B14w); the root target `NucleicRemoteProjection` removed. No capability name, protocol version or ABI fixture changed. The surface baseline gained exactly three keys.
8. **The owner's decisions of 2026-12-11** (in the tracker's table): build rate "Two, with a 60 GiB floor"; lease stdin flow control "Design first, then ask me", then "Stage 1 now; ask again for 2" and "After wave C lands"; the trace identity package "Schedule it after wave C"; the capacity reservation "VM provider only, via SPI"; round U1's members "Approve the recommended set"; the error text "Accept the new text". The design of the stdin flow control is in the notes folder (`lease-stdin-flow-design.md`); its model completes 648 of 648 transfers where today's rules fail 118; stages 2 and 3 need four wire names and one public requirement to be approved.
9. **Not run for the wave:** whole Linux suites at the head (each package ran its own), Windows builds, the app's whole suite, the static musl build with the final script, a live kernel or real hardware for the gate.
10. **Working rules that changed:** two heavy jobs at once with a 60 GiB floor for the second; the workers lost their API authentication for about half an hour, and reports that were on disk made the work recoverable, so a worker writes its report file after every step; the scope ledger refuses overlapping file claims, and a refused grant on a reply is silent, so the supervisor checks the returned scope.

### Results of 2026-12-14 and 2026-12-15 (the start of Phase 1)

The packages below are committed on the session branch (not yet on `dev`): test hygiene `e51abbf36` and `928ef8516`; the wire benchmark and the OPT-1.1 baseline `c9fa45b45`; the trace identity follow-up of OPT-0.2 `8a7d6ff01`; OPT-1.5 part A `f686c49e8`; OPT-1.1 items 1 and 2 `b8ca44278`; lease stdin flow control stage 1, a follow-up of OPT-0.7, `bcde897bd`; OPT-2.6 host-git round SB1 `29a72e0a5`, `8d80b870a` and `e7ff43243`; OPT-1.2 step W1 `3dffba5d3`. **Written and not committed:** the first half of the OPT-1.5 wire part (reviewed; four must-fix findings; in a fix round) and OPT-1.2 step W2. **Planned:** host-git round SB2. The tracker's Track O section holds each package's row, the owner's decisions, the rulings, the known limits, the follow-ups and the list of what waits for the owner; the host git plan holds decisions H3-D302 to H3-D311 and limits 212 to 236. What the work found that bears on this document, with numbers and where they were measured:

1. **Test hygiene.** Test helpers that waited for a git child or a thread with a semaphore held a cooperative-pool thread for the whole wait (18 sites: 6 in the package's tests, 12 in the app's), so a parallel run starved unrelated deadline tests. They suspend now. Two timing tests measured the machine and not the product: the git runner's deadline clock starts when its task resumes after the spawn, which was about 11 s after the child started under load in one measurement, so `hungCommandIsKilledAtTheDeadline` now asserts what the runner promises (it throws `.timedOut` and returns within 150 s of a 300 s child), and the drill library's wall-clock bound is half of each scenario's own time (worst measured 9 %). Measured on the Mac, `HydrangeaCoreTests` whole target, three runs each: before 1, 0 and 0 issues (283.6, 285.8, 241.9 s), after 0, 0 and 0 (243.1, 274.0, 288.3 s); no speed claim. 67 synchronous `waitUntilExit()` setup helpers and about 20 other sleeps remain; both git runners have the late clock.
2. **OPT-1.1, the baseline: the handoff's picture of the 2 MiB path is half out of date, and two criteria cannot be met as written.** The benchmark (`hydrangea-wire-bench`, Linux container and Mac, release) shows all five items still present (item 5 except that the LAN transport already uses the singleton event loop group). For a peer that announces byte strings the encode is cheap (0.18 to 0.44 ms for 2 MiB) and the cost is the number of copies (22 payload-sized allocations, 25 times the payload, before the codec change); for an older peer it is the 73.7 ms encode, 246 ms decode and 1.9 million allocations of an integer array, and a ping behind such a stream waits 0.7 s (p50) to 5 s (p99). **The criterion "under 2 ms p99 ping latency under a concurrent 2 MiB shard transfer" is below the physics of a 1 Gbit/s link with 2 MiB frames:** one frame takes 16.8 ms to serialise and a frame the transport has accepted cannot be overtaken, so a scheduler's best is about p50 8 ms and p99 17 ms unless bulk frames are split (a wire change; an owner question); measured today: p50 9.8 ms and p99 14.9 ms on an unlimited in-memory link, 59 ms and 69 ms on a 1 Gbit/s model. **Noise is bound by the cipher, not by copies:** the bare `ChaChaPoly.seal` is 78 % (64 B), 83 % (4 KiB), 65 % (256 KiB) and 96 % (2 MiB) of `SecureSession.seal` on Linux, so "5 to 7 copies down to 1" saves at most 4 to 35 % of the time depending on size, and is not reachable through the public crypto API, which takes and returns `Data` ("at most 3, one of them in the library" is). The serial message loops of both ends (the host's `messageLoop`, which runs the shard pump with its disk read and SHA-256 inside it, and `SyncClient`'s, which decodes every frame ahead of a pong) are the cause of the unlimited-link latency, and the client's loop is not in the handoff's anchors. The qualifier's sort is below anything else and should be dropped from the package. Recommended order: the loop concurrency with the codec, then Noise and framing, then the byte budget and lanes with the client's pong path and the dial stagger.
3. **OPT-1.1 items 1 and 2, the CBOR codec: the criterion must be stated per kind.** "At least 3x CBOR encode and decode" is met for the integer-array form (2 MiB chunk, Linux: encode 70.55 ms to 2.12 ms, 33 times; decode 217.10 ms to 6.19 ms, 35 times; macOS 28.5 and 34.4 times; allocations of a 1 MiB frame 950,514 to 70), for `JSONValue` (encode 31 times, decode 16 times, allocations 38,576 to 804 for 14 KB; macOS 41 and 13 times) and for the heavy structured kinds (heads page of 4,000: encode 4.7 times, decode 2.6 times; transcript chunk of 500 events: 8.6 and 5.0 times), and for the byte-string form it is met as "one payload-sized allocation in encode" (4 to 1; 10 MiB allocated to 2.1 MiB for a 2 MiB payload), where time was never the point. **It is not met for small structured decode:** 2.5 times on Linux (8 of 147 kinds reach 3x) and 2.2 times on macOS (7 of 147), because the `Decodable` machinery itself, one decoder box and one container box per value, sets the floor; nor for every small encode (127 of 147 kinds reach 3x on Linux). "At least 5 times fewer heap allocations on 1 MiB frames" is 152 to 68 for a byte-string frame (the rest is Noise, framing and transport) and 950,514 to 70 for an integer-array frame. Identity with the old codec is proved by a differential suite (every ABI fixture in both dialects and both byte forms, 100,000 generated and mutated cases per run under fixed seeds; the reviewer's own 8.8 million cases under AddressSanitizer; nine deliberate mutations each fail it). The review found a memory-safety defect in the new decoder (a keyed container kept past `decode` read freed input) and it is fixed. A measurement trap for later: on Linux the byte-string pipeline's `seal` step looked 30 to 40 % slower after the change in the default run, which is glibc's mmap threshold moving with the number of large allocations, not the codec; compare with `MALLOC_MMAP_THRESHOLD_` fixed.
4. **OPT-0.2's follow-up, trace identity: the handoff's package did not reach the application's declarations, and the claim it relied on was false.** Redo's ask-or-rerun outcome is unchanged against before for every kind of step; what changed is the stated reason and that the trace no longer claims coverage it does not have. The coverage a gate-active container declares is built in the app (`AppStore.hydrangeaTraceEnvironment`), not in the public constant `HydrangeaTraceCoverage.containerWithShell`, which engines advertise and which still lists network; the engine observer's `agentRuntime` flag is Claude-only and cannot feed the marker; and the owner decided on 2026-12-14 to stop claiming network coverage until a kernel send hook exists, because the gate sees `connect` only. A VM used through the `mac_vm_exec` and `linux_vm_exec` tools never reaches the observer, so the Linux guest's identity is a fix of a path a local session does not take. Review 1 found one CRITICAL defect in the first version (a later run's marker reached back into an earlier host-run step); the second review found no must-fix and five notes.
5. **OPT-1.5 part A: the handover defect is real and reproduced, and the handoff's wire design needs less than it says.** On the unmodified head, after a handover the old host kept granting a path that the successor also granted and then re-claimed the lock chain on its next local grant (the chain flipped between two hosts). Part A closes it without a wire change and cuts the storm: ten contested paths over 60 s from 600 frames and 600 ledger appends to 60 and 60; a free first write of 1,000 paths at a 20 ms round trip from 20.0 s to 1.26 s (link model, virtual time). **What the handoff had wrong:** (a) **the fence needs no field on `authorityChanged`** and no new counter: the epoch is the lock chain's existing `ownerGeneration`, which is already on every manifest and enforced by the ledger; what is missing is carrying it on lock traffic and enforcing it at grant time (the replicated payload does not change); (b) `HydrangeaLockRequest` has one `sessionID`, so a batched try-acquire needs a path-partitioned reply and not a flag; the port's `tryAcquire(paths:)` already exists and what is missing is its wire form; (c) the anchor `HydrangeaNodeImplicitLockPort.swift` is `HydrangeaImplicitLockPort.swift`, and `HydrangeaLockAuthorityHandover.swift` is in `Evacuation/`; (d) "12 `F_FULLFSYNC`s per denied file" is the Darwin figure, measured on Linux as 7.6 to 7.9 sync calls per ledger append and two appends (`queued`, `released`) per denied path per ask; (e) skipping `updateOnGrant` for a remote chat needs a pure read of the remote-session table because the closure deliberately captures the durability object and never `self`; (f) a local grant that must not be answered before its ledger record costs one append per newly granted path (37 to 43 ms on a Mac) until one holder and one record per request exist. A two-sided partition in which neither side sees the other's head cannot be made safe by any field; the handoff's exit criterion "fail-closed single authority" holds for every party that has seen the higher epoch. The wire part's names were approved "as listed" and an epoch rise is "re-validate and pause" (2026-12-14); the first half (the batched try-acquire) is written and not committed: on the link model a free first write of 1,000 paths is 4 frames and 4 appends in 0.068 s, and the local write of 1,000 free paths on the authority host falls from 32.974 s to 0.101 s on a Mac.
6. **OPT-1.2 (freeze and steps W1, W2): four statements of the handoff are wrong or need a ruling.** (a) **One barrier at the commit is not enough for blob durability:** a WAL commit's sync makes the database durable, not the data of the blob files, and neither ext4 `data=ordered` nor APFS orders a new file's data across a rename; the database could name a manifest whose file is empty after a power cut. The barrier must cover the blob data: a plain sync of each blob before its rename, one `F_FULLFSYNC` of each touched fan-out directory (at most 256) right before the commit on Darwin, one directory `fsync` per touched fan-out directory on Linux; a row is inserted only after its file passed the barrier. (b) **"Under 1 ms per single-row write" is not reachable on the Mac with full durability:** `synchronous=FULL` with `fullfsync` costs a drive-cache flush per commit (several ms on an SSD); the target is one commit and one drive flush (0.4 ms on Linux). (c) **Item 4, "without `legacy/` duplication", is a downgrade data-loss hazard unless older builds are fenced off:** the legacy medium is authoritative at every start (`prepareDocument` writes it over the node primary, and an absent legacy document writes "absent"), so an older build started on a root that a newer build stopped mirroring would overwrite every newer node document or remove it; the freeze adds marker files that make an older build refuse, and a rollback command. The same behaviour means that today a daemon folder whose `legacy/` folder is lost wipes its node documents at the next start: found, not fixed. (d) One database is two: the store's bookkeeping and the node's settings are owned by different code and convert and roll back independently; the handoff's list also named the holding ledger, the compaction judgements and the lock ledger, which the owner left out (the move covers the measured cost). **What the freeze measured on today's code** (Linux, debug, a test store about half the size of the owner's largest project, 25,000 heads): start-up's store part 6.0 to 6.3 s (the handoff's exit criterion names about 23 s for `reconcile.prereqs`; the freeze finds about twice the half-size store's figure on the owner's largest project), saving one stream head 140 ms and a rewrite of 7 MB, a checkpoint 176 ms in two files, a clean-up pass on 300,000 manifests 28 s without its cache and 3.1 s at best with +100 to +121 MB of memory (target under 1 s and 50 MB; a prototype did 0.29 s and 1.5 MB). **W1** (`3dffba5d3`) is the SQLite wrapper and its linking: Darwin imports the SDK's module, Linux gets a system library target declared without pkg-config (with it the static musl link took the host's library folder and failed on architecture), and the static build pins SQLite 3.55.0 by two digests; nothing uses it yet. **W2** (written) stores lists as rows and not as JSON blobs, so a checkpoint is one head row and one root row and one commit. About 21.5 engineer-days in eight steps.
7. **Lease stdin flow control, stage 1 (a follow-up of OPT-0.7's stated regression).** A command that does not read its stdin now stalls only itself; the rules of OPT-0.7's three fix rounds (probe and go-back, the 30 s loss rule) are unchanged except where stage 1 states otherwise. The queue is bounded at 64 MiB on the HostKernel and the other unpaced engines (a silent gap that the borrower repairs) and unbounded on the paced engines (MicroVM, Darwin Containerized): on the pipe engine, 108 reader-stop rows give the same verdicts with and without the bound, and the bound's one cost is that a writer more than 80 MiB ahead of a paused command fails visibly with `stdinLost`. The design's 648-row grid has no row worse and 26 rows that failed before complete; a neighbour lease's 20 MiB transfer completed at the link rate while a stalled command never read. What stage 2 must take from it: the refusal re-send can repeat the retained window into a mux that is still full (up to 68.5 MiB extra in a failing row) until credit exists; a dead Containerization relay with a live process stalls that command's stdin until it exits; a refusal by the HostKernel bound is silent; offer admission still runs on the view's input loop ("1b").
8. **OPT-2.6, host-git round SB1: the sandbox's core exists and is switched off.** The confinement core, the self-test and the pool of scratch areas are in `HydrangeaHostSafety` (51 `@_spi(HostSafety) public` declarations in group C, approved "as listed"), the helper is a small C program in the app bundle, and the app's runner wraps every spawn path, the LFS push step included. With the switch off every git call is byte-identical to before; with it on a write that cannot be confined is refused and never run unprotected. Two defects were reproduced by the first review and closed: a confined process could swap a writable root for a link and the next call would grant the link's target (now the helper denies create and unlink of every root entry and the core drops a root that no longer resolves to itself), and location folders outside every root were granted write with no bound (now a shape check and a deny list). The self-test took 3.6 to 14.4 s against a 10 s wait and, once failed in the build's environment, stayed failed for the whole launch; it is retried at most once a minute now. Cost with the switch on: +6 to +13 ms per call (about 7 %). **What the handoff did not say:** the round's second review assigned its findings and notes to SB2, and one to SB3 (limits 223 to 234 of the host git plan); the user's own `.gitconfig` stays honoured; the owner's acceptance test (a push over his ssh, a fetch, a signed commit, an https push with a keychain password) comes after SB2 and the default stays off until it passes and SB3 confines the package runner.
9. **Public and wire changes of the round:** none in the committed packages except SB1's SPI group C (14 rows, 51 keys, approved), a new helper executable in the app bundle, a hidden defaults key `nucleic.hostgit.confinement` (default off), the notices M117 and M118, and, for OPT-1.2 W1, a Linux system library target and a SQLite pin in the static build script. **Not committed:** the OPT-1.5 wire names (two messages, two capabilities, new optional fields, eight fixture files). No capability name, protocol version or ABI fixture changed in a commit.
10. **Not run:** the app's whole suite at the head except once under load for SB1 (96 issues against 81 on the unmodified head, 88 identities failing on both), Windows builds, the iOS compile of the round's commits, a static musl build of the head after `ad654466d` (that one was built: `nucleicd` x86_64, 466,651,424 bytes, 2,691 s at `-j 1`; OPT-1.2 W1 built one with SQLite 3.55.0 on its own tree), a real containerized session for the trace identity (the pid check and the viewer's badge), a real two-Mac link, and the release-signed helper. **The surface check fails on the head with 28 failures that come from another chat's feature merged from `dev` (the remote rail preview); this work did not absorb them.**
11. **What is next:** the OPT-1.5 wire part's fix round and commit, then the fence; OPT-1.1 items 3 to 5 in the recommended order; OPT-1.2 W3 (migration, verification, the downgrade fence, the rollback command) after W2's commit; host-git round SB2 and the owner's acceptance test; the decision on lease stdin stage 2 (four wire names) and on the bound for paced engines; the kernel send hook; and the owner's questions in the tracker (`containerWithShell`, the p99 criterion and frame splitting, the `remoteLockAuthority` sentinel, the 28 failures, the daemon `legacy/` wipe, release signing). The owner's decisions of 2026-12-14 and 2026-12-15 are in the tracker's table: "Stop claiming coverage, hook later"; the lock names "as listed" and "re-validate and pause"; the SB1 list "Approve as listed", the pool "4 areas, one-off when busy", rules compiled "In the helper"; the recommended option of each question of the OPT-1.2 freeze; the disk floors "Keep the floor; I'll free space"; for SB2 the innermost trusted root, the new field `writeTarget`, the default off and the rest as recommended.
12. **Working rules that changed:** the disk floors stay (a job waits and never bends them; named Time Machine snapshots are thinned when the volume falls under 40 GiB); each commit holds exactly the reviewed snapshot and is made with explicit paths only; a worker's report is copied to the notes folder after every step.

**Added on 2026-12-16** (three commits after `493a7b173`; items 11 and 12 above describe the state before them, and where item 11 names the lock wire part's fix round or OPT-1.2 W2's commit, items 14 and 13 say what happened). The tracker's Track O section holds each row, the public and wire list of the commits, the known limits and the joint verification.

13. **OPT-1.2 step W2, the metadata database, is committed (`4bc5b0c5b`, not wired).** The schema as written has seven deviations from the freeze's section d.2 (each accepted by the supervisor and listed in `opt-1.2-w2.md`; W3 works from the schema as written). Two of them matter most: lists are stored as rows and not as JSON blobs, so a checkpoint is one head row and one root row in one commit; and an id is stored as 32 bytes only when it is 64 lowercase hex characters, one rule for every write and lookup, so a non-canonical id is never confused with a canonical one. The database reproduces every JSON file the store wrote byte for byte in the tests (heads, the ledger in its own order, writer epochs, the usage account, the eviction journal and the graph rows), on the generator's fixtures, on edge values and on a random walk. An unknown key is dropped by the first rewrite of its file, as today; the database keeps the value and so drops the same key, and the importer refuses a project that `HydrangeaShardMetaJSON.differences` finds a difference in. **Numbers** (debug builds; Linux and macOS): one durable head change is 0.24 to 0.25 ms on Linux and 0.5 to 1.3 ms on a Mac, against 1.7 to 2.5 ms and 9.8 to 12.4 ms for the whole-file rewrite of today; on 4,017 heads, 9.2 ms against 71.5 ms; the start-up read of 25,002 heads is 124 ms against 313 ms of JSON on Linux. **Limit:** a ledger page with an empty session id is refused by the database, so its project stays on JSON. **Next:** W3 (the migration with verification, the downgrade fence and the rollback export), which is reviewed before it is committed; W4 to W8 after it.

14. **The lock wire part, first half, is committed (`e57bc491a`): one batched, non-waiting lock request behind a host capability.** The two messages and the capability `canTryAcquireLocks` are the names the owner approved on 2026-12-14, and the holder is `user@<device>#<projectUUID>`, bound to the sending device, not the literal `user@<device>` of section 5.2: the authority keeps one origin record per holder, so a holder shared across projects is refused a release once the device has acquired in another project. The batch decides up to 256 paths in one engine turn and writes one ledger record for the granted subset and none for a denied batch. **Numbers** (the commit message and the link model of `opt-1.5-wire1.md`, section 5): on a Mac, a local write of 100 new paths falls from 3.5 s to 0.04 s and one of 1,000 from 33 s to 0.1 s; a denied batch is one request and no append; 10 contested paths over 60 s take 3 frames and no append (part A: 60 frames and 60 appends). **Reviews:** three reviews and two fix rounds. The first found four must-fix defects (a holder's origin record cleared during an in-flight request; a stray release not marked in flight; a release sent only to the granting authority, which leaked holds at every handover; a `notAuthority` refusal while granted paths were still held); the second found an idle client that never retried an owed release and a host that ran an inline release before a delayed batch; the third found no must-fix finding. **Stated limits:** the per-path holder keeps its collision against old hosts when one relative path is locked in two projects on one authority; the host still runs the batch and the release of one session in different tasks, so the client repairs a late grant within the 60 s fold grace; the review's small items are open. The surface baseline gains only the 33 keys of this commit. **Next:** the fence (the `authorityEpoch` fields on the existing verbs, `canFenceLockAuthority`, "re-validate and pause"), whose notes are the third review's list under 'For the fence step' in `opt-1.5-wire1-review3.md`; the three files outside the package are waiting for a Windows and an iOS build by hand.

15. **The joint verification of 2026-12-16 (head `4bc5b0c5b`) found one failure of ours, and it is fixed (`313f0b412`).** Linux, the Mac's package suites, the Mac's root build and the static musl `nucleicd` (45 m 45 s, 471,034,064 bytes, one SQLite copy, pinned SQLite 3.55.0) all built; the failures were known or load-dependent, except the 100 MiB lease test, which failed in every whole-target run. That test measured a real defect of stage 1 (`opt-stdin-stage1-debug.md`): a channel that kept refusing made the borrower re-send its whole retained window at every backoff and every heartbeat, so 16 MiB of stdin over a ten-minute stall put 2,136 MiB on the wire at an unlimited link rate (133 times the payload). The fix re-sends one input per round after the first, and the re-sent bytes are bounded by two windows plus one input per backoff and per heartbeat while the channel stays full: 2,136 MiB falls to 91 MiB, the transfer still completes exactly, and the test asserts 107 MiB at 600 s (53 MiB at 120 s). The surface check fails with the same 28 failures as before, which come from another feature merged from `dev`. **What the verification could not run:** Windows, iOS, a release-signed build, the whole root app suite, a real container or VM session, and the musl binary under qemu.
