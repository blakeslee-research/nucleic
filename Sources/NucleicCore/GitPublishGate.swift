import Foundation

/// The gate that stands between an agent and the user's *git history* — the sibling of
/// ``GitHubPublishGate``, and deliberately built as its mirror so the two cannot drift.
///
/// ``GitHubPublishGate`` covers what an agent says on GitHub. This covers what an agent puts
/// under the user's name in the repository: a commit is authored as the user and read by
/// everyone who later runs `git log` or opens the pull request it lands in, and a push makes
/// it everyone's problem at once. Both are things the user is accountable for at work, which
/// is the whole reason they are approved individually rather than waved through by whatever
/// blanket permission the Bash tool happens to be running under.
///
/// Before this existed the in-container `git` shim was report-only — it spawned real git
/// first and told the host afterwards (`POST /git-event`,
/// ``MCPApprovalServer/GitReportHandler``) — so the only checkpoint was the surrounding Bash
/// approval, which auto mode auto-approves, a remembered "Allow Always" on Bash satisfies,
/// and a wrapper script (`bash deploy.sh`, `make release`) hides the git from entirely. The
/// shim now asks the host *before* it spawns git (`POST /git-gate`, awaited), and this type
/// is what answers.
///
/// Scope is deliberately **commit and push only**. `add`, `merge`, `rebase`, `stash`,
/// `checkout` and friends rearrange a working tree the agent was already asked to work in;
/// they leave nothing signed by the user for a colleague to read. Gating them would put a
/// card in front of ordinary work and teach the user to click through cards, which is how a
/// gate stops being a gate.
///
/// The classification is ``GitCommandSummary/classify(argv:)`` — the same ground-truth parse
/// the activity feed uses — filtered to those two subcommands, so the gate and the feed can
/// never disagree about what a command does.
public enum GitPublishGate {

    // MARK: Classification

    /// The git subcommands the in-container shim asks about at all — its coarse pre-filter, so a
    /// read-heavy turn (`git status`, `git diff`, `git log`) never pays for a round trip. The host
    /// still has the final say: a subcommand in here that turns out not to write (a `--dry-run`
    /// push) classifies to `nil` below and is allowed silently.
    ///
    /// Kept in sync with ``gatedAction(argv:)`` by `GitPublishGateTests`.
    public static let gatedSubcommands: Set<String> = ["commit", "push"]

    /// The action this argv would record or publish, or `nil` when it writes nothing under the
    /// user's name — which the gate answers with a silent allow.
    public static func gatedAction(argv: [String]) -> GitCommandSummary.ObservedGitOp? {
        gatedAction(argv: argv, message: nil)
    }

    /// As ``gatedAction(argv:)``, but threading the commit message the shim resolved (from `-m`, a
    /// `-F <file>`, or stdin) so the op's label can carry the commit's subject even when git was
    /// going to read the message from a file the host cannot see.
    public static func gatedAction(argv: [String], message: String?) -> GitCommandSummary.ObservedGitOp? {
        let argv = stripLeadingGit(argv)
        // A dry run prints what git *would* do and writes nothing, so it is not the user's name on
        // anything. Only the unambiguous long form: `-n` is `--dry-run` for push but `--no-verify`
        // for commit, and guessing wrong here would let a commit through unseen.
        guard !argv.contains("--dry-run") else { return nil }
        guard let op = GitCommandSummary.classify(argv: argv, heredoc: message) else { return nil }
        return gatedSubcommands.contains(op.kind) ? op : nil
    }

    /// Whether this push rewrites what is already on the remote — `--force`/`-f`, a
    /// `--force-with-lease`, or a `--delete` of a remote ref. The card flags it, because a
    /// force-push is the one push that can destroy a colleague's work rather than add to it.
    public static func isDestructivePush(argv: [String]) -> Bool {
        let argv = stripLeadingGit(argv)
        guard GitCommandSummary.classify(argv: argv)?.kind == "push" else { return false }
        for token in argv {
            if token == "--" { break }
            if token == "--force" || token == "--delete" { return true }
            if token.hasPrefix("--force-with-lease") || token.hasPrefix("--force-if-includes") {
                return true
            }
            // Bundled short flags (`-fu`), but not a long flag that merely starts with one dash.
            if token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1,
                token.dropFirst().contains(where: { $0 == "f" || $0 == "d" })
            {
                return true
            }
        }
        return false
    }

    /// The card's one-line title. Normally the classifier's label, but a commit whose message git
    /// was going to read from a file (`-F <path>`) parses only as a bare "Commit changes" — the
    /// parser can't open a container path and the shim can, so when the shim resolved the text we
    /// put its subject back on the title.
    public static func title(_ op: GitCommandSummary.ObservedGitOp, message: String?) -> String {
        guard op.kind == "commit", !op.label.contains(": "), let message,
            let subject = message.split(separator: "\n", omittingEmptySubsequences: false)
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty })
        else { return op.label }
        let verb = op.label.hasPrefix("Amend") ? "Amend commit" : "Commit"
        let clipped = subject.count > 72 ? subject.prefix(71) + "…" : Substring(subject)
        return "\(verb): \(clipped)"
    }

    /// What the agent is told when the user denies a commit or a push. Names the alternative rather
    /// than leaving it to guess, and closes the obvious end-runs: a gate the user just shut is not
    /// an invitation to find another spelling of the same write.
    public static func denial(_ op: GitCommandSummary.ObservedGitOp) -> String {
        let alternative =
            op.kind == "push"
            ? "Leave the commits local and tell the user what is ready to push, so they can push it "
                + "themselves."
            : "Leave the changes in the working tree and tell the user what you would have "
                + "committed, along with the message you wanted to use."
        return """
            Blocked by Nucleic: the user did not approve this (\(op.label)). Do not retry the \
            command and do not route around it — a wrapper script, an aliased or absolute-path \
            git, a different porcelain, or writing refs by hand is the same write and will be \
            refused the same way. \(alternative)
            """
    }

    /// Whether a *shell command* — the text an agent asks to run through Bash — commits or pushes
    /// somewhere inside it, so the surrounding permission request can be held to the same rule as
    /// the gate itself: decided by the user, this once, never from a remembered allow or auto mode.
    ///
    /// This is the second lock on the same door rather than the door: it sees only the command the
    /// agent typed, so `bash deploy.sh` looks like nothing. That case is exactly what the
    /// in-container shim catches, and neither layer relies on the other.
    public static func commandPublishes(_ command: String) -> Bool {
        // Heredocs first: a commit message that reads "push this later" is prose, not a push.
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        for segment in ShellLexer.splitSegments(flattened) {
            // Peel `then`/`do` and any `sudo`/`env VAR=1` prefix, so a commit inside a loop body or
            // behind an env assignment is still a commit.
            let tokens = ShellLexer.stripLeadingPrefixes(
                ShellLexer.stripBodyIntroducers(ShellLexer.tokenize(segment)))
            guard let head = tokens.first, head == "git" || head.hasSuffix("/git") else { continue }
            if gatedAction(argv: Array(tokens.dropFirst()), message: bodies.first) != nil {
                return true
            }
        }
        return false
    }

    // MARK: Approval identity

    /// The gate's tool name in an ``ApprovalRequest``. Not an MCP tool anyone can call — the agent
    /// never asks for this, the shim does — but approvals are keyed by tool name, and the card and
    /// the "no remembered allow" rule both dispatch on it.
    public static let toolName = "git_publish"
    /// Fully-qualified form, matching the other Nucleic-owned tools.
    public static let qualifiedToolName = "mcp__nucleic__git_publish"

    // MARK: Decision

    /// Decide one `POST /git-gate` call: allow silently, or surface an approval and suspend on it.
    ///
    /// Exactly ``GitHubPublishGate/decide(_:sessionID:approvals:now:isolation:emit:)``'s shape, for
    /// the same reasons: the request goes straight to ``ApprovalCoordinator/waitForDecision(_:)``
    /// and ``ApprovalCoordinator/cachedDecision(toolName:input:)`` is **never** consulted, so no
    /// remembered allow — from this tool or any other — can wave a commit or a push through unseen.
    /// The card offers no "Allow Always" either (`SessionDetailView`).
    ///
    /// Session teardown denies anything still suspended (`cancelOutstanding`), so an interrupted or
    /// cancelled run can never commit or push on its way out.
    ///
    /// `autoApprove` is the chat's Auto mode: the user's standing decision to allow everything, so
    /// a commit or push goes through without a card.
    ///
    /// Runs on the *caller's* actor (`isolation:`), so the four backends — all actors — can hand it
    /// their own isolated `emit` directly instead of hopping the two events onto detached tasks,
    /// where "requested" could land after "resolved".
    public static func decide(
        _ call: MCPApprovalServer.GitGateCall,
        sessionID: SessionID,
        approvals: ApprovalCoordinator,
        autoApprove: Bool = false,
        now: () -> Date = { Date() },
        isolation: isolated (any Actor)? = #isolation,
        emit: (AgentEvent.Kind) -> Void
    ) async -> MCPApprovalServer.GitGateDecision {
        guard !autoApprove, let op = gatedAction(argv: call.argv, message: call.message)
        else { return .allow }

        var input: [String: JSONValue] = [
            "kind": .string(op.kind),
            "label": .string(op.label),
            "command": .string(commandLine(call.argv)),
            "cwd": .string(call.cwd),
            "force": .bool(isDestructivePush(argv: call.argv)),
        ]
        // The literal text that would land in history, and the repo context the shim gathered so
        // the card can say *what* is being committed or pushed rather than only that it is.
        if let message = call.message, !message.isEmpty { input["message"] = .string(message) }
        if let context = call.context, !context.isEmpty { input["context"] = .string(context) }

        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID,
            toolCallID: nil,
            toolName: qualifiedToolName,
            input: .object(input),
            title: title(op, message: call.message),
            // `.network` rather than a bespoke risk: it is already `Risk.isHigh`, which is what
            // stops a phone notification or Live Activity from allowing this with one tap without
            // opening the app's biometric-gated card.
            risk: .network,
            createdAt: now())

        emit(.approvalRequested(request))
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved))

        switch resolved.decision {
        case .allow, .allowAlways:
            return .allow
        case .deny, .cancelRun:
            return .deny(reason: denial(op))
        }
    }

    // MARK: Rendering

    /// The argv rendered back as a command line for the approval card — the ground truth beside
    /// whatever prose the message claims. Quoted only where a token needs it, so the common case
    /// reads like what the agent typed.
    public static func commandLine(_ argv: [String]) -> String {
        (["git"] + stripLeadingGit(argv)).map(quoteIfNeeded).joined(separator: " ")
    }

    /// Drops a leading `git` / `/usr/bin/git`, which the shim omits but a caller (or a test) may
    /// include. ``GitCommandSummary/classify(argv:)`` expects the tokens *after* `git` and would
    /// read a duplicated one as an unknown subcommand.
    private static func stripLeadingGit(_ argv: [String]) -> [String] {
        guard let first = argv.first, first == "git" || first.hasSuffix("/git") else { return argv }
        return Array(argv.dropFirst())
    }

    private static func quoteIfNeeded(_ token: String) -> String {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=@#+,")
        guard !token.isEmpty, token.unicodeScalars.allSatisfy(safe.contains) else {
            return "'" + token.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }
        return token
    }
}
