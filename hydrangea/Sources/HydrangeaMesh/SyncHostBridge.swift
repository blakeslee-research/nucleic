import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaTransfer

/// The accepting host's result for a Mac trust prompt. `busy` is distinct from a user decline so
/// another transport for the same ceremony can fail locally without lying to the joining user.
public enum MacPairingApprovalOutcome: Sendable, Equatable {
    case approved
    case declined
    case busy
}

/// A first pairing that needs the accepting user's decision (tenancy plan §4): a device whose
/// kind can own sessions, or a `headless` device. Built by `ConnectionHandler` from the
/// authenticated handshake and the pairing `Hello`.
public struct InboundPairingAsk: Sendable, Equatable {
    public let deviceID: String
    public let label: String
    /// The Noise static key the handshake just authenticated.
    public let staticPublicKey: Data
    /// The kind the device declares: a claim, shown as one, never a right.
    public let kind: PeerKind
    /// The rights the device asked for (`Hello.requestedGrants`); empty when it asked for none.
    public let requestedGrants: [DeviceGrant]

    public init(
        deviceID: String, label: String, staticPublicKey: Data, kind: PeerKind,
        requestedGrants: [DeviceGrant] = []
    ) {
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.kind = kind
        self.requestedGrants = requestedGrants
    }
}

/// The accepting side's answer to an `InboundPairingAsk`.
public enum InboundPairingDecision: Sendable, Equatable {
    /// Pin the device as one of the owner's own, exactly as a confirmed Mac is pinned today.
    case member
    /// Pin the device as a guest holding this grant, which the accepting device signed. The
    /// grant must name the asking device; it is returned in `Welcome.grant`.
    case guest(GuestGrant)
    /// The user declined.
    case declined
    /// Another pairing decision is still open.
    case busy
}

/// One local project a guest grant can name (tenancy plan §7.1; owner decision t).
public struct GuestProjectKey: Sendable, Equatable, Hashable {
    /// `SharedProjectIdentity.key`: `project.<rootCommitSHA>`, else `project.remote:<normalizedRemote>`; the string a
    /// `GuestGrant.projects` entry holds.
    public let key: String
    /// The host's `SessionSummary.projectID` for sessions in this project.
    public let projectID: String
    /// The project's display name, for the picker.
    public let name: String

    public init(key: String, projectID: String, name: String) {
        self.key = key
        self.projectID = projectID
        self.name = name
    }
}

public struct SyncAppMessage: Sendable, Equatable {
    public let namespace: String
    public let body: JSONValue

    public init(namespace: String, body: JSONValue) {
        self.namespace = namespace
        self.body = body
    }

    /// A namespace is a routing key, never content: it is used as a dictionary key on both sides
    /// and echoed in diagnostics, so it is bounded as well as charset-checked. An unbounded
    /// (or thousand-label) namespace from a peer is an allocation lever, not a use case.
    public static let namespaceByteLimit = 128
    public static let namespaceLabelLimit = 8

    public static func isValidNamespace(_ namespace: String) -> Bool {
        guard namespace.utf8.count <= namespaceByteLimit else { return false }
        let labels = namespace.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.count <= namespaceLabelLimit else { return false }
        return labels.allSatisfy { label in
            let bytes = label.utf8
            guard let first = bytes.first, let last = bytes.last,
                  isASCIILowercaseOrDigit(first), isASCIILowercaseOrDigit(last)
            else { return false }
            return bytes.allSatisfy {
                isASCIILowercaseOrDigit($0) || $0 == UInt8(ascii: "-")
            }
        }
    }

    private static func isASCIILowercaseOrDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

public struct SyncAppMessagePeer: Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let grantedScope: DeviceScope

    public init(deviceID: String, deviceName: String, grantedScope: DeviceScope) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.grantedScope = grantedScope
    }
}

/// The authenticated device behind a lane verb (B5 §4.1), as the connection proved it.
public struct SyncLanePeer: Sendable, Equatable {
    public let deviceID: String
    public let grantedScope: DeviceScope
    /// Whether the connection rides the relay. A lane server never streams over it; the
    /// connection refuses such verbs before the bridge sees them, and the bridge may check again.
    public let isRelay: Bool

    public init(deviceID: String, grantedScope: DeviceScope, isRelay: Bool = false) {
        self.deviceID = deviceID
        self.grantedScope = grantedScope
        self.isRelay = isRelay
    }
}

/// The authority seam between the sync server and the running host (RUNTIME §1; the phone is
/// "another renderer of the same authority"). `SyncHost` depends only on this, so it's
/// testable with a fake and the real `AppStore` conformance stays thin.
///
/// All methods hop to wherever the authority lives (the `AppStore` conformance is
/// `@MainActor`); callers `await` them off the connection tasks.
public protocol SyncHostBridge: Sendable {
    var hostInfo: HostInfo { get async }
    var capabilities: WireCapabilities { get async }
    /// What kind of host this is (`PeerKind`), stamped into `Welcome.hostKind` so a device
    /// pairing directly with it pins the right kind. Defaulted `.mac`; a runner's bridge returns
    /// `.cloud` (docs/HYDRANGEA_RUNNER.md §3).
    var hostKind: PeerKind { get async }
    /// The model/effort catalog the phone's pickers mirror (SYNC §5.2), sent in `Welcome`.
    var modelCatalog: WireModelCatalog { get async }
    /// The Intelligence rail's ladder plus every (purpose × level) route resolved against this
    /// host's *current* provider/quota/incident posture (SYNC §5.2), sent in `Welcome` and
    /// re-pushed as `HostMsg.intelligenceCatalog` when that posture moves. `.empty` (the default)
    /// means this host doesn't route, and a remote keeps its manual model/effort pickers.
    var intelligenceCatalog: WireIntelligenceCatalog { get async }
    /// This host's build channel. `ConnectionHandler` rejects a `hello` whose channel is
    /// incompatible with it (`ReleaseChannel.isCompatible`) and echoes it in `Welcome`.
    /// `nil` disables the gate — the default for minimal/test hosts that don't declare one.
    var releaseChannel: ReleaseChannel? { get async }

    /// Current session list, newest-activity first (the phone sorts attention-first itself).
    func sessionSummaries() async -> [WireSessionSummary]

    /// Snapshot for a cold/warm subscribe: status + pending approvals + a tail (cold) or
    /// the events after `sinceSeq` (warm). Returns nil if the session is unknown.
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot?
    func snapshot(
        _ id: SessionID,
        sinceSeq: UInt64?,
        includeDescendantApprovals: Bool
    ) async -> SessionSnapshot?
    func descendantSessions(of id: SessionID) async -> [SessionID]

    /// The pending approvals of one session, without the transcript tail, tool summaries, or
    /// cursor that a snapshot carries. Tree-approval fan-out asks this once per descendant; a
    /// full cold `snapshot` per descendant is the same answer at many times the cost, and that
    /// is exactly what the default below degrades to for a host that doesn't implement it.
    func pendingApprovals(for id: SessionID) async -> [ApprovalRequest]

    /// First-responder-wins approval (SYNC §5.4). Throws `WireError(.alreadyResolved)` if the
    /// race was lost, `.unknownSession` if gone. `responder` is the `ResponderLabel` of the
    /// remote device answering (recorded as `ApprovalResolved.decidedBy`).
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws
    func resolveOwnedApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        by responder: String
    ) async throws

    /// Queue a follow-up user turn (scope ≥ approve).
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws

    /// Cooperative interrupt (scope ≥ control).
    func interrupt(_ id: SessionID, reason: String?) async throws
    func skipToolCall(_ id: SessionID, toolCallID: String) async throws
    func revert(_ id: SessionID, toSeq: UInt64) async throws
    func stopBackgroundWatches(_ id: SessionID) async throws
    func releaseLocks(_ id: SessionID) async throws
    func handleAppRequest(_ message: SyncAppMessage, from peer: SyncAppMessagePeer) async throws
    func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage>
    /// Start producing one live view (docs/REMOTE_LIVE_VIEWS.md §4). Throw `LiveViewTerminated`
    /// to refuse it with a reason. Reached only on a connection that negotiated live views.
    func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer

    /// Cancel one queued (not-yet-sent) follow-up by id (scope ≥ control).
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws

    /// Resolve a live "host command looks hung" alert (`ClientMsg.resolveProcessStall`, scope ≥
    /// control): `kill == true` tears down that command's whole process tree, `false` dismisses the
    /// alert and lets it run on. `stallID` is the `ProcessStallNote.id`. Defaulted no-op so bridges
    /// that don't run commands keep compiling — they just shouldn't advertise
    /// `canResolveProcessStall`.
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws

    // Control scope: the same actions the Mac can take (UX_IOS §10, lifted to control).
    func dashboardSnapshot() async -> DashboardSnapshot
    func startChat(_ request: StartChatRequest) async throws
    func captureTodo(_ request: CaptureTodoRequest) async throws
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws
    func remoteDeleteTodo(_ id: TodoID) async throws
    func renameSession(_ id: SessionID, to title: String) async throws
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws
    func setArchived(_ id: SessionID, _ archived: Bool) async throws
    /// Hand-mark a chat "Done" (`ClientMsg.markSessionDone`, scope ≥ control): flip its last turn's
    /// disposition to `.completed` so a chat stuck reading "Awaiting Input" drops out of "needs
    /// you". A no-op unless the chat is idle at `.awaitingInput`. Defaulted no-op so bridges that
    /// don't classify dispositions keep compiling — they just shouldn't advertise
    /// `canMarkSessionDone`.
    func markSessionDoneRemote(_ id: SessionID) async throws
    func deleteSessionRemote(_ id: SessionID) async throws
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws
    func discard(_ id: SessionID) async throws
    // Mid-session model / reasoning / automation changes (the Mac header's affordances).
    func setSessionModel(_ id: SessionID, _ model: String?) async throws
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws
    /// Move an existing chat's Intelligence rail (`ClientMsg.setSessionIntelligence`). The host
    /// re-routes within the chat's fixed backend lane and applies the resulting model + effort +
    /// routing note — the remote names the stop, never the pair.
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws
    /// Resolve every rail stop for one draft or chat (`ClientMsg.previewIntelligence`) with this
    /// host's own classifier and router. Always answers: a context the host can't route comes
    /// back with `error` set. Defaulted to that refusal, so a bridge that doesn't route keeps
    /// compiling; it just shouldn't advertise `canPreviewIntelligence`.
    func previewIntelligence(_ request: WireIntelligencePreviewRequest) async -> WireIntelligencePreview
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws

    /// The session's full worktree diff for the phone's Diff tab (`ClientMsg.fetchDiff`).
    /// Nil for an unknown session or one whose diff can't be computed. Defaulted so
    /// bridges that don't serve diffs (fakes, minimal hosts) keep compiling — they just
    /// shouldn't advertise `canFetchDiff`.
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff?

    /// A session's transcript events after `afterSeq` (0 ⇒ the whole transcript, with its header
    /// so a requester can build a faithful mirror file), for full-transcript mesh sync
    /// (`ClientMsg.fetchTranscript`). Served from a live controller OR an on-disk transcript this
    /// device holds — owned, or mirrored from another device — so a peer that doesn't *run* the
    /// session can still serve its history. Returns nil when this device holds no transcript for
    /// `id` (⇒ `transcriptUnavailable(notHeld)`). `revertEpoch` is this holder's revert epoch for
    /// the session (`SessionSummary.revertEpoch`) — rides `TranscriptFetchComplete` so the
    /// requester can verify the serve matches the owner's advertised transcript generation before
    /// committing; nil when unknown (a pre-epoch transcript). Defaulted nil so bridges that don't
    /// serve transcripts keep compiling — they just shouldn't advertise `canSyncTranscripts`.
    func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
        -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])?
    /// The same serve as `transcriptEvents`, with the events as a bounded source the fetch stream
    /// reads one batch at a time, so serving a long transcript never holds its whole history (a
    /// file cursor, or a live session read from its file plus a short in-memory tail). Defaulted
    /// to `transcriptEvents` wrapped in a `TranscriptArrayEventSource`, so a bridge that only
    /// answers with an array serves exactly what it did.
    func transcriptSource(_ id: SessionID, afterSeq: UInt64) async -> TranscriptServe?

    // Hydrangea shard replication serving (docs/HYDRANGEA_SHARDING.md §8.1) — this device's
    // `HydrangeaShardStore`, read-only. Blobs are ciphertext, verified by the store before being
    // served (§7.2: a rotted blob answers as absent, never poisons the mesh). Bridges without a
    // Hydrangea store must provide explicit inert answers and must not advertise
    // `canServeHydrangea`.
    /// This member's Hydrangea head state (`nil` project = all enrolled projects).
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead]
    /// Applied-pin markers this device can *prove* right now (§7.1): a durable
    /// `hydrangea_applied_project_pin` record whose promised objects still live in the project's
    /// current common object database, checked with `git cat-file -e` at reply time. Never derived
    /// from mirrored shards, a descriptor match, or a local head — a holder can hold every shard
    /// of a closure it has never applied. Defaulted empty, so a bridge that cannot prove anything
    /// serves a reply byte-identical to the legacy one.
    func hydrangeaAppliedProjectPins(projectUUID: UUID?) async -> [HydrangeaAppliedProjectPin]
    /// A held manifest ciphertext, or nil (⇒ `hydrangeaManifestUnavailable(notHeld)`).
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data?
    /// A held shard ciphertext, or nil (⇒ `hydrangeaShardUnavailable(notHeld)`).
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data?

    // Hydrangea lock arbitration (HYDRANGEA_SHARDING §17.5) — served only by the domain's lock
    // authority (the host running the project's control container, §17.3). Bridges without a lock
    // authority must provide explicit inert answers; a non-authority answers `cancelled`.
    /// Whether a `hydrangeaLockAcquire` would park (⇒ send an interim `queued` decision first).
    func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool
    /// Arbitrate a remote session's acquire. Suspends until granted/cancelled — the caller
    /// runs it off the message loop. The agent-side contract (LOCKING §4.6) is unchanged;
    /// the suspension just spans the wire.
    func hydrangeaLockAcquire(_ request: HydrangeaLockRequest, from deviceID: String) async
        -> HydrangeaLockDecisionMsg.Outcome
    /// Release a remote session's locks (`paths == nil` = all). True only after the authority
    /// accepted, applied, and durably observed the corresponding ledger mutation.
    func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool
    /// Arbitrate a remote holder's batched, non-waiting request (`hydrangeaLockTryAcquire`): every
    /// path decided on its own in one engine turn under ONE holder, one ledger record for the
    /// granted set, never parks. The caller runs it off the message loop. Defaulted to a
    /// `notPermitted` refusal, so a bridge with no lock authority compiles unchanged and never
    /// grants (it does not advertise `canTryAcquireLocks` either).
    func hydrangeaLockTryAcquire(
        _ request: HydrangeaLockTryRequest, from deviceID: String
    ) async -> HydrangeaLockTryDecision

    /// Live host-side changes to fan out to subscribed clients. One shared stream; `SyncHost`
    /// multiplexes per-connection filtering/verbosity on top.
    func broadcasts() async -> AsyncStream<HostBroadcast>

    /// The mesh peers this host knows (mesh P4) — for the device list and the transfer
    /// destination picker (`ClientMsg.listPeers`). Defaulted to empty so bridges that don't
    /// participate in the mesh keep compiling; they just shouldn't advertise `canListPeers`.
    func peerSummaries() async -> [PeerSummary]

    /// Where this host can currently be dialed (mesh P4) — sent in `Welcome.addresses` so
    /// clients keep fresh reconnect hints. Defaulted nil for bridges that don't mesh.
    var localAddresses: PeerAddresses? { get async }

    /// Whether to accept a *Mac* peer's first pairing (mesh P4). Consulted only on the TOFU
    /// path when the hello claims a device kind that can own sessions — pairing a Mac grants
    /// it control of this one, so the plan requires an explicit confirm on the accepting Mac
    /// on top of QR-secret possession. Phones keep the existing pure-TOFU flow. Defaulted to
    /// accept, so test/minimal bridges pair without UI.
    func approveMacPairing(
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome

    /// Decide a first pairing that needs the accepting user (tenancy plan §4): a session-owning
    /// kind or a `headless` device. The default maps `approveMacPairing` to `.member`,
    /// `.declined` or `.busy`, so a bridge that predates guests never issues one; a bridge that
    /// can sign grants overrides it to offer member or guest.
    func decideInboundPairing(_ ask: InboundPairingAsk) async -> InboundPairingDecision

    /// The host's projects a guest grant can name. A project with no repo identity is left out, so a project-scoped guest never sees
    /// it. The default returns none, so a host that does not implement it serves a project-scoped guest nothing.
    func guestProjectKeys() async -> [GuestProjectKey]

    /// The mesh peer table or presence just changed (a device paired, connected, disconnected,
    /// or refreshed its addresses). A hook for the host app to refresh its published peer
    /// state; defaulted no-op.
    func meshPeersChanged() async

    // MARK: Mesh "join" — roster gossip

    /// This host's current view of the group (live members + revocation tombstones), pushed to a
    /// connecting client that advertised `canSyncRoster` so joining via any member converges the
    /// whole mesh. Defaulted empty for bridges that don't participate (they shouldn't advertise
    /// `canSyncRoster`).
    func meshRoster() async -> MeshRosterPush

    /// Merge a roster pushed by `deviceID`: auto-pin unknown mac members (auto-trusting the
    /// introducer), apply revocation tombstones, reconcile dial loops, and re-gossip onward. The
    /// receiving side of `ClientMsg.meshRoster` / `HostMsg.meshRoster`. Defaulted no-op.
    func mergeMeshRoster(_ push: MeshRosterPush, from deviceID: String) async

    // MARK: Remote pairing-code mint ("add a device to this mesh")

    /// Open a pairing window on this host and return its join code (`nucleic://pair?d=…`), for a
    /// control-scope client relaying it ("add a device"). Nil when the host can't mint one right
    /// now (e.g. the sync server isn't running). Defaulted nil so bridges that don't host pairing
    /// keep compiling — they just shouldn't advertise `canMintPairingCode`.
    func mintPairingCode() async -> String?
    /// Close a pairing window opened by `mintPairingCode` (the relaying client dismissed its
    /// sheet) so the one-time secret doesn't stay armed. Defaulted no-op.
    func cancelPairingCode() async

    /// Answer a Mac-pair confirm forwarded to a control client (`ClientMsg.respondMacPair`) — the
    /// phone that shared the join code approving/denying the joining Mac. Applies only when
    /// `requestID` exactly matches the pending attempt (a stale or legacy nil answer is ignored).
    /// Defaulted no-op.
    func respondToMacPairing(deviceID: String, requestID: UUID?, approve: Bool) async

    // MARK: Session transfer — destination importer surface (mesh P5)
    // The source drives a transfer as our client; `ConnectionHandler` forwards each verb here
    // after gating on `.control` + mac peer. Each returns the `HostMsg`s to send back, in order
    // (usually one; a final chunk returns both its ack AND `transferReady`). Defaulted to reject
    // so bridges that don't accept transfers keep compiling — they just shouldn't advertise
    // `canReceiveSessionTransfer`.

    /// Evaluate an offer and reply `transferAccept` or `transferReject`.
    func receiveTransferOffer(_ offer: TransferOffer, from deviceID: String) async -> [HostMsg]
    /// Persist a chunk and reply `transferChunkAck`; the last chunk of the last item also replies
    /// `transferReady` once the session is staged (or `transferReject` on a hash/git failure).
    func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg]
    /// Phase-2 commit: activate the staged session and reply `transferCommitted` (idempotent).
    func receiveTransferCommit(_ transferID: String) async -> [HostMsg]
    /// The source abandoned the transfer; discard any staged data.
    func receiveTransferCancel(_ transferID: String) async

    /// Move a session *this* host owns to `destinationDeviceID`, on a peer's request
    /// (`ClientMsg.requestSessionTransfer`) — the sending peer may name itself ("bring it here")
    /// or any other device it can see. Throws the same `SessionTransferError`s the local menu
    /// surfaces, so the requester gets a `WireError` instead of silence. Defaulted to throw so
    /// bridges that can't move sessions keep compiling — they just shouldn't advertise
    /// `canTransferOnRequest`.
    func transferSession(_ id: SessionID, to destinationDeviceID: String) async throws

    // MARK: Hydrangea runner — intelligence delegation + credential mesh
    // (docs/HYDRANGEA_RUNNER.md §5–6.) All defaulted no-op: a Mac host today neither delegates
    // intelligence nor ingests mesh credentials — it just doesn't advertise
    // `canDelegateIntelligence` / `canReceiveSealedCredentials`. A runner host's bridge overrides
    // these.

    /// The answer to a delegated intelligence call this host pushed
    /// (`HostMsg.intelligenceRequest`). Correlate by `result.id`; drop stale/unknown ids.
    func receiveIntelligenceResult(_ result: WireIntelligenceResult, from deviceID: String) async

    /// A connected device advertised `canProvideIntelligence` — enroll it as a worker in this
    /// host's mesh AFM queue (HYDRANGEA_RUNNER §5). `connectionID` scopes the registration to
    /// one connection so a superseded socket's teardown can't unregister its replacement;
    /// `send` pushes one `HostMsg.intelligenceRequest` at the device. Defaulted no-op — a host
    /// that never delegates just ignores the offer.
    func intelligenceWorkerConnected(
        deviceID: String, connectionID: String, profile: IntelligenceWorkerProfile,
        send: @escaping @Sendable (WireIntelligenceRequest) async -> Void
    ) async
    /// The registering connection closed — withdraw the worker (matched on `connectionID`).
    /// Defaulted no-op.
    func intelligenceWorkerDisconnected(deviceID: String, connectionID: String) async
    /// A device's credential manifest — descriptors + refresh leases, never secret bytes. Merge
    /// per kind on `updatedAt`; arbitrate leases with `CredentialRefreshLease.merged`.
    func receiveCredentialManifest(_ manifest: CredentialManifest, from deviceID: String) async
    /// Credential records sealed to this host's sealing key (answering
    /// `HostMsg.credentialNeeded`, or a proactive push after a device-side refresh).
    func receiveCredentialProvision(_ envelope: SealedCredentialEnvelope, from deviceID: String) async

    /// What this host wants from connected devices (`HostMsg.credentialNeeded`, runner §6):
    /// the missing credential kinds + the X25519 key to seal them to. Pushed post-hello to
    /// approve-scope peers. Defaulted nil — a Mac host lacks nothing over the mesh.
    func credentialNeed() async -> WireCredentialNeed?

    /// A device deleted credential kinds mesh-wide (`ClientMsg.credentialRevoke`): clear the
    /// local copies, record the tombstones, and fan them out — to this host's other clients
    /// (`HostMsg.credentialRevoked`) and peer-ward. Defaulted no-op so bridges that don't
    /// revoke keep compiling — they just shouldn't advertise `canRevokeCredentials`.
    func receiveCredentialRevocation(_ tombstones: [CredentialTombstone], from deviceID: String) async

    /// Every credential tombstone this host has recorded, pushed post-hello
    /// (`HostMsg.credentialRevoked`) so a device that was offline during a deletion converges
    /// on connect. Nil means the source cannot provide a verified answer.
    func credentialTombstones() async -> [CredentialTombstone]?

    /// The runner-pool credential this device holds (HYDRANGEA_RUNNER §0.2 item 4), pushed
    /// post-hello to control-scope peers the way relay memberships are — so every trusted mesh
    /// device manages the same pool instead of PoP-enrolling its own (which rotates the secret
    /// out from under the sharer). Defaulted nil for bridges that hold none.
    func runnerPoolCredential() async -> WireRunnerPoolCredential?

    /// Clone a git repository and register it as a project (`ClientMsg.createProject`,
    /// CLOUD_RUNTIME §4.3) — how a device seeds work onto a fresh runner. Returns the outcome
    /// (echoing the request's `requestID`) for the requester's `HostMsg.projectCreated`; throws
    /// a `WireError` on failure, which `ConnectionHandler` folds into a failed outcome. The full
    /// project row reaches every client through the dashboard broadcast. Defaulted to reject so
    /// bridges that don't create projects keep compiling — they just shouldn't advertise
    /// `canCreateProjects`.
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated

    /// The same verb with the *authenticated* sending device attached. A request carrying
    /// `WireCreateProjectRequest.materialize` reproduces pinned Hydrangea content instead of
    /// cloning a URL, and that route needs to know who is asking — the payload cannot name the
    /// source, because a peer would then be able to claim any device's content. A plain clone is
    /// unaffected and keeps going wherever `createProject(_:)` already sent it. Defaulted to drop
    /// the identity and forward, so every existing bridge keeps compiling and keeps its behaviour.
    func createProject(
        _ request: WireCreateProjectRequest, from sourceDeviceID: String
    ) async throws -> WireProjectCreated

    // MARK: Mesh casting (CastMessages.swift)
    // Both defaulted empty so bridges that don't cast keep compiling — they just shouldn't
    // advertise `canCast`.

    /// Every (origin, channel) this host holds casts for — owned publishes AND mirrored peers'
    /// casts — so `ConnectionHandler` can serve a `castSubscribe` catch-up pass over all of them.
    func castTips() async -> [CastTip]

    /// The catch-up reply for one (origin, channel) at the given cursor, pre-chunked into
    /// ordered `CastCatchUp` batches (≤ `CastCatchUp.maxCastsPerBatch` each, last one
    /// `complete: true`). State channels return the compacted snapshot (`reset: true`); stream
    /// channels the gap `(afterSeq, tip]`, or a reset when the cursor fell below the retention
    /// floor.
    func castCatchUp(origin: String, channel: String, afterSeq: UInt64) async -> [CastCatchUp]

    /// A client's live composer report (`ClientMsg.composerTyping`, mesh composer streaming):
    /// republish it on the `composer.typing` cast channel stamped with the sender's identity,
    /// or tombstone the session's entry when `active` is false. Defaulted no-op so bridges that
    /// don't relay keep compiling — they just shouldn't advertise `canStreamComposer`.
    func receiveComposerTyping(_ typing: WireComposerTyping, from deviceID: String) async

    /// Mesh dispatch: start a chat and answer with a correlated, definitive outcome —
    /// idempotent per `requestID` (a repeated id acks the already-created session and starts
    /// nothing, so the dispatcher's timeout-retry can never double-start). Defaulted to a
    /// failure outcome so bridges that don't dispatch keep compiling — they just shouldn't
    /// advertise `canAcknowledgeDispatch`.
    func startChatAcknowledged(_ request: StartChatRequest, requestID: String) async -> WireChatStarted

    /// The same verb with the *authenticated* sending device attached. `StartChatRequest` also
    /// carries a self-asserted `hydrangeaOriginDeviceID`; that field is the *origin* of the work
    /// and a peer can write anything into it, so anything trust-bearing — idempotency keys, the
    /// materialization receipt — must key off this parameter instead. Defaulted to drop the
    /// identity and forward, so every existing bridge keeps compiling and keeps its behaviour.
    func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String, from sourceDeviceID: String
    ) async -> WireChatStarted

    /// Remote control: the client's *own* "start a chat here" (`ClientMsg.startChatDirect`), a
    /// different feature from dispatch — no accept gate, not idempotent — that nonetheless answers
    /// with the same correlated `WireChatStarted` so the surface can render "started" / "unknown
    /// project" / the error instead of the silence the v1 shared frame gave it (SDK design §7.2(b)).
    /// Defaulted to `startChat` with its throw mapped into the outcome, so every existing bridge
    /// gets the verb for free — a bridge only needs its own implementation to report the created
    /// `sessionID`.
    func startChatDirect(
        _ request: StartChatRequest, requestID: String, from requestingDeviceID: String
    ) async -> WireChatStarted

    // MARK: Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md)
    // All defaulted so bridges that don't broker sign-in keep compiling — they just shouldn't
    // advertise `canBrokerAgentLogin`.

    /// Start one remote sign-in attempt (`ClientMsg.agentLoginBegin`): run the provider's OAuth
    /// flow host-side, pushing the consent challenge — and eventually the result — back at the
    /// initiating connection through `send`. MUST return promptly (kick the flow off in a task):
    /// the caller is the connection's serial dispatch loop, and the flow blocks for minutes
    /// awaiting the browser round-trip — including the `agentLoginCallback` that arrives on this
    /// same loop. Defaulted to an immediate failed result.
    func beginAgentLogin(
        _ request: WireAgentLoginBegin, from deviceID: String,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) async
    /// The captured redirect for an in-flight attempt (`ClientMsg.agentLoginCallback`) — resume
    /// the flow awaiting it. Correlated by `requestID`; stale/unknown ids are dropped. Defaulted
    /// no-op.
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async
    /// The device abandoned an attempt (`ClientMsg.agentLoginCancel`) — discard its PKCE state;
    /// the flow answers with a failed result. Defaulted no-op.
    func cancelAgentLogin(requestID: String) async
    /// The host's per-provider install/auth state for the `HostMsg.agentAuthStatus` push (sent
    /// post-hello and re-broadcast on change). Empty ⇒ nothing pushed. Defaulted empty.
    func providerAuthStatuses() async -> [WireProviderAuthStatus]

    // MARK: Account-level synced settings (SyncedSettings)

    /// The account-level synced settings this host currently holds — stamped into
    /// `Welcome.settings` on connect so a device starts from the host's truth. Defaulted to
    /// `.default` for bridges that don't sync settings (they shouldn't advertise
    /// `canSyncSettings`).
    var syncedSettings: SyncedSettings { get async }

    /// Apply a device's requested settings change (`ClientMsg.updateSettings`): persist it,
    /// enforce any dependent host state (e.g. force the Hydrangea method on so the
    /// relayed lock-screen approval can actually reach this Mac), then broadcast the authoritative
    /// result as `HostMsg.settings` so every device converges. Defaulted no-op so bridges that
    /// don't sync settings keep compiling — they just shouldn't advertise `canSyncSettings`.
    func updateSyncedSettings(_ settings: SyncedSettings) async

    /// A follower attached to, re-attached to, or stopped a lane this host writes
    /// (`ClientMsg.laneFollow`, hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.1). The
    /// connection has already refused relay paths and checked scope; the bridge decides whether
    /// `peer` may follow this subject, then streams frames through `sink` in order. `sink` returns
    /// false once the connection is gone, and the bridge must then stop. Defaulted: a host without
    /// a lane server answers `end: notDesignated`.
    func laneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async
    /// A follower's applied cursor and missing chunks (`ClientMsg.laneAck`). Defaulted no-op.
    func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async
    /// B9 W4: a follower switched its role on a session lane this host writes, in place, keeping
    /// its cursor (`ClientMsg.laneRoleSwitch`). The connection has already refused relay paths
    /// and checked scope. Defaulted no-op: a host that does not take it does not advertise
    /// `canSwitchLaneRoles`, and the follower drops and reopens its lane instead.
    func laneRoleSwitch(_ roleSwitch: LaneRoleSwitch, from peer: SyncLanePeer) async
}

extension SyncHostBridge {
    public func laneRoleSwitch(_ roleSwitch: LaneRoleSwitch, from peer: SyncLanePeer) async {}
}

extension SyncHostBridge {
    public func hydrangeaLockTryAcquire(
        _ request: HydrangeaLockTryRequest, from deviceID: String
    ) async -> HydrangeaLockTryDecision {
        HydrangeaLockTryDecision(
            requestID: request.requestID, projectUUID: request.projectUUID,
            domainRef: request.domainRef, sessionID: request.sessionID,
            granted: [], denied: [], refusal: .notPermitted)
    }
}

extension SyncHostBridge {
    public func laneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        guard !request.stop else { return }
        _ = await sink(LaneFrame(
            subject: request.subject, epoch: 0, frameSeq: 0,
            end: LaneEnd(reason: .notDesignated)))
    }
    public func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {}
}

extension SyncHostBridge {
    public func interrupt(_ id: SessionID) async throws {
        try await interrupt(id, reason: nil)
    }

    /// Default: no provable applied-pin markers. A bridge with a metadata database and a Hydrangea
    /// service overrides this; everyone else keeps the legacy heads reply exactly as it was.
    public func hydrangeaAppliedProjectPins(
        projectUUID: UUID?
    ) async -> [HydrangeaAppliedProjectPin] { [] }

    /// Default host kind: a Mac. A runner host overrides this to `.cloud`.
    public var hostKind: PeerKind { get async { .mac } }
    /// Default: this host doesn't route Intelligence, so it advertises no ladder and a remote
    /// falls back to picking a model and effort by hand.
    public var intelligenceCatalog: WireIntelligenceCatalog { get async { .empty } }
    public func setSessionIntelligence(_ id: SessionID, level: Int) async throws {}
    public func previewIntelligence(
        _ request: WireIntelligencePreviewRequest
    ) async -> WireIntelligencePreview {
        WireIntelligencePreview(
            requestID: request.requestID, purpose: nil, routes: [],
            error: "This host doesn't route Intelligence.")
    }
    public func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws {}
    public func markSessionDoneRemote(_ id: SessionID) async throws {}
    public func resolveOwnedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {
        throw WireError(code: .unsupported, message: "owner-only approval resolver unavailable")
    }
    public func interrupt(_ id: SessionID, reason: String?) async throws {
        throw WireError(code: .unsupported, message: "interrupt unavailable", sessionID: id)
    }
    public func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        throw WireError(code: .unsupported, message: "skip tool call unavailable", sessionID: id)
    }
    public func revert(_ id: SessionID, toSeq: UInt64) async throws {
        throw WireError(code: .unsupported, message: "revert unavailable", sessionID: id)
    }
    public func stopBackgroundWatches(_ id: SessionID) async throws {
        throw WireError(code: .unsupported, message: "background-watch stop unavailable", sessionID: id)
    }
    public func releaseLocks(_ id: SessionID) async throws {
        throw WireError(code: .unsupported, message: "lock release unavailable", sessionID: id)
    }
    public func handleAppRequest(
        _ message: SyncAppMessage, from peer: SyncAppMessagePeer
    ) async throws {
        throw WireError(code: .unsupported, message: "app messages unavailable")
    }
    public func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage> {
        AsyncStream { $0.finish() }
    }
    public func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        throw LiveViewTerminated(reason: .unsupported)
    }
    public func snapshot(
        _ id: SessionID,
        sinceSeq: UInt64?,
        includeDescendantApprovals: Bool
    ) async -> SessionSnapshot? {
        guard let own = await snapshot(id, sinceSeq: sinceSeq) else { return nil }
        guard includeDescendantApprovals else {
            return SessionSnapshot(
                summary: own.summary, recentEvents: own.recentEvents,
                pendingApprovals: own.pendingApprovals, cursor: own.cursor,
                toolSummaries: own.toolSummaries, treePendingApprovals: nil)
        }
        var byID = Dictionary(
            own.pendingApprovals.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for descendant in await descendantSessions(of: id) {
            for request in await pendingApprovals(for: descendant) { byID[request.id] = request }
        }
        let tree = byID.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.rawValue < $1.id.rawValue
        }
        return SessionSnapshot(
            summary: own.summary, recentEvents: own.recentEvents,
            pendingApprovals: own.pendingApprovals, cursor: own.cursor,
            toolSummaries: own.toolSummaries, treePendingApprovals: tree)
    }
    public func descendantSessions(of id: SessionID) async -> [SessionID] {
        WorkerSessionTree(await sessionSummaries()).descendants(of: id)
    }
    /// Legacy conformers answer through the snapshot they already implement — identical content,
    /// so behavior is unchanged; a host that can read its approval table directly overrides this.
    public func pendingApprovals(for id: SessionID) async -> [ApprovalRequest] {
        await snapshot(id, sinceSeq: nil)?.pendingApprovals ?? []
    }
    public func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    public func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
        -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? { nil }
    public func transcriptSource(_ id: SessionID, afterSeq: UInt64) async -> TranscriptServe? {
        guard let served = await transcriptEvents(id, afterSeq: afterSeq) else { return nil }
        return TranscriptServe(
            header: served.header, revertEpoch: served.revertEpoch,
            events: TranscriptArrayEventSource(served.events))
    }
    public func peerSummaries() async -> [PeerSummary] { [] }
    /// Default: no declared channel, so the channel gate is a no-op (test/minimal hosts).
    public var releaseChannel: ReleaseChannel? { get async { nil } }
    public var localAddresses: PeerAddresses? { get async { nil } }
    public func approveMacPairing(
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome { .approved }
    public func decideInboundPairing(_ ask: InboundPairingAsk) async -> InboundPairingDecision {
        switch await approveMacPairing(
            deviceID: ask.deviceID, label: ask.label, staticPublicKey: ask.staticPublicKey)
        {
        case .approved: return .member
        case .declined: return .declined
        case .busy: return .busy
        }
    }
    public func guestProjectKeys() async -> [GuestProjectKey] { [] }
    public func meshPeersChanged() async {}
    public func meshRoster() async -> MeshRosterPush { MeshRosterPush() }
    public func mergeMeshRoster(_ push: MeshRosterPush, from deviceID: String) async {}
    public func mintPairingCode() async -> String? { nil }
    public func cancelPairingCode() async {}
    public func respondToMacPairing(deviceID: String, requestID: UUID?, approve: Bool) async {}

    public func receiveTransferOffer(_ offer: TransferOffer, from deviceID: String) async -> [HostMsg] {
        [.transferReject(TransferReject(
            transferID: offer.transferID, reason: .internalError,
            message: "This device can't receive session transfers."))]
    }
    public func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg] { [] }
    public func receiveTransferCommit(_ transferID: String) async -> [HostMsg] {
        [.transferReject(TransferReject(transferID: transferID, reason: .internalError))]
    }
    public func receiveTransferCancel(_ transferID: String) async {}
    public func transferSession(_ id: SessionID, to destinationDeviceID: String) async throws {
        throw SessionTransferError.rejected(
            .internalError, message: "This device can't move sessions.")
    }

    public func receiveIntelligenceResult(
        _ result: WireIntelligenceResult, from deviceID: String
    ) async {}
    public func intelligenceWorkerConnected(
        deviceID: String, connectionID: String, profile: IntelligenceWorkerProfile,
        send: @escaping @Sendable (WireIntelligenceRequest) async -> Void
    ) async {}
    public func intelligenceWorkerDisconnected(deviceID: String, connectionID: String) async {}
    public func receiveCredentialManifest(
        _ manifest: CredentialManifest, from deviceID: String
    ) async {}
    public func receiveCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String
    ) async {}

    public func runnerPoolCredential() async -> WireRunnerPoolCredential? { nil }

    public func credentialNeed() async -> WireCredentialNeed? { nil }

    public func receiveCredentialRevocation(
        _ tombstones: [CredentialTombstone], from deviceID: String
    ) async {}

    public func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        throw WireError(code: .unsupported, message: "This host can't create projects.")
    }

    public func createProject(
        _ request: WireCreateProjectRequest, from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        try await createProject(request)
    }

    public func castTips() async -> [CastTip] { [] }
    public func castCatchUp(origin: String, channel: String, afterSeq: UInt64) async -> [CastCatchUp] { [] }

    public func receiveComposerTyping(_ typing: WireComposerTyping, from deviceID: String) async {}

    public func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String
    ) async -> WireChatStarted {
        WireChatStarted(requestID: requestID, error: "This host can't accept mesh dispatches.")
    }

    public func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String, from sourceDeviceID: String
    ) async -> WireChatStarted {
        await startChatAcknowledged(request, requestID: requestID)
    }

    public func startChatDirect(
        _ request: StartChatRequest, requestID: String, from requestingDeviceID: String
    ) async -> WireChatStarted {
        do {
            try await startChat(request)
            // Started, but this bridge never learned the id — the outcome still beats silence.
            return WireChatStarted(requestID: requestID)
        } catch let wire as WireError {
            return WireChatStarted(requestID: requestID, error: wire.message)
        } catch {
            return WireChatStarted(requestID: requestID, error: "\(error)")
        }
    }

    public var syncedSettings: SyncedSettings { get async { .default } }
    public func updateSyncedSettings(_ settings: SyncedSettings) async {}

    public func beginAgentLogin(
        _ request: WireAgentLoginBegin, from deviceID: String,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) async {
        await send(.agentLoginResult(WireAgentLoginResult(
            requestID: request.requestID, error: "This host can't broker agent sign-in.")))
    }
    public func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {}
    public func cancelAgentLogin(requestID: String) async {}
    public func providerAuthStatuses() async -> [WireProviderAuthStatus] { [] }
}

public struct WorkerSessionTree: Sendable {
    private let summaries: [SessionID: WireSessionSummary]

    /// The input is a wire list from a peer, not a local invariant: a duplicated session id must
    /// not trap the whole host. Last one wins, matching how a mirrored list is applied elsewhere.
    public init(_ summaries: [WireSessionSummary]) {
        self.summaries = Dictionary(
            summaries.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    public func contains(_ sessionID: SessionID, inSubtreeOf ancestorID: SessionID) -> Bool {
        if sessionID == ancestorID { return true }
        var cursor: SessionID? = sessionID
        var visited: Set<SessionID> = []
        while let current = cursor, visited.insert(current).inserted,
              let summary = summaries[current]
        {
            if summary.workerRootSessionID == ancestorID || summary.workerParentSessionID == ancestorID {
                return true
            }
            cursor = summary.workerParentSessionID
        }
        return false
    }

    public func descendants(of ancestorID: SessionID) -> [SessionID] {
        summaries.keys
            .filter { $0 != ancestorID && contains($0, inSubtreeOf: ancestorID) }
            .sorted { $0.rawValue < $1.rawValue }
    }
}

/// The wire `SessionSummary` lives in HydrangeaProtocol but collides by name with the app's
/// own view-model `SessionSummary`; alias it so host code is unambiguous.
public typealias WireSessionSummary = HydrangeaProtocol.SessionSummary

/// A host-side change worth pushing to subscribers. `SyncHost` translates these into
/// `HostMsg`s, filtered by each connection's subscriptions and verbosity.
public enum HostBroadcast: Sendable {
    case events(SessionID, [AgentEvent])
    case approvalRequested(ApprovalRequest)
    case approvalResolved(ApprovalResolved)
    case sessionUpdated(WireSessionSummary)
    /// The session *list* changed in a way `sessionUpdated` can't express — a deletion.
    /// Clients replace their mirrored list wholesale (the same `HostMsg.sessionList` they
    /// seed from on connect), so a removed row disappears without waiting for a reconnect.
    case sessionList([WireSessionSummary])
    case dashboard(DashboardSnapshot)
    /// The current collapsed Bash summary lines for a session changed (mesh session sync) — the
    /// owner (re)computed them for the session it has open. `SyncHost` fans this out to that
    /// session's subscribers as `HostMsg.toolSummaries` so peer viewers can resolve the loading
    /// placeholder on each card without recomputing the model work themselves.
    case toolSummaries(SessionID, [ToolSummaryLine])
    /// A session's transcript was truncated in place — the owner reverted (undid) the chat to just
    /// before a prior message (undo). `SyncHost` fans this out to *every* connected device as
    /// `HostMsg.transcriptReverted` — not just this session's live subscribers — so any device that
    /// holds a stored copy (a peer Mac's proactive mirror, a phone's offline cache) *shrinks* it to
    /// the new tip instead of resurrecting the reverted tail on its next open. `throughSeq` is the
    /// transcript's new tip (0 ⇒ the whole transcript was cleared). `revertEpoch` is the session's
    /// revert count *after* this revert — receivers record it as their held epoch so the next
    /// reconcile pass knows their truncated copy converged (SessionSummary.revertEpoch).
    case transcriptReverted(SessionID, throughSeq: UInt64, revertEpoch: UInt64?)
    /// A Mac is mid-pairing and needs allow/deny (mesh P4) — fanned out to control-scope clients so
    /// the phone that shared the join code can approve it (`HostMsg.macPairRequested`).
    case macPairRequested(WireMacPairRequest)
    /// The pending Mac-pair was answered/withdrawn — clients dismiss the forwarded prompt.
    case macPairResolved(deviceID: String, approved: Bool)
    /// A batch of mesh casts to fan out (mesh casting) — a local publish, or the freshly
    /// inserted subset of a peer's casts being re-forwarded. Per-connection filtering (client
    /// opt-in, channel scope, echo suppression) happens in `ConnectionHandler.deliver`.
    case casts([WireCast])
    /// The account-level synced settings changed (`SyncedSettings`) — fanned out to every
    /// connected device as `HostMsg.settings` so the mesh converges on one truth (the value
    /// also rides `Welcome.settings` at connect time).
    case settings(SyncedSettings)
    /// The Intelligence routes were re-resolved — a provider connected or signed out, a quota
    /// window filled or reset, an incident opened or cleared. Fanned out as
    /// `HostMsg.intelligenceCatalog` to every routing-capable client so a rail that has been on
    /// screen for hours still previews the model the host would actually pick (the connect-time
    /// value rides `Welcome.intelligence`).
    case intelligenceCatalog(WireIntelligenceCatalog)
    /// This host produced a new Hydrangea manifest (HYDRANGEA_SHARDING §8.2 step 1) — fanned out as
    /// `HostMsg.hydrangeaHeadAdvanced` to clients that advertised `canMirrorHydrangea` (Macs and
    /// runners; never phones, D13). Mirrors pull-fetch what they lack; a missed push is healed
    /// by the reconcile pass (heads are state).
    case hydrangeaHeadAdvanced(HydrangeaHead)
    /// This host's Hydrangea storage posture changed. Mirror-capable clients use it to refresh
    /// their live peer presence and durable offline observation.
    case hydrangeaStorageChanged(WireHydrangeaStoragePresence)
    /// This host — as a lock authority — appended to a project's lock ledger (HYDRANGEA_SHARDING
    /// §17.5): fanned out as `HostMsg.hydrangeaLockLedgerAdvanced` to `canMirrorHydrangea` clients,
    /// which chain-sync the `lock` stream and re-fold. A missed push heals on reconcile.
    case hydrangeaLockLedgerAdvanced(HydrangeaHead)
}
