import Foundation

/// The gate that stands between an agent and GitHub's *public* surface.
///
/// A sandboxed agent holds `GH_TOKEN`/`GITHUB_TOKEN` (``GitHubCredentials``), so until this existed
/// a `gh pr comment` published the moment it ran and the in-container shim only reported it
/// afterwards (`POST /gh-event`, ``MCPApprovalServer/GhReportHandler``, explicitly non-blocking).
/// The first the user heard of a wrong or half-formed comment was after their coworkers could read
/// it. The shim now asks the host *before* it spawns real gh (`POST /gh-gate`, awaited — the same
/// blocking shape as codex's `/pre-tool-use` edit gate), and this type is what answers.
///
/// Scope is deliberately **GitHub-visible publishing**, not everything mutating: a `git push` to
/// the agent's own branch is not what embarrasses anyone, while a comment, a review, an opened or
/// merged pull request, a release, or a write `gh api` all put words under the user's name where
/// their colleagues see them. Settings and CI actions gh also models (`secret.set`, `workflow.run`,
/// `repo.sync`, …) stay observed-but-ungated.
///
/// The classification itself is ``GhCommandSummary/classify(argv:)`` — the same ground-truth parse
/// the activity feed uses — filtered to the publishing nouns, so the gate and the feed can never
/// disagree about what a command does.
public enum GitHubPublishGate {

    // MARK: Classification

    /// The gh nouns the in-container shim asks about at all — its coarse pre-filter, so a read-heavy
    /// turn (`gh pr view`, `gh run list`) never pays for a round trip. The host still has the final
    /// say: a noun in here whose verb is a read classifies to `nil` below and is allowed silently.
    ///
    /// Kept in sync with ``publishingAction(argv:)`` by `GitHubPublishGateTests`.
    public static let gatedNouns: Set<String> = ["pr", "issue", "release", "gist", "api"]

    /// The action this argv would publish, or `nil` when it publishes nothing others can see —
    /// which the gate answers with a silent allow.
    public static func publishingAction(argv: [String]) -> GhCommandSummary.ObservedGhOp? {
        guard let op = GhCommandSummary.classify(argv: argv) else { return nil }
        return isPublishing(kind: op.kind) ? op : nil
    }

    /// Whether a `GhCommandSummary` kind (`pr.comment`, `secret.set`, `api`, …) puts something on
    /// GitHub that a person other than the user can read.
    static func isPublishing(kind: String) -> Bool {
        if kind == "api" { return true }  // only classified at all for a write method
        let noun = kind.split(separator: ".").first.map(String.init) ?? kind
        return ["pr", "issue", "release", "gist"].contains(noun)
    }

    /// What the agent is told when the user denies a publish. Points at the draft path rather than
    /// leaving it to guess: a denied review has somewhere to go
    /// (``PullRequestReview``/`PendingReviewStore`), and a retry loop against a gate the user just
    /// closed helps nobody.
    public static func denial(_ op: GhCommandSummary.ObservedGhOp) -> String {
        """
        Blocked by Nucleic: the user did not approve publishing this to GitHub (\(op.label)). \
        Do not retry the command and do not route around it (a raw curl to api.github.com is the \
        same publish). Give the user the text you wanted to post — for a pull-request review, file \
        it with `nucleic_pull_request_review` so it lands as a draft they can submit — and let them \
        publish it themselves.
        """
    }

    /// Whether a *shell command* — the text an agent asks to run through Bash — publishes to GitHub
    /// somewhere inside it, so the surrounding permission request can be held to the same rule as
    /// this gate: decided by the user, this once, never from a remembered allow or auto mode.
    ///
    /// The sibling of ``GitPublishGate/commandPublishes(_:)``, and the same caveat applies — it
    /// reads only the command the agent typed, and the in-container shim is what catches a publish
    /// hidden inside a script.
    public static func commandPublishes(_ command: String) -> Bool {
        let (flattened, _) = ShellLexer.stripHeredocs(command)
        for segment in ShellLexer.splitSegments(flattened) {
            let tokens = ShellLexer.stripLeadingPrefixes(
                ShellLexer.stripBodyIntroducers(ShellLexer.tokenize(segment)))
            guard let head = tokens.first, head == "gh" || head.hasSuffix("/gh") else { continue }
            if publishingAction(argv: tokens) != nil { return true }
        }
        return false
    }

    // MARK: Approval identity

    /// The gate's tool name in an ``ApprovalRequest``. Not an MCP tool anyone can call — the agent
    /// never asks for this, the shim does — but approvals are keyed by tool name, and the card and
    /// the "no remembered allow" rule both dispatch on it.
    public static let toolName = "github_publish"
    /// Fully-qualified form, matching the other Nucleic-owned tools.
    public static let qualifiedToolName = "mcp__nucleic__github_publish"

    // MARK: Decision

    /// Decide one `POST /gh-gate` call: allow silently, or surface an approval and suspend on it.
    ///
    /// Follows `ClaudeCodeBackend.handleHostExecCall`: the request goes straight to
    /// ``ApprovalCoordinator/waitForDecision(_:)`` and ``ApprovalCoordinator/cachedDecision(toolName:input:)``
    /// is **never** consulted, so no remembered allow — from this tool or any other — can wave a
    /// post through unseen. The card offers no "Allow Always" either (`SessionDetailView`), which is
    /// what the user asked for: every post is looked at once, individually.
    ///
    /// Session teardown denies anything still suspended (`cancelOutstanding`), so an interrupted or
    /// cancelled run can never publish on its way out.
    ///
    /// `autoApprove` is the chat's Auto mode: the user's standing decision to allow everything, so
    /// a publish goes through without a card.
    ///
    /// Runs on the *caller's* actor (`isolation:`), so the four backends — all actors — can hand it
    /// their own isolated `emit` directly instead of hopping the two events onto detached tasks,
    /// where "requested" could land after "resolved".
    public static func decide(
        _ call: MCPApprovalServer.GhGateCall,
        sessionID: SessionID,
        approvals: ApprovalCoordinator,
        autoApprove: Bool = false,
        now: () -> Date = { Date() },
        isolation: isolated (any Actor)? = #isolation,
        emit: (AgentEvent.Kind) -> Void
    ) async -> MCPApprovalServer.GhGateDecision {
        guard !autoApprove, let op = publishingAction(argv: call.argv) else { return .allow }

        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID,
            toolCallID: nil,
            toolName: qualifiedToolName,
            input: .object([
                "kind": .string(op.kind),
                "label": .string(op.label),
                "command": .string(commandLine(call.argv)),
                "cwd": .string(call.cwd),
                "bodies": .array(call.bodies.map { .string($0) }),
            ]),
            title: op.label,
            // `.network` rather than a bespoke risk: it is already `Risk.isHigh`, which is what
            // stops a phone notification or Live Activity from allowing a publish with one tap
            // without opening the app's biometric-gated card.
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

    /// The argv rendered back as a command line for the approval card — the ground truth beside
    /// whatever prose the body claims. Quoted only where a token needs it, so the common case reads
    /// like what the agent typed.
    public static func commandLine(_ argv: [String]) -> String {
        (["gh"] + argv.drop(while: { $0 == "gh" || $0.hasSuffix("/gh") }))
            .map(quoteIfNeeded)
            .joined(separator: " ")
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
