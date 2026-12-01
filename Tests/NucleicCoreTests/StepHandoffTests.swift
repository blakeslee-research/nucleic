import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTransfer

@testable import NucleicCore

/// The app's half of the step-boundary handoff (platform plan B2), over recorded backend streams:
/// pausing a running turn keeps its pending approvals (they travel in the checkpoint), continuing
/// it shows them again under their own IDs rather than asking again, an answer given before the
/// continued run reaches the call is held and forwarded exactly once, and a checkpoint the
/// backend refuses leaves the session waiting for the user instead of errored.
@Suite("Step-boundary handoff", .serialized)
struct StepHandoffTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeController(
        backend: StepRecordingBackend
    ) throws -> (controller: SessionController, transcript: URL, cleanup: @Sendable () -> Void) {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-step-\(UUID().uuidString)")
        let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("transcript.jsonl"))
        let header = SessionHeader(
            sessionID: backend.sessionID, backend: .claudeCode, worktree: "/tmp",
            createdAt: Self.now)
        let writer = try TranscriptWriter(url: url, header: header)
        let session = Session(
            id: backend.sessionID, projectID: .generate(), backend: .claudeCode,
            backendSessionID: "native-1", title: "step handoff", status: .idle,
            transcriptPath: url.path, createdAt: Self.now, updatedAt: Self.now)
        TestProcessGuards.install()
        let controller = SessionController(
            session: session, backend: backend, transcript: writer, conversational: true,
            now: { Self.now })
        return (controller, url, { try? FileManager.default.removeItem(atPath: dir) })
    }

    private func transcriptKinds(_ url: URL) throws -> [String] {
        try TranscriptReader(url: url).read().events.map { event in
            switch event.kind {
            case .approvalRequested(let request): "requested:\(request.id.rawValue)"
            case .approvalResolved(let resolved): "resolved:\(resolved.id.rawValue)"
            case .runFinished: "runFinished"
            case .error: "error"
            default: "other"
            }
        }
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    // MARK: Source

    @Test func aPausedTurnKeepsItsPendingApprovalAndStampsIt() async throws {
        let backend = StepRecordingBackend()
        let (controller, url, cleanup) = try makeController(backend: backend)
        defer { cleanup() }
        #expect(await controller.supportsStepBoundaries)
        await controller.start(prompt: AgentInput(text: "run the checks"))
        #expect(await until { await controller.snapshot.pendingApprovals.count == 1 })

        let checkpoint = try #require(try await controller.pauseForHandoff())
        #expect(checkpoint.stepIndex == 2)
        #expect(checkpoint.turn.turnIndex == 1)
        #expect(checkpoint.pendingApprovals.map(\.approvalID) == [StepRecordingBackend.carriedID])
        // Not orphan-denied: the card stays, and the transcript records no resolution.
        #expect(await controller.snapshot.pendingApprovals.map(\.id) == [StepRecordingBackend.carriedID])
        #expect(!(try transcriptKinds(url)).contains("resolved:\(StepRecordingBackend.carriedID.rawValue)"))
        #expect(await controller.snapshot.session.status == .awaitingInput)
    }

    @Test func nothingRunningIsQuiescent() async throws {
        let backend = StepRecordingBackend()
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }
        #expect(try await controller.pauseForHandoff() == nil)
        #expect(backend.pauseCount == 0)
    }

    @Test func aQueuedFollowUpBlocksThePause() async throws {
        let backend = StepRecordingBackend()
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }
        await controller.start(prompt: AgentInput(text: "run the checks"))
        #expect(await until { await controller.snapshot.pendingApprovals.count == 1 })
        try await controller.sendInput(AgentInput(text: "and then the docs"))
        await #expect(throws: SessionController.StepHandoffError.followUpQueued) {
            try await controller.pauseForHandoff()
        }
        #expect(backend.pauseCount == 0)
    }

    // MARK: Destination

    @Test func aCarriedApprovalIsReRegisteredNotAskedAgain() async throws {
        let backend = StepRecordingBackend(resume: .reAsk)
        let (controller, url, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        #expect(await controller.resumeAfterHandoff(at: StepRecordingBackend.checkpoint) == nil)
        // The carried card is up under its own ID; the live request is folded into it.
        #expect(await until { backend.liveRequestRaised })
        #expect(await controller.snapshot.pendingApprovals.map(\.id) == [StepRecordingBackend.carriedID])
        try await controller.respondToApproval(
            StepRecordingBackend.carriedID, .allow(), by: "Mac")
        #expect(await until { await controller.snapshot.session.status == .awaitingInput })
        #expect(backend.responses.map(\.id) == [backend.liveID])
        let kinds = try transcriptKinds(url)
        #expect(!kinds.contains("requested:\(backend.liveID.rawValue)"))
        #expect(kinds.contains("resolved:\(StepRecordingBackend.carriedID.rawValue)"))
        #expect(!kinds.contains("resolved:\(backend.liveID.rawValue)"))
        #expect(await controller.snapshot.pendingApprovals.isEmpty)
    }

    @Test func anAnswerGivenEarlyIsHeldAndForwardedExactlyOnce() async throws {
        let backend = StepRecordingBackend(resume: .reAsk, holdBeforeAsking: true)
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        #expect(await controller.resumeAfterHandoff(at: StepRecordingBackend.checkpoint) == nil)
        // The user answers the carried card before the continued run reaches the call.
        try await controller.respondToApproval(StepRecordingBackend.carriedID, .allow(), by: "Mac")
        try await controller.respondToApproval(
            StepRecordingBackend.carriedID, .deny(reason: "second thoughts"), by: "iPhone")
        #expect(backend.responses.isEmpty)
        #expect(await controller.snapshot.pendingApprovals.isEmpty)
        backend.releaseAsk()
        #expect(await until { await controller.snapshot.session.status == .awaitingInput })
        #expect(backend.responses.map(\.id) == [backend.liveID])
        #expect(backend.responses.map(\.responder) == ["Mac"])
    }

    @Test func anUnknownIDStillFallsThroughToTheBackend() async throws {
        let backend = StepRecordingBackend()
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }
        await #expect(throws: BackendError.self) {
            try await controller.respondToApproval(ApprovalID(rawValue: "never"), .allow(), by: "Mac")
        }
    }

    @Test(arguments: [StepRecordingBackend.Resume.refuse, .unsupported])
    func aRefusedCheckpointLeavesTheSessionForTheUser(resume: StepRecordingBackend.Resume) async throws {
        let backend = StepRecordingBackend(resume: resume)
        let (controller, url, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let refusal = await controller.resumeAfterHandoff(at: StepRecordingBackend.checkpoint)
        #expect(refusal != nil)
        #expect(SessionController.refusesCheckpoint(try #require(refusal)))
        #expect(await until { await controller.snapshot.session.status == .awaitingInput })
        // Not an errored turn: no error event, no synthesized terminal.
        let kinds = try transcriptKinds(url)
        #expect(!kinds.contains("error"))
        #expect(!kinds.contains("runFinished"))
    }

    // MARK: Native positions

    @Test func claudesTranscriptPositionIsReadUnderThisHostsWorktree() {
        let checkpoint = AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "s"), backend: .claudeCode,
            turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: 1,
            native: .init(
                backendSessionID: "native-1", relativePath: "projects/-src-wt/native-1.jsonl",
                byteLength: 10, sha256: nil, boundary: .claudeDeferMarker(toolUseID: "t")),
            pendingToolCall: .init(toolCallID: "t", toolName: "Bash", input: .object([:])),
            pendingApprovals: [],
            worktree: .init(path: "/src/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Self.now)
        let moved = AppStore.localized(
            checkpoint, nativeTranscriptPath: "/Users/me/.claude/projects/-dst-wt/native-1.jsonl")
        #expect(moved.native.relativePath == "projects/-dst-wt/native-1.jsonl")
        #expect(moved.native.boundary == checkpoint.native.boundary)
        #expect(AppStore.localized(checkpoint, nativeTranscriptPath: nil) == checkpoint)
    }

    @Test func theCodexRolloutShipsCutToItsBoundary() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // Round 6d (S1-1): a rollout path is the exact shape Codex writes (`CodexRolloutPath`), and the thread id that ends
        // the file name must be the session's backend id; the old fixture names (`rollout-thread-1.jsonl`) are refused.
        let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
        let relative = "sessions/2026/10/13/rollout-2026-10-13T10-00-00-\(thread).jsonl"
        let rollout = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("boundary\ntorn tail after the kill".utf8).write(to: rollout)
        let checkpoint = AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "s"), backend: .codex,
            turn: .init(turnIndex: 1, nativeTurnID: "turn-1"), stepIndex: 1,
            native: .init(
                backendSessionID: thread, relativePath: relative, byteLength: 9,
                sha256: nil, boundary: .codexFunctionCallOutput(callID: "call_1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Self.now)
        let staging = home.appendingPathComponent("staging", isDirectory: true)

        let source = try AppStore.stageCodexRollout(
            for: checkpoint, in: staging, codexHome: home.path)
        #expect(source.itemID == TransferBackendPayloadSource.codexStepRolloutItemID)
        #expect(source.restoresBackendSession)
        #expect(try Data(contentsOf: source.sourceURL) == Data("boundary\n".utf8))
        let metadata = try JSONDecoder().decode(
            AppStore.CodexStepRolloutMetadata.self, from: source.metadata)
        #expect(metadata.relativePath == relative)
        #expect(metadata.byteLength == 9)

        // A rollout shorter than the boundary cannot be shipped.
        try Data("short".utf8).write(to: rollout)
        #expect(throws: AppStore.StepHandoffPauseError.self) {
            try AppStore.stageCodexRollout(for: checkpoint, in: staging, codexHome: home.path)
        }
    }

    @Test func onlyARolloutUnderSessionsMayLand() {
        // Round 6d (S1-1): only the exact shape Codex writes is accepted; `rollout-a.jsonl` is not one.
        #expect(AppStore.isSafeCodexRelativePath(
            "sessions/2026/10/13/rollout-2026-10-13T10-00-00-01a11dc6-5adf-7b42-be22-7ed16e3e3521.jsonl"))
        #expect(!AppStore.isSafeCodexRelativePath("sessions/2026/10/13/rollout-a.jsonl"))
        #expect(!AppStore.isSafeCodexRelativePath("sessions/../auth.json"))
        #expect(!AppStore.isSafeCodexRelativePath("state_5.sqlite"))
        #expect(!AppStore.isSafeCodexRelativePath("sessions//rollout.jsonl"))
        #expect(!AppStore.isSafeCodexRelativePath("/sessions/rollout.jsonl"))
    }
}

/// A step-capable backend replaying recorded streams. `start` runs two steps, raises one approval
/// and waits; `pauseAtNextStep` parks there and ends the stream with no `runFinished`, as A4's
/// adapters do. `resume(at:)` either refuses the checkpoint the way A5's pre-flight does, or
/// re-raises the paused call's approval under a new ID (as the CLI does) and finishes the turn
/// once it is answered.
final class StepRecordingBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode
    static let carriedID = ApprovalID(rawValue: "approval-carried")
    static let sessionIDValue = SessionID(rawValue: "s-step-handoff")

    enum Resume: Sendable, CustomTestStringConvertible {
        case reAsk, refuse, unsupported
        var testDescription: String { "\(self)" }
    }

    static let checkpoint = AgentStepCheckpoint(
        sessionID: sessionIDValue, backend: .claudeCode,
        turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: 2,
        native: .init(
            backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
            boundary: .claudeDeferMarker(toolUseID: "call_2")),
        pendingToolCall: .init(toolCallID: "call_2", toolName: "Bash", input: .object([:])),
        pendingApprovals: [.init(
            approvalID: carriedID, toolCallID: "call_2", toolName: "Bash",
            input: .object(["command": .string("make test")]), title: "Run make test",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))],
        worktree: .init(path: "/tmp", branch: nil, headCommit: nil, uncommittedDigest: nil),
        resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))

    let capabilities = BackendCapabilities(
        interactiveApprovals: true, allowAlwaysScopes: [.session], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)
    var sessionID: SessionID { Self.sessionIDValue }
    let liveID = ApprovalID(rawValue: "approval-live")
    let approvals = ApprovalCoordinator()

    private let resumeMode: Resume
    private let holdBeforeAsking: Bool
    private let lock = NSLock()
    private var running: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var askGate: CheckedContinuation<Void, Never>?
    private var askReleased = false
    private var recordedResponses: [(id: ApprovalID, responder: String)] = []
    private var pauses = 0
    private var raised = false

    init(resume: Resume = .reAsk, holdBeforeAsking: Bool = false) {
        self.resumeMode = resume
        self.holdBeforeAsking = holdBeforeAsking
    }

    var pauseCount: Int { lock.withLock { pauses } }
    var liveRequestRaised: Bool { lock.withLock { raised } }
    var responses: [(id: ApprovalID, responder: String)] { lock.withLock { recordedResponses } }
    var supportsStepBoundaries: Bool { true }

    private static func event(_ kind: AgentEvent.Kind, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sessionIDValue, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
            backend: id, nativeType: nil, kind: kind)
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { running = continuation }
            continuation.yield(Self.event(.sessionStarted(SessionStarted(
                backendSessionID: "native-1", model: "m", cwd: "/tmp", toolNames: [])), 1))
            continuation.yield(Self.event(.approvalRequested(ApprovalRequest(
                id: Self.carriedID, sessionID: Self.sessionIDValue, toolCallID: "call_2",
                toolName: "Bash", input: .object(["command": .string("make test")]),
                title: "Run make test", risk: .execute,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000))), 2))
        }
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func pauseAtNextStep() async throws -> AgentStepCheckpoint {
        let stream = lock.withLock { () -> AsyncThrowingStream<AgentEvent, Error>.Continuation? in
            pauses += 1
            defer { running = nil }
            return running
        }
        guard let stream else { throw BackendError.notRunning }
        stream.finish()
        var parked = Self.checkpoint
        parked = AgentStepCheckpoint(
            sessionID: parked.sessionID, backend: parked.backend, turn: .init(turnIndex: nil, nativeTurnID: nil),
            stepIndex: parked.stepIndex, native: parked.native,
            pendingToolCall: parked.pendingToolCall, pendingApprovals: [],
            worktree: parked.worktree, resume: parked.resume, createdAt: parked.createdAt)
        return parked
    }

    func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        switch resumeMode {
        case .refuse:
            return AsyncThrowingStream { $0.finish(throwing: StepResumeError.markerMissing(toolUseID: "call_2", transcript: "/tmp/native-1.jsonl")) }
        case .unsupported:
            return AsyncThrowingStream { $0.finish(throwing: BackendError.unsupported("off here")) }
        case .reAsk:
            break
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(Self.event(.assistantText(TextChunk(
                    messageID: "resumed", text: "continuing", isPartial: false)), 10))
                if self.holdBeforeAsking { await self.waitForAsk() }
                let live = ApprovalRequest(
                    id: self.liveID, sessionID: Self.sessionIDValue, toolCallID: "call_2",
                    toolName: "Bash", input: .object(["command": .string("make test")]),
                    title: "Run make test", risk: .execute,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_001))
                self.lock.withLock { self.raised = true }
                continuation.yield(Self.event(.approvalRequested(live), 11))
                let resolved = await self.approvals.waitForDecision(live)
                continuation.yield(Self.event(.approvalResolved(resolved), 12))
                continuation.yield(Self.event(.runFinished(RunFinished(outcome: .completed)), 13))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func releaseAsk() {
        let gate = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            askReleased = true
            defer { askGate = nil }
            return askGate
        }
        gate?.resume()
    }

    private func waitForAsk() async {
        await withCheckedContinuation { gate in
            let released = lock.withLock { () -> Bool in
                if askReleased { return true }
                askGate = gate
                return false
            }
            if released { gate.resume() }
        }
    }

    func send(_ input: AgentInput) async throws {}

    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {
        let outcome = await approvals.resolve(approvalID, decision, by: responder)
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
        lock.withLock { recordedResponses.append((approvalID, responder)) }
    }

    func interrupt() async {}

    func shutdown() async {
        let stream = lock.withLock { () -> AsyncThrowingStream<AgentEvent, Error>.Continuation? in
            defer { running = nil }
            return running
        }
        stream?.finish()
        await approvals.cancelOutstanding(reason: "shutdown")
    }
}
