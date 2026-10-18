import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeadControl

/// Starts, feeds and stops the daemon's sessions, for the control socket and for mesh peers (the
/// node's control delegate). Every backend comes from the ``HydrangeadPluginRegistry``; until the
/// plugin targets land (A2 P9) none is installed, so:
///
/// - a start records the session as unavailable and answers `notInstalled(backend)` (owner
///   decision 2026-10-16: the registry reports a missing plugin; there is no stub backend type);
/// - input to that session, or to one an out-of-process client leased, answers
///   `notInstalled(backend)` too, because the daemon holds no backend to deliver it to;
/// - a stop forgets an unavailable session, and ends a leased one's leases and approvals;
/// - at most `maxUnavailable` unavailable records are kept (sessions.maxUnavailable, 32): a start
///   past it reaps the oldest, so a peer that keeps starting an absent backend cannot grow the
///   table. A reaped session answers `unknownSession` afterwards, as a stopped one does.
///
/// Slice 3 replaces the `installed` arm with a running `AgentBackend` per session.
public actor HydrangeadSessionController {
    private let sessions: HydrangeadSessionTable
    private let plugins: HydrangeadPluginRegistry
    private let brokers: HydrangeadApprovalBrokers
    private let toolServer: ToolEndpointServer
    /// Sessions a start requested (as opposed to a lease), with the backend they asked for.
    private var started: [SessionID: BackendID] = [:]
    private let maxUnavailable: Int
    /// How many unavailable records the cap has reaped since the daemon started.
    public private(set) var reapedUnavailable = 0

    public init(
        sessions: HydrangeadSessionTable, plugins: HydrangeadPluginRegistry,
        brokers: HydrangeadApprovalBrokers, toolServer: ToolEndpointServer,
        maxUnavailable: Int = HydrangeadConfiguration.Sessions.defaultMaxUnavailable
    ) {
        self.sessions = sessions
        self.plugins = plugins
        self.brokers = brokers
        self.toolServer = toolServer
        self.maxUnavailable = max(0, maxUnavailable)
    }

    /// Start a session. Throws ``ControlError`` (`notInstalled` for every backend in this build).
    public func start(_ request: ControlSessionStart) async throws -> SessionID {
        let id = request.sessionID ?? SessionID.generate()
        guard !id.rawValue.isEmpty else {
            throw ControlError(code: .invalidRequest, message: "the session id is empty")
        }
        if let existing = await sessions.record(id), !existing.isFinished {
            throw ControlError(
                code: .invalidRequest, message: "session \(id.rawValue) already exists",
                sessionID: id)
        }
        switch plugins.availability(request.backend) {
        case .notInstalled:
            await sessions.begin(id, backend: request.backend)
            started[id] = request.backend
            await reapUnavailable()
            throw HydrangeadPluginRegistry.notInstalledError(request.backend, session: id)
        case .installed:
            throw ControlError(
                code: .failed,
                message: "this build does not run plugin sessions yet (D1 slice 3)",
                backend: request.backend, sessionID: id)
        }
    }

    /// Deliver a turn. Throws `unknownSession`, or `notInstalled` for a session whose backend this
    /// host does not hold.
    public func send(_ id: SessionID, _ input: AgentInput) async throws {
        try await requireDeliverable(id)
    }

    /// What every act on a running agent (input, interrupt, a tool-call skip) checks first.
    public func requireDeliverable(_ id: SessionID) async throws {
        guard let record = await sessions.record(id), !record.isFinished else {
            throw ControlError(
                code: .unknownSession, message: "no live session \(id.rawValue) on this host",
                sessionID: id)
        }
        if case .notInstalled = plugins.availability(record.backend) {
            throw HydrangeadPluginRegistry.notInstalledError(record.backend, session: id)
        }
        throw ControlError(
            code: .failed, message: "this build does not run plugin sessions yet (D1 slice 3)",
            backend: record.backend, sessionID: id)
    }

    /// Stop a session: an unavailable one is forgotten, a leased one's leases are revoked and its
    /// waiting approvals denied. False when no live session has that id.
    public func stop(_ id: SessionID) async -> Bool {
        guard let record = await sessions.record(id), !record.isFinished else { return false }
        if started.removeValue(forKey: id) != nil {
            await sessions.forget(id)
            return true
        }
        await toolServer.endSession(id)
        await brokers.end(id, reason: "The session was stopped.")
        await sessions.finish(id)
        return true
    }

    /// Forget the oldest unavailable records until at most `maxUnavailable` remain.
    private func reapUnavailable() async {
        var unavailable: [SessionID] = []
        for record in await sessions.all() where !record.isFinished && started[record.sessionID] != nil {
            if case .notInstalled = plugins.availability(record.backend) {
                unavailable.append(record.sessionID)
            }
        }
        for id in unavailable.dropLast(maxUnavailable) {
            started.removeValue(forKey: id)
            await sessions.forget(id)
            reapedUnavailable += 1
        }
    }

    /// A leased session's last lease went away.
    public func leaseEnded(_ id: SessionID) {
        started.removeValue(forKey: id)
    }

    /// Every session the daemon knows, oldest start first.
    public func list() async -> [ControlSession] {
        await sessions.all().map { record in
            let state: ControlSessionState
            if record.isFinished {
                state = .finished
            } else if started[record.sessionID] != nil,
                case .notInstalled = plugins.availability(record.backend)
            {
                state = .unavailable
            } else if started[record.sessionID] != nil {
                state = .running
            } else {
                state = .leased
            }
            return ControlSession(
                sessionID: record.sessionID, backend: record.backend, state: state,
                startedAt: record.startedAt, finishedAt: record.finishedAt)
        }
    }
}
