import Foundation
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import Testing

@testable import NucleicCore

/// Codex app-server's A4 step boundary (`CodexStepBoundary`). The F4 spike kept no raw rollouts
/// in the repo, so the rollout lines here are shaped from docs/spikes/F4_CODEX_RESUME.md §5.1:
/// `response_item:function_call`, then `event_msg:item_completed` (the early hint), then the
/// `function_call_output` record that is the durable boundary. The boundary's pure halves (record
/// detection, line reader, tracker, resume plan) are pinned in HydrangeaPluginCodexTests; these drive
/// the app-side `CodexAppServerBackend` against scripted app-servers.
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

    @Test func stepBoundariesAreOffByDefault() async {
        #expect(!CodexAppServerBackend.Configuration().stepBoundaries)
        #expect(!CodexAppServerBackend().supportsStepBoundaries)
        await #expect(throws: BackendError.self) {
            _ = try await CodexAppServerBackend().pauseAtNextStep()
        }
    }

    // MARK: - Scripted app-server, end to end

    /// A stand-in `codex app-server` (POSIX sh): answers the handshake, then runs two tool steps,
    /// writing each `function_call_output` to the rollout half a second after `item/completed`,
    /// the F4 ordering. The pause must land on the record, not on the notification.
    private static func writeFakeAppServer(in dir: URL, rollout: URL) throws -> URL {
        let script = dir.appendingPathComponent("fake-codex")
        let source = #"""
            #!/bin/sh
            R='\#(rollout.path)'
            step() {
              printf '%s\n' "{\"method\":\"item/started\",\"params\":{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\",\"item\":{\"type\":\"commandExecution\",\"id\":\"$1\",\"command\":\"cat a.txt\",\"status\":\"inProgress\"}}}"
              printf '%s\n' "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"exec_command\",\"call_id\":\"$1\"}}" >> "$R"
              printf '%s\n' "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\",\"item\":{\"type\":\"commandExecution\",\"id\":\"$1\",\"command\":\"cat a.txt\",\"status\":\"completed\",\"exitCode\":0,\"aggregatedOutput\":\"x\"}}}"
              sleep 0.5 </dev/null >/dev/null 2>&1
              printf '%s\n' "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"call_id\":\"$1\",\"output\":\"x\"}}" >> "$R"
              sleep 0.5 </dev/null >/dev/null 2>&1
            }
            while IFS= read -r line; do
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
              method=$(printf '%s' "$line" | sed -n 's/.*"method":"\([^"]*\)".*/\1/p')
              case "$method" in
                initialize) printf '%s\n' "{\"id\":$id,\"result\":{}}" ;;
                thread/start|thread/resume) printf '%s\n' "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"thr-1\",\"path\":\"$R\",\"cwd\":\"/w\"},\"model\":\"gpt-fake\",\"cwd\":\"/w\"}}" ;;
                turn/start)
                  printf '%s\n' "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn-1\",\"status\":\"inProgress\"}}}"
                  sleep 0.5 </dev/null >/dev/null 2>&1
                  step call_1
                  step call_2
                  printf '%s\n' "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"thr-1\",\"turn\":{\"id\":\"turn-1\",\"status\":\"completed\"}}}"
                  ;;
                "") ;;
                *) [ -n "$id" ] && printf '%s\n' "{\"id\":$id,\"error\":{\"code\":-32601,\"message\":\"unsupported\"}}" ;;
              esac
            done
            """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private static func scratch() throws -> (dir: URL, rollout: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-step-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("sessions/2026/10/09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rollout = dir.appendingPathComponent("rollout-thr-1.jsonl")
        try Data((#"{"type":"session_meta","payload":{"id":"thr-1"}}"# + "\n").utf8)
            .write(to: rollout)
        return (dir, rollout)
    }

    private static func run(_ worktree: URL) -> RunSpec {
        RunSpec(
            sessionID: session, worktree: worktree.path,
            prompt: AgentInput(parts: [.text("go")]), model: "gpt-fake")
    }

    @Test func scriptedTurnEmitsStepsAndFinishes() async throws {
        let (dir, rollout) = try Self.scratch()
        let script = try Self.writeFakeAppServer(in: dir, rollout: rollout)
        let backend = CodexAppServerBackend(
            configuration: .init(executable: script.path, stepBoundaries: true))
        var kinds: [AgentEvent.Kind] = []
        for try await event in backend.start(Self.run(dir)) { kinds.append(event.kind) }
        let steps = kinds.filter(\.isStepBoundary)
        #expect(steps.map(\.tag) == ["stepStarted", "stepCompleted", "stepStarted", "stepCompleted"])
        if case .stepCompleted(let last) = steps.last {
            #expect(last.toolCallID == "call_2")
            #expect(last.durability.source == .codexRollout)
            #expect(last.durability.byteOffset == ClaudeStepBoundary.fileLength(rollout.path))
        }
        #expect(kinds.contains { if case .runFinished = $0 { true } else { false } })
    }

    @Test func pauseKillsAtTheDurableRecordAndEndsWithoutRunFinished() async throws {
        let (dir, rollout) = try Self.scratch()
        let script = try Self.writeFakeAppServer(in: dir, rollout: rollout)
        let backend = CodexAppServerBackend(
            configuration: .init(executable: script.path, stepBoundaries: true))
        let stream = backend.start(Self.run(dir))
        let collected = Collected()
        let consumer = Task {
            for try await event in stream { await collected.append(event.kind) }
        }
        // Arm the pause once the first step has started (before its record lands).
        while await !collected.kinds.contains(where: \.isStepBoundary) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let checkpoint = try await backend.pauseAtNextStep()
        try await consumer.value

        #expect(checkpoint.backend == .codex)
        #expect(checkpoint.stepIndex == 1)
        #expect(checkpoint.native.boundary == .codexFunctionCallOutput(callID: "call_1"))
        #expect(checkpoint.native.backendSessionID == "thr-1")
        #expect(checkpoint.turn.nativeTurnID == "turn-1")
        #expect(checkpoint.native.relativePath == "sessions/2026/10/09/rollout-thr-1.jsonl")
        // The rollout is valid up to the record the pause landed on, and that record is its tail.
        let bytes = try Data(contentsOf: rollout)
        let length = try #require(checkpoint.native.byteLength)
        let prefix = String(decoding: bytes.prefix(Int(length)), as: UTF8.self)
        #expect(prefix.hasSuffix(#""call_id":"call_1","output":"x"}}"# + "\n"))
        #expect(!prefix.contains("call_2"))

        let kinds = await collected.kinds
        #expect(kinds.filter(\.isStepBoundary).map(\.tag) == ["stepStarted", "stepCompleted"])
        #expect(!kinds.contains { if case .runFinished = $0 { true } else { false } })
        #expect(!kinds.contains { if case .error = $0 { true } else { false } })
    }
}

private actor Collected {
    private(set) var kinds: [AgentEvent.Kind] = []
    func append(_ kind: AgentEvent.Kind) { kinds.append(kind) }
}

// MARK: - A5 resume at a step checkpoint

/// `resume(at:spec:)`. The rollout lines are the same shapes the A4 tests use
/// (docs/spikes/F4_CODEX_RESUME.md §5.1), and the end-to-end test drives a scripted app-server
/// that records the requests it receives, which is the contract F4 verified: `thread/resume`
/// (with the destination `cwd`), then `turn/start` with `input: []`, and no `thread/start`.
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
            prompt: prompt, model: "gpt-fake", fork: fork)
    }

    @Test func stepResumeIsRefusedWhenOffAndFailsTypedWhenOn() async throws {
        let checkpoint = Self.checkpoint(byteLength: nil, sha256: nil, relativePath: nil)
        await #expect(throws: BackendError.self) {
            for try await _ in CodexAppServerBackend().resume(at: checkpoint, spec: Self.spec()) {}
        }
        let on = CodexAppServerBackend(configuration: .init(stepBoundaries: true))
        await #expect(throws: StepResumeError.sessionMismatch(
            checkpoint: Self.thread, spec: "other")) {
            for try await _ in on.resume(
                at: checkpoint, spec: Self.spec(backendSessionID: "other")) {}
        }
    }

    /// A stand-in app-server for the resumed half: it logs every request, and after `turn/start`
    /// runs the one remaining tool step (`call_2`) and completes the turn.
    private static func writeResumeFakeAppServer(
        in dir: URL, rollout: URL, requests: URL
    ) throws -> URL {
        let script = dir.appendingPathComponent("fake-codex-resume")
        let source = #"""
            #!/bin/sh
            R='\#(rollout.path)'
            LOG='\#(requests.path)'
            while IFS= read -r line; do
              printf '%s\n' "$line" >> "$LOG"
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
              method=$(printf '%s' "$line" | sed -n 's/.*"method":"\([^"]*\)".*/\1/p')
              case "$method" in
                initialize) printf '%s\n' "{\"id\":$id,\"result\":{}}" ;;
                thread/resume) printf '%s\n' "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"\#(CodexStepBoundaryTests.thread)\",\"path\":\"$R\",\"cwd\":\"/w\"},\"model\":\"gpt-fake\",\"cwd\":\"/w\"}}" ;;
                turn/start)
                  printf '%s\n' "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn-2\",\"status\":\"inProgress\"}}}"
                  sleep 0.3 </dev/null >/dev/null 2>&1
                  printf '%s\n' "{\"method\":\"item/started\",\"params\":{\"threadId\":\"t\",\"turnId\":\"turn-2\",\"item\":{\"type\":\"commandExecution\",\"id\":\"call_2\",\"command\":\"cat b.txt\",\"status\":\"inProgress\"}}}"
                  printf '%s\n' "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"exec_command\",\"call_id\":\"call_2\"}}" >> "$R"
                  printf '%s\n' "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"t\",\"turnId\":\"turn-2\",\"item\":{\"type\":\"commandExecution\",\"id\":\"call_2\",\"command\":\"cat b.txt\",\"status\":\"completed\",\"exitCode\":0,\"aggregatedOutput\":\"x\"}}}"
                  sleep 0.3 </dev/null >/dev/null 2>&1
                  printf '%s\n' "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"call_id\":\"call_2\",\"output\":\"x\"}}" >> "$R"
                  sleep 0.3 </dev/null >/dev/null 2>&1
                  printf '%s\n' "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"t\",\"turn\":{\"id\":\"turn-2\",\"status\":\"completed\"}}}"
                  ;;
                "") ;;
                *) [ -n "$id" ] && printf '%s\n' "{\"id\":$id,\"error\":{\"code\":-32601,\"message\":\"unsupported\"}}" ;;
              esac
            done
            """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test func resumeIssuesThreadResumeThenAnEmptyTurnAndKeepsStepsFlowing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rollout = dir.appendingPathComponent("rollout.jsonl")
        try Data((Self.rolloutLines().joined(separator: "\n") + "\n").utf8).write(to: rollout)
        let requests = dir.appendingPathComponent("requests.log")
        let script = try Self.writeResumeFakeAppServer(
            in: dir, rollout: rollout, requests: requests)
        // No relative path: the scripted server's rollout is not under a CODEX_HOME.
        let checkpoint = Self.checkpoint(byteLength: nil, sha256: nil, relativePath: nil)

        let backend = CodexAppServerBackend(
            configuration: .init(executable: script.path, stepBoundaries: true))
        // The destination worktree is the app-server's cwd, so it has to exist.
        let destination = dir.appendingPathComponent("work-b", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var kinds: [AgentEvent.Kind] = []
        for try await event in backend.resume(
            at: checkpoint, spec: Self.spec(worktree: destination.path))
        {
            kinds.append(event.kind)
        }

        let log = try String(contentsOf: requests, encoding: .utf8)
            .split(separator: "\n").compactMap { try? JSONValue(parsing: String($0)) }
        let methods = log.compactMap { $0["method"]?.stringValue }
        #expect(methods.contains("thread/resume"))
        #expect(!methods.contains("thread/start"))
        let resumeIndex = try #require(methods.firstIndex(of: "thread/resume"))
        let turnIndex = try #require(methods.firstIndex(of: "turn/start"))
        #expect(resumeIndex < turnIndex)
        let resume = try #require(log.first { $0["method"]?.stringValue == "thread/resume" })
        #expect(resume["params"]?["threadId"]?.stringValue == Self.thread)
        #expect(resume["params"]?["cwd"]?.stringValue == destination.path)
        let turn = try #require(log.first { $0["method"]?.stringValue == "turn/start" })
        #expect(turn["params"]?["threadId"]?.stringValue == Self.thread)
        #expect(turn["params"]?["input"] == .array([]))

        // Step numbering continues from the checkpoint (one step was already durable).
        let steps = kinds.filter(\.isStepBoundary)
        #expect(steps.map(\.tag) == ["stepStarted", "stepCompleted"])
        if case .stepStarted(let started) = steps.first {
            #expect(started.stepIndex == 1)
            #expect(started.toolCallID == "call_2")
        }
        #expect(kinds.contains { if case .runFinished = $0 { true } else { false } })
        #expect(!kinds.contains { if case .error = $0 { true } else { false } })
    }
}
