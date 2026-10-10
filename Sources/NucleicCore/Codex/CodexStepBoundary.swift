import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Codex app-server's durable step boundary (platform plan A4;
/// hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §4.2; evidence in docs/spikes/F4_CODEX_RESUME.md).
///
/// **The boundary is the rollout record, not the notification.** `item/completed` for a tool item
/// reaches the client *before* its `function_call_output` is in the rollout JSONL (0/20 halts on
/// the event had it; 20/20 on the record did). Halting on the event leaves an orphan call that a
/// resume answers with a synthetic `"aborted"` even though a write's side effect already happened.
/// So:
///
/// - `stepStarted` fires on `item/started` for a tool item (`commandExecution`, `fileChange`,
///   `mcpToolCall`);
/// - `stepCompleted` fires when the tailed rollout (`SessionStarted.nativeTranscriptPath`, the
///   thread's `path`) gains that call's `function_call_output` / `custom_tool_call_output` line;
/// - a pause kills the process at that moment. Not `turn/interrupt`, which writes a
///   `<turn_aborted>` user-role message into the thread. Codex pauses *between* calls, so the
///   checkpoint has no pending call; `thread/resume` + `turn/start {input: []}` continues (A5).
///
/// The rollout must be readable by this process (a host run, or a container whose `CODEX_HOME`
/// is shared with the host); otherwise no `stepCompleted` is ever durable here and a pause never
/// lands. Behind `CodexAppServerBackend.Configuration.stepBoundaries` (default off) until B2's
/// real-CLI end-to-end. Verified against `verifiedCLIVersion` with a scripted model (F4 §0).
enum CodexStepBoundary {
    /// The codex-cli build the F4 spike verified the rollout ordering against.
    static let verifiedCLIVersion = "0.161.0"
    /// How often the rollout tail is polled. The record lands a few ms after `item/completed`.
    static let pollInterval: Duration = .milliseconds(20)

    /// The item types that are tool calls (and so steps).
    static let toolItemTypes: Set<String> = ["commandExecution", "fileChange", "mcpToolCall"]
    /// Rollout `response_item` payload types that are a call's durable output.
    static let outputPayloadTypes: Set<String> = ["function_call_output", "custom_tool_call_output"]

    /// The `call_id` of a rollout line that is a tool call's output record; nil otherwise.
    static func outputCallID(inRolloutLine line: String) -> String? {
        guard line.contains("_output"), let root = try? JSONValue(parsing: line),
            root["type"]?.stringValue == "response_item",
            let payload = root["payload"],
            let type = payload["type"]?.stringValue, outputPayloadTypes.contains(type)
        else { return nil }
        return payload["call_id"]?.stringValue ?? ""
    }

    /// `sessions/YYYY/MM/DD/rollout-….jsonl`: the part of the rollout path under `CODEX_HOME`.
    static func relativeRolloutPath(_ absolute: String?) -> String? {
        guard let absolute, let range = absolute.range(of: "/sessions/", options: .backwards)
        else { return nil }
        return "sessions/" + absolute[range.upperBound...]
    }

    /// The SHA-256 of a file's first `length` bytes, if this process can read that many.
    static func prefixSHA256(path: String, length: UInt64) -> String? {
        guard let data = FileManager.default.contents(atPath: path), UInt64(data.count) >= length
        else { return nil }
        return SHA256.hash(data: data.prefix(Int(length))).map { String(format: "%02x", $0) }
            .joined()
    }

    /// Splits appended rollout bytes into complete lines, each with the file offset just past it.
    /// A trailing partial line is held until its newline arrives (a torn last line is never a
    /// boundary).
    struct LineReader: Sendable {
        private(set) var offset: UInt64
        private var pending = Data()

        init(startingAt offset: UInt64) { self.offset = offset }

        mutating func consume(_ chunk: Data) -> [(line: String, endOffset: UInt64)] {
            pending.append(chunk)
            var out: [(String, UInt64)] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex..<newline]
                offset += UInt64(lineData.count + 1)
                out.append((String(decoding: lineData, as: UTF8.self), offset))
                pending.removeSubrange(pending.startIndex...newline)
            }
            return out
        }
    }

    /// The per-run step state machine. Pure: the backend feeds it notifications and rollout lines
    /// and emits what it returns.
    struct Tracker: Sendable {
        private struct Step: Sendable {
            let index: Int
            let itemID: String
            let name: String
        }
        private(set) var completedSteps = 0
        private var nextIndex = 0
        private var open: [Step] = []
        /// Set by `pauseAtNextStep()`; the next durable output is where the run parks.
        var pauseArmed = false
        /// The call whose durable output the run parked after, with the rollout length then.
        private(set) var parkedAfter: (callID: String, rolloutLength: UInt64)?

        init() {}

        /// A JSON-RPC notification: `item/started` for a tool item opens a step.
        mutating func notification(method: String, params: JSONValue) -> [AgentEvent.Kind] {
            guard method == "item/started", let item = params["item"],
                let type = item["type"]?.stringValue, CodexStepBoundary.toolItemTypes.contains(type)
            else { return [] }
            let id = item["id"]?.stringValue ?? ""
            let name = type == "mcpToolCall"
                ? (item["tool"]?.stringValue ?? type) : type
            let step = Step(index: nextIndex, itemID: id, name: name)
            nextIndex += 1
            open.append(step)
            return [.stepStarted(StepStarted(
                stepIndex: step.index, toolCallID: id.isEmpty ? nil : id, toolName: name))]
        }

        /// One complete rollout line ending at `endOffset`. An output record closes the step with
        /// the same id (codex uses the call id as the item id), else the oldest open one. Returns
        /// `parked == true` when a pause was armed and this record is where it lands.
        mutating func rolloutLine(_ line: String, endOffset: UInt64)
            -> (events: [AgentEvent.Kind], parked: Bool)
        {
            guard let callID = CodexStepBoundary.outputCallID(inRolloutLine: line),
                !open.isEmpty
            else { return ([], false) }
            let position = open.firstIndex { $0.itemID == callID && !callID.isEmpty } ?? 0
            let step = open.remove(at: position)
            completedSteps += 1
            let event = AgentEvent.Kind.stepCompleted(StepCompleted(
                stepIndex: step.index, toolCallID: step.itemID.isEmpty ? nil : step.itemID,
                toolName: step.name,
                durability: StepDurabilityMarker(source: .codexRollout, byteOffset: endOffset)))
            guard pauseArmed else { return ([event], false) }
            pauseArmed = false
            parkedAfter = (callID.isEmpty ? step.itemID : callID, endOffset)
            return ([event], true)
        }

        /// The checkpoint for a run parked after a durable output. Nil until one has landed.
        func checkpoint(
            sessionID: SessionID, threadID: String, turnID: String?, rolloutPath: String?,
            run: RunSpec, createdAt: Date
        ) -> AgentStepCheckpoint? {
            guard let parkedAfter else { return nil }
            return AgentStepCheckpoint(
                sessionID: sessionID, backend: .codex,
                turn: .init(turnIndex: nil, nativeTurnID: turnID), stepIndex: completedSteps,
                native: .init(
                    backendSessionID: threadID,
                    relativePath: CodexStepBoundary.relativeRolloutPath(rolloutPath),
                    byteLength: parkedAfter.rolloutLength,
                    sha256: rolloutPath.flatMap {
                        CodexStepBoundary.prefixSHA256(path: $0, length: parkedAfter.rolloutLength)
                    },
                    boundary: .codexFunctionCallOutput(callID: parkedAfter.callID)),
                pendingToolCall: nil, pendingApprovals: [],
                worktree: .init(
                    path: run.worktree, branch: nil, headCommit: nil, uncommittedDigest: nil),
                resume: .init(
                    model: run.model, effort: run.effort, autoApprove: run.autoApprove,
                    sandbox: nil),
                createdAt: createdAt)
        }
    }
}
