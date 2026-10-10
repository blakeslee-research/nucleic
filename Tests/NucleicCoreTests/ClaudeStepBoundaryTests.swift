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
