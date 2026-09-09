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

    public init(
        hostID: String,
        presence: RunnerPresence,
        live: Bool,
        canAcknowledgeDispatch: Bool
    ) {
        self.hostID = hostID
        self.presence = presence
        self.live = live
        self.canAcknowledgeDispatch = canAcknowledgeDispatch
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
        context: HydrangeaDispatchContext? = nil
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
    }
}

public struct HydrangeaDispatchLanding: Codable, Sendable, Equatable {
    public let hostID: String
    public let sessionID: SessionID
    public let projectID: ProjectID
    public let cloned: Bool
    public let isCloudRunner: Bool

    public init(
        hostID: String,
        sessionID: SessionID,
        projectID: ProjectID,
        cloned: Bool,
        isCloudRunner: Bool
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.projectID = projectID
        self.cloned = cloned
        self.isCloudRunner = isCloudRunner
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

public extension HydrangeaNode {
    /// Place a fresh chat, parking it durably when no candidate accepts it.
    func dispatch(chat: HydrangeaChatDispatch) async -> HydrangeaDispatchResult {
        await acquireDispatchOperation()
        defer { releaseDispatchOperation() }
        if let landing = await attemptDispatch(chat) { return .landed(landing) }

        let id = UUID().uuidString
        do {
            try await dispatchStore.enqueueMeshDispatch(MeshDispatchRecord(
                id: id,
                projectID: chat.projectID,
                message: chat.message,
                model: chat.model,
                effort: chat.effort,
                auto: chat.auto,
                createdAt: serverDependencies.clock.now()))
            return .parked(recordID: id)
        } catch {
            return .refused(.noDurableQueue)
        }
    }

    /// Drain the durable queue once. Contexts are advisory by record id: records that appeared
    /// after the app snapshot are left queued, while stale contexts are ignored. Project-orphan
    /// deletion is app-owned in Stage E and occurs while that context snapshot is assembled.
    func drainParkedDispatches(
        contexts: [HydrangeaQueuedDispatchContext]
    ) async -> [HydrangeaQueuedDispatchResolution] {
        guard beginDispatchOperationIfIdle() else { return [] }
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
                  chat.auto == record.auto,
                  let landing = await attemptDispatch(chat)
            else { continue }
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
        requestID: String
    ) async -> WireChatStarted {
        guard let dispatch = delegates.dispatch else {
            return WireChatStarted(
                requestID: requestID,
                error: "This host can't accept mesh dispatches.")
        }
        return await dispatch.runDispatchedChat(request, requestID: requestID)
    }

    private var dispatchStore: any MeshDispatchPersisting {
        // `.full` construction guarantees this witness. Other profiles can call the public API,
        // so retain a fail-closed fallback rather than force-casting an optional capability.
        delegates.dispatch?.dispatchStore ?? UnavailableMeshDispatchStore.shared
    }

    private func attemptDispatch(
        _ chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchLanding? {
        let nodeCandidates = dispatchCandidates()
        let requestCandidates = chat.context?.candidates.map {
            MeshDispatchScorer.Candidate(
                hostID: $0.hostID,
                presence: $0.presence,
                live: $0.live,
                canAcknowledgeDispatch: $0.canAcknowledgeDispatch)
        } ?? []
        let candidates = nodeCandidates.isEmpty ? requestCandidates : nodeCandidates
        guard let originDeviceID = serverDependencies.ownerDeviceIDProvider.value()
                ?? chat.context?.originDeviceID
        else { return nil }
        var excluded = Set(chat.context?.excludedHostIDs ?? [])
        excluded.insert(originDeviceID)
        while let pick = MeshDispatchScorer.rank(
            candidates: candidates,
            project: chat.project,
            backend: nil,
            excluding: excluded,
            cloneURL: chat.cloneURL
        ).first {
            let targetProjectID: ProjectID
            if let held = pick.projectID {
                targetProjectID = held
            } else if let cloneURL = chat.cloneURL {
                let requestID = UUID().uuidString
                let request = WireCreateProjectRequest(
                    gitURL: cloneURL,
                    branch: chat.cloneBranch,
                    requestID: requestID)
                guard let outcome = try? await createRemoteProject(
                    request,
                    on: pick.hostID,
                    options: HydrangeaRequestOptions(timeoutSeconds: 180)),
                      let created = outcome.projectID
                else {
                    excluded.insert(pick.hostID)
                    continue
                }
                targetProjectID = created
            } else {
                excluded.insert(pick.hostID)
                continue
            }

            let requestID = UUID().uuidString
            let request = StartChatRequest(
                projectID: targetProjectID,
                message: chat.message,
                model: chat.model,
                effort: chat.effort,
                auto: chat.auto,
                requestID: requestID,
                hydrangeaOriginDeviceID: originDeviceID,
                sshOverCloudflared: chat.sshOverCloudflared)
            var outcome = try? await startDispatchedChat(
                request,
                on: pick.hostID,
                options: HydrangeaRequestOptions(timeoutSeconds: 10))
            if outcome == nil {
                outcome = try? await startDispatchedChat(
                    request,
                    on: pick.hostID,
                    options: HydrangeaRequestOptions(timeoutSeconds: 5))
            }
            if let sessionID = outcome?.sessionID {
                if let client = currentCommittedClient() {
                    _ = await client.runtime.sendCommand(.listSessions, to: pick.hostID)
                    _ = await client.runtime.sendCommand(.listDashboard, to: pick.hostID)
                }
                let candidate = candidates.first { $0.hostID == pick.hostID }
                return HydrangeaDispatchLanding(
                    hostID: pick.hostID,
                    sessionID: sessionID,
                    projectID: chat.projectID,
                    cloned: pick.mustClone,
                    isCloudRunner: candidate?.presence.kind == .cloud)
            }
            excluded.insert(pick.hostID)
        }
        return nil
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
