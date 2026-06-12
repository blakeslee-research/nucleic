import Foundation
import Testing

@testable import NucleicCore

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

private func makeController(
    backend: any AgentBackend,
    worktreeManager: (any WorktreeManaging)? = nil,
    project: Project? = nil,
    worktree: Worktree? = nil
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
        now: { fixedNow })
    return (controller, url, { try? FileManager.default.removeItem(atPath: dir) })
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

        #expect(events.map(\.seq) == [1, 2, 3, 4])
        let snap = await controller.snapshot
        #expect(snap.session.status == .finished)
        #expect(snap.session.lastSeq == 4)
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
        #expect(events.map(\.seq) == [1, 2, 3, 4])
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

/// Minimal thread-safe box for capturing a value across the test's concurrent tasks.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}
