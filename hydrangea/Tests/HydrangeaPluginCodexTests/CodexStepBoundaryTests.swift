import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// Codex app-server's A4 step boundary (`CodexStepBoundary`). The F4 spike kept no raw rollouts
/// in the repo, so the rollout lines here are shaped from docs/spikes/F4_CODEX_RESUME.md §5.1:
/// `response_item:function_call`, then `event_msg:item_completed` (the early hint), then the
/// `function_call_output` record that is the durable boundary.
/// The backend's end-to-end halves (a scripted app-server) stay in the embedding app's tests with
/// the backend until it moves.
@Suite struct CodexStepBoundaryTests {
    private static let session = SessionID(rawValue: "codex-step-session")

    static func call(_ id: String) -> String {
        #"{"timestamp":"2026-10-08T23:08:21.100Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"cat a.txt\"}","call_id":"\#(id)"}}"#
    }
    static func hint(_ id: String) -> String {
        #"{"timestamp":"2026-10-08T23:08:21.110Z","type":"event_msg","payload":{"type":"item_completed","item_id":"\#(id)"}}"#
    }
    static func output(_ id: String, type: String = "function_call_output") -> String {
        #"{"timestamp":"2026-10-08T23:08:21.120Z","type":"response_item","payload":{"type":"\#(type)","call_id":"\#(id)","output":"HYDRANGEA"}}"#
    }
    static func itemStarted(_ id: String, type: String = "commandExecution") -> JSONValue {
        .object(["item": .object(["type": .string(type), "id": .string(id)])])
    }

    @Test func onlyTheOutputRecordIsDurable() {
        #expect(CodexStepBoundary.outputCallID(inRolloutLine: Self.call("call_1")) == nil)
        #expect(CodexStepBoundary.outputCallID(inRolloutLine: Self.hint("call_1")) == nil)
        #expect(CodexStepBoundary.outputCallID(inRolloutLine: Self.output("call_1")) == "call_1")
        #expect(CodexStepBoundary.outputCallID(
            inRolloutLine: Self.output("call_2", type: "custom_tool_call_output")) == "call_2")
        #expect(CodexStepBoundary.outputCallID(inRolloutLine: "{not json") == nil)
    }

    @Test func lineReaderHoldsATornLastLine() {
        var reader = CodexStepBoundary.LineReader(startingAt: 100)
        let first = Self.call("c") + "\n" + String(Self.output("c").prefix(20))
        let lines = reader.consume(Data(first.utf8))
        #expect(lines.count == 1)
        #expect(lines[0].endOffset == 100 + UInt64(Self.call("c").utf8.count + 1))
        let rest = String(Self.output("c").dropFirst(20)) + "\n"
        let more = reader.consume(Data(rest.utf8))
        #expect(more.map(\.line) == [Self.output("c")])
        #expect(reader.offset == 100 + UInt64(first.utf8.count + rest.utf8.count))
    }

    @Test func stepsStartOnItemStartedAndCompleteOnTheRecord() {
        var tracker = CodexStepBoundary.Tracker()
        #expect(tracker.notification(method: "item/started", params: .object([
            "item": .object(["type": .string("agentMessage"), "id": .string("m")]),
        ])).isEmpty)
        #expect(tracker.notification(method: "item/started", params: Self.itemStarted("call_1"))
            == [.stepStarted(StepStarted(
                stepIndex: 0, toolCallID: "call_1", toolName: "commandExecution"))])
        // item/completed is only a hint: it closes nothing.
        #expect(tracker.notification(method: "item/completed", params: Self.itemStarted("call_1"))
            .isEmpty)
        #expect(tracker.rolloutLine(Self.call("call_1"), endOffset: 10).events.isEmpty)
        #expect(tracker.rolloutLine(Self.hint("call_1"), endOffset: 20).events.isEmpty)
        let done = tracker.rolloutLine(Self.output("call_1"), endOffset: 30)
        #expect(!done.parked)
        #expect(done.events == [.stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: "call_1", toolName: "commandExecution",
            durability: StepDurabilityMarker(source: .codexRollout, byteOffset: 30)))])
        #expect(tracker.completedSteps == 1)
    }

    @Test func anArmedPauseParksAtTheNextDurableOutput() throws {
        var tracker = CodexStepBoundary.Tracker()
        _ = tracker.notification(method: "item/started", params: Self.itemStarted("call_1"))
        _ = tracker.rolloutLine(Self.output("call_1"), endOffset: 30)
        _ = tracker.notification(method: "item/started", params: Self.itemStarted(
            "call_2", type: "fileChange"))
        tracker.pauseArmed = true
        #expect(!tracker.rolloutLine(Self.hint("call_2"), endOffset: 40).parked)
        let landed = tracker.rolloutLine(Self.output("call_2"), endOffset: 55)
        #expect(landed.parked)
        #expect(landed.events.map(\.tag) == ["stepCompleted"])

        let run = RunSpec(
            sessionID: Self.session, worktree: "/root/f4-spike/work",
            prompt: AgentInput(parts: []), model: "gpt-6.1", effort: "medium",
            extensions: RunExtensions())
        let checkpoint = try #require(tracker.checkpoint(
            sessionID: Self.session, threadID: "01a11dc6", turnID: "turn-1",
            rolloutPath: "/root/.codex/sessions/2026/10/08/rollout-x.jsonl", run: run,
            createdAt: Date(timeIntervalSinceReferenceDate: 0)))
        #expect(checkpoint.backend == .codex)
        #expect(checkpoint.stepIndex == 2)
        #expect(checkpoint.pendingToolCall == nil)  // Codex pauses between calls
        #expect(checkpoint.turn.nativeTurnID == "turn-1")
        #expect(checkpoint.native.byteLength == 55)
        #expect(checkpoint.native.relativePath == "sessions/2026/10/08/rollout-x.jsonl")
        #expect(checkpoint.native.boundary == .codexFunctionCallOutput(callID: "call_2"))
        #expect(checkpoint.resume.model == "gpt-6.1")
    }
}

// MARK: - A5 resume at a step checkpoint

/// `CodexStepBoundary.resumePlan` and `localRolloutPath`. The rollout lines are the same shapes the A4
/// tests use (docs/spikes/F4_CODEX_RESUME.md §5.1).
extension CodexStepBoundaryTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let sourceWorktree = "/root/f4-spike/work"
    private static let destinationWorktree = "/root/f4-spike/other/work-b"
    private static let relative = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(thread).jsonl"

    /// A rollout paused after `call_1`'s output, plus the bytes of a following call.
    private static func rolloutLines() -> [String] {
        [
            #"{"type":"session_meta","payload":{"id":"\#(thread)"}}"#,
            call("call_1"), hint("call_1"), output("call_1"),
        ]
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkpoint(
        callID: String = "call_1", byteLength: UInt64?, sha256: String?,
        relativePath: String? = relative, stepIndex: Int = 1
    ) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: session, backend: .codex,
            turn: .init(turnIndex: nil, nativeTurnID: "turn-1"), stepIndex: stepIndex,
            native: .init(
                backendSessionID: thread, relativePath: relativePath, byteLength: byteLength,
                sha256: sha256, boundary: .codexFunctionCallOutput(callID: callID)),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(
                path: sourceWorktree, branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: "gpt-fake", effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSinceReferenceDate: 813_000_000))
    }

    private static func spec(
        worktree: String = destinationWorktree, backendSessionID: String = thread,
        prompt: AgentInput? = nil, fork: Bool = false
    ) -> ResumeSpec {
        ResumeSpec(
            sessionID: session, backendSessionID: backendSessionID, worktree: worktree,
            prompt: prompt, model: "gpt-fake", fork: fork, extensions: RunExtensions())
    }

    /// Writes the rollout under a scratch `CODEX_HOME` at the checkpoint's relative path.
    private static func shippedRollout(_ lines: [String]) throws -> (home: String, path: String) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-home-\(UUID().uuidString)", isDirectory: true)
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return (home.path, url.path)
    }

    @Test func theCheckpointMapsOntoThreadResumeAndAnEmptyTurn() throws {
        let lines = Self.rolloutLines()
        let shipped = try Self.shippedRollout(lines)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: shipped.path))
        let checkpoint = Self.checkpoint(
            byteLength: UInt64(bytes.count), sha256: Self.sha256Hex(bytes))

        let located = CodexStepBoundary.localRolloutPath(
            checkpoint: checkpoint, spec: Self.spec(), environment: ["CODEX_HOME": shipped.home])
        #expect(located == shipped.path)

        let plan = try CodexStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(), rolloutPath: located)
        #expect(plan.threadID == Self.thread)
        #expect(plan.callID == "call_1")
        #expect(plan.stepIndex == 1)
        #expect(plan.rolloutPath == shipped.path)
        // A moved worktree is passed to `thread/resume`; the same worktree keeps the thread's.
        #expect(plan.resumeCWD == Self.destinationWorktree)
        let same = try CodexStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(worktree: Self.sourceWorktree),
            rolloutPath: nil)
        #expect(same.resumeCWD == nil)
        #expect(same.rolloutPath == nil)
    }

    @Test func theShippedRolloutIsCheckedAgainstTheCheckpoint() throws {
        let lines = Self.rolloutLines()
        let shipped = try Self.shippedRollout(lines)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: shipped.path))
        let length = UInt64(bytes.count)
        let digest = Self.sha256Hex(bytes)
        func plan(_ checkpoint: AgentStepCheckpoint, path: String? = shipped.path) throws {
            _ = try CodexStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: Self.spec(), rolloutPath: path)
        }
        // Exactly what was shipped, and a longer file whose prefix still matches.
        try plan(Self.checkpoint(byteLength: length, sha256: digest))
        let longer = try Self.shippedRollout(lines + [Self.call("call_2")])
        try plan(Self.checkpoint(byteLength: length, sha256: digest), path: longer.path)
        // No byte length (the source could not read it): only existence is checked.
        try plan(Self.checkpoint(byteLength: nil, sha256: nil))

        #expect(throws: StepResumeError.rolloutMissing(path: "/nonexistent/rollout.jsonl")) {
            try plan(Self.checkpoint(byteLength: length, sha256: digest),
                path: "/nonexistent/rollout.jsonl")
        }
        // Truncated in transit.
        #expect(throws: StepResumeError.rolloutMismatch(path: shipped.path)) {
            try plan(Self.checkpoint(byteLength: length + 10, sha256: digest))
        }
        // Same length, different bytes.
        #expect(throws: StepResumeError.rolloutMismatch(path: shipped.path)) {
            try plan(Self.checkpoint(byteLength: length, sha256: String(repeating: "0", count: 64)))
        }
        // The checkpoint names an output that is not in the prefix (a cut before the record).
        let upToCall = Data((lines.prefix(2).joined(separator: "\n") + "\n").utf8)
        #expect(throws: StepResumeError.boundaryMissing(callID: "call_1")) {
            try plan(Self.checkpoint(
                byteLength: UInt64(upToCall.count), sha256: Self.sha256Hex(upToCall)))
        }
    }

    @Test func aCheckpointThatDoesNotFitIsRefusedBeforeAnyProcessStarts() throws {
        let checkpoint = Self.checkpoint(byteLength: nil, sha256: nil)
        func refused(_ spec: ResumeSpec, _ expected: StepResumeError) {
            #expect(throws: expected) {
                _ = try CodexStepBoundary.resumePlan(
                    checkpoint: checkpoint, spec: spec, rolloutPath: nil)
            }
        }
        refused(Self.spec(backendSessionID: "other"),
            .sessionMismatch(checkpoint: Self.thread, spec: "other"))
        refused(Self.spec(prompt: AgentInput(text: "continue")), .promptNotAllowed)
        refused(Self.spec(fork: true), .forkNotAllowed)

        let claudeBoundary = AgentStepCheckpoint(
            sessionID: checkpoint.sessionID, backend: .codex, turn: checkpoint.turn,
            stepIndex: 1,
            native: .init(
                backendSessionID: Self.thread, relativePath: nil, byteLength: nil, sha256: nil,
                boundary: .claudeDeferMarker(toolUseID: "toolu_x")),
            pendingToolCall: nil, pendingApprovals: [], worktree: checkpoint.worktree,
            resume: checkpoint.resume, createdAt: checkpoint.createdAt)
        #expect(throws: StepResumeError.wrongBoundary) {
            _ = try CodexStepBoundary.resumePlan(
                checkpoint: claudeBoundary, spec: Self.spec(), rolloutPath: nil)
        }
        let wrongBackend = AgentStepCheckpoint(
            sessionID: checkpoint.sessionID, backend: .claudeCode, turn: checkpoint.turn,
            stepIndex: 1, native: checkpoint.native, pendingToolCall: nil,
            pendingApprovals: [], worktree: checkpoint.worktree, resume: checkpoint.resume,
            createdAt: checkpoint.createdAt)
        #expect(throws: StepResumeError.wrongBackend(.claudeCode)) {
            _ = try CodexStepBoundary.resumePlan(
                checkpoint: wrongBackend, spec: Self.spec(), rolloutPath: nil)
        }
    }

    @Test func theRolloutHomeFollowsTheContainerThenTheProcessThenTheDefault() {
        let checkpoint = Self.checkpoint(byteLength: nil, sha256: nil)
        #expect(CodexStepBoundary.localRolloutPath(
            checkpoint: checkpoint, spec: Self.spec(), environment: [:])
            == NSHomeDirectory() + "/.codex/" + Self.relative)
        #expect(CodexStepBoundary.localRolloutPath(
            checkpoint: Self.checkpoint(byteLength: nil, sha256: nil, relativePath: nil),
            spec: Self.spec(), environment: [:]) == nil)
    }
}
