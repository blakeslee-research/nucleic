import Foundation
import Testing

@testable import NucleicCore

/// Codex app-server's A4 step boundary (`CodexStepBoundary`). The F4 spike kept no raw rollouts
/// in the repo, so the rollout lines here are shaped from docs/spikes/F4_CODEX_RESUME.md §5.1:
/// `response_item:function_call`, then `event_msg:item_completed` (the early hint), then the
/// `function_call_output` record that is the durable boundary.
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
            prompt: AgentInput(parts: []), model: "gpt-6.1", effort: "medium")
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
