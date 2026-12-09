import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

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
public enum CodexStepBoundary {
    /// The codex-cli build the F4 spike verified the rollout ordering against.
    public static let verifiedCLIVersion = "0.161.0"
    /// How often the rollout tail is polled. The record lands a few ms after `item/completed`.
    public static let pollInterval: Duration = .milliseconds(20)

    /// The item types that are tool calls (and so steps).
    public static let toolItemTypes: Set<String> = ["commandExecution", "fileChange", "mcpToolCall"]
    /// Rollout `response_item` payload types that are a call's durable output.
    public static let outputPayloadTypes: Set<String> = ["function_call_output", "custom_tool_call_output"]

    /// The `call_id` of a rollout line that is a tool call's output record; nil otherwise.
    public static func outputCallID(inRolloutLine line: String) -> String? {
        guard line.contains("_output"), let root = try? JSONValue(parsing: line),
            root["type"]?.stringValue == "response_item",
            let payload = root["payload"],
            let type = payload["type"]?.stringValue, outputPayloadTypes.contains(type)
        else { return nil }
        return payload["call_id"]?.stringValue ?? ""
    }

    /// `sessions/YYYY/MM/DD/rollout-….jsonl`: the part of the rollout path under `CODEX_HOME`.
    public static func relativeRolloutPath(_ absolute: String?) -> String? {
        guard let absolute, let range = absolute.range(of: "/sessions/", options: .backwards)
        else { return nil }
        return "sessions/" + absolute[range.upperBound...]
    }

    /// The SHA-256 of a file's first `length` bytes, if this process can read that many.
    public static func prefixSHA256(path: String, length: UInt64) -> String? {
        guard let data = FileManager.default.contents(atPath: path), UInt64(data.count) >= length
        else { return nil }
        return SHA256.hash(data: data.prefix(Int(length))).map { String(format: "%02x", $0) }
            .joined()
    }

    /// Splits appended rollout bytes into complete lines, each with the file offset just past it.
    /// A trailing partial line is held until its newline arrives (a torn last line is never a
    /// boundary).
    public struct LineReader: Sendable {
        public private(set) var offset: UInt64
        private var pending = Data()

        public init(startingAt offset: UInt64) { self.offset = offset }

        public mutating func consume(_ chunk: Data) -> [(line: String, endOffset: UInt64)] {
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

    // MARK: - Resume (A5)

    /// What `resume(at:spec:)` needs to continue a turn parked after a durable output
    /// (F4_CODEX_RESUME §5.1, §9), derived and validated from the checkpoint:
    ///
    /// - the rollout shipped to `<CODEX_HOME>/<native.relativePath>` is the whole session state
    ///   (the sqlite projection is rebuildable), so `thread/resume {threadId}` finds it there;
    /// - `thread/resume` alone starts nothing, so a `turn/start` with `input: []` follows. It
    ///   opens a **new turn id** (the interrupted one stays interrupted) and appends no user
    ///   message, so the model sees the same input as an uninterrupted loop;
    /// - `cwd` is passed to `thread/resume` only when the worktree moved: Codex then appends an
    ///   `<environment_context>` for the new cwd and runs later calls there. Absolute paths the
    ///   model already wrote into earlier calls are history and stay as recorded.
    public struct ResumePlan: Sendable, Equatable {
        public let threadID: String
        /// The call whose output the pause landed after.
        public let callID: String
        /// Steps already durable in the turn; the first resumed tool call is step `stepIndex`.
        public let stepIndex: Int
        public let sourceWorktree: String
        public let destinationWorktree: String
        /// The rollout as this host sees it, when it could be located and checked.
        public let rolloutPath: String?

        /// The `cwd` for `thread/resume`; nil keeps the thread's recorded one.
        public var resumeCWD: String? {
            sourceWorktree == destinationWorktree ? nil : destinationWorktree
        }
    }

    /// Validate `checkpoint` against `spec`. When `rolloutPath` is readable here, the shipped
    /// rollout is checked against the checkpoint (length, SHA-256 of the first `byteLength`
    /// bytes, and that the call's output record is inside that prefix) so a wrong or truncated
    /// ship is a typed error rather than a Codex `no rollout found` or a silent "aborted" call.
    /// Bytes past `byteLength` are tolerated; shipping exactly `byteLength` is the sender's job
    /// (a call that started after the boundary would resume as `"aborted"`).
    public static func resumePlan(
        checkpoint: AgentStepCheckpoint, spec: ResumeSpec, rolloutPath: String?
    ) throws -> ResumePlan {
        guard checkpoint.backend == .codex else {
            throw StepResumeError.wrongBackend(checkpoint.backend)
        }
        guard case .codexFunctionCallOutput(let callID) = checkpoint.native.boundary else {
            throw StepResumeError.wrongBoundary
        }
        guard spec.backendSessionID == checkpoint.native.backendSessionID else {
            throw StepResumeError.sessionMismatch(
                checkpoint: checkpoint.native.backendSessionID, spec: spec.backendSessionID)
        }
        guard spec.prompt == nil || spec.prompt?.parts.isEmpty == true else {
            throw StepResumeError.promptNotAllowed
        }
        guard !spec.fork else { throw StepResumeError.forkNotAllowed }
        // h3-sdk-fix-5-q2 (the app's transfer review): the checkpoint's relative path can come from a peer. One that is
        // not exactly a rollout path Codex writes for this thread (`rolloutShape`, by bytes) is never resumed: the
        // function's existing answer for a rollout it cannot locate, with the name escaped (`printable`).
        if let relative = checkpoint.native.relativePath {
            guard let shape = rolloutShape(relative),
                sameThread(shape.threadID, checkpoint.native.backendSessionID)
            else { throw StepResumeError.rolloutMissing(path: HydrangeaPathBytes.printable(relative)) }
        }
        var checked: String?
        if let rolloutPath {
            // OPT-0.9 fix round 1 (9-1, 9-4): the rollout is reached through `CheckpointFile` (below the home, no link
            // followed, a regular file, reads bounded by `CheckpointFile.readLimit`), and the path is shown escaped.
            // A file that is not there, or is a link, a directory, a FIFO or outside the home, is a rollout that
            // is missing (the answer for an unreadable one before). Only the first `byteLength` bytes are read.
            let shown = HydrangeaPathBytes.printable(rolloutPath, limit: CheckpointPath.maxBytes * 2)
            guard
                case .opened(let file) = CheckpointFile.at(
                    path: rolloutPath, relativePath: checkpoint.native.relativePath)
            else { throw StepResumeError.rolloutMissing(path: shown) }
            checked = rolloutPath
            if let length = checkpoint.native.byteLength {
                guard file.size >= length else {
                    throw StepResumeError.rolloutMismatch(path: shown)
                }
                // Read ONCE: the digest is taken over these very bytes, so what is hashed is what is scanned
                // for the call's output (a second read could differ).
                guard let prefix = file.bytes(firstBytes: length) else {
                    throw StepResumeError.rolloutMismatch(path: shown)
                }
                if let expected = checkpoint.native.sha256 {
                    var hasher = SHA256()
                    prefix.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                    guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
                        throw StepResumeError.rolloutMismatch(path: shown)
                    }
                }
                let found = String(decoding: prefix, as: UTF8.self).split(separator: "\n")
                    .contains { outputCallID(inRolloutLine: String($0)) == callID }
                guard found else { throw StepResumeError.boundaryMissing(callID: callID) }
            }
        }
        return ResumePlan(
            threadID: checkpoint.native.backendSessionID, callID: callID,
            stepIndex: checkpoint.stepIndex, sourceWorktree: checkpoint.worktree.path,
            destinationWorktree: spec.worktree, rolloutPath: checked)
    }

    /// Where the checkpoint's rollout is on this host: `<CODEX_HOME>/<relativePath>`, with
    /// `CODEX_HOME` from the container's env, else this process's (host runs), else `~/.codex`.
    /// Nil when the checkpoint has no relative path or a containerized run names no home.
    ///
    /// h3-sdk-fix-5-q2: also nil (the answer for "no relative path") when the relative path, which can come from a
    /// peer's checkpoint, is not exactly a rollout path Codex writes for the checkpoint's thread (`rolloutShape`, judged
    /// by bytes): before, `sessions/` followed by `../` + U+0301 + `q` + U+0600 + `/..` repeated was joined as given and
    /// climbed out of the home. `resumePlan` refuses such a checkpoint itself.
    public static func localRolloutPath(
        checkpoint: AgentStepCheckpoint, spec: ResumeSpec,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let given = checkpoint.native.relativePath,
            CheckpointPath.isValid(given, allowedFirstComponents: ["sessions"]),
            let shape = rolloutShape(given),
            sameThread(shape.threadID, checkpoint.native.backendSessionID)
        else { return nil }
        let relative = shape.relativePath
        let home: String
        if let named = spec.container?.env["CODEX_HOME"], !named.isEmpty {
            home = named
        } else if spec.container == nil {
            if let named = environment["CODEX_HOME"], !named.isEmpty {
                home = named
            } else {
                home = NSHomeDirectory() + "/.codex"
            }
        } else if let containerHome = spec.container?.env["HOME"], !containerHome.isEmpty {
            home = containerHome + "/.codex"
        } else {
            return nil
        }
        return home + "/" + relative
    }

    // MARK: - Rollout paths (h3-sdk-fix-5-q2)

    /// A rollout path as Codex writes it below `CODEX_HOME`, checked: the path (only ASCII letters, digits, `-`, `.` and
    /// `/`) and the thread id that ends its file name.
    struct RolloutShape: Equatable, Sendable {
        /// `sessions/YYYY/MM/DD/rollout-YYYY-MM-DDThh-mm-ss-<uuid>.jsonl`, exactly as given.
        let relativePath: String
        /// The 36-character id that ends the file name (as written, case kept).
        let threadID: String
    }

    /// The longest rollout path accepted, in bytes (the app's `CodexRolloutPath.maxBytes`).
    static let rolloutPathMaxBytes = 128

    /// The shape of `relativePath`, or nil when it is not exactly a rollout path Codex writes:
    /// `sessions/YYYY/MM/DD/rollout-YYYY-MM-DDThh-mm-ss-<uuid>.jsonl`, ASCII only, at most `rolloutPathMaxBytes` bytes.
    /// The app's `CodexRolloutPath.parse` (`Sources/NucleicCore/AppStore+Transfer.swift`), rule for rule. Judged on the
    /// path's BYTES (`HydrangeaPathBytes.components`, a cut at every 0x2F byte, empty pieces kept): Swift's `Character`
    /// operations take a `/` followed by a combining mark (U+0301), or preceded by a prepended-class code point
    /// (U+0600), as one cluster with it, so `split(separator: "/")` did not see that separator; the byte whitelist
    /// leaves no such byte in. Pure; never touches the disk.
    static func rolloutShape(_ relativePath: String) -> RolloutShape? {
        let bytes = Array(relativePath.utf8)
        guard !bytes.isEmpty, bytes.count <= rolloutPathMaxBytes, bytes.allSatisfy(isRolloutPathByte) else { return nil }
        let pieces = HydrangeaPathBytes.components(bytes)
        guard pieces.count == 5, pieces[0] == Array("sessions".utf8),
            pieces[1].count == 4, pieces[2].count == 2, pieces[3].count == 2,
            (pieces[1] + pieces[2] + pieces[3]).allSatisfy(isASCIIDigit)
        else { return nil }
        let name = pieces[4]
        let prefix = Array("rollout-".utf8)
        let suffix = Array(".jsonl".utf8)
        let stampTemplate = Array("dddd-dd-ddTdd-dd-dd".utf8)   // `d`: an ASCII digit; any other byte stands for itself
        let uuidTemplate = Array("hhhhhhhh-hhhh-hhhh-hhhh-hhhhhhhhhhhh".utf8)   // `h`: an ASCII hex digit, either case
        let stampEnd = prefix.count + stampTemplate.count
        let uuidStart = stampEnd + 1
        let uuidEnd = uuidStart + uuidTemplate.count
        guard name.count == uuidEnd + suffix.count,
            Array(name[0..<prefix.count]) == prefix,
            matches(Array(name[prefix.count..<stampEnd]), stampTemplate, wildcard: UInt8(ascii: "d"), isASCIIDigit),
            name[stampEnd] == UInt8(ascii: "-"),
            matches(Array(name[uuidStart..<uuidEnd]), uuidTemplate, wildcard: UInt8(ascii: "h"), isASCIIHexDigit),
            Array(name[uuidEnd...]) == suffix
        else { return nil }
        return RolloutShape(
            relativePath: String(decoding: bytes, as: UTF8.self),
            threadID: String(decoding: name[uuidStart..<uuidEnd], as: UTF8.self))
    }

    /// Whether a rollout's thread id (from its file name) and a session's backend id are the same id, ASCII case folded
    /// (the app's `CodexRolloutPath.sameThread`).
    static func sameThread(_ fromFileName: String, _ backendSessionID: String) -> Bool {
        func folded(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte }
        let left = fromFileName.utf8.map(folded)
        return !left.isEmpty && left == backendSessionID.utf8.map(folded)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        isASCIIDigit(byte) || (byte >= 0x61 && byte <= 0x66) || (byte >= 0x41 && byte <= 0x46)
    }

    /// ASCII letters and digits, `-`, `.` and `/`: nothing else can be in a rollout path.
    private static func isRolloutPathByte(_ byte: UInt8) -> Bool {
        isASCIIDigit(byte) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") || byte == HydrangeaPathBytes.slash
    }

    private static func matches(
        _ bytes: [UInt8], _ template: [UInt8], wildcard: UInt8, _ accepts: (UInt8) -> Bool
    ) -> Bool {
        guard bytes.count == template.count else { return false }
        for (byte, expected) in zip(bytes, template) {
            if expected == wildcard {
                guard accepts(byte) else { return false }
            } else if byte != expected {
                return false
            }
        }
        return true
    }

    /// The per-run step state machine. Pure: the backend feeds it notifications and rollout lines
    /// and emits what it returns.
    public struct Tracker: Sendable {
        private struct Step: Sendable {
            let index: Int
            let itemID: String
            let name: String
        }
        public private(set) var completedSteps = 0
        private var nextIndex = 0
        private var open: [Step] = []
        /// Set by `pauseAtNextStep()`; the next durable output is where the run parks.
        public var pauseArmed = false
        /// The call whose durable output the run parked after, with the rollout length then.
        public private(set) var parkedAfter: (callID: String, rolloutLength: UInt64)?

        public init() {}

        /// A resumed turn (A5): `completedSteps` calls are already durable, so the next tool
        /// item continues the numbering.
        public init(resumingAfter completedSteps: Int) {
            self.completedSteps = completedSteps
            self.nextIndex = completedSteps
        }

        /// A JSON-RPC notification: `item/started` for a tool item opens a step.
        public mutating func notification(method: String, params: JSONValue) -> [AgentEvent.Kind] {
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
        public mutating func rolloutLine(_ line: String, endOffset: UInt64)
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
        public func checkpoint(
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
