# Hydrangea project materialization — slice 3 implementation contract

This is the binding implementation contract for slice 3, the first user-visible Mac-to-Mac vertical slice. Slices 1 and 2 are frozen at commits `ac7c0075` and `b70393f6b`. This slice makes an eligible Mac capture its exact Hydrangea project state, rank another Mac as an applied holder, materializer, or URL cloner, materialize the repository under the destination control root, and start the dispatched chat in an isolated worktree that reproduces the origin checkout's dirty state.

Line numbers below were re-verified in the shared worktree on 2026-09-12. Declaration and function names are the ownership boundaries if a sibling edit shifts a line. Every file mapped by `tools/hydrangea-convergence/check.py` must change with its standalone twin in the same worker; AppStore, NucleicApp, and GRDB are monorepo-only. No capability may advertise this feature until the final worker closes the gate.

The core invariant remains: project-scoped `history` and nil-session `worktreeSnapshot` are independent writer lanes. A dispatch uses the exact two heads named by one origin writer's `HydrangeaMaterializationPin`; it never chooses a cross-writer “newest” head, never orders by time, and never treats mirrored ciphertext as proof that Git objects were applied.

## 1. Frozen inputs, decisions, and literals

### 1.1 Slice-1 and slice-2 inputs

All declarations and behavior frozen by `SCRATCH-slice1-spec.md` and `SCRATCH-slice2-spec.md` are inputs, not reopening points. In particular:

- writer heads are keyed by `HydrangeaStoredHeadKey`, writer epochs are durable, nil key generation normalizes to generation 1, and new project-content consumers use `strictWriterHeads`;
- `HydrangeaPinnedHead`, `HydrangeaPinnedBranch`, and `HydrangeaMaterializationPin` are unchanged at `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:126-192` and `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift:126-192`;
- `HydrangeaService.captureProjectForDispatch(_:)` remains the only dispatch barrier and returns the exact pin. Its error surface remains `HydrangeaProjectCaptureError`, including `fenceUnavailable`, `projectContentPolicyExcluded`, and `defaultBranchMissing` (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:67-105,1435-1547` and the standalone twin);
- `HydrangeaProjectContentPolicy` remains default-local-only; slice 3 must not enable project capture for ordinary cloned projects;
- `HydrangeaRestore.applyProjectHistory` and `redirtyExistingWorktree` retain their validation contracts (`Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:363-419,421-482` and the standalone twin);
- `HydrangeaSyncCoordinator.prepareRestoreWithActivity` may stage heads without publishing them, and `executeBackfill` commits staged heads only after the whole requested closure verifies (`Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1326-1365,1452-1577` and the standalone twin);
- the one node-owned `HydrangeaProjectMutationFence` and the fixed project-before-session lock order remain mandatory for capture, materialization, transfer, and integration; and
- the deferred slice-1 rule, “do not proxy a writer-bearing lock release through a legacy authority,” is closed in this slice, as specified in §2.8.

The frozen legacy strings remain byte-for-byte unchanged:

```text
worktreeSnapshot
history
nativeTranscript
lock
gitPack
jsonlSegment
lockEvent
nucleic.runner.presence.v1
nucleic.carbon.projectKey
nucleic.hydrangea.projectKey
refs/nucleic/carbon/
refs/nucleic/hydrangea/
canServeCarbon
canServeHydrangea
covalenceOriginDeviceID
carbonOriginDeviceID
ownerDeviceID
keyGeneration
canReadHydrangeaWriterHeads
writer-epochs.json
full
selfContainedDelta
root-checkout
history-branch-index.json
```

The frozen manifest hashes remain:

```text
full    3caf4bf01a7eb0bcf3cd0335d007eb45e56a07d766982fef6d33063015f0cc13
minimal aab326c8532a010dd46c769c043971a5ebb94dcbe8076cd923b02b1298dafe71
gen-7   779a454271eae348527218d36e78516675e6b3edc1128d4f6e419d21cc788805
```

The canonical codec and pin are `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:118-148` and `Tests/NucleicHydrangeaTests/HydrangeaManifestTests.swift:94-108`, with identical standalone seams. Slice 3 must not regenerate either ABI corpus or change these hashes.

### 1.2 Slice-3 literals

Slice 3 introduces and freezes these semantic strings:

```text
materialized
held
materialized
cloned
capturing
materializing
cloning
starting
waiting
canMaterializeProjects
```

`"materialized"` is both a holding reason and an acquisition value; those are separate enums with the same frozen raw value. The placeholder phases are exactly `"capturing"`, `"materializing"`, `"cloning"`, `"starting"`, and `"waiting"`. Do not add synonyms such as `preparing`, `copying`, or `queued` to the wire/persisted/UI model.

The acquisition journal phase strings (first six) and held-pin state strings (last three) are also frozen:

```text
staging
objectsVerified
destinationReserved
renamed
registered
failed
unknown
complete
incomplete
```

The new hidden-ref prefix is `refs/nucleic/materialized/`. The unavailable-reason identifiers are `noFreeHost`, `noDurableProjectState`, `noDecryptingHost`, `unenrolledWithoutClone`, and `projectContentPolicyExcluded`. Generation-1 custody retains the exact filename `<UUID>.key` and Keychain account `<UUID>`; generation `n > 1` uses `<UUID>.g<n>.key` and Keychain account `<UUID>#<n>`. No other spelling is allowed.

### 1.3 Host writer-head capability decision

There is **no second host capability named** `canReadHydrangeaWriterHeads`. That spelling remains the true-only `WireClientCapabilities` bit already decoded and emitted at `Sources/NucleicProtocol/Sync/PeerTypes.swift:382-397,436-470,496-497` and its protocol twin. Slice 3 reuses the new host `WireCapabilities.canMaterializeProjects` bit as the host's receive-direction promise that it understands writer-discriminated heads and can complete project materialization. This is the design B.4 choice: one host bit, not two nearly equivalent host bits.

## 2. Frozen additive DTO and codec declarations

All declarations in this section land in Worker 1 and form the interface freeze for every later worker. Optional/default values are compatibility behavior, not convenience.

### 2.1 Acquisition, key-generation, and applied-pin vocabulary

Add these declarations to `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift` after the slice-2 pin types and before fetch/reply payloads (`:126-192,252-278`), and identically to `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift`:

```swift
public enum HydrangeaProjectAcquisition: String, Sendable, Codable, Equatable {
    case held
    case materialized
    case cloned
}

public struct HydrangeaDecryptableProjectKey: Sendable, Codable, Equatable, Hashable {
    public let projectUUID: UUID
    public let generation: UInt64

    public init(projectUUID: UUID, generation: UInt64) {
        self.projectUUID = projectUUID
        self.generation = generation
    }

    private enum CodingKeys: String, CodingKey { case projectUUID, generation }
}

public struct HydrangeaAppliedProjectPin: Sendable, Codable, Equatable {
    /// Destination-local project ID whose common Git object database was verified.
    public let projectID: ProjectID
    public let sourceProjectUUID: UUID
    public let writerDeviceID: String
    public let historyManifestID: String
    public let rootCheckoutManifestID: String

    public init(
        projectID: ProjectID, sourceProjectUUID: UUID, writerDeviceID: String,
        historyManifestID: String, rootCheckoutManifestID: String
    ) {
        self.projectID = projectID
        self.sourceProjectUUID = sourceProjectUUID
        self.writerDeviceID = writerDeviceID
        self.historyManifestID = historyManifestID
        self.rootCheckoutManifestID = rootCheckoutManifestID
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, sourceProjectUUID, writerDeviceID
        case historyManifestID, rootCheckoutManifestID
    }
}
```

`generation` must be normalized before construction, so it is never zero and generation 1 is represented as `1`, not nil. Arrays of key generations are sorted by uppercase UUID string and then generation. Applied pins are sorted by `projectID.rawValue`, `writerDeviceID`, history manifest ID, then root manifest ID. A proof is only valid when both pinned heads use this writer and source UUID; the accompanying heads carry owner generation, sequence, and key generation.

Extend `HydrangeaHeadsReply` at `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:269-278` and its twin exactly as follows:

```swift
public struct HydrangeaHeadsReply: Sendable, Codable, Equatable {
    public let requestID: String
    public let heads: [HydrangeaHead]
    public let appliedProjectPins: [HydrangeaAppliedProjectPin]

    public init(
        requestID: String, heads: [HydrangeaHead],
        appliedProjectPins: [HydrangeaAppliedProjectPin] = []
    ) {
        self.requestID = requestID
        self.heads = heads
        self.appliedProjectPins = appliedProjectPins
    }

    private enum CodingKeys: String, CodingKey { case requestID, heads, appliedProjectPins }
}
```

Its decoder uses `decodeIfPresent(...) ?? []`. Its explicit encoder always encodes `requestID` and `heads`, and encodes `appliedProjectPins` only when nonempty. The old two-field construction must encode exactly as before.

### 2.2 Credential-stripped project descriptor

Extend `ProjectDescriptor` at `Sources/NucleicProtocol/Sync/TransferMessages.swift:252-282` and its twin with this final optional property and final initializer argument:

```swift
public struct ProjectDescriptor: Sendable, Codable, Equatable {
    public let projectID: ProjectID
    public let name: String
    public let rootCommitSHA: String?
    public let normalizedRemote: String?
    public let defaultBranch: String
    /// A usable origin URL with password, token, URL user-info, query, and fragment removed.
    public let cloneURL: String?

    public init(
        projectID: ProjectID, name: String, rootCommitSHA: String?,
        normalizedRemote: String?, defaultBranch: String, cloneURL: String? = nil
    ) {
        self.projectID = projectID
        self.name = name
        self.rootCommitSHA = rootCommitSHA
        self.normalizedRemote = normalizedRemote
        self.defaultBranch = defaultBranch
        self.cloneURL = cloneURL
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, name, rootCommitSHA, normalizedRemote, defaultBranch, cloneURL
    }
}
```

The explicit decoder defaults `cloneURL` to nil. The explicit encoder writes all five legacy keys exactly as synthesized encoding does today and uses `encodeIfPresent` for `cloneURL`. `AppStore.projectDescriptors()` is the presence producer seam (`Sources/NucleicCore/AppStore.swift:22833-22852`): it may populate `cloneURL` only after stripping embedded credentials. Its cache and synchronous `descriptor(for:)` fallback are at `Sources/NucleicCore/AppStore.swift:2426-2433`; the fallback leaves `cloneURL` nil, and add/remove/change-remote invalidation must prevent a stale URL from becoming routing authority. Also populate the already-optional encrypted-manifest `HydrangeaManifest.ProjectRef.cloneURL` from the same sanitized probe in `HydrangeaService.projectRef` (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:375-385` and twin). `ProjectDescriptor.matches` at `Sources/NucleicProtocol/Sync/TransferMessages.swift:275-281` remains for legacy transfer but is forbidden for materialization identity authority.

Add one shared pure identity decision beside the descriptor so the protocol scorer and AppStore receiver cannot drift:

```swift
public enum HydrangeaMaterializationIdentityMatch: Sendable, Equatable {
    case match
    case noMatch
    case conflict
}

public extension ProjectDescriptor {
    func materializationIdentityMatch(
        _ other: ProjectDescriptor
    ) -> HydrangeaMaterializationIdentityMatch
}
```

Same ID plus any present/present root or remote disagreement is .conflict; same ID with no disagreement is .match. For different IDs, at least one present identity fact must agree and no present fact may disagree to return .match. A root match paired with two disagreeing remotes, or a remote match paired with two disagreeing roots, is .conflict; unrelated facts are .noMatch. The pinned scorer and receiver both use this function. The legacy matches OR-rule is unchanged for transfer and pinless compatibility dispatch.

### 2.3 Create-project materialization source and outcome

Add beside `WireCreateProjectRequest` at `Sources/NucleicProtocol/Sync/RunnerMessages.swift:110-174` and its twin:

```swift
public struct WireHydrangeaMaterializeSource: Sendable, Codable, Equatable {
    public let project: ProjectDescriptor
    public let pin: HydrangeaMaterializationPin
    /// Credential-stripped URL for explicit degraded clone fallback.
    public let fallbackCloneURL: String?
    /// Stable for every retry of this acquisition on this host.
    public let acquisitionRequestID: String
    /// Ordered origin-first source device IDs; duplicates are removed by the sender.
    public let sourceCandidates: [String]

    public init(
        project: ProjectDescriptor, pin: HydrangeaMaterializationPin,
        fallbackCloneURL: String? = nil, acquisitionRequestID: String,
        sourceCandidates: [String]
    ) {
        self.project = project
        self.pin = pin
        self.fallbackCloneURL = fallbackCloneURL
        self.acquisitionRequestID = acquisitionRequestID
        self.sourceCandidates = sourceCandidates
    }

    private enum CodingKeys: String, CodingKey {
        case project, pin, fallbackCloneURL, acquisitionRequestID, sourceCandidates
    }
}
```

Extend the existing request without changing its first four parameters:

```swift
public struct WireCreateProjectRequest: Sendable, Codable, Equatable {
    public let gitURL: String
    public let branch: String?
    public let name: String?
    public let requestID: String?
    public let materialize: WireHydrangeaMaterializeSource?

    public init(
        gitURL: String, branch: String? = nil, name: String? = nil,
        requestID: String? = nil,
        materialize: WireHydrangeaMaterializeSource? = nil
    ) {
        self.gitURL = gitURL
        self.branch = branch
        self.name = name
        self.requestID = requestID
        self.materialize = materialize
    }

    private enum CodingKeys: String, CodingKey {
        case gitURL, branch, name, requestID, materialize
    }
}
```

The source decoder uses `decodeIfPresent` for `fallbackCloneURL`; its encoder omits nil. The request decoder uses `decodeIfPresent` for `materialize`; synthesized/explicit encoding must omit it when nil. A plain clone has a nonempty `gitURL` and `materialize == nil`. A materialization request has `gitURL == ""`, nonnil `materialize`, nonnil `requestID`, and `requestID == materialize.acquisitionRequestID`. Neither form, both forms, a mismatch, or a nil materialization request ID is a terminal validation error before any mutation. Both descriptor `cloneURL` and source `fallbackCloneURL` are credential-stripped; the latter is the authoritative fallback for this request and, when both are present, must equal the former.

Extend the response:

```swift
public struct WireProjectCreated: Sendable, Codable, Equatable {
    public let requestID: String?
    public let projectID: ProjectID?
    public let name: String?
    public let error: String?
    public let acquisition: HydrangeaProjectAcquisition?

    public init(
        requestID: String?, projectID: ProjectID? = nil, name: String? = nil,
        error: String? = nil, acquisition: HydrangeaProjectAcquisition? = nil
    ) {
        self.requestID = requestID
        self.projectID = projectID
        self.name = name
        self.error = error
        self.acquisition = acquisition
    }

    private enum CodingKeys: String, CodingKey {
        case requestID, projectID, name, error, acquisition
    }
}
```

Decode and encode `acquisition` with `decodeIfPresent`/`encodeIfPresent`. Old clone callers may still receive nil from an old peer; new successful slice-3 receivers return `.materialized` or `.cloned`. The holder tier does not send create-project and lands as `.held` after acknowledged start validates its applied marker.

### 2.4 Prepared start

Append this property to `StartChatRequest` at `Sources/NucleicProtocol/Sync/Dashboard.swift:228-316` and its twin:

```swift
    /// Exact origin checkout to use for an applied-holder/materialized start.
    public let materializedCheckout: HydrangeaMaterializationPin?
```

Append this final initializer parameter and assignment:

```swift
        startOnRequestingDevice: Bool = false,
        materializedCheckout: HydrangeaMaterializationPin? = nil

        self.materializedCheckout = materializedCheckout
```

The full `CodingKeys` remains exactly:

```swift
private enum CodingKeys: String, CodingKey {
    case projectID, message, model, effort, baseBranch, useWorktree, auto, attachments
    case requestID, intelligence, ship, worktreeMode, sshOverCloudflared
    case startOnRequestingDevice, materializedCheckout
    case hydrangeaOriginDeviceID = "covalenceOriginDeviceID"
    case legacyHydrangeaOriginDeviceID = "carbonOriginDeviceID"
}
```

Decode with `decodeIfPresent`. Encode with `encodeIfPresent` after the existing fields. Do not alter dual emission of the frozen `covalenceOriginDeviceID`/`carbonOriginDeviceID` keys (`Sources/NucleicProtocol/Sync/Dashboard.swift:318-376`). Legacy starts remain byte-identical.

### 2.5 Runner presence

Extend `RunnerPresence` at `Sources/NucleicProtocol/Sync/MeshCastChannels.swift:305-364` and its twin:

```swift
    public let canMaterializeProjects: Bool
    public let decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey]
```

Add final defaulted initializer parameters after `updatedAt`:

```swift
        updatedAt: Date,
        canMaterializeProjects: Bool = false,
        decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey] = []
```

The complete keys are:

```swift
private enum CodingKeys: String, CodingKey {
    case hostName, kind, canRunAgents, acceptsMeshDispatch, activeSessionCount
    case maxConcurrent, backends, projects, canCreateProjects, updatedAt
    case canMaterializeProjects, decryptableProjectKeyGenerations
}
```

The current custom decoder (`:345-363`) remains lenient and adds false/empty defaults. Replace the synthesized encoder with an explicit encoder that writes every legacy field in the same order and with the same optional behavior as before: encode the required legacy values, `encodeIfPresent(maxConcurrent)`, then backends, projects, `canCreateProjects`, and `updatedAt`. It encodes `canMaterializeProjects` only when true and `decryptableProjectKeyGenerations` only when nonempty. Before encoding, the generation list must already be normalized, de-duplicated, and sorted. Default presence JSON must be exactly the currently pinned JSON.

The list is evidence of successful `HydrangeaKeyCustody.key(for:generation:)`, never inference from pairing, an offered credential, a non-missing head, or an escrow row. On Macs, node/app presence refresh may probe custody for generation pairs named by locally or mesh-visible project heads/pins; successful iCloud recovery republishes presence and requests a parked-dispatch drain. A failed read advertises nothing and never calls `ensureKey`. This key-recovery redrain is Mac custody behavior, not slice-4 runner-key landing.

### 2.6 Host capabilities

Add to `WireCapabilities` at `Sources/NucleicProtocol/Sync/WireMessages.swift:173-302,383-586` and its twin:

```swift
    public let canMaterializeProjects: Bool
```

Append `canMaterializeProjects: Bool = false` to the initializer, assign it, and append this exact CodingKey:

```swift
    case canMaterializeProjects
```

The custom decoder uses `decodeIfPresent(Bool.self, forKey: .canMaterializeProjects) ?? false`. The custom encoder at `Sources/NucleicProtocol/Sync/WireMessages.swift:558-586` continues writing every preexisting Bool exactly as today but writes this new Bool only as:

```swift
if canMaterializeProjects {
    try c.encode(true, forKey: .canMaterializeProjects)
}
```

Thread the property through the positional overlay in `HydrangeaServerBridgeAdapter.replacingNodeCapabilities` (`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:555-637`). Never accidentally reset it while replacing node-owned capabilities.

### 2.7 Dispatch record and landing

Extend the persisted/request-fallback `HydrangeaDispatchCandidate` at `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:4-23` and its standalone twin:

```swift
public let welcomeCanMaterializeProjects: Bool
public let projectionHostIsReady: Bool
public let heldPinnedState: MeshDispatchScorer.HeldPinnedState

private enum CodingKeys: String, CodingKey {
    case hostID, presence, live, canAcknowledgeDispatch
    case welcomeCanMaterializeProjects, projectionHostIsReady, heldPinnedState
}
```

Append initializer defaults `welcomeCanMaterializeProjects: Bool = false`, `projectionHostIsReady: Bool = true`, and `heldPinnedState: MeshDispatchScorer.HeldPinnedState = .unknown`. Its explicit decoder uses those defaults. Its encoder omits false welcome capability, omits true readiness, and omits `.unknown`, reproducing legacy JSON exactly. Production snapshots pass every value explicitly; old parked/context rows are re-derived before ranking and cannot use the compatibility defaults as fresh authority.

Extend `HydrangeaChatDispatch` at `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:43-91` and its standalone twin with:

```swift
    public let projectUUID: UUID?
    public let headBranch: String?
    public let materializationPin: HydrangeaMaterializationPin?
    public let hasDurableHeads: Bool
```

Append final defaulted initializer parameters in that order and assign them. Its explicit keys are frozen as:

```swift
private enum CodingKeys: String, CodingKey {
    case projectID, projectName, project, cloneURL, cloneBranch, message
    case model, effort, auto, reveal, sshOverCloudflared, context
    case projectUUID, headBranch, materializationPin, hasDurableHeads
}
```

The explicit decoder defaults the new optionals to nil and `hasDurableHeads` to false. The explicit encoder reproduces the old synthesized form for all old fields, uses `encodeIfPresent` for the three new optionals, and emits `hasDurableHeads` only when true. New captures require `hasDurableHeads == (materializationPin != nil)`, `projectUUID == materializationPin.projectUUID`, and `headBranch == materializationPin.headBranch`; the optional shape exists only so old parked rows decode.

Extend `HydrangeaDispatchLanding` at `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:93-113` and its twin with:

```swift
    public let acquisition: HydrangeaProjectAcquisition?

    private enum CodingKeys: String, CodingKey {
        case hostID, sessionID, projectID, cloned, isCloudRunner, acquisition
    }
```

Append `acquisition: HydrangeaProjectAcquisition? = nil` to its initializer. Add explicit CodingKeys for all old fields plus `acquisition`, decode it if present, and encode it if present. **Retain and continue encoding `cloned: Bool`.** Every new landing sets acquisition nonnil and sets `cloned == (acquisition == .cloned)`; an old landing remains byte-identical and interprets `acquisition == nil` through `cloned` only.

### 2.8 Close the writer-head proxy gate

`PeerClient.hydrangeaLockRelease` currently checks only remote `canServeHydrangea` (`Sources/NucleicCore/Sync/PeerClient.swift:911-930`). Keep that check. Additionally, if `release.requiredHeads` contains any writer-bearing project-content head (`ownerDeviceID != nil` for nil-session `history` or nil-session `worktreeSnapshot`), require the remote host's `WireCapabilities.canMaterializeProjects == true`. Otherwise fail locally without sending. Legacy single-lane releases still require only `canServeHydrangea`.

This is deliberately the host bit, not the existing client bit: `PeerClient` is deciding whether the **host receiving the proxied release** understands the writer lanes. Pin missing/default capability tests beside the existing hello capability tests and `PeerClient` gate tests. The hello client continues true-only emission of `canReadHydrangeaWriterHeads` at `Sources/NucleicCore/Sync/PeerClient.swift:180-210`.

## 3. One scorer for cockpit, dispatch, and rebalance

The scorer seam is `Sources/NucleicProtocol/Sync/MeshDispatch.swift:14-160` and its protocol twin. Replace the clone Boolean as the primary decision with these exact declarations:

```swift
public enum MeshDispatchScorer {
    public enum HeldPinnedState: String, Sendable, Codable, Equatable {
        case unknown
        case complete
        case incomplete
    }

    public enum Mode: Sendable, Equatable {
        case dispatch
        case holderOnly
    }

    public enum Acquisition: Sendable, Equatable {
        case holder(projectID: ProjectID)
        case materialize(existingProjectID: ProjectID?)
        case clone
    }

    public struct Candidate: Sendable, Equatable {
        public let hostID: String
        public let presence: RunnerPresence
        public let live: Bool
        public let canAcknowledgeDispatch: Bool
        public let canReceiveSessionTransfer: Bool
        /// The Welcome/host capability, distinct from the presence policy bit.
        public let welcomeCanMaterializeProjects: Bool
        public let projectionHostIsReady: Bool
        public let heldPinnedState: HeldPinnedState

        public init(
            hostID: String, presence: RunnerPresence, live: Bool,
            canAcknowledgeDispatch: Bool, canReceiveSessionTransfer: Bool = false,
            welcomeCanMaterializeProjects: Bool = false,
            projectionHostIsReady: Bool = true,
            heldPinnedState: HeldPinnedState = .unknown
        ) {
            self.hostID = hostID
            self.presence = presence
            self.live = live
            self.canAcknowledgeDispatch = canAcknowledgeDispatch
            self.canReceiveSessionTransfer = canReceiveSessionTransfer
            self.welcomeCanMaterializeProjects = welcomeCanMaterializeProjects
            self.projectionHostIsReady = projectionHostIsReady
            self.heldPinnedState = heldPinnedState
        }
    }

    public struct Pick: Sendable, Equatable {
        public let hostID: String
        public let acquisition: Acquisition
        public let activeSessionCount: Int

        public init(
            hostID: String, acquisition: Acquisition, activeSessionCount: Int
        ) {
            self.hostID = hostID
            self.acquisition = acquisition
            self.activeSessionCount = activeSessionCount
        }
    }

    public static func rank(
        candidates: [Candidate], project: ProjectDescriptor, backend: BackendID?,
        excluding: Set<String> = [], cloneURL: String? = nil,
        pin: HydrangeaMaterializationPin? = nil,
        mode: Mode = .dispatch
    ) -> [Pick]
}
```

Compatibility helpers such as `Pick.mustClone` may remain as computed properties, but no caller may route from them. `Acquisition` is authoritative.

### 3.1 Eligibility common to all tiers

A candidate is eligible only if it is not in `excluding` (which always contains the origin), is live, can acknowledge dispatch, can own sessions, can run agents, accepts mesh dispatch, supports the requested backend when its backend list is nonempty, is below `maxConcurrent`, and has `projectionHostIsReady == true`. `projectionHostIsReady` moves into the node candidate snapshot; it must no longer be an AppStore-only prefilter (`Sources/NucleicCore/AppStore.swift:22854-22870`; missing today from `Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:80-94`).

The node snapshots peer liveness/capability, folded presence, projection readiness, and applied-pin probe state once per ranking pass. `AppStore.meshDispatchOutlook` (`Sources/NucleicCore/AppStore.swift:22873-22903`) calls `rank` with the identical field values, project descriptor, backend, credential-stripped clone URL, pin, exclusions, and `.dispatch` mode used by `HydrangeaNodeDispatch.attemptDispatch` (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:247-270`). A shared pure candidate builder owns the join; neither caller adds a private prefilter or post-rank reorder.

### 3.2 Strict tier order

Rank in these tiers, exhausting one tier before considering the next. Within a tier preserve the current comparator at `Sources/NucleicProtocol/Sync/MeshDispatch.swift:105-120`: load ratio uses `activeSessionCount / (maxConcurrent ?? 8)`; loads within 0.1 prefer a Mac over a cloud runner; remaining ties use lower load then lexicographic host ID.

1. **Holder.** With a nonnil pin, the candidate has a strictly matched local descriptor, `heldPinnedState == .complete` for that exact pin, and advertises every exact normalized key-generation pair the pin needs. With a nil pin on an unchanged legacy/policy-excluded dispatch, the existing descriptor match remains a holder and no applied proof is required. Its acquisition is `.holder(projectID: destinationLocalID)`. `unknown` is never optimistic eligibility for a pinned holder.
2. **Materializer.** A pin exists; both `presence.canMaterializeProjects` and `welcomeCanMaterializeProjects` are true; presence contains the exact normalized `(pin.projectUUID, history.keyGeneration)` and `(pin.projectUUID, rootCheckout.keyGeneration)` pairs; and any matched existing descriptor passed strict identity without an applied proof. Its acquisition is `.materialize(existingProjectID: match?.projectID)`.
3. **Clone.** `mode == .dispatch`, the candidate advertises `canCreateProjects`, and `cloneURL` is nonempty. Its acquisition is `.clone`.

If the history and root heads use the same generation, one advertised pair satisfies both; otherwise both are required. A nil pin disables only the materializer tier and preserves the pre-slice-3 descriptor-holder/clone behavior. The materialization origin path never invokes that compatibility branch after a failed capture: an enrolled local-only project with no completed pin parks/reports `noDurableProjectState` before ranking rather than silently degrading.

`HydrangeaNodeRebalance` must call this scorer with `.holderOnly` (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodeRebalance.swift:165-167`). That mode disables both materialize and clone regardless of advertised capability. Session rebalance remains a move among already prepared holders.

### 3.3 Bounded applied-pin probing

Candidate construction first uses the last folded proof. It marks `complete` only when the reply claims both exact writer-lane manifest IDs and positions, contains the matching applied proof, and presence proves custody for every normalized generation; an explicit mismatch/missing element is `incomplete`. If no proof has been seen for an otherwise plausible descriptor, it marks `unknown`, sends one targeted `HydrangeaHeadsFetch`, and waits only within the existing bounded candidate-snapshot deadline (maximum 3 seconds for the whole pass, never 3 seconds per peer). Replies update the node cache and the next/current pass. Timeout remains `unknown`, so the host may become a materializer but never a holder. Scoring itself remains synchronous and pure.

## 4. Origin-side dispatch state machine

The origin seams are `AppStore.dispatchChatToMesh`, `nodeDispatchChatToMesh`, and `hydrangeaChatDispatch` (`Sources/NucleicCore/AppStore.swift:23258-23354`), the node attempt/drain (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:151-215,247-331`), and the pending card (`Sources/NucleicCore/Cast/HydrangeaSessionMirror.swift:47-81`, with its standalone continuity twin).

### 4.1 Capture before placement

`nodeDispatchChatToMesh` performs this ordered barrier:

1. Reject archived/inactive and ephemeral projects. A project excluded by `projectContentPolicy` cannot publish a materialization claim: if it has a legacy holder/clone route, keep the pre-slice-3 pinless dispatch path; otherwise report `projectContentPolicyExcluded`/`unenrolledWithoutClone`. Never call capture for that compatibility path.
2. Open or update the `PendingHydrangeaDispatch` card immediately with phase `"capturing"`; the card exists for every dispatch, not only durable parking.
3. Build the `HydrangeaService.ProjectInput` from the authoritative `AppStore.projectInputs` seam (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:527-529`) and call `captureProjectForDispatch` under the slice-2 mutation fence.
4. On success, refresh the descriptor and construct `HydrangeaChatDispatch` with the exact `materializationPin`, `pin.projectUUID`, `pin.headBranch`, `hasDurableHeads == true`, and a credential-stripped clone URL. On a typed capture ineligibility, present its specific error; do not manufacture a partial pin.
5. Hand the captured request to the node. The parked payload persists the pin, but the pin is not immortal authority.

Every unassigned parked-drain attempt resolves the current active project through the dispatch delegate and reruns the same capture barrier before any new ranking. It replaces the captured in-memory pin only after the new capture succeeds. A removed/archived/policy-excluded project becomes an explicit terminal parked failure. A busy/mutating project stays parked in `"capturing"` and retries; it never routes with a stale pin. An already assigned ambiguous side effect first reconciles its exact persisted request with its sticky host and does not rank; after that host returns an explicit terminal failure and clears assignment, the next ranking pass reruns capture. `drainParkedDispatches` at `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:175-215` therefore cannot call `attemptDispatch` directly on only the old minimal record.

### 4.2 Acquisition IDs and attempts

For each `(dispatchIntentID, hostID, acquisition mode, pin digest)` derive one deterministic acquisition request ID. It is not a random UUID created inside a retry loop. A different pin or a clone fallback gets a different ID; repeated transport attempts for the same side effect reuse the same ID.

Extend `MeshDispatchRecord` at `Sources/NucleicCore/Cast/MeshDispatchQueue.swift:7-30` and its standalone twin with final optional assignment fields:

```swift
public let assignedHostID: String?
public let assignedCreateRequest: WireCreateProjectRequest?
public let assignedStartRequest: StartChatRequest?
public let assignedAcquisition: HydrangeaProjectAcquisition?
public let assignedIsCloudRunner: Bool?
```

Append same-named nil-defaulted initializer parameters and CodingKeys. Absence decodes to nil and nil encodes by omission, preserving old parked-record JSON. Before sending any create/start side effect, atomically replace the same durable record ID through `MeshDispatchPersisting.enqueueMeshDispatch` with the exact host and request. Create ambiguity is represented by nonnil create request and nil start request; after create success, persist its acquisition plus the fully formed start request before sending start. Holder starts persist `.held` plus the start directly. A sticky drain sends only these saved requests and never reconstructs one from mutable project state. Explicit terminal failure clears the assignment before a fresh capture/rank; success removes the record.

`attemptDispatch` walks the scorer's strict tier order:

- `.holder`: do not create or clone. Move the card to `"starting"` and send the materialized start; the destination resolves the applied-pin record, commits/refreshes binding and tenancy, and starts.
- `.materialize`: move the card to `"materializing"`; send `WireCreateProjectRequest(gitURL: "", branch: pin.headBranch, name: project.name, requestID: acquisitionID, materialize: source)`. `sourceCandidates` is origin first, then direct holders, relay holders, then other known holders. The RPC budget is 900 seconds, matching the existing large clone budget at `Sources/NucleicCore/Git/ProjectCloner.swift:83-86`. A timeout retries once with the same request ID and same host.
- `.clone`: move the card to `"cloning"`; send the existing plain create request with a nonempty credential-stripped URL and the deterministic clone-mode acquisition ID. A successful new receiver reports `.cloned`; an old receiver's nil acquisition is interpreted as cloned only for this plain-clone arm.

After successful held/materialized acquisition, send `StartChatRequest.materializedCheckout = pin`. The request's `projectID` is the destination-local ID from `.holder(projectID:)` or `WireProjectCreated.projectID`; after clone it is the clone response's local ID and `materializedCheckout` is nil. The start request has one stable dispatch request ID, a 300-second first budget, and one 30-second retry with the same ID. Move the card to `"starting"` while either call is in flight.

An explicit correlated terminal error may exclude that host and resume scoring. A disconnect, cancellation after send, or timeout is **ambiguous**, not terminal. After the second acquisition timeout, persist the chosen host/acquisition ID and move the card to `"waiting"`; do not rerank until that same host returns a terminal journal result. Apply the same sticky-host rule to an ambiguous acknowledged start, because the session may exist. Reconnect queries/retries the same durable receipt. This replaces the current unconditional exclude-on-error behavior at `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:271-331`.

The final landing always contains destination local session ID, origin project ID for AppStore attribution, and acquisition. The destination-local project ID is create/start plumbing only. `HydrangeaDispatchLanding.cloned` remains the compatibility projection required by §2.7.

### 4.3 Cloud runners in slice 3

Managed/cloud runners remain clone-only. Provisioning may cause an immediate ranking pass, but a runner with no slice-4 project keys cannot satisfy materializer eligibility. The current post-join drain at `Sources/NucleicCore/AppStore.swift:23384-23400` may therefore rank it only in tier 3. Slice 4 adds key landing and the second presence/redrain trigger; slice 3 must not claim that keys land on runners.

## 5. Receiving-side materialization

### 5.1 Authenticated routing and delegate boundary

The current create-project handler has the authenticated device ID but drops it (`Sources/NucleicCore/Sync/ConnectionHandler.swift:867-879`). Add this bridge overload at the existing `SyncHostBridge` create seam (`Sources/NucleicCore/Sync/SyncHostBridge.swift:346-353,567-569`):

```swift
func createProject(
    _ request: WireCreateProjectRequest,
    from sourceDeviceID: String
) async throws -> WireProjectCreated
```

Its protocol default forwards to legacy `createProject(_:)`, preserving embedders. `ConnectionHandler` calls the authenticated overload. `HydrangeaServerBridgeAdapter.createProject` (`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:427-429`) routes `materialize != nil` to the node dispatch delegate and `materialize == nil` to existing host control. Ordinary URL clone remains `HydrangeaHostControlDelegate.createProject` (`Sources/NucleicCore/Node/HydrangeaHostDelegate.swift:176-178`; adapter bridge `:841-843`).

Replace only the reserved method at `Sources/NucleicCore/Node/HydrangeaDispatchDelegate.swift:13-17` and its standalone twin with:

```swift
func materializeProject(
    _ request: WireCreateProjectRequest,
    from sourceDeviceID: String
) async throws -> WireProjectCreated
```

The AppStore conformance lives at `Sources/NucleicCore/AppStore+HydrangeaNode.swift:351-385`. It requires nonempty authenticated `sourceDeviceID`; the payload cannot override it. A materialize request sent through the plain host-control path or a plain clone sent through the node delegate is a test failure.

Do the same for acknowledged starts: add an authenticated overload beside `SyncHostBridge.startChatAcknowledged` (`Sources/NucleicCore/Sync/SyncHostBridge.swift:376-381`):

```swift
func startChatAcknowledged(
    _ request: StartChatRequest,
    requestID: String,
    from sourceDeviceID: String
) async -> WireChatStarted
```

Its default forwards to the legacy two-argument method. `ConnectionHandler` supplies its authenticated `deviceID`; `HydrangeaServerBridgeAdapter` passes it through the node dispatch ingress at `Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:440-445`. Extend `HydrangeaDispatchDelegate.runDispatchedChat` (`Sources/NucleicCore/Node/HydrangeaDispatchDelegate.swift:6-11`) with `sourceDeviceID: String`, and make the AppStore conformance pass that exact value to durable receipt reservation. For a materialized start, require `request.hydrangeaOriginDeviceID == sourceDeviceID`; never key idempotency from the self-asserted payload alone.

### 5.2 Durable public records and persistence API

Put `HydrangeaAcquisitionJournalPhase` in a new paired Core file, `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterialization.swift` and `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterialization.swift`, so the engine and monorepo journal share one enum. Put `HydrangeaMaterializedNamespaceBinding` beside the monorepo metadata-store vocabulary (`Sources/NucleicCore/Persistence/SessionMetadataStore.swift:77-118`):

```swift
public enum HydrangeaAcquisitionJournalPhase: String, Sendable, Codable, Equatable {
    case staging
    case objectsVerified
    case destinationReserved
    case renamed
    case registered
    case failed
}

public struct HydrangeaMaterializedNamespaceBinding: Sendable, Codable, Equatable {
    public let localProjectID: ProjectID
    public let sourceProjectUUID: UUID
    public let sourceDeviceID: String
    public let createdAt: Date

    public init(
        localProjectID: ProjectID, sourceProjectUUID: UUID,
        sourceDeviceID: String, createdAt: Date
    ) {
        self.localProjectID = localProjectID
        self.sourceProjectUUID = sourceProjectUUID
        self.sourceDeviceID = sourceDeviceID
        self.createdAt = createdAt
    }
}
```

The journal key is `(sourceDeviceID, acquisitionRequestID)`. Its immutable payload digest covers the authenticated source ID, origin project ID, derived project UUID, root commit, normalized remote, default branch, exact pin, and acquisition mode. A retry with the same key and a different digest is a terminal conflict before fetch, Git, filesystem, project-cache, binding, or presence mutation.

The start-receipt key is `(sourceDeviceID, dispatchIntentID)` and similarly stores an immutable request digest, optional terminal session ID, optional terminal error, and timestamps. A reserved row with neither result means the receiver must reconcile/retry the same side effect; it is not permission to create another session.

Register GRDB migrations after v47 at `Sources/NucleicCore/Persistence/GRDBMetadataStore.swift:453-474` for:

- `hydrangea_materialized_namespace_binding`, primary key `(local_project_id, source_project_uuid, source_device_id)`, with exactly the four model fields above and a foreign key to `project(id)` where supported;
- `hydrangea_project_acquisition`, primary key `(source_device_id, acquisition_request_id)`, containing payload digest, frozen phase, staging/final paths, local/origin IDs, source UUID, serialized verified pin, optional terminal acquisition/error, and timestamps;
- `hydrangea_applied_project_pin`, keyed by `(local_project_id, source_project_uuid, source_device_id, history_manifest_id, root_manifest_id)`, containing the canonical pin, common-object-database path identity, promised commit/tree object IDs, and verification timestamp; and
- `hydrangea_dispatch_start_receipt`, primary key `(source_device_id, dispatch_intent_id)`, containing payload digest, optional session ID, optional terminal error, and timestamps.

Extend `SessionMetadataStore` and every fake/default with named transaction APIs; the concrete GRDB implementation owns SQL. The interface must expose: load/reserve/advance/finish acquisition; load/reserve/finish start receipt; list/upsert/delete namespace bindings; list/upsert/delete applied pins; and this project insertion primitive:

```swift
func insertProjectIfAbsent(_ project: Project) async throws -> Bool
```

`insertProjectIfAbsent` performs SQL `INSERT`, returns false on an existing ID, and never updates any existing column. Materialized registration must never call `saveProject`, whose current implementation upserts (`Sources/NucleicCore/Persistence/GRDBMetadataStore.swift:477-495`). The compare, project insert, binding insert, applied-marker insert, and journal `registered` transition occur in one GRDB transaction after filesystem promotion.

### 5.3 Identity authority

The origin project UUID must equal the slice-1/2 derivation from the origin `ProjectID` (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:541-544`). Validate that before touching local state. The strict repository identity triple is `(origin ProjectID, rootCommitSHA, normalizedRemote)` plus that derived UUID assertion.

Materialization matching rules are:

- a local row with the same `ProjectID` is accepted only when every identity fact present on both sides agrees; any root-commit or normalized-remote disagreement is a same-ID/different-triple terminal conflict;
- if both normalized remotes are present and disagree, fail closed even when root commits match;
- a different-ID local row may be the same repository only when at least one comparable root/remote fact agrees and no fact present on both sides disagrees;
- a request with neither usable identity fact may create only its exact origin ID in a nonexisting destination; it may not adopt a different local row; and
- revalidate repository identity after staging/fetch and before registration/recovery.

Do not call broad `ProjectDescriptor.matches` (`Sources/NucleicProtocol/Sync/TransferMessages.swift:275-281`). `AppStore.resolveTransferProject` remains transfer-only and unchanged (`Sources/NucleicCore/AppStore.swift:21014-21043`); materialization must not reuse it. Same-ID conflicts are rejected before object fetch, ref update, worktree mutation, project cache mutation, presence publication, or holding-ledger change.

### 5.4 Destination, staging, and journal recovery

If a strict match exists, retain its local ID/settings and use its `rootPath`; persist `HydrangeaMaterializedNamespaceBinding` for the origin namespace. Otherwise allocate beneath `~/.nucleic/control/<sanitized-slug>` through `ProjectCloner.controlBase`/`uniqueDestination` (`Sources/NucleicCore/Git/ProjectCloner.swift:21-25,53-63`). Create a deterministic hidden staging directory in the final destination's parent filesystem, keyed by a safe digest of `(sourceDeviceID, acquisitionRequestID)`. It must not be discoverable as a project.

Hold the destination project's slice-2 mutation-fence writer lease across existing-repository object/ref application and across new-repository promotion/registration. For a new project, key the lease by the derived origin project UUID before the Project row exists. If session state is also touched, acquire project then session in the frozen order. A retry may reenter only through journal reconciliation, never around the fence.

For a new repo run exactly `git init -b <validated-default-branch>`. Never call `ProjectCloner.initRepo`, which creates an unrelated seed commit (`Sources/NucleicCore/Git/ProjectCloner.swift:104-138`). If `ProjectDescriptor.cloneURL` exists, configure it as `origin` without fetching. Existing repositories receive immutable objects and refs only; never rewrite their main working files.

Journal transitions are monotonic:

1. `staging`: identity/pin/digest validated, deterministic staging path recorded, provisional tenancy active.
2. `objectsVerified`: exact closures are local, indexed, and all promised Git objects verify.
3. `destinationReserved`: final path and project ID passed a fresh collision check and are recorded.
4. `renamed`: same-volume no-replace rename promoted staging to final path.
5. `registered`: compare-and-insert/project binding/applied marker committed; retries return its stored success.
6. `failed`: explicit terminal error stored; retries return it without side effects.

Boot recovery runs from the project-load startup sequence before dispatch acceptance or presence advertises materialization (`Sources/NucleicCore/AppStore.swift:4071-4115`). For `staging` or `objectsVerified`, it may resume from verified artifacts or delete only the journal-owned staging directory and retry. For `destinationReserved`, it inspects both exact paths: staging-only retries the no-replace rename; final-only is the crash window after rename and advances only after full identity/object verification; both or neither fail closed. For `renamed`, it completes compare-and-insert/binding/applied-marker registration after revalidation. `registered` and `failed` return their stored terminal result. A final path that appeared independently or changed identity is never deleted or overwritten. Once promotion may have happened, cancellation never deletes the destination. Orphan binding/journal discrepancies fail closed and retain tenancy until repaired.

### 5.5 Exact closure acquisition and key recovery

The paired Core file introduced in §5.2 also freezes the project-shaped engine boundary. AppStore owns strict local-row matching, journal transactions, final-path reservation/promotion, and GRDB registration; the engine owns repository initialization, exact backfill, object application/verification, and the ref transaction at the supplied existing-repo or staging path:

```swift
public struct HydrangeaProjectMaterializationRequest: Sendable, Equatable {
    public let sourceDeviceID: String
    public let acquisitionRequestID: String
    public let project: ProjectDescriptor
    public let pin: HydrangeaMaterializationPin
    public let destinationProjectID: ProjectID
    public let repositoryPath: String
    public let repositoryAlreadyExists: Bool
    public let sourceCandidates: [String]

    public init(
        sourceDeviceID: String, acquisitionRequestID: String,
        project: ProjectDescriptor, pin: HydrangeaMaterializationPin,
        destinationProjectID: ProjectID, repositoryPath: String,
        repositoryAlreadyExists: Bool, sourceCandidates: [String]
    ) {
        self.sourceDeviceID = sourceDeviceID
        self.acquisitionRequestID = acquisitionRequestID
        self.project = project
        self.pin = pin
        self.destinationProjectID = destinationProjectID
        self.repositoryPath = repositoryPath
        self.repositoryAlreadyExists = repositoryAlreadyExists
        self.sourceCandidates = sourceCandidates
    }
}

public struct HydrangeaMaterializedProject: Sendable, Equatable {
    public let projectID: ProjectID
    public let verifiedRepositoryPath: String
    public let commonGitDirectory: String
    public let appliedPin: HydrangeaAppliedProjectPin

    public init(
        projectID: ProjectID, verifiedRepositoryPath: String,
        commonGitDirectory: String, appliedPin: HydrangeaAppliedProjectPin
    ) {
        self.projectID = projectID
        self.verifiedRepositoryPath = verifiedRepositoryPath
        self.commonGitDirectory = commonGitDirectory
        self.appliedPin = appliedPin
    }
}

public func materializeProject(
    _ request: HydrangeaProjectMaterializationRequest,
    progress: (@Sendable (HydrangeaAcquisitionJournalPhase) async -> Void)? = nil
) async throws -> HydrangeaMaterializedProject
```

This is `HydrangeaService.materializeProject`, alongside the service's existing reconciliation/acquisition responsibilities (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:1864-1955,2223-2345` and standalone twin). `progress` is local orchestration only; it never creates a wire message. It may report only the frozen journal phases, and AppStore remains authority for committing the phase transition.

Add this API to `HydrangeaSyncCoordinator` beside `prepareRestoreWithActivity` (`Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1326-1365,1452-1577`) and identically to the standalone twin:

```swift
public func prepareProjectMaterialization(
    pin: HydrangeaMaterializationPin,
    candidates: [String]
) async throws -> HydrangeaStagedHeads
```

It runs under one project activity lease and requests exactly `pin.history` and `pin.rootCheckout`, including writer, owner generation, sequence, manifest ID, and normalized key generation. It must not call generic “current” selection. It fetches and verifies complete closures into `HydrangeaStagedHeads`, then commits both exact heads only after both closures verify. Failure advances neither head.

Candidate ordering is origin first, direct exact-head holders, relay exact-head holders, then other holders. Generalize the current candidate ranking at `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1831-1846`; do not reorder across those groups by time. `needsDirectLink` is candidate-local: attempt the direct upgrade for that candidate, then continue to another exact holder/relay instead of failing the whole request. The actual backfill remains bounded/streaming through `executeBackfill` (`:1452-1577`).

Make custody generation-aware at `Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:14-115` and its twin:

```swift
public func key(
    for uuid: UUID, generation: UInt64
) -> HydrangeaCrypto.ProjectKey?
```

Keep `key(for:)` as the exact generation-1 compatibility wrapper. Cache, disk path, escrow failure tracking, and injected escrow/recover closures key by `(UUID, normalized generation)`. `HydrangeaKeyEscrow` adds generation parameters at `Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift:541-637` and its twin; generation 1 uses the frozen service/account unchanged, while later generations use the frozen account spelling from §1.2. Thread the signature through `HydrangeaDurabilityEscrowSeam` and the runtime factory (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:4-37,245-266` and standalone node twin).

Materialization calls `key(for:generation:)` for every pinned generation and fails if any is absent. It **never calls `ensureKey`**. In slice 3, Mac iCloud Keychain escrow is the only recovery mechanism for a missing destination key; Linux runner credential delivery is slice 4.

### 5.6 Apply history and install refs

After exact closure acquisition, call `HydrangeaRestore.applyProjectHistory(pin, repoPath:)` (`Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:363-419`). Then verify every pinned branch tip with `git cat-file -e <tip>^{commit}` and verify the root checkout manifest's `branchTipSHA`, `worktreeTreeSHA`, and optional `indexTreeSHA` as the expected Git object types.

Validate every incoming short branch through `git check-ref-format --branch`; escape hidden-ref path components rather than interpolating input. Use one `git update-ref --stdin` transaction for the default and head branches:

- new repository: create both refs when distinct, then check out the origin head branch cleanly;
- existing repository, missing ref: create it at the pinned tip;
- existing repository, same tip: leave it;
- existing repository, local tip ancestor of pinned tip: fast-forward it in the transaction; and
- existing repository, divergent or source-behind: preserve the local ref and write the incoming tip to `refs/nucleic/materialized/<acquisitionRequestID>/<escaped-branch>`.

Never force an existing branch and never mutate an existing root checkout. The later chat bases from `pin.headTipSHA`, not from whichever visible ref name was preserved. Persist the applied-pin marker only after the ref transaction and live object verification succeed.

### 5.7 Register or bind, then report

For a new destination construct the project with the origin ID through the explicit initializer (`Sources/NucleicCore/Project.swift:1468-1502`). Apply destination-local sandbox and nvrsion defaults exactly as clone registration does (`Sources/NucleicCore/AppStore.swift:5147-5211`); do not copy origin-local settings. Register through `insertProjectIfAbsent`, reread on a losing race, and accept only an exact strict-identity match.

For an existing strict match, retain its local ID, name, root path, sandbox, and nvrsion settings. In both cases commit a namespace binding and `"materialized"` tenancy before reporting success or starting. A no-op retry returns the stored local ID and acquisition. The receiver reports `.materialized` when it had to apply/prepare the pin and `.cloned` only after URL clone fallback.

### 5.8 Terminal failure and clone fallback

On an explicit materialization-path failure, if and only if `materialize.fallbackCloneURL` is nonempty and the host's existing plain-clone policy accepts it, invoke the existing clone path with a distinct deterministic clone acquisition ID. Do this before committing the outer acquisition journal to `failed`; that phase is terminal only after fallback is unavailable or also fails. A partially staged materialization is never reused as a clone destination. Clone success commits the outer journal as `registered` with acquisition `.cloned`, and the origin sends a start with `materializedCheckout == nil`.

If no clone URL exists, clone policy refuses, clone fails, identity conflicts, key generation is unavailable, or physical-space preflight/ENOSPC fails, store and return an explicit terminal error. The origin may then exclude that host and rank another. Cleanup is restricted to the request-owned unregistered staging directory; incoming immutable objects in an existing repository remain, and registered projects/bindings are never deleted by retry cleanup.

## 6. Prepared acknowledged start

The receiving start seams are `ConnectionHandler` (`Sources/NucleicCore/Sync/ConnectionHandler.swift:707-726`), `HydrangeaServerBridgeAdapter` (`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:440-445`), `AppStore.startChatAcknowledged` (`Sources/NucleicCore/AppStore.swift:22072-22127`), and `AppStore.createSession` (`Sources/NucleicCore/AppStore.swift:11863-12005`). The client correlations are `HydrangeaNodeClient.startDispatchedChat` and `createRemoteProject` (`Sources/NucleicCore/Node/HydrangeaNodeClient.swift:248-261,282-295`).

### 6.1 Durable idempotency before side effects

`ConnectionHandler` continues routing nil-request-ID legacy starts to host control exactly as today (`Sources/NucleicCore/Sync/ConnectionHandler.swift:714-718`). A materialized checkout requires a nonnil request ID and authenticated source device ID. Before project resolution, worktree creation, session insertion, or controller start, `startChatAcknowledged` reserves `(sourceDeviceID, requestID)` with the canonical request digest.

- Same key and different digest returns a terminal conflict.
- A completed receipt returns the original `WireChatStarted` without creating or starting anything.
- A reserved incomplete receipt reconciles the recorded worktree/session state and resumes or returns the one side effect; it never allocates a second session.
- A terminal failed receipt returns the same correlated error.

The current in-memory `recentDispatches` cache (`Sources/NucleicCore/AppStore.swift:2007,22072-22127`) may remain only as an optimization over the durable receipt. It is not authority.

### 6.2 Revalidate and prepare

For `materializedCheckout != nil`, require the authenticated source ID to equal `hydrangeaOriginDeviceID`, then resolve the destination-local project by the exact applied marker/binding, not by assuming the origin project ID is local. Refresh/commit the binding and `"materialized"` tenancy before continuing. Revalidate:

- both exact local `HydrangeaStoredHeadKey` values equal the pin positions and manifest IDs;
- the durable applied-pin marker matches the full pin and this project's current common object database; and
- every promised branch commit plus root `branchTipSHA`, worktree tree, and index tree still passes `git cat-file -e` with the expected type.

If shard heads are present but the applied marker is missing/stale, rerun the idempotent existing-repository materialization apply before start. A holder is never trusted only because it mirrored ciphertext.

Add this Core-only carrier beside the AppStore start code:

```swift
struct HydrangeaPreparedCheckout: Sendable, Equatable {
    let pin: HydrangeaMaterializationPin
    let sourceDeviceID: String
    let dispatchIntentID: String
}
```

Append `preparedCheckout: HydrangeaPreparedCheckout? = nil` to `createSession`. When nonnil, `createSession` bypasses destination `baseBranch`, nvrsion trunk selection, the request's `useWorktree` verdict, and any `inheritWorktreeFrom` reuse. It always creates a fresh ordinary isolated non-nvrsion session worktree from the verified `pin.headTipSHA`; a materialized start with nonnil `inheritWorktreeFrom` is rejected rather than inheriting unrelated dirt. This exception must not change the Project's persisted nvrsion preference. The current nvrsion/shared-trunk and `inheritWorktreeFrom` decision seams are `Sources/NucleicCore/AppStore.swift:11904-11932`; the trunk path is `Sources/NucleicCore/Project.swift:1566-1570`.

Extend `GitWorktreeManager.create` at `Sources/NucleicCore/Git/WorktreeManager.swift:301-349` with final `baseSHA: String? = nil`. When present, validate the full object ID and use it as the base while retaining normal unique `nucleic/<slug>` branch allocation and the existing rollback (`:339-346`). Do not resolve it through a mutable branch name.

After worktree creation, call `HydrangeaRestore.redirtyExistingWorktree(projectUUID:manifestID:at:)` with the pinned root manifest (`Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:421-482`). Only after its tip/tree validation and index/worktree replay succeed may AppStore insert/finish the session and start the agent. Any failure uses normal worktree/branch/session rollback and commits a correlated terminal failure receipt. No agent may observe the clean intermediate checkout.

## 7. Applied-holder proof and materialized tenancy

### 7.1 Proof production

`HydrangeaHeadsReply.appliedProjectPins` is populated only from `hydrangea_applied_project_pin` records. Before emitting each entry, resolve its current Project and common object database, compare the stored pin, and live-probe all promised commits/trees with `git cat-file -e`. Drop stale entries from the reply and asynchronously invalidate their record. Never infer proof from local shard heads, a descriptor match, a prior presence card, or journal phase earlier than `registered`.

The head request/reply seam is `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:252-278`; the sync host/client head handlers that already exchange those arrays remain the transport. A destination with a verified applied record may be a holder even when the current request needs no bytes. Before a holder start, §6 refreshes the binding/tenancy and repeats verification.

### 7.2 Holding reason and inventory

Add `case materialized` with raw value `"materialized"` to `HydrangeaHoldingReason` and every exhaustive validation/transition switch (`Sources/NucleicCore/Hydrangea/HydrangeaHoldingLedger.swift:3-11,58-119` and standalone twin). Put it after `.owner`; existing raw values remain unchanged. Only durable Project/binding/provisional-journal tenancy enters this reason; a placement decision cannot synthesize it. Any prior reason may transition to `.materialized` when tenancy commits, and it may leave only after complete inventory proves all tenancy gone, at which point ordinary placement recomputes the reason.

Add this field to `HydrangeaStorageInventorySnapshot` (the planner's `Candidate.inventory`) at `Sources/NucleicCore/Hydrangea/HydrangeaEvictionPlanner.swift:6-42,157-225` and its twin:

```swift
public let tenantedProjectUUIDs: Set<UUID>
```

Append `tenantedProjectUUIDs: Set<UUID> = []` to its initializer and assign it. The default preserves source compatibility for complete legacy inventories, but every production inventory producer must pass the explicitly derived set; only tests/old embedders may rely on empty.

The AppStore inventory producer (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:531-574`) derives it from live Project rows, durable namespace bindings, nonterminal acquisition journals, and registered applied-pin records. Inventory is incomplete if any of those durable reads failed. `HydrangeaEvictionPlanner.evaluate` checks tenancy immediately after complete-inventory validation and before activity/holder decisions (`Sources/NucleicCore/Hydrangea/HydrangeaEvictionPlanner.swift:249-269`). A tenanted UUID is never an eviction candidate, so the check precedes the slice-1 per-writer-lane placement requirements carried by `Candidate.replicaSetsByLane` (`:157-224`).

Reconciliation at `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:1864-1955` and the standalone twin must not overwrite `.materialized` from placement output while tenancy exists. Ledger creation/replication callbacks (`:2223-2284`) union placement with tenancy. `bytesCountedAgainstCap` (`:2193-2205`) excludes `.materialized` exactly as owner-held user work, while total physical bytes remain visible and physical-space preflight remains mandatory. `fetchCopies`/`restoreWorktree` (`:2292-2345`) cannot demote tenancy.

A project UUID remains protected while **either** a live Project row or any binding/applied/journal tenancy exists. Removing a Project explicitly removes its bindings/applied markers only through a deliberate project-delete transaction; an orphan binding fails closed and continues protection. Whole-project eviction additionally retains slice-1 all-writer holder confirmation.

## 8. UI contract

Replace `MeshDispatchOutlook` at `Sources/NucleicCore/AppStore.swift:20456-20471` with the existing holder/cloner cases plus:

```swift
public enum MeshDispatchUnavailableReason: Sendable, Equatable {
    case noFreeHost
    case noDurableProjectState
    case noDecryptingHost
    case unenrolledWithoutClone
    case projectContentPolicyExcluded
}

public enum MeshDispatchOutlook: Sendable, Equatable {
    case unavailable(reason: MeshDispatchUnavailableReason)
    case unattributed
    case holder(hostName: String)
    case materializer(hostName: String)
    case cloner(hostName: String)
}
```

The reason spellings are frozen: `noFreeHost`, `noDurableProjectState`, `noDecryptingHost`, `unenrolledWithoutClone`, and `projectContentPolicyExcluded`. Do not collapse them to one disabled row. `lands` is true for holder/materializer/cloner only.

`AppStore.meshDispatchOutlook` and `meshDispatchCandidates` (`Sources/NucleicCore/AppStore.swift:22854-22903`) use the scorer parity rules in §3. The precedence for no pick is: explicit policy exclusion; inactive/ephemeral/not-enrolled without clone; no completed durable pin; eligible live hosts exist but none advertises the exact key/materialization ability; otherwise no free host.

Use these exact composer strings in the destination menu/help at `Sources/NucleicApp/NewChatComposer.swift:341-425`:

```text
The first run will materialize this project on <host>.
This project has no complete Hydrangea snapshot yet.
No free mesh host can decrypt this project yet.
No host on your mesh is free right now.
```

The ineligible/policy-excluded row must use the existing project-enrollment/policy terminology and never claim a network outage. The send seam at `Sources/NucleicApp/NewChatComposer.swift:1749-1773` opens the pending card before awaiting capture.

Extend `PendingHydrangeaDispatch` at `Sources/NucleicCore/Cast/HydrangeaSessionMirror.swift:47-81` and the standalone twin with these exact declarations:

```swift
public enum HydrangeaDispatchPlaceholderPhase: String, Sendable, Codable, Equatable {
    case capturing
    case materializing
    case cloning
    case starting
    case waiting
}

public var phase: HydrangeaDispatchPlaceholderPhase
public var hostName: String?
```

Append `phase: HydrangeaDispatchPlaceholderPhase = .waiting` and `hostName: String? = nil` to the initializer. `AppStore.openPendingHydrangeaDispatch`, rehydration, and `pendingHydrangeaStatus` (`Sources/NucleicCore/AppStore.swift:23408-23496`) update the same card through capture, acquisition, start, and parking; they do not create a second progress model. This slice adds no granular progress `HostMsg` or new wire envelope.

`PendingHydrangeaDispatch.id` now means the stable dispatch-intent ID allocated before capture. If the attempt parks, `MeshDispatchRecord.id` uses that same value; if it lands immediately, the placeholder is removed by that value. This broadens the current parked-only comment at `Sources/NucleicCore/Cast/HydrangeaSessionMirror.swift:42-49` without changing the field or inventing a second correlation ID.

## 9. Capability gate and readiness

`AppStore.capabilities` is the host Welcome producer (`Sources/NucleicCore/AppStore.swift:20496-20564`); `localRunnerPresence` is the matching cast producer (`Sources/NucleicCore/AppStore.swift:22820-22830`). They must derive one internal predicate and publish the same answer.

The predicate is true only when all of these are live in this build and runtime: slice-1 writer heads and proxy gate; slice-2 self-contained capture/pin/fence/staged heads; generation-aware custody with Darwin escrow; the exact materialization coordinator/apply/ref path; authenticated routing; durable acquisition, binding, applied-pin, and start-receipt stores plus boot recovery; compare-and-insert registration; prepared base-SHA worktree/redirty start; scorer/presence/applied proof; and tenancy-aware reconciliation/cap/eviction. It is also false when the current platform cannot perform the Mac path.

Create one explicit monorepo Core build gate in new `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift`, owned by Worker 6:

```swift
enum HydrangeaProjectMaterializationBuildGate {
    #if os(macOS)
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}
```

During Workers 1–5, the same declaration is present with `isEnabled = false` on every platform. Worker 6 changes it to the conditional form only after the Mac E2E passes; every non-Mac platform remains false. No partial worker may advertise `WireCapabilities.canMaterializeProjects`, `RunnerPresence.canMaterializeProjects`, or decryptable key generations as evidence of usable materialization. The positional capability overlay (`Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:555-637`) and presence publication must preserve the one predicate.

## 10. ABI, DTO pins, and required tests

### 10.1 Protocol ABI

`fixtures/protocol-abi/README.md:3-26` and `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:200-432` define the compatibility rule. Do **not** regenerate `fixtures/protocol-abi/v1` or `v2`. For every additive field above:

- decode the absent field to nil/false/empty;
- encode the default by omission when required by this contract;
- byte-compare every pre-slice-3 representative construction to its existing fixture; and
- add new, separately pinned JSON/CBOR cases for the new shape without replacing legacy bytes.

Specifically cover `ProjectDescriptor.cloneURL`, both create-project forms, all three acquisition strings, `WireProjectCreated.acquisition`, `StartChatRequest.materializedCheckout`, default/nondefault `RunnerPresence`, default/true `WireCapabilities.canMaterializeProjects`, empty/nonempty `HydrangeaHeadsReply.appliedProjectPins`, old/new `HydrangeaChatDispatch`, and old/new `HydrangeaDispatchLanding`. Keep the origin alias keys pinned exactly.

`HydrangeaNodeDTOCodingTests` currently pins dispatch/outcome/scheduler DTOs, `HydrangeaRebalanceCandidate`, and RunnerPresence at `Tests/NucleicHydrangeaTests/Node/HydrangeaNodeDTOCodingTests.swift:569-619`; keep the legacy rebalance and default-presence JSON byte-for-byte identical. Add separate pinned JSON for old and new dispatch/landing/candidate shapes, all acquisition raw values, nondefault presence, and unassigned/assigned `MeshDispatchRecord`. If the shared candidate snapshot makes an additive field reachable from `HydrangeaRebalanceCandidate`, its default must be explicitly omitted rather than changing the legacy pin. Mirror applicable tests to the standalone tree.

### 10.2 Scorer and seam tests

Rewrite `Tests/NucleicProtocolTests/MeshDispatchScorerTests.swift:1-136` and its twin around the three tiers and `.holderOnly`. Required cases: complete holder beats lighter materializer/cloner; materializer beats lighter cloner; `unknown` and `incomplete` are not holders; both host and presence bits are required; exact generation pairs are required; projection-not-ready is rejected identically; clone is pin-independent but needs URL; deterministic load/ID tie; rebalance never materializes/clones.

Update `Tests/NucleicHydrangeaTests/Node/HydrangeaDispatchSeamTests.swift:80-191` and its twin: nil-ID legacy start remains host-control; plain clone remains host-control; materialize routes only to node dispatch; authenticated source IDs reach create/start delegates; a spoofed `hydrangeaOriginDeviceID` is rejected; nil/mismatched materialization IDs are rejected; 900-second acquisition and 300+30-second start use stable IDs; one explicit terminal failure reranks; two ambiguous timeouts persist sticky host and do not call another candidate.

Update `Tests/NucleicCoreTests/AppStoreMeshDispatchOfferTests.swift:152-231`: a no-remote eligible project with a completed pin and an exact-key capable Mac reports `.materializer`; a verified applied holder reports `.holder`; clone-only reports `.cloner`; and each unavailable reason is distinguishable. The preview's first pick must equal the engine's first pick for the same candidate snapshot.

### 10.3 Destination and recovery tests

Add focused Core/GRDB tests for:

- same ID/same identity retry and same ID/different root or two-present-remote disagreement;
- different-ID strict adoption retaining the destination local ID/settings and inserting `HydrangeaMaterializedNamespaceBinding`;
- new project explicit origin ID, control-root unique destination, no seed commit, and compare-and-insert collision;
- existing refs missing/equal/fast-forward/divergent, including the escaped hidden ref and no existing-worktree mutation;
- exact two-lane staged fetch, source/direct/relay ordering, candidate-local `needsDirectLink`, missing generation, and `ensureKey` never called;
- materialize success, allowed clone fallback, absent-URL failure, clone failure, physical-space refusal, and cleanup limited to unregistered staging;
- journal restart/fault injection after every phase (`staging`, `objectsVerified`, `destinationReserved`, `renamed`, `registered`, `failed`), including a path race and identity change;
- applied proof absent/stale/live, `unknown` probe timeout, and holder binding/tenancy before start;
- durable start receipt reserved before worktree/session side effects, same-ID/same-digest replay, different-digest rejection, crash after worktree/session creation, and exactly one session; and
- prepared start forcing an isolated base-SHA worktree despite `useWorktree == false` and nvrsion, exact dirty index/worktree reproduction, agent-after-redirty ordering, and rollback.

Add holding tests for `.materialized` validation/transitions, reconciliation preservation, cap exclusion, physical bytes still counted, complete/incomplete tenancy inventory, Project-row-only tenancy, binding-only fail-closed tenancy, and eviction refusal before holder/activity logic.

### 10.4 Mac vertical E2E

Add the end-to-end test alongside the real two-AppStore loopback suites, using `MacToMacPairingEndToEndTests` (`Tests/NucleicCoreTests/MacToMacPairingEndToEndTests.swift:8-11`), `UnifiedProjectionEndToEndTests` (`Tests/NucleicCoreTests/UnifiedProjectionEndToEndTests.swift:9-17`), and the storage-mode loopback harness (`Tests/NucleicHydrangeaTests/HydrangeaStorageModeLoopbackTests.swift`; standalone twin) as the reference seams. Use the `.serializedHydrangeaNodeOverride` suite trait from test support.

The scenario is binding: Mac A creates a local-only Git project with no remote, commits a base, then creates staged, unstaged, deleted, renamed, mode/symlink, and untracked-unignored changes. Mac B begins with no Project row/repository but can recover the existing generation-1 project key through injected Mac escrow. Dispatch on A captures the exact pin, B ranks as materializer, B materializes/registers/binds, acknowledged start creates one isolated session worktree, and the agent-visible checkout matches A's committed base, index, and worktree bytes/modes. Instrument Git transport and assert no clone/fetch/remote URL access occurred. Retry acquisition/start across simulated reply loss and assert one project, one binding, one session, and the same receipts. The test must run with the capability gate enabled only in its controlled harness until Worker 6 flips the production Mac gate.

### 10.5 Documentation

In the completing worker, update the materialization, queue, SDK, resuscitation, and runner documentation to describe the shipped Mac path and its boundaries: `docs/HYDRANGEA_SHARDING.md` (especially the stale origin assumptions at `:164-181,701-729,1081-1085,1107-1119`), `docs/HYDRANGEA_QUEUE.md` and `hydrangea/docs/HYDRANGEA_QUEUE.md`, `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §5.6/§10.7, `docs/AGENT_RESUSCITATION.md` §5.3/§6.3, and `docs/HYDRANGEA_RUNNER.md`. State that Macs can materialize local-only projects, runners are clone-only until slice 4, ordinary cloned-project full capture remains slice 5, and transfer is unchanged. Documentation must use the exact acquisition, phase, capability, and unavailable-reason vocabulary in this contract.

## 11. Worker ownership and dependency order

Workers use named functions/declarations as boundaries and may not tidy adjacent code. “Twin” means the exact mapping in `tools/hydrangea-convergence/check.py`: protocol mappings are `:17-134`, Core Hydrangea mappings `:136-155`, Cast continuity `:497-503`, and Node/Dispatch mappings `:923-949`. AppStore, NucleicApp, `SessionMetadataStore`, and `GRDBMetadataStore` are monorepo-only. Every standalone addition must also pass the forbidden-stem rules in `tools/hydrangea-purity/check.py:21-37`.

### Worker 1 — protocol DTOs and pure scorer (first)

Own only:

- declarations/codecs named in §2.1–2.6 in `Sources/NucleicProtocol/Sync/{HydrangeaMessages,TransferMessages,RunnerMessages,Dashboard,MeshCastChannels,WireMessages}.swift` and their `hydrangea/Sources/HydrangeaProtocol/Sync/` twins;
- `MeshDispatchScorer` in `Sources/NucleicProtocol/Sync/MeshDispatch.swift:14-160` and twin;
- only the corresponding cases in `ProtocolABIFixtureTests` and `MeshDispatchScorerTests`, plus the existing `stageGSchedulerDTOsHavePinnedStableJSON` function's RunnerPresence/rebalance assertions in `HydrangeaNodeDTOCodingTests.swift:594-623`; update mapped twins.

It does not touch Core routing, AppStore, storage, or capability producers. Deliver the exact declarations and codecs from §2 before any consumer begins.

### Worker 2 — node dispatch, authenticated routing, and proxy gate

Depends on Worker 1. Own only:

- `HydrangeaChatDispatch`, `HydrangeaDispatchLanding`, `attemptDispatch`, dispatch/drain recapture, sticky attempt state, and acquisition correlation in `Sources/NucleicCore/Node/Dispatch/HydrangeaNodeDispatch.swift:43-113,151-215,247-331` and the standalone Node twin;
- `MeshDispatchRecord` optional sticky assignment fields and same-ID atomic replacement in `Sources/NucleicCore/Cast/MeshDispatchQueue.swift:7-40` and its standalone twin;
- candidate snapshot construction/readiness/applied-probe join in `HydrangeaNodePresence.swift:80-94`, and rebalance scorer invocation in `HydrangeaNodeRebalance.swift:165-167`, plus twins;
- only `HydrangeaDispatchDelegate.materializeProject` and any narrowly required recapture/readiness snapshot requirements at `HydrangeaDispatchDelegate.swift:5-24`, plus twin;
- authenticated create routing in `ConnectionHandler.swift:867-879`, `SyncHostBridge.swift:346-353,567-569`, and `HydrangeaServerBridgeAdapter.swift:427-445,555-637,841-843`;
- `HydrangeaNodeClient.createRemoteProject`/`startDispatchedChat` correlation (`:248-295`);
- `PeerClient.hydrangeaLockRelease` writer gate (`:911-930`); and
- `HydrangeaDispatchSeamTests` and the existing `dispatchOutcomeDTOHasPinnedStableJSON` plus new materialization-dispatch/landing/record functions in `HydrangeaNodeDTOCodingTests.swift:569-592`; update mapped twins. Worker 2 must not edit Worker 1's `stageGSchedulerDTOsHavePinnedStableJSON` region.

It threads the new capability but does not enable it or implement AppStore materialization.

### Worker 3 — Mac destination, GRDB, exact apply, and prepared start

Depends on Workers 1–2 declarations. Own only:

- the paired new `HydrangeaProjectMaterialization.swift` files, including `HydrangeaService.materializeProject`, request/result, and journal-phase enum; new start/binding/journal/applied-pin records and APIs in `SessionMetadataStore.swift:77-118`; concrete migrations/transactions after `GRDBMetadataStore.swift:453-495`; and their dedicated tests;
- the one new monorepo↔standalone file-pair entry for `HydrangeaProjectMaterialization.swift` in `tools/hydrangea-convergence/check.py`; no unrelated mapping reorder;
- AppStore `HydrangeaDispatchDelegate.materializeProject` conformance at `AppStore+HydrangeaNode.swift:351-385`, a new materialization helper adjacent to but distinct from plain `AppStore.createProject` at `AppStore.swift:22230-22259`, boot recovery in `loadProjects` (`:4071-4115`), `startChatAcknowledged` (`:22072-22127`), `createSession` prepared-checkout decisions (`:11863-12005`), and only required project registration helpers around `addClonedProject` (`:5147-5211`);
- `ProjectCloner.controlBase`/`uniqueDestination` use without changing `initRepo` (`ProjectCloner.swift:21-25,53-138`), and `GitWorktreeManager.create(baseSHA:)` (`WorktreeManager.swift:301-349`);
- new exact `prepareProjectMaterialization` plus only candidate/source-selection and staged-backfill support in `HydrangeaSyncCoordinator.swift:1326-1365,1452-1577,1831-1846` and twin;
- only project-history/ref/redirty validation helpers in `HydrangeaRestore.swift:363-482` and twin;
- generation-aware custody/escrow/runtime seams in `HydrangeaKeyCustody.swift:14-115`, `HydrangeaCrypto.swift:541-637`, and `Node/Durability/HydrangeaDurabilityRuntime.swift:4-37,245-266`, plus standalone twins; and
- focused destination, identity, ref, journal, prepared-start, and custody tests.

Worker 3 does not change holding/cap/eviction policy or origin UI/scoring.

### Worker 4 — tenancy, applied proof publication, cap, and eviction

May start after Worker 1; integrates against Worker 3's frozen persistence APIs. Own only:

- `.materialized` logic in `HydrangeaHoldingLedger.swift:3-119` and twin;
- `tenantedProjectUUIDs`, the early tenancy guard, and associated planner tests in `HydrangeaEvictionPlanner.swift:6-42,157-269` and twin;
- reconciliation, ledger callbacks, cap accounting, and fetch/restore non-demotion in `HydrangeaService.swift:1864-1955,2193-2345` and twin;
- `AppStore.storageInventory` tenancy derivation in `AppStore+HydrangeaNode.swift:531-574`;
- applied-pin reply production only at the existing heads-reply host seam, using Worker 3's store API; and
- holding/reconciliation/cap/eviction/applied-proof tests and twins.

It does not edit materialization Git/GRDB transactions or origin dispatch/UI.

### Worker 5 — origin capture, cockpit parity, placeholder, and composer

Depends on Workers 1–2 and the frozen Worker-3/4 interfaces. Own only:

- `MeshDispatchOutlook`, capability predicate scaffolding left false, `localRunnerPresence`, descriptor clone URL stripping, `meshDispatchCandidates`, `meshDispatchOutlook`, `nodeDispatchChatToMesh`, `hydrangeaChatDispatch`, parked presentation/rehydration/status, and landing fold in `Sources/NucleicCore/AppStore.swift:20456-20564,22820-22903,23248-23510`;
- only the dispatch-delegate recapture/readiness implementations at `AppStore+HydrangeaNode.swift:351-385,527-529`;
- `PendingHydrangeaDispatch` phase/host fields in `Sources/NucleicCore/Cast/HydrangeaSessionMirror.swift:47-81` and its standalone continuity twin;
- Hydrangea destination menu/help/send behavior in `Sources/NucleicApp/NewChatComposer.swift:341-425,1749-1773`; and
- `AppStoreMeshDispatchOfferTests` and focused pending-state/capture-barrier tests.

It must call the Worker-1 scorer and Worker-2 node state machine; it may not duplicate ranking.

### Worker 6 — Mac E2E and the one-way capability enable

Depends on Workers 1–5 passing. Own only:

- the new Mac loopback E2E and narrowly required shared test harness extensions in the named suites/support;
- final protocol-ABI/default-encoding audit, convergence/purity audit, and the complete regression command set;
- the documentation updates in §10.5;
- the single build-gate declaration/value and the exact `AppStore.capabilities`/`localRunnerPresence` predicate wiring prepared by Worker 5.

It first runs the E2E with a test override, then changes the production gate to true under `#if os(macOS)` only. It may not paper over a missing prerequisite by weakening the predicate or marking a test expected-failure.

## 12. Verification commands

Run portable/heavy work in a scratch Linux container with the worktree mounted at the same path. The monorepo is **not** a valid Linux build target because its dependency graph currently breaks on `MCPHTTPTransport`; do not diagnose that as a slice-3 regression. The standalone Hydrangea package is the Linux authority:

```bash
swift build --package-path hydrangea
swift test --package-path hydrangea
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

Run Apple-framework monorepo builds/tests on the macOS toolchain via `host_exec`, not in this Linux session container:

```bash
swift build --target NucleicProtocol
swift build --target NucleicCore
swift build --target NucleicApp
swift test --filter ProtocolABIFixtureTests
swift test --filter MeshDispatchScorerTests
swift test --filter HydrangeaNodeDTOCodingTests
swift test --filter HydrangeaDispatchSeamTests
swift test --filter AppStoreMeshDispatchOfferTests
swift test --filter HydrangeaProjectMaterialization
swift test --filter HydrangeaMaterializationMacVerticalSlice
```

`NucleicCoreTests` and `NucleicAppTests` are Darwin-only. Run the narrow filters after each worker, then the full standalone and monorepo suites in Worker 6. Never update a golden fixture to make a legacy-byte assertion pass.

## 13. Explicitly outside slice 3

Slice 3 does **not** include:

- `"hydrangea-project-key-bundle"`, runner vault delivery, proactive sealed key distribution, per-project credential tombstones, Linux key landing, or Linux materialization advertisement; those are slice 4;
- all-enrolled full/self-contained history for ordinary cloned projects, preference of shard materialization over cloning for them, or the project-content-policy default flip; those are slice 5;
- granular materialization progress frames, a new `HostMsg`, a new ClientMsg verb, or a streaming progress envelope; the local placeholder phases are sufficient here;
- any session/project transfer-protocol change, transfer bundle redirection, transfer importer materialization, or transfer-path fallback;
- LFS, partial-clone, shallow-repository, bare-origin, unmerged-index, detached-head, or Git-operation-state support beyond the slice-2 typed rejection contract;
- automatic branch conflict resolution, forcing destination branches, mutating an existing root worktree, or replaying dirty state into nvrsion trunk;
- relay support for an individual object/root pack that exceeds the existing direct-only limit; and
- operational usage UI, telemetry, or policy hardening beyond the correctness-critical physical-space, tenancy, cap, and eviction rules required before capability enablement.

## Summary (under 400 words)

Slice 3 ships one complete Mac-to-Mac materialization path while preserving every legacy byte and slice-1/2 invariant. An eligible origin opens a pending card, captures an exact history/root pin under the mutation fence, and feeds the same candidate facts to preview and execution. The scorer strictly prefers a live applied holder, then a key-capable materializer, then a URL cloner; rebalance is holder-only. Applied-holder status requires a durable marker and live Git object checks, never merely mirrored shards.

The wire changes are additive and omission-safe: credential-stripped descriptor URL, materialize create source, acquisition result, prepared start pin, host/presence materialization capabilities, exact key generations, applied-pin replies, and dispatch/landing fields. `canMaterializeProjects` doubles as the host writer-head receive bit and closes the deferred lock-release proxy gate. Old constructions and ABI fixtures remain byte-identical.

On receipt, authenticated source ID plus stable acquisition ID address a durable journal. Strict identity checks precede mutation. A new repository is staged on the destination volume, initialized without a seed commit, filled from the exact two pinned closures using recovered generation-aware Mac escrow keys, verified, promoted without replacement, registered by compare-and-insert, and bound to the origin namespace. Existing repositories keep their settings/worktree and preserve divergent refs under `refs/nucleic/materialized/`. Failures may clone only through the explicit fallback; ambiguous timeouts stay sticky to the original host.

Acknowledged start reserves a durable receipt before side effects, revalidates shard heads and applied Git objects, forces an isolated worktree at the verified SHA even for nvrsion/`useWorktree == false`, replays the pinned dirty checkout, and starts the agent only afterward. `materialized` tenancy is cap-exempt and blocks eviction through complete durable inventory.

Six ordered workers land protocol/scorer, routing, destination/persistence, tenancy, origin/UI, then the no-remote dirty-checkout Mac E2E. Only the final worker enables the Mac capability. Runner keys, Linux materialization, cloned-project full capture, granular progress messages, and transfer changes remain deferred.
