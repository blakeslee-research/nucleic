import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

/// Claude's A4 step boundary (`ClaudeStepBoundary`), driven by the F4 spike's recorded evidence
/// (`scripts/spikes/claude-midturn-resume/results/`, the files these tests read copied under
/// `Fixtures/claude-midturn-resume`): the hook order of a real run, its `tool_deferred` result line
/// and the session JSONL it left behind. The CLI version those files were recorded with is pinned
/// against `ClaudeStepBoundary.verifiedCLIVersion`. The control-server route and the backend's
/// switch stay with the host's tests (`NucleicCoreTests/ClaudeStepBoundaryTests`).
@Suite struct ClaudeStepBoundaryTests {
    private static let results = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaPluginClaudeTests
        .appendingPathComponent("Fixtures/claude-midturn-resume", isDirectory: true)

    private static let session = SessionID(rawValue: "claude-step-session")
    private static let worktree = "/tmp/f4-run/hostA/work"

    /// The stream-json lines of a recorded run (the spike stores each as `{"t":…,"line":"…"}`).
    private static func streamLines(_ run: String, _ file: String) throws -> [String] {
        let text = try String(
            contentsOf: results.appendingPathComponent("\(run)/\(file)"), encoding: .utf8)
        return text.split(separator: "\n").compactMap {
            (try? JSONValue(parsing: String($0)))?["line"]?.stringValue
        }
    }

    /// The `PreToolUse` calls of a recorded run, in order, rebuilt from the stream's `tool_use`
    /// blocks (the hook input carries the same id, name and input) and the run's hook log.
    private static func hookCalls(_ run: String, transcriptPath: String?) throws
        -> [ClaudeStepBoundary.HookCall]
    {
        let lines = try streamLines(run, "halt.events.nostream.jsonl")
        let sessionID = try String(
            contentsOf: results.appendingPathComponent("\(run)/session_id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var calls: [ClaudeStepBoundary.HookCall] = []
        for line in lines {
            guard let root = try? JSONValue(parsing: line), root["type"]?.stringValue == "assistant"
            else { continue }
            for block in root["message"]?["content"]?.arrayValue ?? []
            where block["type"]?.stringValue == "tool_use" {
                let input: JSONValue = .object([
                    "session_id": .string(sessionID),
                    "transcript_path": transcriptPath.map(JSONValue.string) ?? .null,
                    "hook_event_name": .string("PreToolUse"),
                    "tool_name": block["name"] ?? .null,
                    "tool_input": block["input"] ?? .null,
                    "tool_use_id": block["id"] ?? .null,
                ])
                if let call = ClaudeStepBoundary.HookCall(hookInput: input) { calls.append(call) }
            }
        }
        // The hook log is the ground truth for which hooks fired, in which order.
        let log = try String(
            contentsOf: results.appendingPathComponent("\(run)/hooks.log.txt"), encoding: .utf8)
        let fired = log.split(separator: "\n").filter { $0.contains("PreToolUse #") }
            .compactMap { $0.split(separator: " ").first { $0.hasPrefix("id=") }?.dropFirst(3) }
            .map(String.init)
        #expect(calls.map(\.toolUseID) == fired)
        return calls
    }

    /// The F4 `predefer2` run: Read runs, the pause is armed, the Write's hook answers `defer`,
    /// and the CLI's result carries that Write as `deferred_tool_use`.
    @Test func deferAtTheSecondCallProducesTheRecordedCheckpoint() throws {
        let transcript = Self.results.appendingPathComponent("h-predefer2/transcript-at-halt.jsonl")
        let calls = try Self.hookCalls("h-predefer2", transcriptPath: transcript.path)
        try #require(calls.count == 2)

        var tracker = ClaudeStepBoundary.Tracker()
        let first = tracker.preToolUse(calls[0], transcriptLength: 4_000)
        #expect(first.answer == .proceed)
        #expect(first.events == [.stepStarted(StepStarted(
            stepIndex: 0, toolCallID: calls[0].toolUseID, toolName: "Read"))])

        tracker.pauseArmed = true
        let second = tracker.preToolUse(calls[1], transcriptLength: 9_000)
        #expect(second.answer == .deferCall)
        // The Read's result is durable once the Write's hook fires; the Write never starts.
        #expect(second.events == [.stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: calls[0].toolUseID, toolName: "Read",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 9_000)))])
        #expect(!tracker.pauseArmed)

        let result = try #require(
            try Self.streamLines("h-predefer2", "halt.events.nostream.jsonl").last {
                ClaudeStepBoundary.isResultLine($0)
            })
        let deferred = try #require(ClaudeStepBoundary.deferredToolUse(inResultLine: result))
        #expect(deferred.toolCallID == calls[1].toolUseID)
        #expect(deferred.toolName == "Write")
        #expect(deferred.input == calls[1].input)
        #expect(tracker.turnEnded(transcriptLength: nil).isEmpty)  // nothing left open

        let run = RunSpec(
            sessionID: Self.session, worktree: Self.worktree, prompt: AgentInput(parts: []),
            model: "claude-haiku-5-5", extensions: RunExtensions())
        let now = Date(timeIntervalSinceReferenceDate: 813_000_000)
        let checkpoint = try #require(tracker.checkpoint(
            sessionID: Self.session, fallbackBackendSessionID: nil, run: run, createdAt: now))
        #expect(checkpoint.version == AgentStepCheckpoint.currentVersion)
        #expect(checkpoint.backend == .claudeCode)
        #expect(checkpoint.stepIndex == 1)
        #expect(checkpoint.pendingToolCall == deferred)
        #expect(checkpoint.native.backendSessionID == "385cdff3-d1af-47b6-8863-dea9039258a4")
        #expect(checkpoint.native.boundary == .claudeDeferMarker(toolUseID: calls[1].toolUseID))
        let size = try #require(ClaudeStepBoundary.fileLength(transcript.path))
        #expect(checkpoint.native.byteLength == size)
        #expect(checkpoint.native.sha256?.count == 64)
        #expect(checkpoint.worktree.path == Self.worktree)
        #expect(checkpoint.resume.model == "claude-haiku-5-5")
        // The recorded JSONL ends with the marker a no-prompt `--resume` needs.
        let tail = try String(contentsOf: transcript, encoding: .utf8)
        #expect(tail.contains(#""type":"hook_deferred_tool","toolUseID":"\#(calls[1].toolUseID)""#))
        // And the checkpoint survives the wire.
        #expect(try ProtocolJSON.decode(
            AgentStepCheckpoint.self, from: ProtocolJSON.encode(checkpoint)) == checkpoint)
    }

    @Test func hookAnswersNeverBypassThePermissionGate() throws {
        // Proceed is "no decision": an `allow` here would skip `--permission-prompt-tool`.
        #expect(ClaudeStepBoundary.HookAnswer.proceed.wireJSON() == "{}")
        let deferJSON = try JSONValue(parsing: ClaudeStepBoundary.HookAnswer.deferCall.wireJSON())
        #expect(deferJSON["hookSpecificOutput"]?["hookEventName"]?.stringValue == "PreToolUse")
        #expect(deferJSON["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "defer")
        // The reason is the host's wording, carried verbatim.
        #expect(deferJSON["hookSpecificOutput"]?["permissionDecisionReason"]?.stringValue
            == Self.deferReason)
    }

}

// MARK: - A5 resume at a step checkpoint

/// `resumePlan(checkpoint:spec:transcriptPath:)` driven by the same F4 recordings: the `predefer2`
/// halt (its deferred Write and its JSONL with the `hook_deferred_tool` marker) and the
/// `r-D2-diffnew-rewrite` resume (the re-fired hook sequence on a different worktree, with its
/// `updatedInput`).
extension ClaudeStepBoundaryTests {
    private static let haltRun = "h-predefer2"
    private static let deferredID = "toolu_019aVfmJ2XHwBM4TV2DsoTw1"
    private static let backendSession = "385cdff3-d1af-47b6-8863-dea9039258a4"
    private static let destinationWorktree = "/tmp/f4-run/hostB-elsewhere/work"

    private static var recordedTranscript: URL {
        results.appendingPathComponent("\(haltRun)/transcript-at-halt.jsonl")
    }

    /// The checkpoint the A4 tracker cuts for the recorded halt.
    private static func recordedCheckpoint() throws -> AgentStepCheckpoint {
        let calls = try hookCalls(haltRun, transcriptPath: recordedTranscript.path)
        var tracker = ClaudeStepBoundary.Tracker()
        _ = tracker.preToolUse(calls[0], transcriptLength: 4_000)
        tracker.pauseArmed = true
        _ = tracker.preToolUse(calls[1], transcriptLength: 9_000)
        let run = RunSpec(
            sessionID: session, worktree: worktree, prompt: AgentInput(parts: []),
            model: "claude-haiku-5-5", extensions: RunExtensions())
        return try #require(tracker.checkpoint(
            sessionID: session, fallbackBackendSessionID: nil, run: run,
            createdAt: Date(timeIntervalSinceReferenceDate: 813_000_000)))
    }

    private static func spec(
        worktree: String = destinationWorktree, backendSessionID: String = backendSession,
        prompt: AgentInput? = nil, autoApprove: Bool = true, fork: Bool = false
    ) -> ResumeSpec {
        ResumeSpec(
            sessionID: session, backendSessionID: backendSessionID, worktree: worktree,
            prompt: prompt, model: "claude-haiku-5-5", autoApprove: autoApprove, fork: fork,
            extensions: RunExtensions())
    }

    @Test func aCheckpointThatDoesNotFitIsRefusedBeforeAnyProcessStarts() throws {
        let checkpoint = try Self.recordedCheckpoint()
        func refused(_ spec: ResumeSpec, _ expected: StepResumeError) {
            #expect(throws: expected) {
                _ = try ClaudeStepBoundary.resumePlan(
                    checkpoint: checkpoint, spec: spec, transcriptPath: nil)
            }
        }
        refused(Self.spec(backendSessionID: "other"),
            .sessionMismatch(checkpoint: Self.backendSession, spec: "other"))
        refused(Self.spec(prompt: AgentInput(text: "go on")), .promptNotAllowed)
        refused(Self.spec(fork: true), .forkNotAllowed)
        // An empty prompt is no prompt.
        #expect(throws: Never.self) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: Self.spec(prompt: AgentInput(parts: [])),
                transcriptPath: nil)
        }

        let codexBoundary = AgentStepCheckpoint(
            sessionID: checkpoint.sessionID, backend: .claudeCode, turn: checkpoint.turn,
            stepIndex: 1,
            native: .init(
                backendSessionID: Self.backendSession, relativePath: nil, byteLength: nil,
                sha256: nil, boundary: .codexFunctionCallOutput(callID: "c")),
            pendingToolCall: nil, pendingApprovals: [], worktree: checkpoint.worktree,
            resume: checkpoint.resume, createdAt: checkpoint.createdAt)
        #expect(throws: StepResumeError.wrongBoundary) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: codexBoundary, spec: Self.spec(), transcriptPath: nil)
        }
        let noPending = AgentStepCheckpoint(
            sessionID: checkpoint.sessionID, backend: .claudeCode, turn: checkpoint.turn,
            stepIndex: 1, native: checkpoint.native, pendingToolCall: nil,
            pendingApprovals: [], worktree: checkpoint.worktree, resume: checkpoint.resume,
            createdAt: checkpoint.createdAt)
        #expect(throws: StepResumeError.missingPendingCall(Self.deferredID)) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: noPending, spec: Self.spec(), transcriptPath: nil)
        }
        let wrongBackend = AgentStepCheckpoint(
            sessionID: checkpoint.sessionID, backend: .codex, turn: checkpoint.turn,
            stepIndex: 1, native: checkpoint.native, pendingToolCall: checkpoint.pendingToolCall,
            pendingApprovals: [], worktree: checkpoint.worktree, resume: checkpoint.resume,
            createdAt: checkpoint.createdAt)
        #expect(throws: StepResumeError.wrongBackend(.codex)) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: wrongBackend, spec: Self.spec(), transcriptPath: nil)
        }
    }

}

extension ClaudeStepBoundaryTests {
    /// A host's `defer` wording; the plugin carries whatever the host passes.
    fileprivate static let deferReason = "The host paused this session at a step boundary to move it."
}

private extension ClaudeStepBoundary.HookAnswer {
    func wireJSON() -> String { wireJSON(deferReason: ClaudeStepBoundaryTests.deferReason) }
}
