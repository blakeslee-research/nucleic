import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeadControl

/// Starts, feeds and stops the daemon's sessions, for the control socket and for mesh peers (the
/// node's control delegate). Every backend comes from the ``HydrangeadPluginRegistry``.
///
/// **A backend the registry serves** runs through `AgentBackend` (D1 slice 4b):
///
/// - `start` makes the backend for the session (the registry bound to it, so the backend's host
///   carries the session's approval broker), records the session, and, when the request has an
///   opening turn, begins it. The session's worktree is the request's `workdir`, else the daemon's
///   configured one, and the agent runs on the host (a container placement on the host-kernel rung
///   is a later slice).
/// - Every backend runs one process per turn (`followUpWhileRunning` is false for all of them): the
///   first turn is `start(RunSpec)`, every later one `resume(ResumeSpec)` on the native session id
///   the first reported. `send` therefore begins a turn when the session is idle and queues the
///   input (up to ``maxQueuedInputs``) when one is running; the next turn starts when the stream
///   of the current one ends.
/// - Every `AgentEvent` the backend yields is filed in a per-session log under a cursor of the
///   daemon's own, and ``events(_:)`` serves it to control clients (`sessionEvents`) as a read from
///   a cursor that may wait for the next event. The log keeps `sessions.eventBacklog` events.
/// - Approvals the backend raises sit on the session's broker, which is the one the control
///   socket's `approvals` and `approvalResolve` verbs (and the node's) list and resolve.
/// - `stop` interrupts and shuts the backend down, denies the session's waiting approvals, ends its
///   tool-server leases and finishes the log, so a reader parked on it returns `finished`.
///
/// **A backend the registry does not serve** keeps slice 2's behavior (owner decision 2026-10-16):
///
/// - a start records the session as unavailable and answers `notInstalled(backend)`;
/// - input to that session, or to one an out-of-process client leased, answers `notInstalled` too,
///   because the daemon holds no backend to deliver it to;
/// - a stop forgets an unavailable session, and ends a leased one's leases and approvals;
/// - at most `maxUnavailable` unavailable records are kept (sessions.maxUnavailable, 32): a start
///   past it reaps the oldest, so a peer that keeps starting an absent backend cannot grow the
///   table. A reaped session answers `unknownSession` afterwards, as a stopped one does.
public actor HydrangeadSessionController {
    /// Inputs a session holds while a turn runs; one past it is refused.
    public static let maxQueuedInputs = 32
    /// Finished sessions whose event logs are kept for late readers; the oldest are dropped past it.
    public static let maxFinishedLogs = 64
    /// The longest a `sessionEvents` read waits for an event.
    public static let maxWait: TimeInterval = 60
    /// The most events one `sessionEvents` reply carries by default, and at most.
    public static let defaultEventLimit = 256
    public static let maxEventLimit = 1024

    /// A session a backend runs. Touched only from the controller's isolation.
    private final class Live: @unchecked Sendable {
        let backend: any AgentBackend
        let backendID: BackendID
        let worktree: WorktreePath
        let model: String?
        let effort: String?
        /// The provider's own session id, from the first `sessionStarted`; later turns resume it.
        var nativeSessionID: String?
        var turn: Task<Void, Never>?
        var queue: [AgentInput] = []
        var stopping = false
        /// Tool calls that have started and not completed, by id, for `skipToolCall`.
        var openToolCalls: [String: ToolCall] = [:]
        var lastSeq: UInt64 = 0

        init(
            backend: any AgentBackend, backendID: BackendID, worktree: WorktreePath, model: String?,
            effort: String?
        ) {
            self.backend = backend
            self.backendID = backendID
            self.worktree = worktree
            self.model = model
            self.effort = effort
        }
    }

    /// A session's events under the daemon's cursor.
    private struct EventLog {
        var events: [ControlSessionEvent] = []
        var nextCursor: UInt64 = 1
        var finished = false
        var lastCursor: UInt64 { nextCursor - 1 }
    }

    private struct Waiter {
        let after: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private let sessions: HydrangeadSessionTable
    private let plugins: HydrangeadPluginRegistry
    private let brokers: HydrangeadApprovalBrokers
    private let toolServer: ToolEndpointServer
    private let workdir: String
    private let eventBacklog: Int
    /// Sessions a start requested (as opposed to a lease), with the backend they asked for.
    private var started: [SessionID: BackendID] = [:]
    private var live: [SessionID: Live] = [:]
    private var logs: [SessionID: EventLog] = [:]
    private var finishedLogs: [SessionID] = []
    private var waiters: [SessionID: [UUID: Waiter]] = [:]
    private let maxUnavailable: Int
    /// How many unavailable records the cap has reaped since the daemon started.
    public private(set) var reapedUnavailable = 0

    public init(
        sessions: HydrangeadSessionTable, plugins: HydrangeadPluginRegistry,
        brokers: HydrangeadApprovalBrokers, toolServer: ToolEndpointServer,
        maxUnavailable: Int = HydrangeadConfiguration.Sessions.defaultMaxUnavailable,
        workdir: String = FileManager.default.currentDirectoryPath,
        eventBacklog: Int = HydrangeadConfiguration.Sessions.defaultEventBacklog
    ) {
        self.sessions = sessions
        self.plugins = plugins
        self.brokers = brokers
        self.toolServer = toolServer
        self.maxUnavailable = max(0, maxUnavailable)
        self.workdir = workdir
        self.eventBacklog = max(1, eventBacklog)
    }

    // MARK: Start

    /// Start a session. Throws ``ControlError``: `notInstalled` for a backend the registry does not
    /// serve, `invalidRequest` for an empty id, a duplicate or a missing `workdir`.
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
            return try await startInstalled(id, request)
        }
    }

    private func startInstalled(_ id: SessionID, _ request: ControlSessionStart) async throws
        -> SessionID
    {
        if let input = request.input { try Self.requireTextual(input, session: id) }
        let worktree = request.workdir ?? workdir
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: worktree, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw ControlError(
                code: .invalidRequest, message: "the working directory \(worktree) does not exist",
                backend: request.backend, sessionID: id)
        }
        let backend: any AgentBackend
        do {
            backend = try plugins.bound(to: id).makeBackend(request.backend)
        } catch {
            throw HydrangeadPluginRegistry.notInstalledError(request.backend, session: id)
        }
        let session = Live(
            backend: backend, backendID: request.backend, worktree: worktree, model: request.model,
            effort: request.effort)
        await sessions.begin(id, backend: request.backend, worktree: worktree)
        started[id] = request.backend
        live[id] = session
        logs[id] = EventLog()
        finishedLogs.removeAll { $0 == id }
        if let input = request.input { beginTurn(id, session, input) }
        return id
    }

    // MARK: Input

    /// Deliver a turn: begun at once when the session is idle, else queued behind the running one.
    /// Throws `unknownSession`, `notInstalled` for a session whose backend this host does not hold,
    /// `invalidRequest` for an input the host cannot pass on, and `failed` past
    /// ``maxQueuedInputs``.
    public func send(_ id: SessionID, _ input: AgentInput) async throws {
        try await requireDeliverable(id)
        guard let session = live[id] else {
            // A leased session has no backend in the daemon to deliver to.
            throw ControlError(
                code: .failed,
                message: "session \(id.rawValue) is leased to an out-of-process client; the daemon holds no backend for it",
                backend: await sessions.record(id)?.backend, sessionID: id)
        }
        try Self.requireTextual(input, session: id, backend: session.backendID)
        if session.turn == nil {
            beginTurn(id, session, input)
        } else if session.queue.count < Self.maxQueuedInputs {
            session.queue.append(input)
        } else {
            throw ControlError(
                code: .failed,
                message: "session \(id.rawValue) already holds \(Self.maxQueuedInputs) queued inputs",
                backend: session.backendID, sessionID: id)
        }
    }

    /// What every act on a running agent (input, interrupt, a tool-call skip) checks first: the
    /// session is live, and its backend is one this host holds.
    public func requireDeliverable(_ id: SessionID) async throws {
        guard let record = await sessions.record(id), !record.isFinished else {
            throw ControlError(
                code: .unknownSession, message: "no live session \(id.rawValue) on this host",
                sessionID: id)
        }
        if case .notInstalled = plugins.availability(record.backend) {
            throw HydrangeadPluginRegistry.notInstalledError(record.backend, session: id)
        }
    }

    /// The parts a backend never sees: an attachment is folded into the text by the host before a
    /// backend gets the turn, and this host does not fold them yet.
    private static func requireTextual(
        _ input: AgentInput, session: SessionID, backend: BackendID? = nil
    ) throws {
        for part in input.parts {
            if case .attachment = part {
                throw ControlError(
                    code: .invalidRequest, message: "attachments are not supported on this host",
                    backend: backend, sessionID: session)
            }
        }
    }

    /// Interrupt the running turn (the session stays resumable). A no-op for an idle session.
    public func interrupt(_ id: SessionID) async throws {
        try await requireDeliverable(id)
        await live[id]?.backend.interrupt()
    }

    /// Abandon one stuck tool call of the running turn. Throws `failed` for an id that is not an
    /// open tool call of the session.
    public func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        try await requireDeliverable(id)
        guard let session = live[id], let call = session.openToolCalls[toolCallID] else {
            throw ControlError(
                code: .failed, message: "session \(id.rawValue) has no open tool call \(toolCallID)",
                sessionID: id)
        }
        await session.backend.skipToolCall(call)
    }

    // MARK: Turns

    private func beginTurn(_ id: SessionID, _ session: Live, _ input: AgentInput) {
        session.turn = Task { await self.runTurn(id, session, input) }
    }

    /// One turn: the backend's stream, filed event by event until it ends; then the next queued
    /// input, if any. A stream that throws files an `error` event, so a reader sees the failure.
    private func runTurn(_ id: SessionID, _ session: Live, _ input: AgentInput) async {
        let stream: AsyncThrowingStream<AgentEvent, Error>
        if let native = session.nativeSessionID {
            stream = session.backend.resume(
                ResumeSpec(
                    sessionID: id, backendSessionID: native, worktree: session.worktree,
                    prompt: input, model: session.model, effort: session.effort,
                    extensions: RunExtensions()))
        } else {
            stream = session.backend.start(
                RunSpec(
                    sessionID: id, worktree: session.worktree, prompt: input, model: session.model,
                    effort: session.effort, extensions: RunExtensions()))
        }
        do {
            for try await event in stream { record(event, for: id, session) }
        } catch {
            if !session.stopping {
                record(
                    AgentEvent(
                        sessionID: id, seq: session.lastSeq + 1, at: Date(),
                        backend: session.backendID, nativeType: nil,
                        kind: .error(AgentError(recoverable: false, message: "\(error)"))),
                    for: id, session)
            }
        }
        session.turn = nil
        guard !session.stopping, !session.queue.isEmpty else { return }
        beginTurn(id, session, session.queue.removeFirst())
    }

    /// File an event under the session's next cursor, remember what a later turn or a skip needs,
    /// and wake the readers waiting past the previous cursor.
    private func record(_ event: AgentEvent, for id: SessionID, _ session: Live) {
        guard var log = logs[id], !log.finished else { return }
        session.lastSeq = max(session.lastSeq, event.seq)
        switch event.kind {
        case .sessionStarted(let started): session.nativeSessionID = started.backendSessionID
        case .toolCallStarted(let call): session.openToolCalls[call.toolCallID] = call
        case .toolCallCompleted(let call): session.openToolCalls.removeValue(forKey: call.toolCallID)
        case .toolResult(let result): session.openToolCalls.removeValue(forKey: result.toolCallID)
        case .runFinished: session.openToolCalls.removeAll()
        default: break
        }
        log.events.append(ControlSessionEvent(cursor: log.nextCursor, event: event))
        log.nextCursor += 1
        if log.events.count > eventBacklog { log.events.removeFirst(log.events.count - eventBacklog) }
        logs[id] = log
        wakeReaders(of: id)
    }

    // MARK: Events

    /// The session's events past `request.after`, waiting for one when there is none and the
    /// request asks to. Throws `unknownSession` for a session the daemon holds no log for.
    public func events(_ request: ControlSessionEventsRequest) async throws -> ControlSessionEvents {
        let id = request.sessionID
        guard logs[id] != nil else {
            throw ControlError(
                code: .unknownSession, message: "no session \(id.rawValue) with events on this host",
                sessionID: id)
        }
        let after = request.after ?? 0
        let wait = min(max(request.waitSeconds ?? 0, 0), Self.maxWait)
        let limit = min(max(request.limit ?? Self.defaultEventLimit, 1), Self.maxEventLimit)
        if wait > 0, let log = logs[id], !log.finished, log.lastCursor <= after {
            await park(id, after: after, seconds: wait)
        }
        guard let log = logs[id] else {
            throw ControlError(
                code: .unknownSession, message: "no session \(id.rawValue) with events on this host",
                sessionID: id)
        }
        let pending = log.events.filter { $0.cursor > after }
        let page = Array(pending.prefix(limit))
        var missed: UInt64?
        if let first = log.events.first, first.cursor > after + 1 {
            // The backlog moved past some events this reader never saw.
            missed = first.cursor - 1 - after
        }
        let next = page.last?.cursor ?? after
        return ControlSessionEvents(
            sessionID: id, events: page, next: next,
            finished: log.finished && next >= log.lastCursor, missed: missed)
    }

    /// Suspend until an event past `after` is filed, the session finishes, or `seconds` pass.
    private func park(_ id: SessionID, after: UInt64, seconds: TimeInterval) async {
        let waiter = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await self?.release(waiter, of: id)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters[id, default: [:]][waiter] = Waiter(after: after, continuation: continuation)
        }
        timer.cancel()
    }

    private func release(_ waiter: UUID, of id: SessionID) {
        waiters[id]?.removeValue(forKey: waiter)?.continuation.resume()
        if waiters[id]?.isEmpty == true { waiters.removeValue(forKey: id) }
    }

    /// Resume every reader that has something new to read.
    private func wakeReaders(of id: SessionID) {
        guard let log = logs[id], let parked = waiters[id] else { return }
        for (waiter, entry) in parked where log.finished || log.lastCursor > entry.after {
            release(waiter, of: id)
        }
    }

    // MARK: Stop

    /// Stop a session. A running one is interrupted and shut down, its queue dropped, its waiting
    /// approvals denied and its leases ended; an unavailable one is forgotten; a leased one's
    /// leases are revoked. False when no live session has that id.
    public func stop(_ id: SessionID) async -> Bool {
        guard let record = await sessions.record(id), !record.isFinished else { return false }
        if let session = live[id] {
            await stopRunning(id, session)
            return true
        }
        if started.removeValue(forKey: id) != nil {
            await sessions.forget(id)
            return true
        }
        await toolServer.endSession(id)
        await brokers.end(id, reason: "The session was stopped.")
        await sessions.finish(id)
        return true
    }

    private func stopRunning(_ id: SessionID, _ session: Live) async {
        session.stopping = true
        session.queue.removeAll()
        if session.turn != nil { await session.backend.interrupt() }
        await session.backend.shutdown()
        // The shutdown ends the stream; give the turn's last events (a `runFinished`) the moment
        // they need to be filed before the log closes.
        for _ in 0..<40 where session.turn != nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        session.turn?.cancel()
        live.removeValue(forKey: id)
        started.removeValue(forKey: id)
        await toolServer.endSession(id)
        await brokers.end(id, reason: "The session was stopped.")
        await sessions.finish(id)
        if var log = logs[id] {
            log.finished = true
            logs[id] = log
            wakeReaders(of: id)
            finishedLogs.append(id)
            while finishedLogs.count > Self.maxFinishedLogs {
                logs.removeValue(forKey: finishedLogs.removeFirst())
            }
        }
    }

    /// Stop every running session: the daemon is going down.
    public func stopAll() async {
        for (id, session) in live { await stopRunning(id, session) }
    }

    /// Forget the oldest unavailable records until at most `maxUnavailable` remain.
    private func reapUnavailable() async {
        var unavailable: [SessionID] = []
        for record in await sessions.all()
        where !record.isFinished && started[record.sessionID] != nil && live[record.sessionID] == nil
        {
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
        guard live[id] == nil else { return }
        started.removeValue(forKey: id)
    }

    /// Every session the daemon knows, oldest start first.
    public func list() async -> [ControlSession] {
        await sessions.all().map { record in
            let state: ControlSessionState
            if record.isFinished {
                state = .finished
            } else if live[record.sessionID] != nil {
                state = .running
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
