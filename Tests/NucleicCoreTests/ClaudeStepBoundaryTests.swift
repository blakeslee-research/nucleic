import Foundation
import Testing

@testable import NucleicCore

/// Claude's A4 step boundary (`ClaudeStepBoundary`), driven by the F4 spike's recorded evidence
/// (`scripts/spikes/claude-midturn-resume/results/`): the hook order of a real run, its
/// `tool_deferred` result line and the session JSONL it left behind. The CLI version those files
/// were recorded with is pinned against `ClaudeStepBoundary.verifiedCLIVersion`.
@Suite struct ClaudeStepBoundaryTests {
    private static let results = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // NucleicCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("scripts/spikes/claude-midturn-resume/results", isDirectory: true)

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
            contentsOf: results.appendingPathComponent("\(run)/hooks.log"), encoding: .utf8)
        let fired = log.split(separator: "\n").filter { $0.contains("PreToolUse #") }
            .compactMap { $0.split(separator: " ").first { $0.hasPrefix("id=") }?.dropFirst(3) }
            .map(String.init)
        #expect(calls.map(\.toolUseID) == fired)
        return calls
    }

    @Test func verifiedCLIVersionMatchesTheRecordedEvidence() throws {
        let env = try String(
            contentsOf: Self.results.appendingPathComponent("env.txt"), encoding: .utf8)
        #expect(env.contains("claude:      \(ClaudeStepBoundary.verifiedCLIVersion) (Claude Code)"))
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
            model: "claude-haiku-5-5")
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

    /// The F4 step loop's first hop ran without a pause: every step closes at the turn's result.
    @Test func anUnpausedTurnClosesItsLastStepAtTheResult() throws {
        var tracker = ClaudeStepBoundary.Tracker()
        let read = ClaudeStepBoundary.HookCall(
            toolUseID: "toolu_a", toolName: "Read", input: .object([:]),
            backendSessionID: "s", transcriptPath: nil)
        let write = ClaudeStepBoundary.HookCall(
            toolUseID: "toolu_b", toolName: "Write", input: .object([:]),
            backendSessionID: "s", transcriptPath: nil)
        _ = tracker.preToolUse(read, transcriptLength: nil)
        let second = tracker.preToolUse(write, transcriptLength: 100)
        #expect(second.answer == .proceed)
        #expect(second.events.map(\.tag) == ["stepCompleted", "stepStarted"])
        let end = tracker.turnEnded(transcriptLength: 250)
        #expect(end == [.stepCompleted(StepCompleted(
            stepIndex: 1, toolCallID: "toolu_b", toolName: "Write",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 250)))])
        #expect(tracker.completedSteps == 2)
        // No defer, no checkpoint.
        let run = RunSpec(sessionID: Self.session, worktree: "/w", prompt: AgentInput(parts: []))
        #expect(tracker.checkpoint(
            sessionID: Self.session, fallbackBackendSessionID: "s", run: run, createdAt: Date())
            == nil)
        // An ordinary result line is not a pause.
        let ordinary = #"{"type":"result","subtype":"success","stop_reason":"end_turn","terminal_reason":"completed","result":"DONE"}"#
        #expect(ClaudeStepBoundary.isResultLine(ordinary))
        #expect(ClaudeStepBoundary.deferredToolUse(inResultLine: ordinary) == nil)
    }

    @Test func hookAnswersNeverBypassThePermissionGate() throws {
        // Proceed is "no decision": an `allow` here would skip `--permission-prompt-tool`.
        #expect(ClaudeStepBoundary.HookAnswer.proceed.wireJSON() == "{}")
        let deferJSON = try JSONValue(parsing: ClaudeStepBoundary.HookAnswer.deferCall.wireJSON())
        #expect(deferJSON["hookSpecificOutput"]?["hookEventName"]?.stringValue == "PreToolUse")
        #expect(deferJSON["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "defer")
    }

    @Test func hookInputParsingIgnoresOtherEvents() {
        let post: JSONValue = .object([
            "hook_event_name": .string("PostToolUse"), "tool_use_id": .string("t"),
            "tool_name": .string("Read"),
        ])
        #expect(ClaudeStepBoundary.HookCall(hookInput: post) == nil)
        #expect(ClaudeStepBoundary.HookCall(hookInput: .object(["tool_name": .string("Read")]))
            == nil)
    }

    @Test func hookSettingsInstallOneHTTPHookAndMergeWithConfiguredSettings() throws {
        let hook = ClaudeStepBoundary.hookSettings(baseURL: "http://127.0.0.1:4000", token: "tok")
        let entry = try #require(hook["hooks"]?["PreToolUse"]?[0])
        #expect(entry["matcher"]?.stringValue == "*")
        let http = try #require(entry["hooks"]?[0])
        #expect(http["type"]?.stringValue == "http")
        #expect(http["url"]?.stringValue == "http://127.0.0.1:4000/claude-pre-tool-use")
        #expect(http["headers"]?["Authorization"]?.stringValue == "Bearer tok")

        let base = #"{"model":"x","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[]}],"Stop":[]}}"#
        let merged = ClaudeStepBoundary.mergedSettings(base: base, hookSettings: hook)
        #expect(merged["model"]?.stringValue == "x")
        #expect(merged["hooks"]?["Stop"] == .array([]))
        #expect(merged["hooks"]?["PreToolUse"]?.arrayValue?.count == 2)
        #expect(merged["hooks"]?["PreToolUse"]?[0]?["matcher"]?.stringValue == "Bash")
        #expect(ClaudeStepBoundary.mergedSettings(base: nil, hookSettings: hook) == hook)
    }

    @Test func transcriptPathIsMadeRelativeToTheConfigHome() {
        #expect(ClaudeStepBoundary.relativeTranscriptPath(
            "/root/.claude/projects/-tmp-work/385c.jsonl") == "projects/-tmp-work/385c.jsonl")
        #expect(ClaudeStepBoundary.relativeTranscriptPath("/tmp/elsewhere.jsonl") == nil)
        #expect(ClaudeStepBoundary.relativeTranscriptPath(nil) == nil)
    }

    /// The control-server route end to end: unknown token and malformed bodies proceed; a
    /// registered handler's answer is what the CLI reads.
    @Test func controlServerRouteAnswersWithTheRegisteredHandler() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start(host: "127.0.0.1")
        defer { Task { await server.stop() } }
        let seen = SeenCalls()
        await server.registerClaudePreToolUse(token: "tok") { call in
            await seen.append(call.toolUseID)
            return call.toolName == "Write" ? .deferCall : .proceed
        }
        func post(_ body: String, token: String?) async throws -> JSONValue? {
            var request = URLRequest(
                url: URL(string: "http://127.0.0.1:\(port)\(ClaudeStepBoundary.hookPath)")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            request.httpBody = Data(body.utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return try? JSONValue(parsing: data)
        }
        let write = #"{"hook_event_name":"PreToolUse","tool_name":"Write","tool_use_id":"w1","tool_input":{}}"#
        let read = #"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_use_id":"r1","tool_input":{}}"#
        #expect(try await post(write, token: "tok")?["hookSpecificOutput"]?["permissionDecision"]?
            .stringValue == "defer")
        #expect(try await post(read, token: "tok") == .object([:]))
        #expect(try await post(write, token: "wrong") == .object([:]))
        #expect(try await post("not json", token: "tok") == .object([:]))
        #expect(await seen.ids == ["w1", "r1"])
        await server.unregister(token: "tok")
        #expect(try await post(write, token: "tok") == .object([:]))
    }

    @Test func stepBoundariesAreOffByDefault() {
        #expect(!ClaudeCodeBackend.Configuration().stepBoundaries)
        #expect(!ClaudeCodeBackend().supportsStepBoundaries)
        #expect(ClaudeCodeBackend(configuration: .init(stepBoundaries: true)).supportsStepBoundaries)
    }

    @Test func pauseIsRefusedWhenOffOrIdle() async {
        await #expect(throws: BackendError.self) {
            _ = try await ClaudeCodeBackend().pauseAtNextStep()
        }
        await #expect(throws: BackendError.self) {
            _ = try await ClaudeCodeBackend(configuration: .init(stepBoundaries: true))
                .pauseAtNextStep()
        }
    }
}

private actor SeenCalls {
    private(set) var ids: [String] = []
    func append(_ id: String) { ids.append(id) }
}

// MARK: - A5 resume at a step checkpoint

/// `resume(at:spec:)` driven by the same F4 recordings: the `predefer2` halt (its deferred Write
/// and its JSONL with the `hook_deferred_tool` marker) and the `r-D2-diffnew-rewrite` resume (the
/// re-fired hook sequence on a different worktree, with its `updatedInput`).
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
            model: "claude-haiku-5-5")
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
            prompt: prompt, model: "claude-haiku-5-5", autoApprove: autoApprove, fork: fork)
    }

    private func tempTranscript(_ transform: (String) -> String) throws -> String {
        let source = try String(contentsOf: Self.recordedTranscript, encoding: .utf8)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-resume-\(UUID().uuidString).jsonl")
        try transform(source).write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    @Test func theCheckpointMapsOntoAPromptlessResumeOfTheSameSession() throws {
        let checkpoint = try Self.recordedCheckpoint()
        let plan = try ClaudeStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(), transcriptPath: Self.recordedTranscript.path)
        #expect(plan.arguments == ["--resume", Self.backendSession])
        #expect(plan.pending.toolCallID == Self.deferredID)
        #expect(plan.pending.toolName == "Write")
        #expect(plan.stepIndex == 1)
        #expect(plan.sourceWorktree == Self.worktree)
        #expect(plan.destinationWorktree == Self.destinationWorktree)
        // The recorded JSONL ends with the live marker the resume consumes.
        #expect(ClaudeStepBoundary.hasDeferMarker(
            transcriptPath: Self.recordedTranscript.path, toolUseID: Self.deferredID))
    }

    /// The F4 rewrite resume: the first hook is the deferred Write's id, the rewritten
    /// `updatedInput` is exactly what the spike's hook produced for host B, and the step
    /// numbering continues from the checkpoint.
    @Test func theRefiredHookIsRewrittenAndStepsKeepFlowing() throws {
        let checkpoint = try Self.recordedCheckpoint()
        let plan = try ClaudeStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(), transcriptPath: nil)

        let log = try String(
            contentsOf: Self.results.appendingPathComponent("r-D2-diffnew-rewrite/hooks.log"),
            encoding: .utf8)
        let fired = log.split(separator: "\n").filter { $0.contains("PreToolUse #") }
            .compactMap { $0.split(separator: " ").first { $0.hasPrefix("id=") }?.dropFirst(3) }
            .map(String.init)
        try #require(fired.count == 2)
        #expect(fired[0] == Self.deferredID)  // the same tool_use id, re-fired
        let recorded = try #require(log.split(separator: "\n")
            .first { $0.contains("rewrite updatedInput=") }
            .flatMap { $0.components(separatedBy: "updatedInput=").last })

        let original = checkpoint.pendingToolCall?.input ?? .null
        let write = ClaudeStepBoundary.HookCall(
            toolUseID: Self.deferredID, toolName: "Write", input: original,
            backendSessionID: Self.backendSession, transcriptPath: nil)
        let answer = try #require(plan.hookAnswer(for: write))
        guard case .updateInput(let updated, let auto) = answer else {
            Issue.record("expected an input rewrite")
            return
        }
        #expect(auto)
        #expect(updated == (try JSONValue(parsing: recorded)))
        #expect(updated["file_path"]?.stringValue == "\(Self.destinationWorktree)/b.txt")
        #expect(updated["content"] == original["content"])

        // Steps: the pending call is step 1, the model's next call (a new id) is step 2.
        var tracker = ClaudeStepBoundary.Tracker(resumingAfter: plan.stepIndex)
        let first = tracker.preToolUse(write, transcriptLength: nil)
        #expect(first.events == [.stepStarted(StepStarted(
            stepIndex: 1, toolCallID: Self.deferredID, toolName: "Write"))])
        let read = ClaudeStepBoundary.HookCall(
            toolUseID: fired[1], toolName: "Read", input: .object([:]),
            backendSessionID: Self.backendSession, transcriptPath: nil)
        #expect(plan.hookAnswer(for: read) == nil)  // only the pending call is rewritten
        let second = tracker.preToolUse(read, transcriptLength: 12_000)
        #expect(second.events.map(\.tag) == ["stepCompleted", "stepStarted"])
        #expect(tracker.completedSteps == 2)
    }

    @Test func noRewriteMeansNoDecisionSoThePermissionGateStillRuns() throws {
        let checkpoint = try Self.recordedCheckpoint()
        let plan = try ClaudeStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(worktree: Self.worktree), transcriptPath: nil)
        let write = ClaudeStepBoundary.HookCall(
            toolUseID: Self.deferredID, toolName: "Write",
            input: checkpoint.pendingToolCall?.input ?? .null,
            backendSessionID: Self.backendSession, transcriptPath: nil)
        #expect(plan.hookAnswer(for: write) == nil)
        // A destination that differs but leaves the input untouched (no path in it) is the same.
        let moved = try ClaudeStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: Self.spec(), transcriptPath: nil)
        let bash = ClaudeStepBoundary.HookCall(
            toolUseID: Self.deferredID, toolName: "Bash",
            input: .object(["command": .string("echo hi")]),
            backendSessionID: nil, transcriptPath: nil)
        #expect(moved.hookAnswer(for: bash) == nil)
    }

    @Test func aRewriteIsAskedNotAllowedUnlessTheRunAutoApproves() throws {
        let input: JSONValue = .object(["file_path": .string("/b")])
        let ask = try JSONValue(parsing: ClaudeStepBoundary.HookAnswer
            .updateInput(input, autoApprove: false).wireJSON())
        #expect(ask["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "ask")
        #expect(ask["hookSpecificOutput"]?["updatedInput"] == input)
        let allow = try JSONValue(parsing: ClaudeStepBoundary.HookAnswer
            .updateInput(input, autoApprove: true).wireJSON())
        #expect(allow["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "allow")
        #expect(allow["hookSpecificOutput"]?["hookEventName"]?.stringValue == "PreToolUse")
    }

    @Test func aMissingMarkerIsATypedErrorNotACrash() throws {
        let checkpoint = try Self.recordedCheckpoint()
        // Marker dropped (F4 `drop-marker`): the CLI would say "No deferred tool marker found".
        let dropped = try tempTranscript { source in
            source.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.contains("hook_deferred_tool") }.joined(separator: "\n")
        }
        #expect(throws: StepResumeError.markerMissing(
            toolUseID: Self.deferredID, transcript: dropped)) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: Self.spec(), transcriptPath: dropped)
        }
        // Stale marker: the call already ran once (its result follows the marker).
        let stale = try tempTranscript {
            $0 + #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(Self.deferredID)","content":"ok"}]}}"# + "\n"
        }
        #expect(throws: StepResumeError.markerMissing(
            toolUseID: Self.deferredID, transcript: stale)) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: Self.spec(), transcriptPath: stale)
        }
        // A marker for a different call.
        #expect(!ClaudeStepBoundary.hasDeferMarker(
            transcriptPath: Self.recordedTranscript.path, toolUseID: "toolu_other"))
        // An unreadable path is not checked here (the file may only exist in a container).
        #expect(throws: Never.self) {
            _ = try ClaudeStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: Self.spec(), transcriptPath: "/nonexistent/x.jsonl")
        }
        // The CLI's own text for the same failure.
        #expect(ClaudeStepBoundary.isMarkerMissingMessage(
            "Error: No deferred tool marker found in the resumed session"))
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

    @Test func pathRewritingIsWholePathAndLeavesFreeTextAlone() {
        let from = "/tmp/f4-run/hostA/work", to = "/dest/w"
        func rewrite(_ value: JSONValue) -> JSONValue {
            ClaudeStepBoundary.rewritePaths(in: value, from: from, to: to)
        }
        #expect(rewrite(.string(from)) == .string(to))
        #expect(rewrite(.string(from + "/src/a.swift")) == .string("/dest/w/src/a.swift"))
        #expect(rewrite(.string(from + "2/a")) == .string(from + "2/a"))  // sibling directory
        #expect(rewrite(.string("cd \(from) && ls")) == .string("cd \(from) && ls"))
        #expect(rewrite(.object([
            "edits": .array([.object(["path": .string(from + "/x")])]), "n": .number(1),
        ])) == .object([
            "edits": .array([.object(["path": .string("/dest/w/x")])]), "n": .number(1),
        ]))
        #expect(ClaudeStepBoundary.rewritePaths(in: .string(from + "/x"), from: from + "/", to: to + "/")
            == .string("/dest/w/x"))
        #expect(ClaudeStepBoundary.rewritePaths(in: .string(from), from: from, to: from)
            == .string(from))
    }

    @Test func theTranscriptIsLocatedUnderTheConfigHome() throws {
        let recorded = try Self.recordedCheckpoint()
        let relative = "projects/-tmp-f4-run-hostA-work/\(Self.backendSession).jsonl"
        let checkpoint = AgentStepCheckpoint(
            sessionID: recorded.sessionID, backend: recorded.backend, turn: recorded.turn,
            stepIndex: recorded.stepIndex,
            native: .init(
                backendSessionID: Self.backendSession, relativePath: relative,
                byteLength: nil, sha256: nil, boundary: recorded.native.boundary),
            pendingToolCall: recorded.pendingToolCall, pendingApprovals: [],
            worktree: recorded.worktree, resume: recorded.resume, createdAt: recorded.createdAt)
        let spec = Self.spec()
        #expect(ClaudeStepBoundary.localTranscriptPath(
            checkpoint: checkpoint, spec: spec, environment: ["CLAUDE_CONFIG_DIR": "/cfg"])
            == "/cfg/" + relative)
        #expect(ClaudeStepBoundary.localTranscriptPath(
            checkpoint: checkpoint, spec: spec, environment: [:])
            == NSHomeDirectory() + "/.claude/" + relative)
    }

    @Test func stepResumeIsRefusedWhenOffAndFailsTypedWhenOn() async throws {
        let checkpoint = try Self.recordedCheckpoint()
        await #expect(throws: BackendError.self) {
            for try await _ in ClaudeCodeBackend().resume(at: checkpoint, spec: Self.spec()) {}
        }
        let on = ClaudeCodeBackend(configuration: .init(stepBoundaries: true))
        await #expect(throws: StepResumeError.sessionMismatch(
            checkpoint: Self.backendSession, spec: "other")) {
            for try await _ in on.resume(
                at: checkpoint, spec: Self.spec(backendSessionID: "other")) {}
        }
    }

    @Test func theRouteAnswersTheRewriteForTheRefiredCall() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start(host: "127.0.0.1")
        defer { Task { await server.stop() } }
        let rewritten: JSONValue = .object(["file_path": .string("/dest/w/b.txt")])
        await server.registerClaudePreToolUse(token: "tok") { _ in
            .updateInput(rewritten, autoApprove: true)
        }
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)\(ClaudeStepBoundary.hookPath)")!)
        request.httpMethod = "POST"
        request.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(
            #"{"hook_event_name":"PreToolUse","tool_name":"Write","tool_use_id":"w1","tool_input":{}}"#
                .utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        let reply = try JSONValue(parsing: data)
        #expect(reply["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "allow")
        #expect(reply["hookSpecificOutput"]?["updatedInput"] == rewritten)
    }
}
