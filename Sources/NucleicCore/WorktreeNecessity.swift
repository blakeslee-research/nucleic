import Foundation
import HydrangeaProtocol

/// Whether a new chat cuts its own worktree.
///
/// `always`/`never` are someone saying outright, and are honored without consulting any signal —
/// which is all the Mac composer sends now that its control is a plain on/off button. `auto` says
/// "decide for me": the chat gets a worktree unless the prompt is unambiguously read-only (see
/// `WorktreeNecessity`). It stays because it is a wire value — an older peer, or a client whose
/// control is still the tri-state menu, can put it on a `StartChatRequest`, and
/// `AppStore.remoteStartChat` resolves it on arrival.
public enum WorktreeMode: String, Codable, Sendable, CaseIterable {
    case auto
    case always
    case never

    /// Short label for a control that offers the mode as a choice.
    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .always: return "Worktree"
        case .never: return "No worktree"
        }
    }
}

/// One resolved answer to "does this chat need a worktree?" — the decision, why, and whether it
/// was reached automatically (which is what lets the composer label read "Auto · none" rather than
/// claiming the user chose it).
public struct WorktreeDecision: Sendable, Equatable {
    public var useWorktree: Bool
    /// Human-readable justification, shown as the control's tooltip and logged at creation.
    public var reason: String
    /// `auto` produced this, rather than an explicit `always`/`never`.
    public var automatic: Bool

    public init(useWorktree: Bool, reason: String, automatic: Bool) {
        self.useWorktree = useWorktree
        self.reason = reason
        self.automatic = automatic
    }
}

/// Decides whether a new chat needs its own worktree, from signals the composer has already paid
/// for — the purpose classifier's verdict (`PromptPurposeService`, debounced as the user types)
/// plus a deterministic read of the prompt's shape. No I/O, no model, no added latency.
///
/// **The bias, and why it is this way.** The two mistakes cost wildly different amounts. A spare
/// worktree costs disk and a few seconds of `git worktree add` — and `InactiveWorktreeArtifactSweeper`
/// already reclaims the expensive part (build output) within a minute of the chat going idle. A
/// *missing* worktree costs correctness: `SessionController.hasWorktree` gates autoship
/// (`AppStore.reconcileAutoship`) and commit-based lock release, and the chat edits the user's
/// primary checkout directly with no branch to merge. Nothing promotes a worktree-less session
/// afterward — the backend's native transcript is keyed by cwd
/// (`SessionController.claudeProjectDirName`), so moving a live session's checkout orphans its
/// resume state — which means a wrong "no" is not recoverable in-session.
///
/// So `auto` answers **yes unless every doubt is resolved**: the prompt must read as clearly
/// read-only *and* none of the structural vetoes may apply. Ambiguity, a low-confidence verdict, or
/// no verdict at all all land on "yes".
public enum WorktreeNecessity {
    /// Resolve the mode against the signals. `mainCheckoutBusy` is "another live session in this
    /// project is already running in the main checkout" — two agents in one checkout is exactly
    /// the interference a worktree exists to prevent, so it vetoes the skip on its own.
    public static func decide(
        mode: WorktreeMode,
        verdict: PurposeVerdict?,
        prompt: String,
        attachmentCount: Int = 0,
        autoShip: Bool = false,
        orchestra: Bool = false,
        mainCheckoutBusy: Bool = false
    ) -> WorktreeDecision {
        switch mode {
        case .always:
            return WorktreeDecision(
                useWorktree: true, reason: "Worktree pinned on for this chat.", automatic: false)
        case .never:
            return WorktreeDecision(
                useWorktree: false,
                reason: "Worktree pinned off — this chat runs in the main checkout.",
                automatic: false)
        case .auto:
            break
        }

        // Structural vetoes first: each is a fact about what the chat will *do*, which outranks any
        // read of what its prompt says.
        if attachmentCount > 0 {
            // Attachments are materialized into the session's working tree, which without a
            // worktree is the project root — staging them would litter the user's own checkout.
            return automatic(true, "Files are staged with this chat — they need a worktree to land in.")
        }
        if autoShip {
            // Autoship merges the session's branch. A worktree-less session has none, and
            // `reconcileAutoship` skips it outright, so the chat would silently never ship.
            return automatic(true, "Ship is on — shipping needs a branch of its own.")
        }
        if orchestra {
            // Orchestra workers inherit the supervisor's checkout (`inheritWorktreeFrom`), so the
            // supervisor must have one to lend.
            return automatic(true, "Orchestra subagents run in this chat's checkout.")
        }
        if mainCheckoutBusy {
            return automatic(true, "Another chat is already running in the main checkout.")
        }

        // The read-only test. Either signal alone suffices, but both are conservative on their own
        // terms: the classifier must be at least MEDIUM, and the shape read vetoes on any hint of
        // mutation.
        if let verdict, verdict.purpose == .review, verdict.confidence >= .medium {
            return automatic(
                false, "Reads as a review/explain chat (\(verdict.reason)) — no isolation needed.")
        }
        if ReadOnlyPromptShape.isReadOnly(prompt) {
            return automatic(false, "Reads as a question about the code — no isolation needed.")
        }
        return automatic(true, "Could change files — running on an isolated worktree.")
    }

    private static func automatic(_ useWorktree: Bool, _ reason: String) -> WorktreeDecision {
        WorktreeDecision(useWorktree: useWorktree, reason: reason, automatic: true)
    }
}

/// A deterministic "is this prompt asking to *look*, not to *change*?" read — the sibling of
/// `HeuristicPurposeClassifier`, and deliberately much stricter than it.
///
/// The asymmetry described on `WorktreeNecessity` applies doubly here, because this answer can
/// stand alone. So the test is two-sided: a read verb (or question shape) must be present **and**
/// no mutation verb may appear anywhere in the prompt. The conjunction is what makes
/// "explain why the build fails and fix it" — which reads as a question right up to its last two
/// words — correctly land on a worktree.
public enum ReadOnlyPromptShape {
    /// Verbs and interrogatives that ask for an answer rather than an edit.
    static let readWords: Set<String> = [
        "explain", "explains", "describe", "summarize", "summarise", "summary", "review",
        "audit", "compare", "evaluate", "assess", "understand", "clarify", "outline",
        "show", "find", "locate", "trace", "list", "read", "inspect", "check", "diagnose",
        "what", "why", "where", "which", "who", "when", "how", "does", "did", "is", "are",
        "can", "could", "should", "any",
    ]

    /// Anything that names a change. A single hit anywhere vetoes the read-only verdict, so this
    /// list leans inclusive — a false veto costs one spare worktree, a miss costs the user's
    /// checkout.
    static let mutationWords: Set<String> = [
        "fix", "add", "implement", "build", "create", "write", "refactor", "rename", "move",
        "delete", "remove", "drop", "update", "bump", "migrate", "port", "wire", "hook",
        "install", "upgrade", "downgrade", "revert", "apply", "patch", "generate", "scaffold",
        "replace", "extract", "split", "merge", "rebase", "commit", "push", "ship", "release",
        "run", "make", "set", "change", "swap", "enable", "disable", "convert", "rewrite",
        "clean", "cleanup", "optimize", "optimise", "handle", "support", "refine", "tweak",
        "adjust", "improve", "polish", "harden", "simplify", "consolidate", "dedupe",
        "reorganize", "reorganise", "restructure", "modularize", "test", "unbreak", "repair",
        "reword", "proofread", "translate", "format", "lint", "stub", "draft",
    ]

    /// Multi-word asks that read as changes even when their verb doesn't ("get rid of the
    /// duplication"). Matched as substrings of the lowered prompt.
    static let mutationPhrases: [String] = [
        "get rid of", "take out", "pull out", "tidy up", "clean up", "sort out", "hook up",
        "set up", "spin up", "roll back", "back out", "try making", "have a go at",
    ]

    /// Whether `prompt` asks only to look. Conservative in both directions — an empty prompt, a
    /// bare noun, or anything with a mutation word is not read-only.
    public static func isReadOnly(_ prompt: String) -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Like the purpose heuristic, weigh the head: a pasted log or diff tail is context for the
        // ask, not the ask itself, and its vocabulary would swamp both word sets.
        let prose = strippingCodeReferences(String(trimmed.prefix(2000))).lowercased()
        for phrase in mutationPhrases where prose.contains(phrase) { return false }
        let words = prose.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
        if words.contains(where: { mutationWords.contains($0) }) { return false }
        // A trailing question mark is a read signal in its own right — "WorktreeManager.create?"
        // carries no read verb of its own (and no prose left after stripping) but is plainly a
        // question, so this is checked before the read-word test rather than alongside it.
        if trimmed.hasSuffix("?") { return true }
        return words.contains { readWords.contains($0) }
    }

    /// Drops the parts of a prompt that *name* code rather than say anything about it: backtick
    /// spans, dotted and slashed paths, and camel/Pascal-cased identifiers.
    ///
    /// Without this the veto misfires constantly, because so many symbols are spelled with a
    /// mutation verb — "what does `WorktreeManager.create` do?" is a question about a method, not
    /// an instruction to create anything, and "explain SessionController.updateStatus" is not an
    /// update. Whitespace-token granularity is enough: prose words don't contain a dot between two
    /// letters, a slash, or an interior capital.
    static func strippingCodeReferences(_ text: String) -> String {
        // Backtick spans first — a fenced block's contents are code by declaration, whatever they
        // look like. An unmatched trailing backtick drops the rest, which is the safe direction.
        var withoutCode = ""
        var inCode = false
        for character in text {
            if character == "`" { inCode.toggle(); continue }
            if !inCode { withoutCode.append(character) }
        }
        return withoutCode
            .split(whereSeparator: \.isWhitespace)
            .filter { !isCodeReference($0) }
            .joined(separator: " ")
    }

    private static func isCodeReference(_ token: Substring) -> Bool {
        if token.contains("/") || token.contains("(") || token.contains("_") { return true }
        // An interior capital — camelCase or PascalCase past the first letter. A leading capital
        // alone is just a sentence start.
        if token.dropFirst().contains(where: \.isUppercase) { return true }
        // A dot flanked by letters/digits: `a.b`, but not a sentence's final period.
        let characters = Array(token)
        for index in characters.indices where characters[index] == "." {
            guard index > 0, index + 1 < characters.count else { continue }
            let before = characters[index - 1], after = characters[index + 1]
            if (before.isLetter || before.isNumber) && (after.isLetter || after.isNumber) {
                return true
            }
        }
        return false
    }
}
