import Foundation
import HydrangeaProtocol
import HydrangeaContinuity

/// The app-supplied Stage-E placement facts for one peer. Presence ownership moves into the node
/// in Stage G; until then this value keeps the scheduling boundary explicit and serializable.
public struct HydrangeaDispatchCandidate: Codable, Sendable, Equatable {
    public let hostID: String
    public let presence: RunnerPresence
    public let live: Bool
    public let canAcknowledgeDispatch: Bool
    /// The peer's *Welcome* `canMaterializeProjects`, which is the receive-direction bit and is
    /// deliberately separate from the presence card's send-direction one.
    public let welcomeCanMaterializeProjects: Bool
    public let projectionHostIsReady: Bool
    public let heldPinnedState: MeshDispatchScorer.HeldPinnedState

    public init(
        hostID: String,
        presence: RunnerPresence,
        live: Bool,
        canAcknowledgeDispatch: Bool,
        welcomeCanMaterializeProjects: Bool = false,
        projectionHostIsReady: Bool = true,
        heldPinnedState: MeshDispatchScorer.HeldPinnedState = .unknown
    ) {
        self.hostID = hostID
        self.presence = presence
        self.live = live
        self.canAcknowledgeDispatch = canAcknowledgeDispatch
        self.welcomeCanMaterializeProjects = welcomeCanMaterializeProjects
        self.projectionHostIsReady = projectionHostIsReady
        self.heldPinnedState = heldPinnedState
    }

    private enum CodingKeys: String, CodingKey {
        case hostID, presence, live, canAcknowledgeDispatch
        case welcomeCanMaterializeProjects, projectionHostIsReady, heldPinnedState
    }

    /// The three slice-3 facts default to their *compatibility* values, not their production
    /// ones. Production snapshots always pass every value explicitly; an old parked or embedder
    /// row is re-derived before ranking, so these defaults are never fresh authority.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try c.decode(String.self, forKey: .hostID)
        presence = try c.decode(RunnerPresence.self, forKey: .presence)
        live = try c.decode(Bool.self, forKey: .live)
        canAcknowledgeDispatch = try c.decode(Bool.self, forKey: .canAcknowledgeDispatch)
        welcomeCanMaterializeProjects =
            try c.decodeIfPresent(Bool.self, forKey: .welcomeCanMaterializeProjects) ?? false
        projectionHostIsReady =
            try c.decodeIfPresent(Bool.self, forKey: .projectionHostIsReady) ?? true
        heldPinnedState = try c.decodeIfPresent(
            MeshDispatchScorer.HeldPinnedState.self, forKey: .heldPinnedState) ?? .unknown
    }

    /// Omits each new key at its default so a candidate carrying no slice-3 facts encodes to the
    /// byte-identical legacy object.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostID, forKey: .hostID)
        try c.encode(presence, forKey: .presence)
        try c.encode(live, forKey: .live)
        try c.encode(canAcknowledgeDispatch, forKey: .canAcknowledgeDispatch)
        if welcomeCanMaterializeProjects {
            try c.encode(true, forKey: .welcomeCanMaterializeProjects)
        }
        if !projectionHostIsReady {
            try c.encode(false, forKey: .projectionHostIsReady)
        }
        if heldPinnedState != .unknown {
            try c.encode(heldPinnedState, forKey: .heldPinnedState)
        }
    }
}

/// A caller-supplied placement snapshot. The node derives production placement from its own cast
/// ingress and peer state; this optional carrier remains for an embedder that has its own.
public struct HydrangeaDispatchContext: Codable, Sendable, Equatable {
    public let candidates: [HydrangeaDispatchCandidate]
    public let excludedHostIDs: [String]
    public let originDeviceID: String

    public init(
        candidates: [HydrangeaDispatchCandidate],
        excludedHostIDs: [String],
        originDeviceID: String
    ) {
        self.candidates = candidates
        self.excludedHostIDs = Array(Set(excludedHostIDs)).sorted()
        self.originDeviceID = originDeviceID
    }
}

/// One chat the node should place. The project descriptor and clone facts are deliberately carried
/// with the request during Stage E because the node does not own the app's project table.
public struct HydrangeaChatDispatch: Codable, Sendable, Equatable {
    public let projectID: ProjectID
    public let projectName: String
    public let project: ProjectDescriptor
    public let cloneURL: String?
    public let cloneBranch: String?
    public let message: String
    public let model: String?
    public let effort: String?
    public let auto: Bool?
    public let reveal: Bool
    /// The origin device's "SSH over cloudflared" setting for this project, passed straight to
    /// `StartChatRequest.sshOverCloudflared` so the session tunnels wherever it lands. Optional
    /// with the same meaning as on the wire — `nil` says nothing and leaves the accepting host's
    /// own value alone — which is also what a dispatch record parked before this field existed
    /// decodes to, since synthesized `Codable` reads an optional with `decodeIfPresent`.
    public let sshOverCloudflared: Bool?
    public let context: HydrangeaDispatchContext?
    /// The captured project's Hydrangea identity. Equal to `materializationPin.projectUUID` on
    /// every new capture; optional only so a row parked before slice 3 still decodes.
    public let projectUUID: UUID?
    /// Equal to `materializationPin.headBranch` on every new capture.
    public let headBranch: String?
    /// The exact origin checkout this dispatch may be reproduced from. Nonnil only after the §4.1
    /// capture barrier succeeded; a nil pin disables the materializer tier entirely.
    public let materializationPin: HydrangeaMaterializationPin?
    /// `true` exactly when `materializationPin != nil` on a new capture.
    public let hasDurableHeads: Bool
    /// Environment classes the chat is expected to need, from the project's recent use. Placement
    /// prefers a host with free capacity of them, inside the acquisition tier `rank` already
    /// picked (HYDRANGEA_RUNNER §4.1). A tie-break only: empty ranks exactly as before.
    public let environmentDemand: Set<EnvironmentClass>
    /// Passed straight to `StartChatRequest.fastMode`.
    public let fastMode: Bool?

    public init(
        projectID: ProjectID,
        projectName: String,
        project: ProjectDescriptor,
        cloneURL: String?,
        cloneBranch: String?,
        message: String,
        model: String? = nil,
        effort: String? = nil,
        auto: Bool? = nil,
        reveal: Bool = true,
        sshOverCloudflared: Bool? = nil,
        context: HydrangeaDispatchContext? = nil,
        projectUUID: UUID? = nil,
        headBranch: String? = nil,
        materializationPin: HydrangeaMaterializationPin? = nil,
        hasDurableHeads: Bool = false,
        environmentDemand: Set<EnvironmentClass> = [],
        fastMode: Bool? = nil
    ) {
        self.projectID = projectID
        self.projectName = projectName
        self.project = project
        self.cloneURL = cloneURL
        self.cloneBranch = cloneBranch
        self.message = message
        self.model = model
        self.effort = effort
        self.auto = auto
        self.reveal = reveal
        self.sshOverCloudflared = sshOverCloudflared
        self.context = context
        self.projectUUID = projectUUID
        self.headBranch = headBranch
        self.materializationPin = materializationPin
        self.hasDurableHeads = hasDurableHeads
        self.environmentDemand = environmentDemand
        self.fastMode = fastMode
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, projectName, project, cloneURL, cloneBranch, message
        case model, effort, auto, reveal, sshOverCloudflared, context
        case projectUUID, headBranch, materializationPin, hasDurableHeads
        case environmentDemand, fastMode
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try c.decode(ProjectID.self, forKey: .projectID)
        projectName = try c.decode(String.self, forKey: .projectName)
        project = try c.decode(ProjectDescriptor.self, forKey: .project)
        cloneURL = try c.decodeIfPresent(String.self, forKey: .cloneURL)
        cloneBranch = try c.decodeIfPresent(String.self, forKey: .cloneBranch)
        message = try c.decode(String.self, forKey: .message)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto)
        reveal = try c.decode(Bool.self, forKey: .reveal)
        sshOverCloudflared = try c.decodeIfPresent(Bool.self, forKey: .sshOverCloudflared)
        context = try c.decodeIfPresent(HydrangeaDispatchContext.self, forKey: .context)
        projectUUID = try c.decodeIfPresent(UUID.self, forKey: .projectUUID)
        headBranch = try c.decodeIfPresent(String.self, forKey: .headBranch)
        materializationPin = try c.decodeIfPresent(
            HydrangeaMaterializationPin.self, forKey: .materializationPin)
        hasDurableHeads = try c.decodeIfPresent(Bool.self, forKey: .hasDurableHeads) ?? false
        // A class a later build added is skipped rather than failing a parked dispatch.
        environmentDemand = Set(
            (try c.decodeIfPresent([String].self, forKey: .environmentDemand) ?? [])
                .compactMap(EnvironmentClass.init(rawValue:)))
        fastMode = try c.decodeIfPresent(Bool.self, forKey: .fastMode)
    }

    /// Reproduces the old synthesized form for every old field — required keys encoded, optionals
    /// via `encodeIfPresent` — then appends the new optionals and the true-only flag, so a
    /// pinless dispatch is byte-identical to one parked before slice 3.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(projectName, forKey: .projectName)
        try c.encode(project, forKey: .project)
        try c.encodeIfPresent(cloneURL, forKey: .cloneURL)
        try c.encodeIfPresent(cloneBranch, forKey: .cloneBranch)
        try c.encode(message, forKey: .message)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encodeIfPresent(auto, forKey: .auto)
        try c.encode(reveal, forKey: .reveal)
        try c.encodeIfPresent(sshOverCloudflared, forKey: .sshOverCloudflared)
        try c.encodeIfPresent(fastMode, forKey: .fastMode)
        try c.encodeIfPresent(context, forKey: .context)
        try c.encodeIfPresent(projectUUID, forKey: .projectUUID)
        try c.encodeIfPresent(headBranch, forKey: .headBranch)
        try c.encodeIfPresent(materializationPin, forKey: .materializationPin)
        if hasDurableHeads {
            try c.encode(true, forKey: .hasDurableHeads)
        }
        if !environmentDemand.isEmpty {
            try c.encode(environmentDemand.sorted(), forKey: .environmentDemand)
        }
    }
}

public struct HydrangeaDispatchLanding: Codable, Sendable, Equatable {
    public let hostID: String
    public let sessionID: SessionID
    public let projectID: ProjectID
    /// The compatibility projection of `acquisition`, retained and still encoded. A landing with
    /// `acquisition == nil` came from before slice 3 and is interpreted through this alone.
    public let cloned: Bool
    public let isCloudRunner: Bool
    /// How the destination came to hold the project. Nonnil on every new landing, where
    /// `cloned == (acquisition == .cloned)`.
    public let acquisition: HydrangeaProjectAcquisition?

    public init(
        hostID: String,
        sessionID: SessionID,
        projectID: ProjectID,
        cloned: Bool,
        isCloudRunner: Bool,
        acquisition: HydrangeaProjectAcquisition? = nil
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.projectID = projectID
        self.cloned = cloned
        self.isCloudRunner = isCloudRunner
        self.acquisition = acquisition
    }

    private enum CodingKeys: String, CodingKey {
        case hostID, sessionID, projectID, cloned, isCloudRunner, acquisition
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try c.decode(String.self, forKey: .hostID)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        projectID = try c.decode(ProjectID.self, forKey: .projectID)
        cloned = try c.decode(Bool.self, forKey: .cloned)
        isCloudRunner = try c.decode(Bool.self, forKey: .isCloudRunner)
        acquisition = try c.decodeIfPresent(
            HydrangeaProjectAcquisition.self, forKey: .acquisition)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostID, forKey: .hostID)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(cloned, forKey: .cloned)
        try c.encode(isCloudRunner, forKey: .isCloudRunner)
        try c.encodeIfPresent(acquisition, forKey: .acquisition)
    }
}

public enum HydrangeaDispatchRefusal: String, Codable, Sendable, Equatable {
    case unidentifiableRepository
    case noDurableQueue
}

public enum HydrangeaDispatchResult: Codable, Sendable, Equatable {
    case landed(HydrangeaDispatchLanding)
    case parked(recordID: String)
    case refused(HydrangeaDispatchRefusal)
}

/// Local-only progress for a fresh dispatch. It is deliberately not a wire message: the origin
/// already owns the placeholder card and only needs to know which side effect the node is about
/// to attempt. Existing callers pass no observer and retain exactly the previous behavior.
public enum HydrangeaDispatchProgress: Sendable, Equatable {
    case acquiring(hostID: String, acquisition: HydrangeaProjectAcquisition)
    case starting(hostID: String)
    case waitingForHost
}

/// The Stage-E context for one already-parked record. The node treats these as advisory by id: a
/// disk record with no supplied context is skipped, and a context whose record vanished is ignored.
/// This closes the snapshot/read race without dropping or blindly attempting work.
public struct HydrangeaQueuedDispatchContext: Codable, Sendable, Equatable {
    public let recordID: String
    public let chat: HydrangeaChatDispatch

    public init(recordID: String, chat: HydrangeaChatDispatch) {
        self.recordID = recordID
        self.chat = chat
    }
}

public struct HydrangeaQueuedDispatchResolution: Codable, Sendable, Equatable {
    public let recordID: String
    public let landing: HydrangeaDispatchLanding

    public init(recordID: String, landing: HydrangeaDispatchLanding) {
        self.recordID = recordID
        self.landing = landing
    }
}

/// The exact side effect a dispatch has committed to on one host, written to the durable row
/// *before* it is sent. Its whole purpose is that a request which may or may not have been carried
/// out is replayable verbatim against the same host.
struct HydrangeaDispatchAssignment: Sendable, Equatable {
    let hostID: String
    let createRequest: WireCreateProjectRequest?
    let startRequest: StartChatRequest?
    let acquisition: HydrangeaProjectAcquisition?
    let isCloudRunner: Bool
}

/// The three-way outcome §4.2 requires of every dispatch side effect. The distinction that matters
/// is `terminal` vs `ambiguous`: only an explicit refusal proves the side effect did not happen and
/// so licenses ranking another host. A transport failure proves nothing and parks instead.
enum HydrangeaDispatchAttempt<Value: Sendable>: Sendable {
    case succeeded(Value)
    case terminal
    case ambiguous
}

public extension HydrangeaNode {
    /// Place a fresh chat, parking it durably when no candidate accepts it.
    ///
    /// The durable row is written *before* the first side effect (§4.2), because an acquisition
    /// or start that times out twice is ambiguous rather than failed and has to record the host
    /// it is stuck to. A successful placement removes the row again, so the parked queue still
    /// only ever holds work that has not landed.
    func dispatch(chat: HydrangeaChatDispatch) async -> HydrangeaDispatchResult {
        await dispatch(chat: chat, progress: nil)
    }

    func dispatch(
        chat: HydrangeaChatDispatch,
        progress: (@Sendable (HydrangeaDispatchProgress) async -> Void)?
    ) async -> HydrangeaDispatchResult {
        await acquireDispatchOperation()
        defer { releaseDispatchOperation() }

        let intentID = UUID().uuidString
        let createdAt = serverDependencies.clock.now()
        let durable = await persistDispatchAssignment(
            intentID: intentID, chat: chat, createdAt: createdAt, assignment: nil)
        if let landing = await attemptDispatch(
            chat, intentID: intentID, createdAt: createdAt, durable: durable,
            progress: progress) {
            if durable { try? await dispatchStore.removeMeshDispatch(id: intentID) }
            return .landed(landing)
        }
        return durable ? .parked(recordID: intentID) : .refused(.noDurableQueue)
    }

    /// Drain the durable queue once. Contexts are advisory by record id: records that appeared
    /// after the app snapshot are left queued, while stale contexts are ignored. Project-orphan
    /// deletion is app-owned in Stage E and occurs while that context snapshot is assembled.
    func drainParkedDispatches(
        contexts: [HydrangeaQueuedDispatchContext]
    ) async -> [HydrangeaQueuedDispatchResolution] {
        guard beginDispatchOperationIfIdle() else {
            // A requested drain (`requestDispatchDrain`) that finds a dispatch in progress is not
            // lost: `releaseDispatchOperation` asks for it again once the operation goes idle. A
            // direct call with no requested drain running stays a plain no-op.
            if dispatchDrainTask != nil { dispatchDrainAwaitsOperation = true }
            return []
        }
        defer { releaseDispatchOperation() }

        let supplied = Dictionary(
            contexts.map { ($0.recordID, $0.chat) },
            uniquingKeysWith: { first, _ in first })
        let queued = (try? await dispatchStore.queuedMeshDispatches()) ?? []
        var resolutions: [HydrangeaQueuedDispatchResolution] = []
        for record in queued {
            guard let chat = supplied[record.id],
                  chat.projectID == record.projectID,
                  chat.message == record.message,
                  chat.model == record.model,
                  chat.effort == record.effort,
                  chat.auto == record.auto
            else { continue }

            let placed: HydrangeaDispatchLanding?
            if record.assignedHostID != nil {
                // Already assigned by an ambiguous side effect: reconcile the exact persisted
                // request with its sticky host (§4.2). No recapture, no ranking, and no request
                // rebuilt out of mutable project state.
                placed = await resumeStickyDispatch(record, chat: chat)
            } else {
                // A parked pin is not immortal authority: rerun the §4.1 capture barrier before
                // any new ranking, and route only on what it returns.
                switch await recaptureForDispatch(chat) {
                case .retryLater:
                    continue
                case .terminal:
                    try? await dispatchStore.removeMeshDispatch(id: record.id)
                    continue
                case .recaptured(let recaptured):
                    placed = await attemptDispatch(
                        recaptured,
                        intentID: record.id,
                        createdAt: record.createdAt,
                        durable: true)
                }
            }
            guard let landing = placed else { continue }
            do {
                try await dispatchStore.removeMeshDispatch(id: record.id)
            } catch {
                continue
            }
            resolutions.append(HydrangeaQueuedDispatchResolution(
                recordID: record.id,
                landing: landing))
        }
        return resolutions
    }

    /// Node-owned trigger surface. The temporary migration port supplies only project descriptors
    /// and orphan decisions; peer scoring facts always come from node ingress.
    func drainParkedDispatches() async -> [HydrangeaQueuedDispatchResolution] {
        let port = serverDependencies.clientDependencies.castMigrationPort
        let contexts = await port.queuedDispatchContexts()
        let resolutions = await drainParkedDispatches(contexts: contexts)
        await port.didResolveQueuedDispatches(resolutions)
        return resolutions
    }

    func parkedDispatchCount() async -> Int {
        ((try? await dispatchStore.queuedMeshDispatches()) ?? []).count
    }

    func removeParkedDispatches(projectID: ProjectID) async {
        try? await dispatchStore.removeMeshDispatches(projectID: projectID)
    }
}

extension HydrangeaNode {
    /// The inbound acknowledged-start seam. Acceptance remains entirely host-owned inside the
    /// delegate; the node neither reads settings nor manufactures a request id.
    func dispatch(
        chat request: StartChatRequest,
        requestID: String,
        from sourceDeviceID: String
    ) async -> WireChatStarted {
        guard let dispatch = delegates.dispatch else {
            return WireChatStarted(
                requestID: requestID,
                error: "This host can't accept mesh dispatches.")
        }
        guard !sourceDeviceID.isEmpty else {
            return WireChatStarted(
                requestID: requestID,
                error: "Unauthenticated mesh dispatch.")
        }
        return await dispatch.runDispatchedChat(
            request, requestID: requestID, from: sourceDeviceID)
    }

    /// The inbound materialization seam. Only a request carrying `materialize` is routed here;
    /// the authenticated sending device comes from the connection and the payload cannot name it.
    func materializeProject(
        _ request: WireCreateProjectRequest,
        from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        guard let dispatch = delegates.dispatch else {
            throw WireError(
                code: .unsupported, message: "This host can't materialize projects.")
        }
        guard !sourceDeviceID.isEmpty else {
            throw WireError(
                code: .unauthorized, message: "Unauthenticated materialization request.")
        }
        guard await dispatch.canMaterializeProjectsNow() else {
            throw WireError(
                code: .unsupported,
                message: HydrangeaDispatchRefusalClass.transientPrefix
                    + "This host is temporarily unavailable for project materialization.")
        }
        return try await dispatch.materializeProject(request, from: sourceDeviceID)
    }

    private var dispatchStore: any MeshDispatchPersisting {
        // `.full` construction guarantees this witness. Other profiles can call the public API,
        // so retain a fail-closed fallback rather than force-casting an optional capability.
        delegates.dispatch?.dispatchStore ?? UnavailableMeshDispatchStore.shared
    }

    /// RPC budgets frozen by slice-3 §4.2. Materialization matches the existing large clone
    /// budget; the plain-clone arm keeps the budget it has always had.
    public static let materializeBudgetSeconds = 900.0
    public static let cloneBudgetSeconds = 180.0
    static let startBudgetSeconds = 300.0
    static let startRetryBudgetSeconds = 30.0

    /// One deterministic ID per `(dispatch intent, host, acquisition mode, pin)`. Repeated
    /// transport attempts for the same side effect reuse it, which is what lets the destination
    /// treat a retry as the same acquisition; a different pin or a clone fallback gets a
    /// different one. Never a fresh UUID minted inside a retry loop.
    static func acquisitionRequestID(
        intentID: String,
        hostID: String,
        mode: String,
        pin: HydrangeaMaterializationPin?
    ) -> String {
        let digest = pin.map {
            [$0.projectUUID.uuidString, $0.history.writerDeviceID, $0.history.manifestID,
             String($0.history.snapshotSeq), $0.rootCheckout.writerDeviceID,
             $0.rootCheckout.manifestID, String($0.rootCheckout.snapshotSeq),
             $0.headBranch, $0.headTipSHA].joined(separator: "/")
        } ?? "-"
        // FNV-1a, not `Hasher`: the latter is seeded per process, so a retry after a relaunch
        // would derive a different ID for the same side effect and lose idempotency.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(hostID)\u{1}\(mode)\u{1}\(digest)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return "\(intentID)-\(mode)-\(String(hash, radix: 16))"
    }

    /// Origin first, then every candidate whose folded evidence says it holds this exact pin —
    /// checked out (applied proof) or only mirrored in its shard store (complete residency). Both
    /// can serve the whole closure, so either spares the origin's uplink.
    private static func sourceCandidates(
        originDeviceID: String,
        destinationHostID: String,
        candidates: [MeshDispatchScorer.Candidate]
    ) -> [String] {
        var seen: Set<String> = [destinationHostID]
        var ordered: [String] = []
        let holders = candidates
            .filter { $0.heldPinnedState == .complete || $0.shardResidency == .complete }
            .map(\.hostID)
            .sorted()
        for hostID in [originDeviceID] + holders where seen.insert(hostID).inserted {
            ordered.append(hostID)
        }
        return ordered
    }

    func placementFacts(
        pin: HydrangeaMaterializationPin?
    ) async -> HydrangeaPlacementFacts {
        guard let dispatch = delegates.dispatch else { return .unobserved }
        return await dispatch.placementFacts(pin: pin)
    }

    /// A node with no dispatch delegate has no capture barrier to rerun, which is exactly the
    /// pinless legacy route: take the parked request as it stands.
    private func recaptureForDispatch(
        _ chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchRecapture {
        guard let dispatch = delegates.dispatch else { return .recaptured(chat) }
        return await dispatch.recaptureForDispatch(chat)
    }

    @discardableResult
    private func persistDispatchAssignment(
        intentID: String,
        chat: HydrangeaChatDispatch,
        createdAt: Date,
        assignment: HydrangeaDispatchAssignment?,
        durable: Bool = true
    ) async -> Bool {
        guard durable else { return false }
        do {
            // Same durable ID, so this is an atomic replacement of the parked row rather than a
            // second row for the same intent.
            try await dispatchStore.enqueueMeshDispatch(MeshDispatchRecord(
                id: intentID,
                projectID: chat.projectID,
                message: chat.message,
                model: chat.model,
                effort: chat.effort,
                auto: chat.auto,
                createdAt: createdAt,
                assignedHostID: assignment?.hostID,
                assignedCreateRequest: assignment?.createRequest,
                assignedStartRequest: assignment?.startRequest,
                assignedAcquisition: assignment?.acquisition,
                assignedIsCloudRunner: assignment.map(\.isCloudRunner)))
            return true
        } catch {
            return false
        }
    }

    private func attemptDispatch(
        _ chat: HydrangeaChatDispatch,
        intentID: String,
        createdAt: Date,
        durable: Bool,
        progress: (@Sendable (HydrangeaDispatchProgress) async -> Void)? = nil
    ) async -> HydrangeaDispatchLanding? {
        guard let originDeviceID = serverDependencies.ownerDeviceIDProvider.value()
                ?? chat.context?.originDeviceID
        else { return nil }

        let pin = chat.materializationPin
        let facts = await placementFacts(pin: pin)
        let nodeCandidates = dispatchCandidates(facts: facts)
        // An embedder-supplied snapshot is re-derived against the same facts rather than trusted
        // for the three slice-3 values, whose decode defaults are compatibility, not authority.
        let requestCandidates = chat.context?.candidates.map {
            MeshDispatchScorer.Candidate(
                hostID: $0.hostID,
                presence: $0.presence,
                live: $0.live,
                canAcknowledgeDispatch: $0.canAcknowledgeDispatch,
                welcomeCanMaterializeProjects:
                    facts.materializeCapableHostIDs.contains($0.hostID),
                projectionHostIsReady: facts.readyHostIDs?.contains($0.hostID) ?? true,
                heldPinnedState: facts.heldPinnedStateByHost[$0.hostID] ?? .unknown,
                originCanSupplyProjectKey: facts.keySupplyHostIDs.contains($0.hostID),
                shardResidency: facts.shardResidencyByHost[$0.hostID] ?? .unknown)
        } ?? []
        let candidates = nodeCandidates.isEmpty ? requestCandidates : nodeCandidates

        var excluded = Set(chat.context?.excludedHostIDs ?? [])
        excluded.insert(originDeviceID)
        // Hosts whose materialization failed terminally. They stay eligible to clone, but only
        // behind every other host (tier 3); the destination itself never falls back to Git.
        var materializeExcluded: Set<String> = []
        var loggedMisses: Set<String> = []

        while let pick = MeshDispatchScorer.rank(
            candidates: candidates,
            project: chat.project,
            backend: nil,
            excluding: excluded,
            materializeExcluding: materializeExcluded,
            cloneURL: chat.cloneURL,
            pin: pin,
            mode: .dispatch,
            demand: chat.environmentDemand
        ).first {
            let hostID = pick.hostID
            if pin != nil, case .clone = pick.acquisition {
                logMaterializerMisses(
                    candidates: candidates, chat: chat, pin: pin, excluding: excluded,
                    materializeExcluding: materializeExcluded, pickedHostID: hostID,
                    logged: &loggedMisses)
            }
            let isCloudRunner =
                candidates.first { $0.hostID == hostID }?.presence.kind == .cloud
            let targetProjectID: ProjectID
            let acquisition: HydrangeaProjectAcquisition
            var createRequest: WireCreateProjectRequest?

            switch pick.acquisition {
            case .holder(let projectID):
                // The holder tier never creates or clones: the destination resolves its own
                // applied-pin record from the start request.
                targetProjectID = projectID
                acquisition = .held

            case .materialize:
                // `existingProjectID` is deliberately unused: adoption is the destination's own
                // decision from the descriptor it already has, and a project ID minted on this
                // host is not one the destination can be told to reuse.
                guard let pin else {
                    excluded.insert(hostID)
                    continue
                }
                let acquisitionID = Self.acquisitionRequestID(
                    intentID: intentID, hostID: hostID, mode: "materialize", pin: pin)
                // A key-supply host reached this tier only because this origin offered to seal it
                // the keys (§5.1). If the host no longer will (consent withdrawn, key gone), the
                // destination could only fail, so demote it here instead of asking.
                var sealedKeys: [WireHydrangeaSealedProjectKey] = []
                if facts.keySupplyHostIDs.contains(hostID) {
                    sealedKeys = await sealProjectKeys(
                        for: pin, to: hostID, acquisitionRequestID: acquisitionID)
                    guard !sealedKeys.isEmpty else {
                        diagnosticsLog.append(
                            subsystem: .client,
                            message: "dispatch: no project key sealed for "
                                + "\(hostID.prefix(8)); skipping materialization there",
                            at: serverDependencies.clock.now())
                        materializeExcluded.insert(hostID)
                        continue
                    }
                }
                // No `fallbackCloneURL`: a failed materialization is terminal on the destination
                // and comes back here, where the host is demoted to the last-resort clone tier.
                let request = WireCreateProjectRequest(
                    gitURL: "",
                    branch: pin.headBranch,
                    name: chat.projectName,
                    requestID: acquisitionID,
                    materialize: WireHydrangeaMaterializeSource(
                        project: chat.project,
                        pin: pin,
                        acquisitionRequestID: acquisitionID,
                        sourceCandidates: Self.sourceCandidates(
                            originDeviceID: originDeviceID,
                            destinationHostID: hostID,
                            candidates: candidates),
                        sealedProjectKeys: sealedKeys))
                createRequest = request
                await progress?(.acquiring(hostID: hostID, acquisition: .materialized))
                guard await persistDispatchAssignment(
                    intentID: intentID, chat: chat, createdAt: createdAt,
                    assignment: HydrangeaDispatchAssignment(
                        hostID: hostID, createRequest: request, startRequest: nil,
                        acquisition: nil, isCloudRunner: isCloudRunner),
                    durable: durable)
                else { return nil }
                switch await performAcquisition(
                    request, on: hostID, budget: Self.materializeBudgetSeconds
                ) {
                case .ambiguous:
                    // Twice timed out: stay stuck to this host until it returns a terminal
                    // journal result. Do not rerank — the project may already exist there.
                    return nil
                case .terminal:
                    guard await persistDispatchAssignment(
                        intentID: intentID, chat: chat, createdAt: createdAt,
                        assignment: nil, durable: durable)
                    else { return nil }
                    diagnosticsLog.append(
                        subsystem: .client,
                        message: "dispatch: materialization failed on \(hostID.prefix(8)); "
                            + "it may still clone after every other host",
                        at: serverDependencies.clock.now())
                    materializeExcluded.insert(hostID)
                    continue
                case .succeeded(let created):
                    guard let projectID = created.projectID else {
                        guard await persistDispatchAssignment(
                            intentID: intentID, chat: chat, createdAt: createdAt,
                            assignment: nil, durable: durable)
                        else { return nil }
                        materializeExcluded.insert(hostID)
                        continue
                    }
                    targetProjectID = projectID
                    acquisition = created.acquisition ?? .materialized
                }

            case .clone:
                guard let cloneURL = chat.cloneURL, !cloneURL.isEmpty else {
                    excluded.insert(hostID)
                    continue
                }
                let request = WireCreateProjectRequest(
                    gitURL: cloneURL,
                    branch: chat.cloneBranch,
                    requestID: Self.acquisitionRequestID(
                        intentID: intentID, hostID: hostID, mode: "clone", pin: pin))
                createRequest = request
                await progress?(.acquiring(hostID: hostID, acquisition: .cloned))
                guard await persistDispatchAssignment(
                    intentID: intentID, chat: chat, createdAt: createdAt,
                    assignment: HydrangeaDispatchAssignment(
                        hostID: hostID, createRequest: request, startRequest: nil,
                        acquisition: nil, isCloudRunner: isCloudRunner),
                    durable: durable)
                else { return nil }
                switch await performAcquisition(
                    request, on: hostID, budget: Self.cloneBudgetSeconds
                ) {
                case .ambiguous:
                    return nil
                case .terminal:
                    guard await persistDispatchAssignment(
                        intentID: intentID, chat: chat, createdAt: createdAt,
                        assignment: nil, durable: durable)
                    else { return nil }
                    excluded.insert(hostID)
                    continue
                case .succeeded(let created):
                    guard let projectID = created.projectID else {
                        guard await persistDispatchAssignment(
                            intentID: intentID, chat: chat, createdAt: createdAt,
                            assignment: nil, durable: durable)
                        else { return nil }
                        excluded.insert(hostID)
                        continue
                    }
                    targetProjectID = projectID
                    // An old receiver answers a plain clone with no acquisition at all; that nil
                    // is read as `.cloned` only on this arm.
                    acquisition = created.acquisition ?? .cloned
                }
            }

            let startRequest = StartChatRequest(
                projectID: targetProjectID,
                message: chat.message,
                model: chat.model,
                effort: chat.effort,
                auto: chat.auto,
                requestID: Self.acquisitionRequestID(
                    intentID: intentID, hostID: hostID, mode: "start", pin: pin),
                hydrangeaOriginDeviceID: originDeviceID,
                sshOverCloudflared: chat.sshOverCloudflared,
                materializedCheckout: acquisition == .cloned ? nil : pin,
                fastMode: chat.fastMode)
            guard await persistDispatchAssignment(
                intentID: intentID, chat: chat, createdAt: createdAt,
                assignment: HydrangeaDispatchAssignment(
                    hostID: hostID, createRequest: createRequest, startRequest: startRequest,
                    acquisition: acquisition, isCloudRunner: isCloudRunner),
                durable: durable)
            else { return nil }

            await progress?(.starting(hostID: hostID))
            switch await performStart(startRequest, on: hostID) {
            case .ambiguous:
                // The session may exist. Same sticky rule as an ambiguous acquisition.
                return nil
            case .terminal:
                guard await persistDispatchAssignment(
                    intentID: intentID, chat: chat, createdAt: createdAt,
                    assignment: nil, durable: durable)
                else { return nil }
                excluded.insert(hostID)
                continue
            case .succeeded(let sessionID):
                await refreshRemoteViews(on: hostID)
                return HydrangeaDispatchLanding(
                    hostID: hostID,
                    sessionID: sessionID,
                    projectID: chat.projectID,
                    cloned: acquisition == .cloned,
                    isCloudRunner: isCloudRunner,
                    acquisition: acquisition)
            }
        }
        if pin != nil {
            logMaterializerMisses(
                candidates: candidates, chat: chat, pin: pin, excluding: excluded,
                materializeExcluding: materializeExcluded, pickedHostID: nil,
                logged: &loggedMisses)
        }
        await progress?(.waitingForHost)
        return nil
    }

    /// Record, once per host per dispatch attempt, every gate that kept each candidate out of the
    /// materializer tier (§3.1) whenever a pinned dispatch settles for a clone or for nothing.
    /// This is what makes "Cloning this project on <host>" explicable from the diagnostics log.
    private func logMaterializerMisses(
        candidates: [MeshDispatchScorer.Candidate],
        chat: HydrangeaChatDispatch,
        pin: HydrangeaMaterializationPin?,
        excluding: Set<String>,
        materializeExcluding: Set<String>,
        pickedHostID: String?,
        logged: inout Set<String>
    ) {
        let diagnoses = MeshDispatchScorer.materializerMisses(
            candidates: candidates, project: chat.project, backend: nil,
            excluding: excluding, materializeExcluding: materializeExcluding, pin: pin)
            .filter { !$0.misses.isEmpty }
        let fresh = diagnoses.filter { logged.insert($0.hostID).inserted }
        let detail: String
        if !fresh.isEmpty {
            detail = fresh.map { diagnosis in
                "\(diagnosis.hostID.prefix(8)): "
                    + diagnosis.misses.map(\.rawValue).joined(separator: ",")
            }.joined(separator: "; ")
        } else if diagnoses.isEmpty, logged.insert("").inserted {
            // The empty ID is the "said so once already" marker for the no-candidate case.
            detail = candidates.isEmpty ? "no candidates" : "no candidate missed a gate"
        } else {
            return
        }
        let outcome = pickedHostID.map { "cloning on \($0.prefix(8))" } ?? "no host"
        diagnosticsLog.append(
            subsystem: .client,
            message: "dispatch: materializer tier missed (\(outcome)); \(detail)",
            at: serverDependencies.clock.now())
    }

    private func sealProjectKeys(
        for pin: HydrangeaMaterializationPin,
        to hostID: String,
        acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey] {
        guard let dispatch = delegates.dispatch else { return [] }
        return await dispatch.sealProjectKeys(
            for: pin, to: hostID, acquisitionRequestID: acquisitionRequestID)
    }

    /// Reconcile an assignment an ambiguous side effect left behind. Only the persisted requests
    /// are sent, against only the persisted host, and no ranking happens until that host returns
    /// something terminal.
    private func resumeStickyDispatch(
        _ record: MeshDispatchRecord,
        chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchLanding? {
        guard let hostID = record.assignedHostID else { return nil }
        let isCloudRunner = record.assignedIsCloudRunner ?? false
        var acquisition = record.assignedAcquisition
        var startRequest = record.assignedStartRequest

        if startRequest == nil {
            guard let createRequest = record.assignedCreateRequest,
                  let originDeviceID = serverDependencies.ownerDeviceIDProvider.value()
                    ?? chat.context?.originDeviceID
            else {
                await clearStickyAssignment(record, chat: chat)
                return nil
            }
            let isMaterialize = createRequest.materialize != nil
            switch await performAcquisition(
                createRequest,
                on: hostID,
                budget: isMaterialize ? Self.materializeBudgetSeconds : Self.cloneBudgetSeconds
            ) {
            case .ambiguous:
                return nil
            case .terminal:
                await clearStickyAssignment(record, chat: chat)
                return nil
            case .succeeded(let created):
                guard let projectID = created.projectID else {
                    await clearStickyAssignment(record, chat: chat)
                    return nil
                }
                // The pin comes off the persisted request, never off today's project state.
                let pin = createRequest.materialize?.pin
                let resolved = created.acquisition ?? (isMaterialize ? .materialized : .cloned)
                let request = StartChatRequest(
                    projectID: projectID,
                    message: record.message,
                    model: record.model,
                    effort: record.effort,
                    auto: record.auto,
                    requestID: Self.acquisitionRequestID(
                        intentID: record.id, hostID: hostID, mode: "start", pin: pin),
                    hydrangeaOriginDeviceID: originDeviceID,
                    sshOverCloudflared: chat.sshOverCloudflared,
                    materializedCheckout: resolved == .cloned ? nil : pin,
                    fastMode: chat.fastMode)
                acquisition = resolved
                startRequest = request
                await persistDispatchAssignment(
                    intentID: record.id, chat: chat, createdAt: record.createdAt,
                    assignment: HydrangeaDispatchAssignment(
                        hostID: hostID, createRequest: createRequest, startRequest: request,
                        acquisition: resolved, isCloudRunner: isCloudRunner))
            }
        }

        guard let startRequest, let acquisition else {
            await clearStickyAssignment(record, chat: chat)
            return nil
        }
        switch await performStart(startRequest, on: hostID) {
        case .ambiguous:
            return nil
        case .terminal:
            await clearStickyAssignment(record, chat: chat)
            return nil
        case .succeeded(let sessionID):
            await refreshRemoteViews(on: hostID)
            return HydrangeaDispatchLanding(
                hostID: hostID,
                sessionID: sessionID,
                projectID: record.projectID,
                cloned: acquisition == .cloned,
                isCloudRunner: isCloudRunner,
                acquisition: acquisition)
        }
    }

    private func clearStickyAssignment(
        _ record: MeshDispatchRecord,
        chat: HydrangeaChatDispatch
    ) async {
        await persistDispatchAssignment(
            intentID: record.id, chat: chat, createdAt: record.createdAt, assignment: nil)
    }

    private func performAcquisition(
        _ request: WireCreateProjectRequest,
        on hostID: String,
        budget: Double
    ) async -> HydrangeaDispatchAttempt<WireProjectCreated> {
        let first = await sendAcquisition(request, on: hostID, budget: budget)
        guard case .ambiguous = first else { return first }
        // Same request ID, same host: this re-asks for the one side effect rather than ordering
        // a second one.
        return await sendAcquisition(request, on: hostID, budget: budget)
    }

    private func sendAcquisition(
        _ request: WireCreateProjectRequest,
        on hostID: String,
        budget: Double
    ) async -> HydrangeaDispatchAttempt<WireProjectCreated> {
        do {
            let created = try await createRemoteProject(
                request,
                on: hostID,
                options: HydrangeaRequestOptions(timeoutSeconds: budget))
            if HydrangeaDispatchRefusalClass.isTransient(created.error) { return .ambiguous }
            guard created.error == nil, created.projectID != nil else { return .terminal }
            return .succeeded(created)
        } catch {
            // Every `HydrangeaRemoteRequestError` is a transport outcome: the destination may
            // have done the work and lost the reply, which §4.2 calls ambiguous, not failed.
            return .ambiguous
        }
    }

    private func performStart(
        _ request: StartChatRequest,
        on hostID: String
    ) async -> HydrangeaDispatchAttempt<SessionID> {
        let first = await sendStart(request, on: hostID, budget: Self.startBudgetSeconds)
        guard case .ambiguous = first else { return first }
        return await sendStart(request, on: hostID, budget: Self.startRetryBudgetSeconds)
    }

    private func sendStart(
        _ request: StartChatRequest,
        on hostID: String,
        budget: Double
    ) async -> HydrangeaDispatchAttempt<SessionID> {
        do {
            let started = try await startDispatchedChat(
                request,
                on: hostID,
                options: HydrangeaRequestOptions(timeoutSeconds: budget))
            if HydrangeaDispatchRefusalClass.isTransient(started.error) { return .ambiguous }
            guard started.error == nil else { return .terminal }
            guard let sessionID = started.sessionID else { return .ambiguous }
            return .succeeded(sessionID)
        } catch {
            return .ambiguous
        }
    }

    private func refreshRemoteViews(on hostID: String) async {
        guard let client = currentCommittedClient() else { return }
        _ = await client.runtime.sendCommand(.listSessions, to: hostID)
        _ = await client.runtime.sendCommand(.listDashboard, to: hostID)
    }

    private func acquireDispatchOperation() async {
        guard !beginDispatchOperationIfIdle() else { return }
        await withCheckedContinuation { dispatchOperationWaiters.append($0) }
    }

    private func beginDispatchOperationIfIdle() -> Bool {
        guard !dispatchOperationHeld else { return false }
        dispatchOperationHeld = true
        return true
    }

    private func releaseDispatchOperation() {
        guard !dispatchOperationWaiters.isEmpty else {
            dispatchOperationHeld = false
            // A requested drain returned early behind this operation: run it now. Cleared first,
            // so it fires once; the re-run drains only when something is parked.
            if dispatchDrainAwaitsOperation {
                dispatchDrainAwaitsOperation = false
                requestDispatchDrainAgain()
            }
            return
        }
        dispatchOperationWaiters.removeFirst().resume()
    }
}

private actor UnavailableMeshDispatchStore: MeshDispatchPersisting {
    static let shared = UnavailableMeshDispatchStore()

    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        throw HydrangeaDispatchRefusal.noDurableQueue
    }
    func queuedMeshDispatches() async throws -> [MeshDispatchRecord] { [] }
    func removeMeshDispatch(id: String) async throws {}
    func removeMeshDispatches(projectID: ProjectID) async throws {}
}

extension HydrangeaDispatchRefusal: Error {}
