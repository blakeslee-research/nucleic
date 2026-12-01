import Foundation
import HydrangeaPluginClaude
import Testing

@testable import NucleicCore

/// Claude's A4 step boundary (`ClaudeStepBoundary`), driven by the F4 spike's recorded evidence
/// (`scripts/spikes/claude-midturn-resume/results/`, the four files of the `h-predefer2` run these
/// tests read copied under `Fixtures/claude-midturn-resume/h-predefer2`: `halt.events.nostream.jsonl`,
/// `session_id`, `transcript-at-halt.jsonl` and the hook log as `hooks.log.txt`, which a `.log` name
/// would have kept out of every checkout): the hook order of a real run, its
/// `tool_deferred` result line and the session JSONL it left behind. The boundary's pure half (hook
/// parsing and answers, the tracker, settings merge, the resume plan) moved with its tests into
/// `HydrangeaPluginClaudeTests` (platform plan A2 P9d); what stays here drives the host's control
/// server route and `ClaudeCodeBackend`'s step-boundary switch.
@Suite struct ClaudeStepBoundaryTests {
    private static let results = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // NucleicCoreTests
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
        let deferred = try await post(write, token: "tok")
        #expect(deferred?["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "defer")
        // The route answers with the host's wording (the plugin takes it as data).
        #expect(deferred?["hookSpecificOutput"]?["permissionDecisionReason"]?.stringValue
            == "Nucleic paused this session at a step boundary to move it.")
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
/// and its JSONL with the `hook_deferred_tool` marker), through the backend and the route.
extension ClaudeStepBoundaryTests {
    private static let haltRun = "h-predefer2"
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
