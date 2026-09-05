<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

Audit complete. No files were modified.

---

# 1. EXTENSION POINTS TODAY

**There is no app-defined or opaque payload mechanism in the wire envelope. None of the shapes you named exist.**

A repo-wide grep over `Sources/NucleicProtocol/` for `AnyCodable`, `[String: Data]`, `extensions`, `userInfo`, `appData`, `unknownKeys`, `extra`, `passthrough` returns 8 hits, all of them the *coder-configuration* `userInfo` used to thread the wire dialect — not a wire field:

- `Sources/NucleicProtocol/CBOR/CBOREncoder.swift:45` — `var userInfo: [CodingUserInfoKey: Any] { [.hydrangeaWireDialect: wireDialect] }`
- `Sources/NucleicProtocol/CBOR/CBORDecoder.swift:19` — `let userInfo: [CodingUserInfoKey: Any] = [:]`
- `Sources/NucleicProtocol/Sync/ProtocolJSON.swift:39` — `encoder.userInfo[.hydrangeaWireDialect] = wireDialect`
- `Sources/NucleicProtocol/Sync/WireDialect.swift:23` — the read side of the same

No `AnyCodable`, no `extensions` map, no `appData`, no `[String: Data]` anywhere in the module.

### How the enums are declared — both closed

- `ClientMsg`: `Sources/NucleicProtocol/Sync/MessageEnvelope.swift:6`, closing brace `:263`. **66 cases** (counted mechanically over the declaration), no `custom`, no `opaque`, no `extension` case.
- `HostMsg`: `MessageEnvelope.swift:268`, closing brace `:465`. **53 cases**, the last being `case unknown(String)` at `:464`.

The keyspace is closed too: `private enum EnvelopeKey: String, CodingKey` at `MessageEnvelope.swift:469–537` is a hand-maintained set — every new payload field needs a key added there (and it carries pinned legacy spellings, e.g. `:482` `case hydrangeaFetch = "carbonFetch"`).

### Unknown-tag handling — the docs are correct, and verified

Asymmetric, exactly as documented at `MessageEnvelope.swift:265–267` *("Forward-compatible: unknown tags decode to `.unknown` rather than throwing…")*:

- **Host→client tolerant**: `MessageEnvelope.swift:1055` — `default: self = .unknown(tag)  // forward-compatible`
- **Client→host throws**: `MessageEnvelope.swift:715–718` —
  ```swift
  case let other:
      throw DecodingError.dataCorruptedError(
          forKey: .t, in: c, debugDescription: "Unknown ClientMsg \(other)")
  ```

**Critically, `.unknown` is not a usable carrier.** Its re-encode emits the tag and nothing else — `MessageEnvelope.swift:1198–1199`:
```swift
case .unknown(let tag):
    try c.encode(tag, forKey: .t)
```
The payload is dropped on decode and never recoverable. And even a *recognised* new field is dropped, because every DTO uses explicit `CodingKeys` + hand-written `init(from:)`; there is no unknown-key retention anywhere.

Downstream, an unknown host message is also inert on the client: `SyncClient.Event` (`Sources/NucleicProtocol/Sync/SyncClient.swift:14`) is another closed enum, and the message loop discards the case — `SyncClient.swift:438`: `case .pong, .unknown: break`.

### The one schema-free type already on the wire

`JSONValue` — `Sources/NucleicProtocol/JSONValue.swift:6–13`, a recursive `.null/.bool/.number/.string/.array/.object([String: JSONValue])` with a lenient `init(from:)` at `:18–36` and a `.sortedKeys` canonical form at `:120–125`. Its doc (`JSONValue.swift:3–5`) states the intent: *"the lenient decode surface for all native CLI payloads… so unknown fields and unknown shapes never trap."* But it is scoped to agent payloads, not to the envelope: `AgentEvent.swift:179` (`ToolCall.input`), `:202` (`ToolResult.content`), `:560`/`:570` (native error + passthrough), `Approval.swift:33` (`input`), `:63`/`:80` (`Decision.allow(updatedInput:)`).

There is one genuinely opaque **byte** field on the wire: `TransferBackendPayloadDescriptor.metadata: Data` (`Sources/NucleicProtocol/Sync/TransferMessages.swift:123`), an app/backend-defined blob Hydrangea never parses. And one *open* enum: `TransferItemKind` (`TransferMessages.swift:22–46`) is a `RawRepresentable` string struct, not a Swift enum, so an unknown kind round-trips intact.

### What adding a Nucleic-only message costs today

Every file you'd touch is a byte-convergent twin, so **the Nucleic-only verb literally lands in the Hydrangea SDK source**:

| Monorepo file | Hydrangea twin (must be byte-identical, module names normalized) |
|---|---|
| `Sources/NucleicProtocol/Sync/MessageEnvelope.swift` (case + `EnvelopeKey` + encode/decode arms) | `hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift` |
| `Sources/NucleicProtocol/Sync/ProtocolJSON.swift` (exhaustive `tag(of:)`) | `…/HydrangeaProtocol/Sync/ProtocolJSON.swift` |
| `Sources/NucleicProtocol/Sync/WireMessages.swift` (capability bit to gate it) | `…/HydrangeaProtocol/Sync/WireMessages.swift` |
| `Sources/NucleicProtocol/Sync/SyncClient.swift` (`Event` case + loop branch) | `…/HydrangeaProtocol/Sync/SyncClient.swift` |
| `Sources/NucleicCore/Sync/ConnectionHandler.swift` (host-side `switch msg` at `:476`) | `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift` |
| `Sources/NucleicCore/Sync/SyncHostBridge.swift` (new bridge requirement) | `hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift` |
| `Sources/NucleicCore/Node/HydrangeaHostDelegate.swift` | `hydrangea/Sources/HydrangeaNode/HydrangeaHostDelegate.swift` |
| `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift` + 4 fixture files | `hydrangea/Tests/HydrangeaProtocolTests/…` + hydrangea's own `fixtures/protocol-abi/` (4 more) |

That is the whole point of your question, stated in code: **there is currently no way to add a Nucleic verb without adding it to Hydrangea.**

---

# 2. WHAT IS NUCLEIC-ONLY IN `NucleicProtocol`

`tools/hydrangea-convergence/check.py` is an explicit allowlist, not runtime discovery (`check.py:16–18`). Current numbers (the "201 files / 13 exclusions" figure is stale):

- **17 tree mappings, 284 mapped tree files + 17 `EXPLICIT_FILE_MAPPINGS` = 301 pairs**, **11** `DELIBERATE_EXCLUSIONS` (`check.py:706–718`).
- `PROTOCOL_FILES` (`check.py:18–91`) = **71 twinned files**.

### The only Nucleic-only files under `Sources/NucleicProtocol`

A full tree diff (73 files in `Sources/NucleicProtocol`, 71 in `hydrangea/Sources/HydrangeaProtocol`) yields exactly two, and they are declared as such at `check.py:390–397`:

```
"PullRequestHandoff.swift",
"PullRequestReview.swift",
```
with the rationale: *"App-domain pull-request types. They live in NucleicProtocol only because the iOS remote links that module and renders its own cards — the same reason `ExitPlanMode` and `PlanReview` do. Nothing in them is mesh code, so they do not move to Hydrangea."* Their test suites are ignored symmetrically at `check.py:411–414`.

**So yes — Nucleic-only vocabulary in the protocol module already exists, and there is already a documented, reviewed pattern for it.** But note the caveat: those two types are *inert data* the iOS app renders. They are not referenced by `MessageEnvelope`. Everything the envelope touches is twinned.

### `WireCapabilities` — a fixed struct, not extensible

`Sources/NucleicProtocol/Sync/WireMessages.swift:149–519`. **30 stored `let` properties, no dictionary, no unknown-key retention.** Explicit `CodingKeys` at `:393–416`, hand-written `init(from:)` at `:418–479` (`decodeIfPresent ?? false` per bit), hand-written `encode(to:)` at `:481–518` that emits **every** field unconditionally. Complete field list with declaration lines:

| Line | Field |
|---|---|
| 150 | `canModifyToolInput: Bool` |
| 151 | `allowAlwaysScopes: [AlwaysScope]` |
| 155 | `canFetchDiff` |
| 159 | `canListPeers` |
| 163 | `canUpdateAddresses` |
| 167 | `canReceiveSessionTransfer` |
| 173 | `canSyncRoster` |
| 178 | `canSyncTranscripts` |
| 183 | `canPushLiveActivity` |
| 190 | `canPushToStartLiveActivity` |
| 197 | `canMintPairingCode` |
| 204 | `canReceiveForegroundState` |
| 210 | `canDelegateIntelligence` |
| 216 | `canReceiveSealedCredentials` |
| 221 | `canCreateProjects` |
| 226 | `canCast` |
| 231 | `canStreamComposer` |
| 236 | `canAcknowledgeDispatch` |
| 242 | `canSyncSettings` |
| 248 | `canDirectConnect` |
| 255 | `canBrokerAgentLogin` |
| 261 | `canRevokeCredentials` |
| 267 | `canResolveProcessStall` |
| 273 | `canTransferOnRequest` |
| 278 | `canServeHydrangea` (wire key pinned `"canServeCarbon"`, `:407`; v2 alias `:408`; dual-emit `:508–510`) |
| 283 | `canMarkSessionDone` |
| 291 | `canRouteIntelligence` |
| 299 | `canStartChatDirect` |
| 311 | `canOpenSealedV2` |
| 321 | `maxDecodableWireDialect: Int` |
| 333 | `canRestoreHydrangeaRetainedRootsV1` |

(30 `Bool`s + `allowAlwaysScopes` + `maxDecodableWireDialect` = 32 encoded keys; confirmed against `fixtures/protocol-abi/v1/host/welcome.json`.)

### Already-Nucleic-specific fields in "generic" DTOs

**`WireProject`** (`Sources/NucleicProtocol/Sync/Dashboard.swift:69–128`) — three of them:
- `:77` `isNucleicControlled: Bool`, documented at `:75–76` as *"Whether the project is under Nucleic Control. Gates control-only capabilities on the remote — notably Orchestra, which a non-Control project's sessions may not use."*
- `:81` `nvrsionActive: Bool`
- `:84` `sandboxed: Bool`

**`SessionSummary`** (`WireMessages.swift:691–873`) — `auto` (`:755`), `autoShip` (`:756`), `shipBranch` (`:757`), plus `queuedMessage` (`:731`), `queuedMessages: [QueuedMessage]` (`:735`), `routedLevel`/`routedPurpose` (`:751–752`), `disposition` (`:698`), `revertEpoch` (`:707`), `movedTo`/`arrivedFrom` (`:772`/`:776`). Explicit `CodingKeys` `:827–836`, hand `init(from:)` `:838–872`, **synthesized `encode`** (so nil optionals are omitted).

**The effort sentinel is documented explicitly** at `Dashboard.swift:252–253`, inside `StartChatRequest.intelligence: Int?` (`:255`): *"Orchestra rides the existing `effort` sentinel (with `intelligence` at Max), so it needs no field of its own."* Confirmed on the other side by `ModelCatalog`'s `orchestraSentinel` / `orchestraRequiresControlNote` keys in `fixtures/protocol-abi/v1/host/welcome.json`.

So Nucleic-specific vocabulary is *already* on the twinned wire — it just isn't isolated. It's interleaved with generic fields inside SDK-owned structs.

---

# 3. SDK DELEGATE SEAMS

**Every seam is itself twinned.** `Sources/NucleicCore/Node/**` ↔ `hydrangea/Sources/HydrangeaNode/**` is a 36-file mapping with *no* `monorepo_ignored` (`check.py:545–551`), and `Sources/NucleicCore/Sync/**` ↔ `hydrangea/Sources/HydrangeaMesh/**` is a 24-file mapping whose only app-side exclusions are `CredentialProvider`, `RemoteIntelligence`, `RunnerCredentialVault`, `RunnerPoolClient`, `DiscoveryDomainSetting` (`check.py:489–498`). `SyncHostBridge.swift`, `ConnectionHandler.swift` and `PeerClient.swift` are all twinned (the first two with only import-line `PINNED_FILE_DIFFERENCES`, `check.py:773–782`).

### Host side (app → SDK)

`SyncHostBridge` — `Sources/NucleicCore/Sync/SyncHostBridge.swift:19` (twin: `hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift`). A flat, ~60-requirement `Sendable` protocol of concrete DTO-typed methods. Representative signatures:

```swift
public protocol SyncHostBridge: Sendable {
    var hostInfo: HostInfo { get async }
    var capabilities: WireCapabilities { get async }
    var hostKind: PeerKind { get async }
    var modelCatalog: WireModelCatalog { get async }
    var intelligenceCatalog: WireIntelligenceCatalog { get async }
    var releaseChannel: ReleaseChannel? { get async }
    func sessionSummaries() async -> [WireSessionSummary]
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot?
    func dashboardSnapshot() async -> DashboardSnapshot
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws
    …
}
```
(`SyncHostBridge.swift:19–24`, `:38`, `:65–66`, `:88–90`.) Note it already carries Nucleic-flavoured verbs (`setSessionAutoShip`, `setSessionShipBranch`, `markSessionDoneRemote`) — **the SDK protocol names Nucleic concepts today**.

The node-facing surface, split into two scopes (`hydrangea/Sources/HydrangeaNode/HydrangeaHostDelegate.swift`):

```swift
public protocol HydrangeaHostObservationDelegate: Sendable {   // :71
    func hostSnapshot() async -> HydrangeaHostSnapshot
    func sessionSummaries() async -> [WireSessionSummary]
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot?
    func dashboardSnapshot() async -> DashboardSnapshot
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff?
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch?
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent>
}

public protocol HydrangeaHostControlDelegate: Sendable {       // :105
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws
    func startChat(_ request: StartChatRequest) async throws
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws
    …
}

public protocol HydrangeaHostDelegate:                          // :211
    HydrangeaHostObservationDelegate, HydrangeaHostControlDelegate {}
```

`HydrangeaDispatchDelegate` — `hydrangea/Sources/HydrangeaNode/HydrangeaDispatchDelegate.swift:6`:
```swift
public protocol HydrangeaDispatchDelegate: Sendable {
    func runDispatchedChat(_ request: StartChatRequest, requestID: String) async -> WireChatStarted
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated
    func presenceCard() async -> RunnerPresence
    var dispatchStore: any MeshDispatchPersisting { get }
    func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate]
    func didRebalanceSession(_ id: SessionID, to hostID: String, ackPending: Bool) async
}
```

`HydrangeaCredentialDelegate` — `…/HydrangeaCredentialDelegate.swift:70`; `HydrangeaIntelligenceExecutor` — `:119`; `HydrangeaDurabilityDataSource` — `HydrangeaDurabilityDataSource.swift:37`; `HydrangeaTransferPayloadDelegate` — `hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPayloadDelegate.swift:4`.

They are bundled in `HydrangeaNode.Delegates` (`HydrangeaNodeConfiguration.swift:140–196`):
```swift
struct Delegates: Sendable {
    public var hostObservation: any HydrangeaHostObservationDelegate
    public var hostControl: (any HydrangeaHostControlDelegate)?
    public var durability: any HydrangeaDurabilityDataSource
    public var credentials: (any HydrangeaCredentialDelegate)?
    public var intelligence: (any HydrangeaIntelligenceExecutor)?
    public var transferPayloads: (any HydrangeaTransferPayloadDelegate)?
    public var dispatch: (any HydrangeaDispatchDelegate)?
}
```

**`HydrangeaNodeServerDependencies` is not an app seam** — it is `internal`: `hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift:138` (`struct HydrangeaNodeServerDependencies: Sendable`, no `public`), used only by the node's own `init` (`HydrangeaNode.swift:50`, `:147`).

### Client side — yes, a counterpart exists

`HydrangeaNode.Event` (`hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift:23–41`), a **closed, `Codable`** enum, is the app's inbound stream. `:33` is `case peersChanged(HydrangeaPeerSnapshot)`.

The app consumes it in `Sources/NucleicCore/AppStore+HydrangeaNode.swift:181–239` (`case .peersChanged(let peers): await foldHydrangeaPeerSnapshot(peers)` at `:215–216`), and the fold is at `AppStore+HydrangeaNode.swift:419–428`:
```swift
func foldHydrangeaPeerSnapshot(_ snapshot: HydrangeaPeerSnapshot) async {
    let peers = snapshot.peers.map(PeerClient.PeerPresence.init)
    recordMeshPeerChanges(from: meshPeers, to: peers)
    meshPeers = peers
    …
}
```
landing in `AppStore.meshPeers` (`Sources/NucleicCore/AppStore.swift:1968`).

**But both ends of that fold are SDK-owned fixed structs:**
- `HydrangeaPeerSnapshot` — `hydrangea/Sources/HydrangeaNode/HydrangeaNodeClient.swift:67–89`: `generationID`, `sequence`, `peers`, explicit `CodingKeys` `:78`, hand `init(from:)` `:80–87`.
- `MeshPeer` — `HydrangeaNodeClient.swift:7–62`: 14 `let` fields, no dictionary, no extension slot.
- `PeerClient.PeerPresence` — `Sources/NucleicCore/Sync/PeerClient.swift:211–252` — twinned, likewise fixed.

### Could an app-defined facet be threaded through without Hydrangea knowing its schema?

**Not today, through any of these seams.** Every argument and result is a concrete DTO from the twinned protocol module; the delegate bundle has no free-form slot; `HydrangeaNode.Event` is closed and `Codable`; `MeshPeer` and `PeerPresence` are fixed. Adding a facet means editing SDK source.

**But the pattern already exists twice in this codebase**, which is what makes the answer "not today, and it would be a small change":

1. **Opaque blob on the wire**: `TransferBackendPayloadDescriptor.metadata: Data` (`TransferMessages.swift:123`) rides `TransferOffer.backendPayloadItems` (`:321`) with `decodeIfPresent`-style tolerance at `:354`, and `TransferItemKind` (`:22–46`) is an open raw-string struct. Hydrangea moves these bytes without parsing them; the app owns the schema on both ends.
2. **Generic carriage by value-shape**: `MeshGraph` in `hydrangea/Sources/HydrangeaContinuity/MeshGraph.swift:6`, `:194` accepts `[MeshGraphPeer]`/`[MeshGraphDevice]` — plain `Codable` values — and the app-only adapter `Sources/NucleicCore/AppStore+MeshGraph.swift:6–30` does the projection from `meshPeers` + `pairedDevices`. Hydrangea owns the algorithm; Nucleic owns the mapping.

---

# 4. iOS MODULE SHARING

`ios/NucleicRemote/NucleicRemote.xcodeproj/project.pbxproj` links **exactly two** SwiftPM products, via a local package reference to the repo root (`project.pbxproj:505–510`, `XCLocalSwiftPackageReference "../.."`):

- `NucleicProtocol` — `project.pbxproj:10, 96, 157, 513–515`
- `NucleicTailnet` — `project.pbxproj:12, 97, 158, 517–519`

Import census across `ios/NucleicRemote/**/*.swift`: `NucleicProtocol` ×50, `NucleicTailnet` ×3 (`Models/HostConnection.swift:4`, `Models/RemoteStore.swift:5`, `Views/SettingsView.swift:4`). **Zero** occurrences of `NucleicCore`, `HydrangeaNode`, `HydrangeaMesh`, `HydrangeaProtocol` or `HydrangeaCore`.

`NucleicTailnet` depends only on `NucleicProtocol` (+ the optional TailscaleKit xcframework) — `Package.swift:474–476`.

### Targets shared by both Mac and iOS

Three, not one:
1. **`NucleicProtocol`** — `Package.swift:428–459`; the package's `platforms:` includes `.iOS("18.1")` precisely for it (`Package.swift:563–577`).
2. **`NucleicTailnet`** — `Package.swift:474–476`.
3. **`NucleicRemoteProjection`** — `Package.swift:108–138`. Unusual and directly relevant: its `path:` is `ios/NucleicRemote/NucleicRemote/Views/Transcript`, i.e. **the iOS app's own source directory compiled as a SwiftPM library** with an explicit `sources:` allowlist (`TranscriptProjection.swift`, `IncrementalTranscriptProjection.swift`, `TranscriptProjectionABI.swift`, `TranscriptDisplayRows.swift`, `ToolPresentation.swift`) and a 10-file `exclude:` list of SwiftUI cards. Its dependency is `["NucleicProtocol"]` only. It is *also* twinned into `hydrangea/Sources/HydrangeaRemoteProjection` (`check.py:570–592`) — the ten excludes must stay identical between `Package.swift` and the convergence manifest.

### Where a `NucleicProjection` module would sit

- **`Package.swift`**: as a plain `.target(name: "NucleicProjection", dependencies: ["NucleicProtocol"])` in `crossPlatformTargets` (alongside `NucleicTailnet`, `Package.swift:474`), plus a `.library(name: "NucleicProjection", targets: ["NucleicProjection"])` in `coreProducts` next to `Package.swift:295–299`. It **must not** be in `darwinOnlyTargets` (`Package.swift:141+`) or it won't build for iOS, and it must not appear in `check.py`'s `PROTOCOL_FILES`-style manifests — a new *unmapped* top-level source root is fine because the convergence gate only scans the 17 declared roots.
- **iOS project**: one more `productRef` in the existing `XCLocalSwiftPackageReference "../.."` — a three-line pbxproj edit mirroring `project.pbxproj:12/97/158/517`.
- **Allowed dependencies**: `NucleicProtocol` only (and Foundation). It cannot depend on `NucleicCore` (macOS-only: containerization, GRDB, `Package.swift:496–542`) and must not depend on any `Hydrangea*` target — that would be the layering inversion the whole exercise avoids. `NucleicCore` and the Mac app would then depend on `NucleicProjection`, not the reverse.

The `NucleicRemoteProjection` precedent is the exact template: a pure Foundation + `NucleicProtocol` model target compiled by SwiftPM for host testing *and* by the Xcode app target.

---

# 5. THE PHONE PROFILE

**It exists in code, is enforced, and is tested — but has zero production call sites, and iOS does not link `HydrangeaNode` at all.**

- Declaration: `hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift:72–79`:
  ```swift
  /// The participation profile for this node. Profile deliberately governs dispatch only;
  /// every other optional delegate keeps its existing fail-closed behavior.
  enum Profile: String, Codable, Sendable, CaseIterable { case full, phone, headless }
  ```
  Carried on `Configuration.profile` (`:90`), defaulted `.full` (`:99`), with a back-compat decode at `:129` (`decodeIfPresent(Profile.self) ?? .full`).
- Enforcement, and the *only* thing profile does: `HydrangeaNode.swift:137–139` — `if configuration.profile == .full, delegates.dispatch == nil { throw .dispatchDelegateRequired(profile:) }` (twin at `Sources/NucleicCore/Node/HydrangeaNode.swift:137`).
- Tests: `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeProfileTests.swift:12–25` and its monorepo twin `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeProfileTests.swift:11–24` construct `.phone` and assert it does **not** require a dispatch delegate.
- **No production call site.** A repo-wide grep for `profile: .`/`Profile.phone` across `Sources/`, `ios/`, `hydrangea/Sources` finds only test fixtures (all `.headless`) plus the enforcement check. The Mac's own construction — `Sources/NucleicCore/AppStore+HydrangeaNode.swift:79–85` — **omits `profile:` entirely**, taking the `.full` default.
- **iOS speaks the protocol only.** Per §4, `ios/NucleicRemote` links `NucleicProtocol` + `NucleicTailnet` and imports no Hydrangea module. It runs its own hand-rolled `HostConnection`/`RemoteStore` client.
- The design doc agrees this is unbuilt: `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md:1249–1255` (§5.11) — *"The work is auditing `HydrangeaMesh` for Darwin-mobile conditionals … and shipping the package into the iOS app in place of its hand-rolled client copies"* — and `:2256` lists it as roadmap item 12.

The complementary half is already built, though: `Delegates` explicitly supports the phone shape via `init(hostObservation:hostControl:…)` with `hostControl: nil` (`HydrangeaNodeConfiguration.swift:136–138`, `:178–196`), so an observation-only phone node is constructible today.

---

# 6. ABI FIXTURE IMPACT

The corpus: `fixtures/protocol-abi/{v1,v2}/{client,host}` — `client/` 132 files (66 pairs), `host/` 104 files (52 pairs), i.e. **472 files total**, per `fixtures/protocol-abi/README.md:3–6`. `hydrangea/fixtures/protocol-abi/` is a second, independent corpus driven by the twinned `hydrangea/Tests/HydrangeaProtocolTests/ProtocolABIFixtureTests.swift`.

Determinism comes from the pinned coder decisions in `ProtocolJSON.swift:16–33` — `.sortedKeys` + `.withoutEscapingSlashes`, `.deferredToDate`, `.base64` for `Data` — documented there as *"Sorted keys make the encoding deterministic, which is what lets `fixtures/protocol-abi/` be compared byte-for-byte."*

Two tests gate it (`Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift`):
- `corpusCoversEveryKnownMessageKind` (`:24–51`) — derives expected counts by **text-parsing `MessageEnvelope.swift` itself** (`messageEnumCaseCounts()`, `:133–156`), asserting `client.count == sourceCounts.client` and `host.count + 1 == sourceCounts.host` (the `+1` is `.unknown`, `:32–34`).
- `checkedInVectorsMatchTheCodecs` (`:53–62`) — parameterized over `HydrangeaWireDialect.allCases`; asserts the directory listing equals the expected filename set (`:102`), then byte-compares JSON and CBOR-hex and round-trip-decodes (`:120–123`).

### (a) A new **optional** field on an existing DTO — **byte-stable, no regeneration**

…provided two conditions hold, both of which are already the house style:
- the DTO's `encode` omits `nil` (synthesized `Codable` uses `encodeIfPresent`; `SessionSummary` has explicit `CodingKeys` at `WireMessages.swift:827–836` but **no custom `encode`**, so this holds), and
- the representative fixture value leaves it `nil` (`ProtocolABIFixtureTests.swift:169–178` constructs `summary` with named arguments; a new optional simply isn't passed).

There are two explicit precedents where omission was engineered *for this reason*: `SessionSnapshot` at `WireMessages.swift:951–952` — `// Omit an empty set so the common no-summaries snapshot stays byte-for-byte as before.` — and `StartChatRequest` at `Dashboard.swift:325–327`, omitting empty `attachments` *"so a plain chat stays byte-identical to the pre-attachment wire form."*

**Counter-case:** a new **non-optional** field, or one encoded unconditionally, rewrites every fixture containing that DTO. `WireCapabilities.encode` (`WireMessages.swift:481–518`) emits all 32 keys unconditionally — you can see every `false` bit in `fixtures/protocol-abi/v1/host/welcome.json`. **So a new capability bit always forces regeneration of `welcome.json`/`.cbor.hex` in both dialects on both sides — 8 files.**

### (b) A new `HostMsg`/`ClientMsg` case — **compile error, then test failure; existing fixtures untouched**

The chain is documented at `ProtocolJSON.swift:82–91`: *"adding a case to `ClientMsg` or `HostMsg` without naming it here is a compile error, and `ProtocolABITests` then requires that name to appear in the golden corpus with a fixture."* Concretely:
1. `ProtocolJSON.tag(of:)` (`:93–173` client, `:175–245` host) fails to compile.
2. `corpusCoversEveryKnownMessageKind` fails on the source-derived count (`ProtocolABIFixtureTests.swift:31–34`).
3. `checkedInVectorsMatchTheCodecs`'s directory-set assertion (`:102`) fails until **4 new files** land (`v1`+`v2` × `.json`+`.cbor.hex`) — **8 counting the Hydrangea twin corpus**.

Every *pre-existing* fixture stays byte-identical. Regeneration is opt-in via `NUCLEIC_UPDATE_PROTOCOL_ABI=1` (`ProtocolABIFixtureTests.swift:80–100`), and `fixtures/protocol-abi/README.md:25–26` warns: *"Review the fixture diff as an ABI change. Do not update it merely to make a failing test pass."*

### (c) An opaque extension map — **byte-stable iff optional-and-omitted-when-empty**

- `var ext: [String: JSONValue]?` on a DTO, `nil` in the representative values, encoded with `encodeIfPresent` → **the entire frozen v1 corpus is unchanged.** `JSONValue`'s canonical form already sorts keys (`JSONValue.swift:120–125`), matching `ProtocolJSON`'s `.sortedKeys`, so it is deterministic when non-empty too.
- A **non-optional** `[String: JSONValue]` defaulting to `[:]`, encoded unconditionally, adds `"ext":{}` to every affected fixture → **full regeneration.**
- Adding it as a **new message case** carrying the map → case (b): 8 new files, no existing drift.

Net: **(a) and (c) are free if additive-and-omitted; (b) costs 8 fixture files but no drift; a new capability bit is the one change that always rewrites frozen bytes.**

---

# ASSESSMENT

## What already works, unmodified

Three mechanisms in this codebase would carry Nucleic-specific projection vocabulary today, with Hydrangea remaining schema-blind:

**1. `JSONValue` as the payload type, on a Nucleic-owned facet.** It is already on the wire, already lenient by design (`JSONValue.swift:3–5`), already deterministic under `.sortedKeys`, and already round-trips through both codecs. Hydrangea carries it as bytes; Nucleic decodes it into its own facet structs.

**2. The `TransferBackendPayloadDescriptor.metadata: Data` pattern** (`TransferMessages.swift:123`) — the SDK already moves an app-defined opaque blob it never parses, paired with the open raw-string `TransferItemKind` (`:22–46`) so unknown kinds survive. This is precisely "Hydrangea provides carriage, Nucleic defines the schema," shipped and tested.

**3. The `MeshGraph` value-shaped-carriage pattern** (`hydrangea/Sources/HydrangeaContinuity/MeshGraph.swift:6`, `:194` + `Sources/NucleicCore/AppStore+MeshGraph.swift:6–30`) — SDK owns the algorithm over plain `Codable` values, app owns the projection.

**4. `PullRequestHandoff.swift`/`PullRequestReview.swift`** (`check.py:390–397`) are the *governance* precedent: Nucleic-only types living in the shared protocol module with a reviewed manifest exclusion, specifically so the iOS remote can render them. A `NucleicProjection` target following the `NucleicRemoteProjection` template (`Package.swift:108–138`) is the same move, one layer up.

## What blocks it right now

Everything in the *envelope* is closed and twinned. `ClientMsg`/`HostMsg` (`MessageEnvelope.swift:6`, `:268`), `EnvelopeKey` (`:469`), `SyncClient.Event` (`SyncClient.swift:14`), `WireCapabilities` (`WireMessages.swift:149`), `SyncHostBridge` (`SyncHostBridge.swift:19`), `HydrangeaHostDelegate` (`HydrangeaHostDelegate.swift:211`), `MeshPeer`/`HydrangeaPeerSnapshot` (`HydrangeaNodeClient.swift:7`, `:67`), `PeerPresence` (`PeerClient.swift:211`). Add a Nucleic verb and it lands in `hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift` byte-for-byte — which is the thing you're trying to avoid.

The `.unknown(String)` fallback does **not** help: it drops the payload on decode (`MessageEnvelope.swift:1198–1199`) and is discarded in the client loop (`SyncClient.swift:438`). And unknown *keys* are dropped everywhere, because every DTO hand-writes `init(from:)` against explicit `CodingKeys`.

Meanwhile Nucleic vocabulary is already leaking into the SDK — `WireProject.isNucleicControlled`/`nvrsionActive` (`Dashboard.swift:77`/`:81`), `SessionSummary.auto`/`autoShip`/`shipBranch` (`WireMessages.swift:755–757`), `SyncHostBridge.setSessionAutoShip` (`SyncHostBridge.swift:89`), `ModelCatalog.orchestraSentinel`. So the design goal in §1 of the SDK doc is *already* being violated field-by-field. An extension point isn't a new compromise; it's the fix for one in flight.

## Minimum Hydrangea would need to add

Ranked by cost, cheapest first. **Option A is what I'd recommend.**

**A. One opaque facet field on the three projection DTOs.** Add `public let appFacets: [String: JSONValue]?` (default `nil`, `decodeIfPresent`, `encodeIfPresent`) to `SessionSummary`, `WireProject`, and `MeshPeer`/`PeerPresence`. Hydrangea's contract is one sentence: *carry it, compare it, never interpret it.*
- **Wire cost: zero.** Per Q6(a)/(c), a nil-and-omitted optional leaves the entire frozen v1 corpus byte-identical, exactly as `SessionSnapshot.toolSummaries` (`WireMessages.swift:951–952`) and `StartChatRequest.attachments` (`Dashboard.swift:325–327`) already do.
- **Capability cost: one bit** — and this one bit *does* force regenerating `welcome.json`+`.cbor.hex` in both dialects on both sides (8 files). Reviewable in one diff. You could also skip it: an absent map is self-describing, so the field is safely ignorable without negotiation.
- **Twin cost:** ~5 files edited in Hydrangea, all additive, no new concepts. Hydrangea never learns the words "Orchestra", "nvrsion", or "autoship" — it learns "there is a dictionary here that belongs to the adopter."
- Nucleic then owns everything else in `NucleicProjection`: the facet structs, the encode/decode, and the fold — depending on `NucleicProtocol` only, linked by the Mac app, the iOS app, and (via `NucleicProtocolC`) Windows.

**B. If Nucleic-only *verbs* are genuinely required** (your ~12 owner verbs, if they can't be modelled as facet writes): one generic envelope pair — `ClientMsg.appRequest(namespace: String, body: JSONValue)` / `HostMsg.appEvent(namespace: String, body: JSONValue)` — plus one `canRouteAppMessages` capability bit and one optional `HydrangeaAppMessageDelegate` on `HydrangeaNode.Delegates`. Cost: 2 new cases → 16 new fixture files (8 per corpus, per Q6(b)), no drift in existing bytes; ~7 twinned files; and Hydrangea's routing switch (`ConnectionHandler.swift:476`) gains exactly one branch that forwards a namespaced blob it never opens. This is strictly better than the status quo, where each of the 12 verbs is a full case in the SDK's closed enums.

**C. Do nothing structural.** Keep widening `SessionSummary`/`WireProject` field by field. Cheapest per change, and it is what has been happening — but each addition is a permanent Nucleic word in a generic SDK, and the fields are already interleaved past the point where a future adopter could tell which half is theirs.

**Bottom line:** the projection data can live entirely in a Nucleic-owned module on both ends. Hydrangea's minimal addition is *one nullable opaque map on three DTOs* (plus, optionally, one generic namespaced message pair for verbs). Both the opaque-blob and value-shaped-carriage patterns are already shipping in this repo, the byte-stability rules make the additive path free against the frozen v1 corpus, and the `PullRequestHandoff` exclusion plus the `NucleicRemoteProjection` target give you the governance and packaging templates without inventing anything new.
