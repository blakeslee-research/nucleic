import Foundation
import Testing

@testable import NucleicCore

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

private func makeController(
    backend: any AgentBackend,
    worktreeManager: (any WorktreeManaging)? = nil,
    project: Project? = nil,
    worktree: Worktree? = nil,
    conversational: Bool = false
) throws -> (controller: SessionController, transcriptURL: URL, cleanup: @Sendable () -> Void) {
    let dir = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("nucleic-sc-\(UUID().uuidString)")
    let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("transcript.jsonl"))
    let sessionID = SessionID.generate()
    let header = SessionHeader(
        sessionID: sessionID, backend: .claudeCode,
        worktree: worktree?.path ?? "/tmp", createdAt: fixedNow)
    let writer = try TranscriptWriter(url: url, header: header)
    let session = Session(
        id: sessionID, projectID: project?.id ?? .generate(), backend: .claudeCode,
        title: "test session", status: .idle,
        worktreePath: worktree?.path, branch: worktree?.branch, baseSHA: worktree?.baseSHA,
        transcriptPath: url.path, createdAt: fixedNow, updatedAt: fixedNow)
    let controller = SessionController(
        session: session, backend: backend, transcript: writer,
        worktreeManager: worktreeManager, project: project, worktree: worktree,
        conversational: conversational, now: { fixedNow })
    return (controller, url, { try? FileManager.default.removeItem(atPath: dir) })
}

private func waitForStatus(
    _ controller: SessionController, _ status: SessionStatus, timeoutMs: Int = 3000
) async {
    var elapsed = 0
    while await controller.snapshot.session.status != status && elapsed < timeoutMs {
        try? await Task.sleep(for: .milliseconds(10))
        elapsed += 10
    }
}

private func simpleTurn(_ e: ScriptedBackend.Emitter) {
    e.emit(.sessionStarted(SessionStarted(
        backendSessionID: "be-123", model: "claude-opus-4-8", cwd: "/tmp", toolNames: ["Read"])))
    e.emit(.assistantText(TextChunk(messageID: "m1", text: "Hello.", isPartial: false)))
    e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
    e.emit(.runFinished(RunFinished(outcome: .completed)))
}

@Suite("SessionController — single-writer pipeline")
struct SessionControllerTests {

    @Test func assignsCanonicalSeqAndReachesFinished() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        await controller.start(prompt: AgentInput(text: "hi"))
        let events = await collected.value

        // seq 1 is the injected user turn; then the 4 scripted events.
        #expect(events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(events.first.map { if case .userText(let c) = $0.kind { c.text == "hi" } else { false } } == true)
        let snap = await controller.snapshot
        #expect(snap.session.status == .finished)
        #expect(snap.session.lastSeq == 5)
        #expect(snap.session.backendSessionID == "be-123")
        #expect(snap.session.model == "claude-opus-4-8")
        #expect(snap.pendingApprovals.isEmpty)
    }

    @Test func persistsCanonicalTranscriptJSONL() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, url, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "hi"))
        await controller.join()
        await controller.shutdown()

        let (header, events) = try TranscriptReader(url: url).read()
        #expect(header.backend == .claudeCode)
        #expect(events.map(\.seq) == [1, 2, 3, 4, 5])  // injected userText + 4 scripted
        #expect(events.last.map { if case .runFinished = $0.kind { true } else { false } } == true)
    }

    @Test func approvalRoundTripDrivesStatus() async throws {
        let backend = ScriptedBackend { e, approvals in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-1", model: "m", cwd: "/tmp", toolNames: [])))
            let req = ApprovalRequest(
                id: .generate(), sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                createdAt: fixedNow)
            e.emit(.approvalRequested(req))
            let resolved = await approvals.waitForDecision(req)
            e.emit(.approvalResolved(resolved))
            if case .allow = resolved.decision {
                e.emit(.toolResult(ToolResult(toolCallID: "t1", content: .string("ok"), isError: false)))
            }
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let statusAtApproval = LockedBox<SessionStatus?>(nil)
        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream {
                events.append(event)
                if case .approvalRequested(let req) = event.kind {
                    statusAtApproval.set(await controller.snapshot.session.status)
                    try? await controller.respondToApproval(req.id, .allow())
                }
            }
            return events
        }
        await controller.start(prompt: AgentInput(text: "edit"))
        let events = await collected.value

        #expect(statusAtApproval.get() == .awaitingApproval)
        #expect(events.contains { if case .approvalResolved = $0.kind { true } else { false } })
        #expect(events.contains { if case .toolResult = $0.kind { true } else { false } })
        let snap = await controller.snapshot
        #expect(snap.session.status == .finished)
        #expect(snap.pendingApprovals.isEmpty)
    }

    @Test func multiTurnChatInjectsUserTextAndStaysAlive() async throws {
        // Turn 1, then await a follow-up turn, then end — modeling streaming Claude
        // where a success `result` is a turn boundary (awaitingInput), not run end.
        let backend = ScriptedBackend(multiTurn: { e, _, inputs in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a1", text: "First answer.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            var iterator = inputs.makeAsyncIterator()
            if await iterator.next() != nil {
                e.emit(.assistantText(TextChunk(messageID: "a2", text: "Second answer.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            }
        })
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        await controller.start(prompt: AgentInput(text: "First question"))

        // After turn 1 the session is awaiting input, not finished.
        await waitForStatus(controller, .awaitingInput)
        #expect(await controller.snapshot.session.status == .awaitingInput)

        try await controller.sendInput(AgentInput(text: "Second question"))
        await waitForStatus(controller, .awaitingInput)

        await controller.shutdown()
        let events = await collected.value

        let userTexts = events.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(userTexts == ["First question", "Second question"])
        let assistantTexts = events.compactMap { event -> String? in
            if case .assistantText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(assistantTexts == ["First answer.", "Second answer."])
    }

    @Test func conversationalModeResumesPerTurnAndStaysAlive() async throws {
        // Each turn is its own single-shot run that emits a terminal runFinished;
        // in conversational mode that means "awaiting input", and the next message
        // resumes — modeling per-turn `claude --resume`.
        let turnCount = LockedBox(0)
        let backend = ScriptedBackend { e, _ in
            let n = turnCount.get() + 1
            turnCount.set(n)
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a\(n)", text: "answer \(n)", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)
        // Terminal runFinished does NOT end a conversational session.
        #expect(await controller.snapshot.session.status == .awaitingInput)

        try await controller.sendInput(AgentInput(text: "q2"))
        await waitForStatus(controller, .awaitingInput)

        await controller.shutdown()
        let events = await collected.value

        let userTexts = events.compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
        let answers = events.compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
        #expect(userTexts == ["q1", "q2"])
        #expect(answers == ["answer 1", "answer 2"])
        #expect(turnCount.get() == 2)  // two separate runs (start + resume)
    }

    @Test func conversationalFollowUpSentDuringRunCloseIsNotDropped() async throws {
        // Regression: the real backend emits a turn's terminal `runFinished` (→ the UI
        // flips to awaitingInput and re-enables the composer) BEFORE its event stream
        // actually closes and `runTask` clears. A follow-up sent in that window used to
        // hit `guard runTask == nil` and be silently dropped — the message landed in the
        // transcript with no turn ever started, leaving the chat stuck with no reply.
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }

        await controller.start(prompt: AgentInput(text: "q1"))
        // Turn 1's runFinished has been ingested → awaitingInput, but the stream is held
        // open, so `runTask` is still set: precisely the drop window.
        await waitForStatus(controller, .awaitingInput)

        try await controller.sendInput(AgentInput(text: "q2"))
        // The follow-up must be queued and keep the session live, not dropped.
        #expect(await controller.snapshot.session.status == .running)

        // Release turn 1; the queued q2 must now run as a real (resumed) turn.
        backend.release(turn: 1)
        await waitFor { await self.assistantTexts(controller).contains("answer 2") }
        backend.release(turn: 2)

        await controller.shutdown()
        let events = await collected.value
        let userTexts = events.compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
        let answers = events.compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
        #expect(userTexts == ["q1", "q2"])
        #expect(answers == ["answer 1", "answer 2"])
    }

    private func assistantTexts(_ controller: SessionController) async -> [String] {
        await controller.transcriptSoFar().compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
    }

    private func waitFor(timeoutMs: Int = 3000, _ predicate: @Sendable () async -> Bool) async {
        var elapsed = 0
        while await predicate() == false && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    @Test func streamErrorSynthesizesTerminalStatus() async throws {
        struct Boom: Error {}
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.fail(Boom())
        }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "x"))
        await controller.join()
        let snap = await controller.snapshot
        #expect(snap.session.status == .error)
        #expect(snap.session.lastSeq >= 1)
    }

    @Test func integrateThroughControllerLandsBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })
        let project = repo.project()
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "agent-work")

        // The agent "edits" a file in its worktree, then the turn completes.
        let wtPath = worktree.path
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
            let file = (wtPath as NSString).appendingPathComponent("agent.txt")
            try? "from agent\n".write(toFile: file, atomically: true, encoding: .utf8)
            e.emit(.fileChange(FileChange(path: "agent.txt", kind: .add)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "write a file"))
        await controller.join()

        // Live diff reflects the uncommitted agent edit.
        let diff = try await controller.diff()
        #expect(diff.files.contains { $0.path == "agent.txt" })

        // Integrate squashes the work onto main.
        let result = try await controller.integrate(strategy: .squash)
        guard case .clean = result else {
            Issue.record("expected clean integration, got \(result)")
            return
        }
        #expect(repo.read("agent.txt") == "from agent\n")
    }
}

@Suite("SessionStatus — state machine")
struct SessionStatusTests {
    @Test func terminalStatesAreSticky() {
        let after = SessionStatus.transition(.finished, on: .assistantText(
            TextChunk(messageID: "m", text: "x", isPartial: false)))
        #expect(after == .finished)
    }

    @Test func approvalCycleReturnsToRunning() {
        var s = SessionStatus.idle
        s = SessionStatus.transition(s, on: .sessionStarted(SessionStarted(
            backendSessionID: "b", model: "m", cwd: "/", toolNames: [])))
        #expect(s == .running)
        let req = ApprovalRequest(
            id: .generate(), sessionID: .generate(), toolCallID: nil, toolName: "Write",
            input: .null, title: "t", risk: .write, createdAt: fixedNow)
        s = SessionStatus.transition(s, on: .approvalRequested(req))
        #expect(s == .awaitingApproval)
        s = SessionStatus.transition(s, on: .approvalResolved(ApprovalResolved(
            id: req.id, decision: .allow(), decidedBy: "ui", decidedAt: fixedNow)))
        #expect(s == .running)
    }

    @Test func recoverableErrorDoesNotTerminate() {
        let s = SessionStatus.transition(.running, on: .error(
            AgentError(recoverable: true, message: "retry")))
        #expect(s == .running)
        let fatal = SessionStatus.transition(.running, on: .error(
            AgentError(recoverable: false, message: "boom")))
        #expect(fatal == .error)
    }

    @Test func turnCompletedAwaitsInput() {
        let s = SessionStatus.transition(.running, on: .turnCompleted(
            TurnCompleted(stopReason: "end_turn", usage: nil)))
        #expect(s == .awaitingInput)
    }
}

/// A backend that emits a turn's terminal `runFinished` and then HOLDS its event stream
/// open until `release(turn:)` — reproducing the real `ClaudeCodeBackend` window where the
/// turn already looks finished (status → awaitingInput) but the stream hasn't closed and
/// `runTask` hasn't cleared. Each `start`/`resume` is the next turn, answering "answer N".
private final class GatedTurnBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = BackendCapabilities(
        interactiveApprovals: true, allowAlwaysScopes: [.session], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)

    private let turnCount = LockedBox(0)
    private let gates = LockedBox<[Int: AsyncThrowingStream<AgentEvent, Error>.Continuation]>([:])

    /// Finish the held stream of turn `n`, letting the controller's run loop complete.
    func release(turn n: Int) {
        var g = gates.get()
        let cont = g.removeValue(forKey: n)
        gates.set(g)
        cont?.finish()
    }

    private func run(_ sessionID: SessionID) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let n = turnCount.get() + 1
            turnCount.set(n)
            var seq: UInt64 = 0
            func emit(_ kind: AgentEvent.Kind) {
                seq += 1
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
                    backend: Self.id, nativeType: nil, kind: kind))
            }
            emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            emit(.assistantText(TextChunk(messageID: "a\(n)", text: "answer \(n)", isPartial: false)))
            emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emit(.runFinished(RunFinished(outcome: .completed)))
            // Hold the stream open until the test releases this turn.
            var g = gates.get()
            g[n] = continuation
            gates.set(g)
        }
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> { self.run(run.sessionID) }
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> { run(resume.sessionID) }
    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision) async throws {}
    func interrupt() async {}
    func shutdown() async {
        let g = gates.get()
        gates.set([:])
        for cont in g.values { cont.finish() }
    }
}

/// Minimal thread-safe box for capturing a value across the test's concurrent tasks.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}
