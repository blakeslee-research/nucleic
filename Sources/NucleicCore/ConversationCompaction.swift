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

    /// The transcript as compact Markdown. Tool results are dropped (they are the bulk of a long
    /// session and the agent can re-run them); a failed result is kept as a one-line error.
    public static func transcript(
        from events: [AgentEvent], maxCharacters: Int = maxTranscriptCharacters
    ) -> String {
        func clip(_ text: String, _ limit: Int) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > limit else { return trimmed }
            return String(trimmed.prefix(limit)) + " […]"
        }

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
            case .fileChange(let change):
                lines.append("- file \(change.kind.rawValue): \(change.path)")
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
    public static func request(transcript: String) -> String {
        "\(instructions)\n\n--- CONVERSATION ---\n\(transcript)\n--- END CONVERSATION ---"
    }

    /// The pending-handover text the next turn carries.
    public static func handover(summary: String, model: ConversationCompactionModel) -> String {
        """
        # Compacted conversation summary

        > Your earlier context with the user was compacted by \(model.label). This summary is \
        everything you remember of it; the repository is exactly as you left it.

        \(summary.trimmingCharacters(in: .whitespacesAndNewlines))
        """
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

    public init(
        model: ConversationCompactionModel, deadlineSeconds: Double = 300,
        oauthTokenProvider: (@Sendable () async -> String?)? = nil
    ) {
        self.model = model
        self.deadlineSeconds = deadlineSeconds
        self.oauthTokenProvider = oauthTokenProvider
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
        let request = ConversationCompactionPrompt.request(transcript: transcript)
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
