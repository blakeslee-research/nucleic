import Foundation
import HydrangeaPluginCodex
import HydrangeaProtocol

// Manual context compaction: the composer's "Compact" button (shown once a chat's context window is
// more than half full) has a small cloud model write a summary of the conversation, then restarts
// the chat's native context with that summary waiting as the first thing the agent reads
// (`SessionController.compactContext`). The canonical transcript is untouched — only what the
// *agent* remembers shrinks.

/// Which small cloud model writes the summary. A dedicated Settings choice rather than the cloud
/// classifier's: that one defaults to Off because it ships prompt text off the machine on every
/// draft, whereas compaction is a deliberate click on one chat.
public enum ConversationCompactionModel: String, CaseIterable, Sendable, Identifiable {
    /// Claude's small-task SKU. The default: it answers a one-shot summary without Luna's need to
    /// run at its top reasoning rung (the same reasoning as `CloudPurposeClassifierMode.automatic`).
    case haiku
    /// GPT-6 Luna at `max`. Every Luna rung below `max` costs more than it buys (see
    /// `IntelligenceRouter`), so there is no "Luna" without the top effort.
    case lunaMax

    public static let storageKey = "nucleic.compactionModel"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .haiku: return "Haiku 5.5"
        case .lunaMax: return "Luna Max"
        }
    }

    /// The stored choice; an unset or unrecognized value is Haiku.
    public static var current: ConversationCompactionModel {
        guard let raw = UserDefaults.standard.string(forKey: storageKey) else { return .haiku }
        return ConversationCompactionModel(rawValue: raw) ?? .haiku
    }

    public var cloudModel: CloudPurposeModel {
        switch self {
        case .haiku: return .haiku
        case .lunaMax: return .luna
        }
    }

    public var sku: String { cloudModel.sku }

    /// The reasoning effort passed to the CLI; nil leaves the CLI's own default.
    public var effort: String? {
        switch self {
        case .haiku: return nil
        case .lunaMax: return "max"
        }
    }

    /// The model compaction runs on right now. A chosen model whose provider isn't signed in
    /// yields to the other one — the alternative is a Compact button that silently does nothing.
    /// Nil when neither provider is connected.
    public func resolved(connected: Set<BackendID>) -> ConversationCompactionModel? {
        func reachable(_ model: ConversationCompactionModel) -> Bool {
            let lane = model.cloudModel.backend
            return connected.contains { ($0 == .codexExec ? .codex : $0) == lane }
        }
        if reachable(self) { return self }
        let other: ConversationCompactionModel = self == .haiku ? .lunaMax : .haiku
        return reachable(other) ? other : nil
    }
}

/// Renders a chat's transcript for the summarizing model and holds the instructions it follows.
public enum ConversationCompactionPrompt {
    /// Characters of rendered transcript sent to the model (~100K tokens). Past this, the middle is
    /// dropped: the opening request frames the goal and the tail holds the live state.
    public static let maxTranscriptCharacters = 400_000

    public static let instructions = """
        You are compacting the conversation between a user and a coding agent so the agent can keep \
        working with a much smaller context. Below is the conversation so far: user messages, \
        the agent's replies, and one-line records of the tools it ran and the files it changed. \
        Write the summary the agent will read as its only memory of this work. Plain Markdown, no \
        preamble, and do not use any tools. Cover: (1) the user's goal and every requirement or \
        preference they stated; (2) the current state of the work; (3) what was done — files \
        created or changed, by path, and why; (4) key decisions and their rationale, and \
        approaches ruled out; (5) known issues, failing tests and dead ends; (6) the exact next \
        steps, including anything the user asked for that is not finished yet. Keep specifics \
        the agent cannot re-derive cheaply (paths, commands, names, error messages, user \
        wording) and drop pleasantries, narration and anything already reflected in the code.
        """

    /// Added to ``instructions`` when the chat being compacted is an Orchestra supervisor. The
    /// supervisor's own prompt carries the same list under "Compact instructions" for Claude Code's
    /// auto-compaction, but this summarizer runs as a separate one-shot CLI turn that never sees
    /// that prompt. A summary that loses the worker roster leads the supervisor to dispatch the
    /// same work again, which is the costliest way an Orchestra run can go wrong.
    public static let orchestraSupervisorInstructions = """
        This conversation is an Orchestra supervisor: the agent plans the user's work and \
        delegates it to Nucleic-managed workers rather than doing it itself. Also cover: (7) the \
        current plan; (8) every worker the agent dispatched, with its worker_id, task label, \
        batch or sequence, write scope, and last known state (running, waiting on an answer, \
        completed, failed, or archived), and for each completed or failed worker the substance \
        of its report; (9) worker questions the agent has not answered. Worker ids and reports \
        appear in the records of its nucleic_* tool calls and their results below; copy ids \
        exactly, and call a worker finished only where a report says so.
        """

    /// The Orchestra tools whose results a supervisor's transcript keeps: dispatch results carry
    /// the worker ids, and supervise results carry the workers' questions and reports. Matched on
    /// the bare tool name so a provider's own prefix (`mcp__nucleic__…`) doesn't matter.
    static let orchestraResultToolNames: Set<String> = [
        MCPApprovalServer.orchestraPlanToolName,
        MCPApprovalServer.orchestraWorkerToolName,
        MCPApprovalServer.legacyOrchestraWorkerToolName,
        MCPApprovalServer.orchestraSuperviseToolName,
        MCPApprovalServer.orchestraReplyToWorkerToolName,
        MCPApprovalServer.orchestraUpdateWorkerToolName,
        MCPApprovalServer.orchestraArchiveSubsessionToolName,
    ]

    /// Characters kept from one Orchestra tool result. A supervise result can carry several full
    /// worker reports; the summary needs their substance, not every line.
    static let orchestraResultCharacterLimit = 4_000

    static func isOrchestraResultTool(_ name: String) -> Bool {
        orchestraResultToolNames.contains { bare in
            name == bare || name.hasSuffix("__" + bare) || name.hasSuffix("." + bare)
        }
    }

    /// The transcript as compact Markdown. Tool results are dropped (they are the bulk of a long
    /// session and the agent can re-run them); a failed result is kept as a one-line error. For an
    /// Orchestra supervisor (`orchestraSupervisor`), the results of its Orchestra tools are kept,
    /// clipped: they are the only place worker ids and reports appear, and unlike a file read they
    /// cannot be re-run.
    public static func transcript(
        from events: [AgentEvent], maxCharacters: Int = maxTranscriptCharacters,
        orchestraSupervisor: Bool = false
    ) -> String {
        func clip(_ text: String, _ limit: Int) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > limit else { return trimmed }
            return String(trimmed.prefix(limit)) + " […]"
        }
        func text(of content: JSONValue) -> String {
            if let string = content.stringValue { return string }
            if let parts = content.arrayValue {
                return parts.map { $0["text"]?.stringValue ?? $0.canonicalString() }
                    .joined(separator: "\n")
            }
            return content.canonicalString()
        }

        var orchestraCallIDs: Set<String> = []
        var lines: [String] = []
        for event in events {
            switch event.kind {
            case .userText(let chunk) where !chunk.isPartial:
                let text = clip(chunk.text, 8_000)
                if !text.isEmpty { lines += ["", "## User", text] }
            case .assistantText(let chunk) where !chunk.isPartial && chunk.parentToolCallID == nil:
                let text = clip(chunk.text, 6_000)
                if !text.isEmpty { lines += ["", "## Agent", text] }
            case .toolCallStarted(let call) where call.parentToolCallID == nil:
                lines.append("- tool: " + (HeuristicSummary.actionDescription(call) ?? call.name))
                if orchestraSupervisor && isOrchestraResultTool(call.name) {
                    orchestraCallIDs.insert(call.toolCallID)
                }
            case .fileChange(let change):
                lines.append("- file \(change.kind.rawValue): \(change.path)")
            case .toolResult(let result) where orchestraCallIDs.contains(result.toolCallID):
                let body = clip(text(of: result.content), orchestraResultCharacterLimit)
                if !body.isEmpty {
                    lines.append((result.isError ? "- tool error: " : "- result: ") + body)
                }
            case .toolResult(let result) where result.isError:
                lines.append("- tool error: " + clip(result.content.stringValue ?? "", 300))
            default:
                continue
            }
        }

        let rendered = lines.joined(separator: "\n")
        guard rendered.count > maxCharacters else { return rendered }
        let head = maxCharacters / 5
        let tail = maxCharacters - head
        let omitted = rendered.count - maxCharacters
        return String(rendered.prefix(head))
            + "\n\n[… \(omitted) characters from the middle of the conversation omitted …]\n\n"
            + String(rendered.suffix(tail))
    }

    /// The text handed to the summarizing model on stdin.
    public static func request(transcript: String, orchestraSupervisor: Bool = false) -> String {
        let instructions = orchestraSupervisor
            ? "\(instructions)\n\n\(orchestraSupervisorInstructions)" : instructions
        return "\(instructions)\n\n--- CONVERSATION ---\n\(transcript)\n--- END CONVERSATION ---"
    }

    /// One worker of an Orchestra supervisor, as Nucleic's own records hold it when the chat is
    /// compacted.
    public struct OrchestraRosterEntry: Sendable, Equatable {
        public let workerID: String
        public let task: String
        /// The batch or sequence it was dispatched in ("batch impl", "sequence migrate, step 2 of
        /// 3"), or nil for a one-off worker.
        public let group: String?
        /// Plain-language state ("running", "done", "failed", "archived").
        public let state: String
        /// The files the worker owns, from the write-scope ledger (LOCKING §11.8). Empty for a
        /// worker whose run has ended or that is read-only.
        public let claims: [String]

        public init(
            workerID: String, task: String, group: String?, state: String, claims: [String] = []
        ) {
            self.workerID = workerID
            self.task = task
            self.group = group
            self.state = state
            self.claims = claims
        }
    }

    /// The worker list a compacted supervisor's handover carries, written from Nucleic's records
    /// rather than by the summarizing model, so the ids are exact whatever the summary says. Nil
    /// when the supervisor has no workers.
    public static func orchestraRoster(_ entries: [OrchestraRosterEntry]) -> String? {
        guard !entries.isEmpty else { return nil }
        var lines = [
            "## Orchestra workers (from Nucleic's records)",
            "",
            "> The workers this chat had dispatched when it was compacted, with their exact ids. "
                + "Use these ids to re-bind, archive, or update a worker, and dispatch nothing "
                + "listed here as running or done again. A running worker's questions and "
                + "result arrive through `nucleic_supervise`. Call `nucleic_scope_ledger` to see "
                + "the exact file ownership before assigning any file.",
            "",
        ]
        for entry in entries {
            var line = "- `\(entry.workerID)`: \(entry.task)"
            if let group = entry.group { line += " (\(group))" }
            line += ", \(entry.state)"
            if !entry.claims.isEmpty { line += "; owns \(entry.claims.joined(separator: ", "))" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// The plain-language state a roster line gives a worker.
    public static func rosterState(status: SessionStatus, archived: Bool) -> String {
        if archived { return "archived" }
        switch status {
        case .idle, .provisioning, .queued: return "queued"
        case .running: return "running"
        case .awaitingApproval: return "running, waiting on an approval"
        case .awaitingInput, .finished: return "done"
        case .interrupted: return "interrupted"
        case .error: return "failed"
        }
    }

    /// The pending-handover text the next turn carries. `roster` (an Orchestra supervisor's worker
    /// list from ``orchestraRoster(_:)``) follows the summary.
    public static func handover(
        summary: String, model: ConversationCompactionModel, roster: String? = nil
    ) -> String {
        var text = """
            # Compacted conversation summary

            > Your earlier context with the user was compacted by \(model.label). This summary is \
            everything you remember of it; the repository is exactly as you left it.

            \(summary.trimmingCharacters(in: .whitespacesAndNewlines))
            """
        if let roster { text += "\n\n" + roster }
        return text
    }
}

/// Why a summary couldn't be written, in words the composer button can show.
public struct ConversationCompactionFailure: Error, LocalizedError, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

/// Runs the summarizing model as one unattended CLI turn and returns its text, or throws a
/// ``ConversationCompactionFailure`` saying why it couldn't serve (CLI missing, signed out,
/// deadline, empty answer).
///
/// The prompt goes in on stdin: a long session renders to hundreds of kilobytes, well past what
/// fits in an argv slot.
public struct ConversationCompactor: Sendable {
    public let model: ConversationCompactionModel
    public var deadlineSeconds: Double
    /// Nucleic's mediated Claude login (`ClaudeCredentialBroker.freshAccessToken`). A host-run
    /// `claude` otherwise reads its OWN credential store, which is not the login the user signed
    /// into through Nucleic and is exactly what a stale external login breaks — the same reason
    /// `ClaudeCodeBackend` injects `CLAUDE_CODE_OAUTH_TOKEN` into every host-run chat turn.
    public var oauthTokenProvider: (@Sendable () async -> String?)?
    /// The chat being compacted is an Orchestra supervisor: the summary also covers its plan and
    /// workers (``ConversationCompactionPrompt/orchestraSupervisorInstructions``).
    public var orchestraSupervisor: Bool

    public init(
        model: ConversationCompactionModel, deadlineSeconds: Double = 300,
        oauthTokenProvider: (@Sendable () async -> String?)? = nil,
        orchestraSupervisor: Bool = false
    ) {
        self.model = model
        self.deadlineSeconds = deadlineSeconds
        self.oauthTokenProvider = oauthTokenProvider
        self.orchestraSupervisor = orchestraSupervisor
    }

    /// The Claude lane's CLI arguments. The summary is pure text, so no tools and no session file
    /// (which would otherwise land in the user's own `claude --resume` list on every compaction).
    static let claudeArguments = [
        "-p", "--model", CloudPurposeModel.haiku.cliModel, "--output-format", "text",
        "--no-session-persistence", "--tools", "",
    ]

    /// Environment for the Claude lane: the mediated OAuth token unless the user runs on an API
    /// key (which outranks the subscription, as in `ClaudeCodeBackend`). A blank
    /// `ANTHROPIC_API_KEY` inherited from launchd is stripped, because `claude` prefers it over
    /// the token and then fails to authenticate.
    static func claudeEnvironment(
        token: String?, ambient: [String: String]
    ) -> (env: [String: String], remove: Set<String>) {
        func present(_ value: String?) -> Bool {
            value.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        }
        if present(ambient["ANTHROPIC_API_KEY"]) { return ([:], []) }
        guard let token, present(token) else { return ([:], []) }
        return (["CLAUDE_CODE_OAUTH_TOKEN": token], ["ANTHROPIC_API_KEY"])
    }

    /// The last few lines the CLI said, folded into one clipped fragment for the failure message.
    static func diagnostic(from lines: [String], limit: Int = 300) -> String {
        let joined = lines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(3)
            .joined(separator: " ")
        guard joined.count > limit else { return joined }
        return String(joined.prefix(limit)) + "…"
    }

    public func summarize(transcript: String) async throws -> String {
        let cloud = model.cloudModel
        let args: [String]
        var env: [String: String] = [:]
        var remove: Set<String> = []
        switch model {
        case .haiku:
            args = Self.claudeArguments
            let token = await oauthTokenProvider?()
            (env, remove) = Self.claudeEnvironment(
                token: token, ambient: ProcessInfo.processInfo.environment)
        case .lunaMax:
            // Declawed like the classifier's Codex lane: read-only sandbox, no approvals, no MCP.
            args = ["-c", "mcp_servers={}"]
                + (model.effort.map { ["-c", "model_reasoning_effort=\"\($0)\""] } ?? [])
                + [
                    "exec", "--json", "--skip-git-repo-check",
                    "--sandbox", SandboxMode.readOnly.rawValue,
                    "--ask-for-approval", "never",
                    "-m", cloud.cliModel, "-",
                ]
        }
        let spec = ProcessSpec(
            executable: cloud.executable, args: args, cwd: NSTemporaryDirectory(),
            env: env, stdinMode: .pipe, removeFromEnvironment: remove)
        let handle: any ProcessHandle
        do {
            handle = try await ProcessHost().launch(spec)
        } catch {
            throw ConversationCompactionFailure(
                "Could not start \(cloud.executable): \(error.localizedDescription)")
        }
        let deadline = deadlineSeconds
        let timedOut = TimeoutFlag()
        let killer = Task {
            try? await Task.sleep(for: .seconds(deadline))
            guard !Task.isCancelled else { return }
            timedOut.set()
            handle.sendSignal(SIGKILL)
        }
        defer { killer.cancel() }

        // Written off the cooperative pool: a pipe write blocks once the child's buffer fills.
        let request = ConversationCompactionPrompt.request(
            transcript: transcript, orchestraSupervisor: orchestraSupervisor)
        Task.detached {
            try? handle.writeLine(Data(request.utf8))
            handle.closeStdin()
        }

        // Drained concurrently so a chatty CLI can't fill the pipe, and kept so a failure can say
        // what the CLI said.
        let stderrTask = Task { () -> [String] in
            var tail: [String] = []
            do {
                for try await line in handle.stderrLines {
                    tail.append(String(decoding: line, as: UTF8.self))
                    if tail.count > 20 { tail.removeFirst() }
                }
            } catch {}
            return tail
        }

        var plain: [String] = []
        var messages: [String] = []
        let decoder = CodexExecDecoder()
        do {
            for try await line in handle.stdoutLines {
                if model == .lunaMax {
                    for decoded in decoder.decode(line: line) {
                        guard case .assistantText(let chunk) = decoded.kind, !chunk.isPartial
                        else { continue }
                        messages.append(chunk.text)
                    }
                } else {
                    plain.append(String(decoding: line, as: UTF8.self))
                }
            }
        } catch {}
        let status = await handle.wait()
        let stderr = await stderrTask.value

        guard status == 0 else {
            if timedOut.isSet {
                throw ConversationCompactionFailure(
                    "\(cloud.executable) did not answer within \(Int(deadline)) seconds")
            }
            // `claude -p` reports "Not logged in" on stdout and exits 1; Codex's stdout is JSON
            // events, so its message is on stderr.
            let said = Self.diagnostic(from: model == .haiku ? plain + stderr : stderr)
            throw ConversationCompactionFailure(
                "\(cloud.executable) exited with status \(status)"
                    + (said.isEmpty ? "" : ": \(said)"))
        }
        let text: String? = switch model {
        case .haiku: plain.joined(separator: "\n")
        case .lunaMax:
            messages.reversed().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { throw ConversationCompactionFailure("\(cloud.executable) returned an empty summary") }
        return text
    }
}

/// Set by the deadline task, read after the child exits, so a SIGKILL from our own timer reads as
/// "timed out" rather than a mystery status 137.
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
