# Hydrangea

Hydrangea is Nucleic's technology for durable, encrypted session and worktree data and for moving
that data safely between a person's own devices. It covers four things:

- **Durability.** Content-addressed encrypted shards, manifests, periodic snapshots, and restore —
  a session's working tree and index can be reconstructed on any device that holds the shards and
  the project key.
- **Replication.** A private device mesh speaking a Noise-encrypted CBOR wire protocol, over LAN,
  Tailnet, relay, or direct-path transports.
- **Coordination.** Distributed locks backed by an append-only ledger, with release fencing so a
  stale holder cannot clobber a lock that has already moved on.
- **Continuity.** Cross-host dispatch, parked work, and session movement, so work follows the
  person rather than the machine.

This repository was extracted from the Nucleic monorepo on 2026-08-12. The specifications it was
built against are copied into [`docs/`](docs/) with provenance headers prepended.

Where this package is headed — the full SDK, the `HydrangeaNode` facade, and the migration plan —
is specified in [`docs/HYDRANGEA_SDK_DESIGN.md`](docs/HYDRANGEA_SDK_DESIGN.md).

## Package layout

| Target | What it is |
| --- | --- |
| `HydrangeaProtocol` | The portable wire layer: CBOR codec, Noise handshake and secure channel, frame channels, relay and direct-path transports, the message envelope, and the full wire vocabulary (including `HydrangeaMessages`). Module targets are renamed to `Hydrangea*` per [`HYDRANGEA_SDK_DESIGN.md` §2.1](docs/HYDRANGEA_SDK_DESIGN.md#21-rename-map-first-implementation-step); type names and frozen literals remain unchanged, and parallel-period comparisons use the normalized diffing described in [§8.2](docs/HYDRANGEA_SDK_DESIGN.md#82-parallel-period-drift-policy). |
| `HydrangeaTailnet` | Tailnet transport support. |
| `HydrangeaMesh` | The HydrangeaCore-independent mesh runtime: peer client/host adapters, dialer, roster and path monitoring, identity and pairing stores, and LAN, Tailnet, relay, and push transports. Depends only on `HydrangeaProtocol` and `HydrangeaTailnet`. |
| `HydrangeaCore` | The durability and locking engine: `HydrangeaService`, `HydrangeaCrypto`, `HydrangeaShardStore`, `HydrangeaManifest`, `HydrangeaPayload`, `HydrangeaPlacement`, `HydrangeaSnapshotter`, `HydrangeaRestore`, `HydrangeaSyncCoordinator`, `HydrangeaCadence`, `HydrangeaKeyCustody`, `HydrangeaLockManager`, `HydrangeaLockLedger`, `HydrangeaLockFence`, plus the Support shims that stand in for monorepo-only facilities. |
| `HydrangeaContinuity` | Mesh dispatch queue and session mirror. |
| `HydrangeaNode` | The daemon-ready public facade. Checkpoint 2a defines its Codable configuration, transport, pairing, diagnostics, error, event, and host-delegate contract; server lifecycle behavior lands in the following work orders. |
| `HydrangeaRemoteProjection` | The remote transcript projection and its flat render-diff ABI (`TranscriptProjectionABI`): pure Foundation + `HydrangeaProtocol` model folding with no UI framework. Positioned here ahead of Phase 13; the monorepo's `NucleicRemoteProjection` target stays live and unchanged, and the convergence gate maps both copies. |
| `HydrangeaProtocolTests` | Wire-layer tests, including the golden ABI corpus under `fixtures/protocol-abi/v1`. That corpus is **byte-frozen**: it exists to catch accidental wire changes, so never regenerate it casually — a regenerated fixture that "fixes" a failing test has usually just erased the evidence of a mesh-splitting change. |
| `HydrangeaCoreTests` | Durability and locking tests. |
| `HydrangeaMeshTests` | Portable mesh, host, pairing, transport, intelligence-queue, cast/dispatch, and mesh-to-durability wire-loopback tests duplicated from the monorepo. |
| `HydrangeaNodeTests` | Public-contract coding fixtures plus deterministic server/client lifecycle, pairing, and correlated-request race gates. |
| `HydrangeaRemoteProjectionTests` | Incremental-vs-batch projection prefix-equivalence, display-row grouping, and tool-presentation suites. |

## Consolidated layout

Since F3 (2026-10-10, [PLATFORM_PLAN](docs/HYDRANGEA_PLATFORM_PLAN.md)) the platform's non-Swift
trees live beside the package, moved with `git mv` so history follows:

| Directory | What it is | Projects as |
| --- | --- | --- |
| `os/` | hydrangeaOS: mmdebstrap profiles, packages, images, kernel gate | `hydrangeaos` |
| `shell/` | hydrashell Cargo workspace (`hydrashell`, `hydrashell-observe`, `hydrangeaos-init`) | `hydrashell` |
| `third_party/containerization/` | Vendored, patched Apple Containerization (see its `PATCHES.md`); the monorepo `Package.swift` depends on it by path | `containerization` |
| `third_party/brush/` | Vendored brush fork; the shell's `../../third_party/brush` Cargo path deps still resolve | `nucleic-brush` |
| `third_party/TailscaleKit/` | Untracked, staged by `scripts/build-tailscalekit.sh` | — |

None of them is a SwiftPM target: every target here uses `Sources/` or `Tests/`, so SwiftPM ignores
the nested trees (including Containerization's own `Package.swift`), and `tools/hydrangea-purity`
and `tools/hydrangea-convergence` scan only `Sources/` and `Tests/`. Each tree still projects to its
own child repo through `tools/subtree-sync/projections.toml`, and it also appears in the `hydrangea`
child.

## Building & testing

- swift-tools **6.2**
- Platforms: macOS 27, iOS 18.1 — and Linux is fully supported.
- `swift package resolve`, `swift build`, `swift test`
- Historical extraction baseline: 432 tests in 46 suites (348 tests / 36 suites in
  `HydrangeaProtocolTests`; 84 tests / 10 suites in `HydrangeaCoreTests`).
- Current verified baseline (2026-08-25): **957 tests in 104 suites**, green on Linux. The
  `HydrangeaRemoteProjection` slice contributes 47 tests in 3 suites
  (`IncrementalProjectionEquivalenceTests` 23, `ToolPresentationTests` 14,
  `TranscriptDisplayRowsTests` 10); the remaining 910 tests in 101 suites are the pre-existing
  targets. The older per-target split (2026-08-22, at 826 tests in 100 suites) was
  `HydrangeaProtocolTests` 353/36, `HydrangeaMeshTests` 146/16, `HydrangeaNodeTests` 136/24,
  `HydrangeaCoreTests` 99/10, `HydrangeaTransferTests` 40/4, `HydrangeaMirrorTests` 28/3,
  `HydrangeaContinuityTests` 24/7; those per-target counts have since drifted and the test run
  is authoritative.
- Suggested CI command, per monorepo convention: `swift test --disable-automatic-resolution`
- `Package.resolved` is deliberately committed so that child-repository CI uses a pinned resolution.
- The **`git` executable is a runtime requirement**: snapshot and restore shell out to `git`.

## External dependencies

| Dependency | Version |
| --- | --- |
| [swift-crypto](https://github.com/apple/swift-crypto) | `>= 3.0` |
| [swift-nio](https://github.com/apple/swift-nio) | `>= 2.101.3` |
| swift-nio-ssl ([Joannis fork](https://github.com/Joannis/swift-nio-ssl)) | pinned revision `bc3bd90098701c6c1d7aa6275b6911860fe9d439` |
| TailscaleKit xcframework | optional, local, Darwin-only; declared conditionally when the artifact is present |

## Compatibility freeze — read before renaming anything

**Every serialized string in this package keeps its historical spelling, byte for byte.** Several
of them read as if they belong to an older name. They are not stale: they are on the wire and on
disk in existing installations. Renaming any of them causes **silent data loss or a mesh split** —
sealed shards that no key can open, git refs no restore can find, or peers that can no longer
speak to each other. A global search-and-replace over this table is the single most damaging edit
you can make to this repository.

| Frozen literal | Where | Breaking it costs you |
| --- | --- | --- |
| `nucleic.carbon.enc.v1`, `nucleic.carbon.siv.v1` (HKDF info strings) | `HydrangeaCrypto` | Every sealed shard becomes unopenable. |
| `nucleic.carbon.projectKey` (Keychain service) | `HydrangeaCrypto` | Every escrowed project key is orphaned. |
| `refs/nucleic/carbon/<sessionID>/wt`, `refs/nucleic/carbon/<sessionID>/idx` (git refs) | `HydrangeaSnapshotter` | Existing snapshots in users' own repos become unreachable. |
| `nucleic-carbon-index` (scratch index) | `HydrangeaSnapshotter` | Snapshot/restore loses its on-disk scratch state. |
| `canServeCarbon`, `canMirrorCarbon` (capability keys) | `MessageEnvelope` / `ProtocolJSON` wire layer | Peers stop advertising and recognizing capabilities. |
| The `carbon*` wire discriminator family — `fetchCarbonHeads`, `carbonShardData`, `carbonLockAcquire`, … | `MessageEnvelope` / `ProtocolJSON`, pinned by the ABI fixture corpus | A mesh split: old and new peers cannot decode each other. |
| `covalenceOriginDeviceID`, with legacy decode fallback `carbonOriginDeviceID` | `Dashboard` / `TransferMessages` | Transferred sessions lose their origin attribution. |
| `nucleic.covalenceSessionMirror` (UserDefaults key) | `HydrangeaSessionMirror` | Existing installs silently reset their mirror state. |
| `nucleic.carbon.storageMode`, `.diskCapGiB`, `.snapshotSeconds`, `.relayAllowed`, `.paranoidMode` (UserDefaults keys) | `HydrangeaNodeSettings`, via the §6 import | Imported settings re-read as absent, so every install silently reverts to defaults. |
| `<Application Support>/carbon/` (the durability store directory) | `HydrangeaStoreLocation`, `durabilityStoreRoot` | Every existing install loses its entire local store: shards, manifests, heads and node documents. |

The last row is frozen differently from the others: it is never renamed in place. Installs that
have it keep it permanently, and only installs with no store yet are given the newer
`hydrangea/store/` path — `HydrangeaStoreLocation` picks between them at launch from what is on
disk. Nothing is copied, aliased or dual-written, which is why a rollback can never find half a
store. See §7.1.2 of [`docs/HYDRANGEA_SDK_DESIGN.md`](docs/HYDRANGEA_SDK_DESIGN.md).

The HKDF row is likewise frozen forever *for existing bytes*, but is no longer a dead end for new
ones: a sealed blob may now carry a cleartext, authenticated version envelope, and the newer
`nucleic.hydrangea.*` schedule is reachable only through it. Legacy blobs have no envelope, so they
keep deriving the v1 subkeys and are never re-encrypted. Reading both versions ships before writing
either — an already-installed build cannot be taught the envelope after the fact — so nothing
writes the new version until `HydrangeaCryptoFloor` says the whole fleet can read it (§7.1.1).

The historical record of how these spellings came to be frozen is
[`docs/BRANDING_LAYERS_PLAN.md`](docs/BRANDING_LAYERS_PLAN.md), kept here for exactly that reason.
It documents superseded naming; do not read it as a description of how Hydrangea is described
today.

## Seams — what deliberately stayed in the Nucleic monorepo

This package is the engine, not the application. The following stayed behind on purpose:

- **`AppStore` orchestration** — service lifecycle, the cadence ticker, head broadcasting, lock
  authority wiring, and viewer state.
- **GRDB persistence**, including the frozen `covalence_origin_device_id` column.
- **App-level continuity tests.** `MeshUnifiedSidebarTests.swift` exercises the mirror through
  app-level sidebar/`AppStore` behavior and stays in `Tests/NucleicCoreTests`. The continuity
  engine's own tests live here in `HydrangeaContinuityTests`.

The mesh host adapters (`PeerClient`, `ConnectionHandler`, `SyncHost` / `SyncHostBridge` and the
LAN, tailnet and relay transports), the session-transfer implementation (`HydrangeaTransfer`) and
the transcript mirror (`HydrangeaMirror`) moved into this package at the SDK Phase 8 cutover
(2026-10-09); they are no longer app-side.
- **All macOS and iOS UI.**
- **Cloud services** — the `nucleic-edge` relay and the `nucleic-runner` control plane — and the
  `nucleicd` headless host.

Inside this package those seams appear as injected abstractions rather than missing code: a
closure-injected transport in `HydrangeaSyncCoordinator`, a lightweight git-executor shim, and
persistence protocols such as `MeshDispatchPersisting`.

## Provenance

| Here | Monorepo origin |
| --- | --- |
| `Sources/HydrangeaProtocol` | `Sources/NucleicProtocol` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaTailnet` | `Sources/NucleicTailnet` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaMesh` | `Sources/NucleicCore/Sync/` plus the explicitly listed Support origins below — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaCore` | `Sources/NucleicCore/Hydrangea/` plus named helpers from the `NucleicCore` root and its Windows sources — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaContinuity` | `Sources/NucleicCore/Cast/` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaNode` | `Sources/NucleicCore/Node/` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Tests/HydrangeaProtocolTests`, `Tests/HydrangeaCoreTests` | `Tests/NucleicProtocolTests`, `Tests/NucleicHydrangeaTests` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Tests/HydrangeaMeshTests` | The portable files listed in the HydrangeaMeshTests provenance table below, duplicated from `Tests/NucleicCoreTests` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Tests/HydrangeaNodeTests` | `Tests/NucleicHydrangeaTests/Node/` — monorepo copy deleted at the SDK Phase 8 cutover (2026-10-09); `hydrangea/` is the only copy |
| `Sources/HydrangeaRemoteProjection` | The five SPM-target sources of `ios/NucleicRemote/NucleicRemote/Views/Transcript/` (the folder's ten SwiftUI cards stay app-side) |
| `Tests/HydrangeaRemoteProjectionTests` | `Tests/NucleicRemoteProjectionTests/` |
| `fixtures/` | `fixtures/protocol-abi` |
| `docs/` | `docs/` |

### HydrangeaMesh provenance

| Monorepo origin | Hydrangea path | Disposition |
| --- | --- | --- |
| `Sources/NucleicCore/Sync/PeerClient.swift` | `Sources/HydrangeaMesh/PeerClient.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/ConnectionHandler.swift` | `Sources/HydrangeaMesh/ConnectionHandler.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/SyncHost.swift` | `Sources/HydrangeaMesh/SyncHost.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/SyncHostBridge.swift` | `Sources/HydrangeaMesh/SyncHostBridge.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/PeerDialer.swift` | `Sources/HydrangeaMesh/PeerDialer.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/MeshRosterMerge.swift` | `Sources/HydrangeaMesh/MeshRosterMerge.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/MeshPathMonitor.swift` | `Sources/HydrangeaMesh/MeshPathMonitor.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/SyncTransport.swift` | `Sources/HydrangeaMesh/SyncTransport.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/MeshIntelligence.swift` | `Sources/HydrangeaMesh/MeshIntelligence.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/HostIdentityStore.swift` | `Sources/HydrangeaMesh/HostIdentityStore.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/PairedDeviceStore.swift` | `Sources/HydrangeaMesh/PairedDeviceStore.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/FilePairedDeviceStore.swift` | `Sources/HydrangeaMesh/FilePairedDeviceStore.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/CredentialTombstoneStore.swift` | `Sources/HydrangeaMesh/CredentialTombstoneStore.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/LANTransport.swift` | `Sources/HydrangeaMesh/LANTransport.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/LANBrowser.swift` | `Sources/HydrangeaMesh/LANBrowser.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/LANAddress.swift` | `Sources/HydrangeaMesh/LANAddress.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/TailnetTransport.swift` | `Sources/HydrangeaMesh/TailnetTransport.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/RelayListener.swift` | `Sources/HydrangeaMesh/RelayListener.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/RelayAccess.swift` | `Sources/HydrangeaMesh/RelayAccess.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/Sync/PushRelayClient.swift` | `Sources/HydrangeaMesh/PushRelayClient.swift` | Verbatim modulo module-import rewrites. |
| `Sources/NucleicCore/SecretStore.swift` | `Sources/HydrangeaMesh/Support/SecretStore.swift` | Vendored verbatim. |
| `Sources/NucleicCore/KeychainOwnedAccess.swift` | `Sources/HydrangeaMesh/Support/KeychainOwnedAccess.swift` | Vendored verbatim. |
| `Sources/NucleicCore/PortableLogging.swift` | `Sources/HydrangeaMesh/Support/PortableLogging.swift` | Deleted at the Phase 8 cutover; Mesh uses `HydrangeaCore`'s identical copy. |
| `Sources/NucleicCore/SecretFile.swift` | `Sources/HydrangeaMesh/Support/SecretFile.swift` | Deleted at the Phase 8 cutover; Mesh uses `HydrangeaCore`'s identical copy. |
| `Sources/NucleicCore/Windows/FilePermissions.swift` | `Sources/HydrangeaMesh/Support/FilePermissions.swift` | Deleted at the Phase 8 cutover with the Mesh `SecretFile`, its only user. |
| `Sources/NucleicCore/LinuxSupport.swift` (`LinuxSecretStore` only) | `Sources/HydrangeaMesh/Support/LinuxSecretStore.swift` | Shim: verbatim declaration with extraction header. |
| `Sources/NucleicCore/NucleicPaths.swift` (`dataRoot` only) | `Sources/HydrangeaMesh/Support/NucleicPaths.swift` | Shim: minimal data-root surface. |
| `Sources/NucleicCore/Transfer/TransferChannel.swift` (`TransferReply`, `TransferChannel`) | `Sources/HydrangeaMesh/Support/TransferChannel.swift` | Shim: verbatim declarations with extraction header. |
| `Sources/NucleicCore/Transcript.swift` (`SessionHeader`), `Sources/NucleicCore/Cast/CastPersistence.swift` (`CastTip`), `Sources/NucleicCore/Transfer/SessionTransferCoordinator.swift` (`SessionTransferError`) | `Sources/HydrangeaMesh/Support/SyncHostBridgeTypes.swift` | Deleted at the Phase 8 cutover: Mesh now depends on `HydrangeaContinuity` for `CastTip` and uses `HydrangeaTransfer`'s `SessionTransferError`. |
| `Sources/NucleicCore/Sync/SyncHostBridge.swift` (`NucleicProtocol.SessionSummary` qualification) | `Sources/HydrangeaMesh/Support/NucleicProtocolNamespace.swift` | Deleted at the Phase 8 cutover; `SyncHostBridge` names `HydrangeaProtocol.SessionSummary` directly. |

### HydrangeaMeshTests provenance

Test bodies are byte-identical to their monorepo origins. Only the import lines shown below differ;
the two one-to-many `NucleicCore` rewrites let the test target exercise the original cross-module
mesh/durability seam without adding `HydrangeaCore` to the `HydrangeaMesh` library target.

| Monorepo origin | Hydrangea path | Import-line rewrite |
| --- | --- | --- |
| `Tests/NucleicCoreTests/SyncTestSupport.swift` | `Tests/HydrangeaMeshTests/SyncTestSupport.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh` + `@testable import HydrangeaCore`. |
| `Tests/NucleicCoreTests/SyncHostTests.swift` | `Tests/HydrangeaMeshTests/SyncHostTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/PeerClientTests.swift` | `Tests/HydrangeaMeshTests/PeerClientTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/RelayListenerTests.swift` | `Tests/HydrangeaMeshTests/RelayListenerTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/FilePairedDeviceStoreTests.swift` | `Tests/HydrangeaMeshTests/FilePairedDeviceStoreTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/MeshIntelligenceQueueTests.swift` | `Tests/HydrangeaMeshTests/MeshIntelligenceQueueTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/MeshRosterMergeTests.swift` | `Tests/HydrangeaMeshTests/MeshRosterMergeTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/CastSyncTests.swift` | `Tests/HydrangeaMeshTests/CastSyncTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/CompositeSyncListenerTests.swift` | `Tests/HydrangeaMeshTests/CompositeSyncListenerTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/SyncTransportSettingTests.swift` | `Tests/HydrangeaMeshTests/SyncTransportSettingTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `import NucleicTailnet` → `import HydrangeaTailnet`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/MeshDispatchSyncTests.swift` | `Tests/HydrangeaMeshTests/MeshDispatchSyncTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/SyncHostLivenessTests.swift` | `Tests/HydrangeaMeshTests/SyncHostLivenessTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/SyncHostReconnectNudgeTests.swift` | `Tests/HydrangeaMeshTests/SyncHostReconnectNudgeTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh`. |
| `Tests/NucleicCoreTests/HydrangeaWireLoopbackTests.swift` | `Tests/HydrangeaMeshTests/HydrangeaWireLoopbackTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaMesh` + `@testable import HydrangeaCore`. |

### HydrangeaNode provenance

Checkpoint 2b keeps the package authoritative and the live monorepo copies byte-convergent after
the exact target-collapse import rewrites in this table. `HydrangeaMesh`, `HydrangeaCore`, and
`HydrangeaContinuity` types are already inside monorepo target `NucleicCore`, so the monorepo
copies do not import those modules back into themselves.

| Monorepo origin | Hydrangea path | Import-line rewrite |
| --- | --- | --- |
| `Sources/NucleicCore/Node/Client/HydrangeaClientCompatibilityLease.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientCompatibilityLease.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Client/HydrangeaClientCorrelation.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientCorrelation.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`. |
| `Sources/NucleicCore/Node/Client/HydrangeaClientHandlers.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientHandlers.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Client/HydrangeaClientLifecycle.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Client/HydrangeaClientMembership.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientMembership.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Client/HydrangeaClientRuntime.swift` | `Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/HydrangeaCredentialDelegate.swift` | `Sources/HydrangeaNode/HydrangeaCredentialDelegate.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`. |
| `Sources/NucleicCore/Node/HydrangeaNode.swift` | `Sources/HydrangeaNode/HydrangeaNode.swift` | None. |
| `Sources/NucleicCore/Node/HydrangeaNodeClient.swift` | `Sources/HydrangeaNode/HydrangeaNodeClient.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaContinuity`. |
| `Sources/NucleicCore/Node/HydrangeaNodeConfiguration.swift` | `Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`. |
| `Sources/NucleicCore/Node/HydrangeaHostDelegate.swift` | `Sources/HydrangeaNode/HydrangeaHostDelegate.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/HydrangeaNodeDiagnostics.swift` | `Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift` | None. |
| `Sources/NucleicCore/Node/HydrangeaNodePairing.swift` | `Sources/HydrangeaNode/HydrangeaNodePairing.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Server/HydrangeaServerLifecycle.swift` | `Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Server/HydrangeaTransportManager.swift` | `Sources/HydrangeaNode/Server/HydrangeaTransportManager.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `import NucleicTailnet` → `import HydrangeaTailnet`; package adds `import HydrangeaMesh`. |
| `Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift` | `Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`. |
| App integration injects `transcriptsDir`'s parent directly (no monorepo file) | `Sources/HydrangeaNode/Support/LegacyNodePaths.swift` | Extraction shim: standalone fallback for the legacy paired-device-store path; removed in Phase 7. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeDTOCodingTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeDTOCodingTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeClientRaceTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeClientRaceTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeCorrelationRaceTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeCorrelationRaceTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeOutboundPairingRaceTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeOutboundPairingRaceTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeTestSupport.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeServerTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodeServerTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |
| `Tests/NucleicHydrangeaTests/Node/HydrangeaNodePairingTests.swift` | `Tests/HydrangeaNodeTests/HydrangeaNodePairingTests.swift` | `import NucleicProtocol` → `import HydrangeaProtocol` + `import HydrangeaMesh`; `@testable import NucleicCore` → `@testable import HydrangeaNode`. |

Shared copies are compared with the module-name normalization described in §8.2. Apart from the
Hydrangea-side target-directory and module-import renames, differences are limited to:

1. New files that exist only here — `Package.swift`, this README, and extraction shims (each
   marked with a `// Extraction shim` comment).
2. Test import lines rewritten from monorepo modules to the corresponding `Hydrangea*` modules,
   including the documented one-to-many `NucleicCore` splits in `HydrangeaMeshTests`.
3. The provenance header comment prepended to each file in `docs/`.

## License

No license file yet. All rights reserved by the owner pending an explicit licensing decision — the
Nucleic monorepo has no root `LICENSE` for this repository to inherit.
