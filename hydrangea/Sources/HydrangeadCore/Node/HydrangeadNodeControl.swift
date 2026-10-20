import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeadControl

/// Inbound pairing requests waiting for an answer from the control socket, keyed by the node's
/// request id. The node holds the handshake open until `respondToInboundPairing` or its own
/// deadline; ``HydrangeadNodeControl`` adds and retires entries as the node reports them.
public actor HydrangeadPairingRequests {
    private var pending: [UUID: HydrangeaInboundPairingRequest] = [:]

    public init() {}

    func add(_ request: HydrangeaInboundPairingRequest) {
        pending[request.requestID] = request
    }

    @discardableResult
    func remove(_ requestID: UUID) -> Bool {
        pending.removeValue(forKey: requestID) != nil
    }

    /// Oldest first.
    public func all() -> [HydrangeaInboundPairingRequest] {
        pending.values.sorted {
            ($0.requestedAt, $0.requestID.uuidString) < ($1.requestedAt, $1.requestID.uuidString)
        }
    }

    public var count: Int { pending.count }
}

/// The daemon's node control scope (D1 slice 2): what a paired peer may make this host do. Pairing
/// confirmations wait in ``HydrangeadPairingRequests`` for the control socket; approvals resolve on
/// the session brokers; input, interrupts and starts go through the ``HydrangeadSessionController``
/// (which runs a plugin backend, or answers `notInstalled(backend)` for one this host lacks). Every
/// other act names itself as
/// unsupported on this host rather than succeeding silently.
struct HydrangeadNodeControl: HydrangeaHostControlDelegate {
    let pairing: HydrangeadPairingRequests
    let brokers: HydrangeadApprovalBrokers
    let controller: HydrangeadSessionController
    /// The backend a peer's start runs on when its model names none.
    let defaultBackend: BackendID

    func inboundPairingConfirmationRequested(_ request: HydrangeaInboundPairingRequest) async {
        await pairing.add(request)
    }

    func inboundPairingConfirmationClosed(
        requestID: UUID, reason: HydrangeaInboundPairingCloseReason
    ) async {
        await pairing.remove(requestID)
    }

    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        try await resolve(id, decision, by: responder)
    }

    func resolveOwnedApproval(_ id: ApprovalID, _ decision: Decision, by responder: String)
        async throws
    {
        try await resolve(id, decision, by: responder)
    }

    private func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        if await brokers.resolve(id, decision, by: responder) == .unknownID {
            throw HydrangeadNodeControlError.unknownApproval(id.rawValue)
        }
    }

    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await controller.send(id, input)
    }

    func interrupt(_ id: SessionID, reason: String?) async throws {
        try await controller.interrupt(id)
    }

    func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        try await controller.skipToolCall(id, toolCallID: toolCallID)
    }

    func startChat(_ request: StartChatRequest) async throws {
        _ = try await controller.start(
            ControlSessionStart(
                backend: BackendID.forModel(request.model) ?? defaultBackend,
                input: request.message.isEmpty ? nil : AgentInput(text: request.message),
                model: request.model, effort: request.effort))
    }

    // Acts this host has no state for: no transcripts to revert, no locks, no projects or todos.

    func revert(_ id: SessionID, toSeq: UInt64) async throws { throw unsupported("revert") }
    func stopBackgroundWatches(_ id: SessionID) async throws {
        throw unsupported("stopBackgroundWatches")
    }
    func releaseLocks(_ id: SessionID) async throws { throw unsupported("releaseLocks") }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        throw unsupported("cancelQueuedMessage")
    }
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws {
        throw unsupported("resolveProcessStall")
    }
    func captureTodo(_ request: CaptureTodoRequest) async throws { throw unsupported("captureTodo") }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        throw unsupported("dispatchTodo")
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        throw unsupported("setTodoStatus")
    }
    func remoteDeleteTodo(_ id: TodoID) async throws { throw unsupported("deleteTodo") }
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        throw unsupported("createProject")
    }
    func renameSession(_ id: SessionID, to title: String) async throws {
        throw unsupported("renameSession")
    }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {
        throw unsupported("setFavorite")
    }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {
        throw unsupported("setArchived")
    }
    func markSessionDoneRemote(_ id: SessionID) async throws { throw unsupported("markSessionDone") }
    func deleteSessionRemote(_ id: SessionID) async throws { throw unsupported("deleteSession") }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {
        throw unsupported("integrate")
    }
    func discard(_ id: SessionID) async throws { throw unsupported("discard") }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {
        throw unsupported("setSessionModel")
    }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        throw unsupported("setSessionEffort")
    }
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws {
        throw unsupported("setSessionIntelligence")
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {
        throw unsupported("setSessionAuto")
    }
    // The two requirements below are named by the SDK delegate itself (vocabulary the purity
    // baseline classifies as MIGRATE); a conformer cannot avoid spelling them, so the bodies spell
    // nothing more.
    func setSessionAutoShip(_ id: SessionID, _ enabled: Bool) async throws {
        throw unsupported("setting a session's delivery flag")
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        throw unsupported("setting a session's delivery branch")
    }

    private func unsupported(_ act: String) -> HydrangeadNodeControlError { .unsupported(act) }
}

public enum HydrangeadNodeControlError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsupported(String)
    case unknownApproval(String)

    public var description: String {
        switch self {
        case .unsupported(let act): return "\(act) is not supported on this host"
        case .unknownApproval(let id): return "no outstanding approval \(id)"
        }
    }
}
