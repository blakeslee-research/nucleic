import Foundation

/// On-device/cloud "intelligence" the UI uses for soft features: glanceable
/// conversation summaries and auto-generated session names. The app provides an
/// Apple Foundation Models implementation; `HeuristicIntelligence` is the
/// dependency-free fallback (also used in tests and when AFM is unavailable/off).
public protocol IntelligenceProviding: Sendable {
    /// A short "what just happened" blurb for the conversation summary card.
    func summarize(session: Session, events: [AgentEvent]) async -> String
    /// A concise title derived from the session's first user message, or nil to
    /// keep the existing (e.g. randomly generated) name.
    func sessionName(fromFirstMessage message: String) async -> String?
    /// A handful of search keywords for a session's index — concrete terms (files,
    /// components, features, error text) distilled from its `title` and a `digest` of what
    /// the agent did, so a sidebar search matches a chat on more than its literal title.
    /// Runs as background work on the AFM queue. Has a heuristic default (significant tokens
    /// of the title + digest); the model-backed provider overrides it with a cleaner set.
    func sessionKeywords(title: String, digest: String) async -> [String]
    /// A concise title re-derived once the session has actually run, from the opening
    /// request plus a `digest` of what the agent did — used to upgrade a name that the
    /// first message alone got wrong (a vague "continue", pasted error text, etc.).
    /// Returns nil to keep the current name. Has a heuristic default (keep the name);
    /// the model-backed provider overrides it.
    func sessionName(fromFirstMessage message: String, context digest: String) async -> String?
    /// A one-line gist of a cluster of captured to-do ideas (the home to-do groups).
    /// `group` identifies which group/project the batch belongs to (its id, "" for the
    /// unassigned bucket) so a model-backed provider can coalesce redundant in-flight work
    /// per group. Has a heuristic default; the model-backed provider overrides it.
    func summarizeTodos(_ items: [String], group: String) async -> String
    /// A short, glanceable summary of a single captured idea (shown above its full
    /// text on the list). Has a heuristic default; the model-backed provider
    /// overrides it.
    func summarizeTodo(_ text: String) async -> String
    /// Classifies how the agent's most recent turn ended — asking the user
    /// something (`.awaitingInput`) vs. finishing the work (`.completed`) — from its
    /// last reply, so the sidebar can tell the two apart. Has a heuristic default;
    /// the model-backed provider overrides it.
    func classifyTurn(lastReply: String) async -> TurnDisposition
    /// Triage a batch of captured ideas: rank them by IMPACT (urgent/risky work still
    /// floats to the top) and assign each a level for the inbox's colored badges. Triage
    /// is per-project, so `group` identifies the project the batch belongs to (its id, ""
    /// for the unassigned bucket) — a model-backed provider coalesces redundant in-flight
    /// passes per project. Has a heuristic default; the model-backed provider overrides it.
    func triageTodos(_ items: [TriageInput], group: String) async -> [TriageItem]
    /// Map step of the Bash summary: a one-line, purpose-first gist of a SINGLE shell
    /// command for the collapsed tool-call block — "Ran the test suite" for `swift test`,
    /// never the raw command echoed back. The per-command gists accumulate into the
    /// block's running list (`AppStore`), which `mergeBashSummaries` then condenses. Has a
    /// heuristic default (the command itself); the model-backed provider rephrases it.
    func summarizeBashCommand(_ command: String) async -> String
    /// Reduce step of the Bash summary: merge a block's per-command gists (from
    /// `summarizeBashCommand`) into ONE shorter line. Called additively — re-run as the
    /// block grows — so a long run of commands reads as a single "Built and tested the
    /// app" rather than a command log. Has a heuristic default ("Ran a, b, c"); the
    /// model-backed provider condenses the list.
    func mergeBashSummaries(_ summaries: [String]) async -> String
    /// A non-Read, non-Bash family's merged line(s) when summarization runs over "all tool
    /// calls" — three Greps fold into one "Searched for …". Bash takes the map/reduce path
    /// above; Read is never model-summarized (always the deterministic "Read x, y, z"
    /// merge). `worktreeRoot`, when given, makes file paths render relative to the project's
    /// working directory. Has a heuristic default; the model-backed provider rewrites it.
    func summarizeToolFamily(_ calls: [ToolCall], worktreeRoot: String?) async -> [String]
    /// Fold one newly-landed chunk of trunk work into the running summary of everything the
    /// nvrsion trunk has accumulated since its last promotion (NVRSION §6). `previous` is the
    /// summary so far ("" on the first chunk); `digest` describes the latest contribution (one
    /// session's turn — its goal and the files it landed). Returns the updated summary: a short,
    /// plain-language, imperative-verb description of the trunk's changes, used as the body of the
    /// promotion commit message. Maintained INCREMENTALLY — each call sees only the newest
    /// increment laid over the prior summary — so a small on-device model stays accurate where
    /// summarizing the whole accumulated diff at once would not. Has a heuristic default (accumulate
    /// short clauses); the model-backed provider rewrites it into a clean summary.
    func updateTrunkSummary(previous: String, with digest: String) async -> String
    /// Cross-check a `host_exec` justification against the command it accompanies, on-device, so a
    /// reason that doesn't match what the command actually does is flagged before the user approves
    /// it. The agent supplies both the command and the reason, but this verdict is produced by a
    /// separate local model from that raw text — the agent can't fabricate it. Has a heuristic
    /// default (`.notChecked` — fail toward caution, never a spoofable "trusted"); the model-backed
    /// provider overrides it.
    func auditHostExecReason(command: String, reason: String) async -> HostExecReasonAudit
    /// Classifies what a draft prompt is *for* — planning vs backend vs frontend
    /// implementation vs a quick fix, etc. — so the Intelligence slider's router can pick a
    /// model + effort matched to the task instead of a one-size default. Called from the
    /// composer as the user types (debounced), never awaited on the send path. Has a
    /// heuristic default (`HeuristicPurposeClassifier` keyword/shape analysis); the
    /// model-backed provider overrides it with guided generation over the same fixed label
    /// set, escalating to a one-shot agent CLI call when the on-device model is unsure.
    func classifyPromptPurpose(prompt: String) async -> PurposeVerdict
    /// Classifies what an *agent's* reply prose is about, over the same fixed label set — the
    /// signal Context Switch's turn-end watcher reads for drift the user hasn't typed yet
    /// (CONTEXT_SWITCH §3.2). `reply` is already code-stripped and tail-biased by
    /// `HeuristicSummary.contextSwitchReplyProse`; pass it whole rather than re-truncating from
    /// the front, because the drift lives in the closing "next I'd tackle…" clause.
    ///
    /// Optional, and that is the point: unlike `classifyPromptPurpose` there is deliberately no
    /// heuristic default to collapse to. Reply prose is keyword-dense *about work just
    /// finished*, so a keyword verdict here reads as HIGH-confidence drift almost every turn —
    /// exactly the wrong trigger. Nil means "no reply-side signal", which
    /// `ContextSwitchTurnVerdict.select` already handles by falling back to the prompt.
    func classifyReplyPurpose(reply: String) async -> PurposeVerdict?
    /// Run one raw text generation on this provider's model — the primitive a mesh-delegated
    /// intelligence request executes through (docs/HYDRANGEA_RUNNER.md §5): the delegating host
    /// ships a pre-rendered `IntelligenceDelegate` template and this device just generates.
    /// `priority` slots the work on the local AFM queue alongside the device's own soft-AI work.
    /// Has a nil default (no model — the executor answers with an error so the host falls back
    /// to heuristics immediately); the model-backed provider overrides it.
    func generateText(
        instructions: String, prompt: String, priority: AFMRequestQueue.Priority
    ) async -> String?
}

/// Which tool-call families the AI rewrites in the collapsed block. Read families are
/// never summarized regardless (they get the deterministic "Read x, y, z" merge); this
/// only governs the rest, so the model's effort goes where a bare list is least useful.
public enum ToolSummaryScope: String, CaseIterable, Sendable {
    /// Only Bash families are model-summarized; every other family stays deterministic.
    case bashOnly
    /// Every non-Read family is model-summarized.
    case all
}

extension IntelligenceProviding {
    /// Default: a dependency-free gist, so conformers (and tests) need not implement
    /// it. Declared as a protocol requirement above so the model-backed provider's
    /// override is dynamically dispatched.
    public func summarizeTodos(_ items: [String], group: String) async -> String {
        HeuristicSummary.todoGist(items)  // model-free gist needs no per-group coalescing
    }

    /// Default: keep the current name — without a model there's no better signal than
    /// the first-message name already chosen (see `summarizeTodos` for why this is both
    /// a requirement and an extension default).
    public func sessionName(fromFirstMessage message: String, context digest: String) async -> String? {
        nil
    }

    /// Default: the significant tokens of the title and digest — a model-free keyword set
    /// (see `summarizeTodos` for why this is both a requirement and an extension default).
    public func sessionKeywords(title: String, digest: String) async -> [String] {
        HeuristicSummary.keywords(title: title, digest: digest)
    }

    /// Default: a dependency-free single-line clip (see `summarizeTodos` for why this
    /// is both a requirement and an extension default).
    public func summarizeTodo(_ text: String) async -> String {
        HeuristicSummary.todoLine(text)
    }

    /// Default: a dependency-free guess from the reply's shape (see `summarizeTodos`
    /// for why this is both a requirement and an extension default).
    public func classifyTurn(lastReply: String) async -> TurnDisposition {
        HeuristicTurnClassifier.classify(lastReply)
    }

    /// Default: a dependency-free impact ranking (see `summarizeTodos` for why this is
    /// both a requirement and an extension default).
    public func triageTodos(_ items: [TriageInput], group: String) async -> [TriageItem] {
        HeuristicTriage.triage(items)  // model-free ranking needs no per-project coalescing
    }

    /// Default: the command itself is its own "gist" — `mergeBashSummaries` then lists
    /// these under the "Ran" verb (see `summarizeTodos` for why this is both a requirement
    /// and an extension default).
    public func summarizeBashCommand(_ command: String) async -> String { command }

    /// Default: the deterministic "Ran a, b, c" merge of the per-command gists (deduped,
    /// capped) — the model-free fallback for the reduce step.
    public func mergeBashSummaries(_ summaries: [String]) async -> String {
        HeuristicSummary.joinBashSummaries(summaries)
    }

    /// Default: the deterministic per-family merge ("Searched for x, y") — the model-free
    /// fallback for a non-Bash eligible family.
    public func summarizeToolFamily(_ calls: [ToolCall], worktreeRoot: String?) async -> [String] {
        HeuristicSummary.families(calls).map { HeuristicSummary.line(for: $0, relativeTo: worktreeRoot) }
    }

    /// Default: accumulate a short, deduped "; "-joined clause list (the model-free fold) — the
    /// fallback when Intelligence is off/unavailable, and the seed the model-backed provider
    /// refines (see `summarizeTodos` for why this is both a requirement and an extension default).
    public func updateTrunkSummary(previous: String, with digest: String) async -> String {
        HeuristicSummary.foldTrunkSummary(previous: previous, digest: digest)
    }

    /// Default: no model, so no semantic cross-check is possible — report `.notChecked` rather
    /// than guess. The UI shows this as "not verified" (neutral), so the absence of a model never
    /// reads as a clean bill of health (see `summarizeTodos` for why this is both a requirement and
    /// an extension default).
    public func auditHostExecReason(command: String, reason: String) async -> HostExecReasonAudit {
        .notChecked
    }

    /// Default: the dependency-free keyword/shape verdict (see `summarizeTodos` for why
    /// this is both a requirement and an extension default).
    public func classifyPromptPurpose(prompt: String) async -> PurposeVerdict {
        HeuristicPurposeClassifier.classify(prompt)
    }

    /// Default: nil — no model, so no verdict. Deliberately *not* the keyword heuristic; see
    /// the requirement's comment for why a keyword read of agent prose is worse than silence.
    public func classifyReplyPurpose(reply: String) async -> PurposeVerdict? { nil }

    /// Default: no model to generate with — the delegated-intelligence executor answers with an
    /// error result and the delegating host falls back to its own heuristics (see
    /// `summarizeTodos` for why this is both a requirement and an extension default).
    public func generateText(
        instructions: String, prompt: String, priority: AFMRequestQueue.Priority
    ) async -> String? {
        nil
    }
}

/// Decides — without a model — whether an agent's final reply ends by asking the
/// user something (`.awaitingInput`) or by reporting finished work (`.completed`).
/// The fallback when Intelligence is off/unavailable, and the basis the model refines.
public enum HeuristicTurnClassifier {
    /// Case-fold and fold the typographic apostrophes models routinely emit onto ASCII, so a
    /// marker written `"i'll wait"` still matches prose rendered `"I’ll wait"`. Every marker list
    /// below is authored in ASCII and matched against this form.
    static func normalized(_ text: String) -> String {
        let curly: Set<Character> = ["\u{2019}", "\u{2018}", "\u{02BC}", "\u{00B4}"]
        return String(text.lowercased().map { curly.contains($0) ? Character("'") : $0 })
    }

    public static func classify(_ reply: String) -> TurnDisposition {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .completed }
        // An agent's ask, if any, almost always lands at the very end — so weigh the
        // tail rather than the whole (often long) reply. `suffix` keeps punctuation,
        // so a trailing question mark still counts.
        let tail = normalized(String(trimmed.suffix(400)))
        if tail.contains("?") { return .awaitingInput }
        let askMarkers = [
            "let me know", "would you like", "do you want", "want me to", "should i",
            "shall i", "could you", "can you", "please confirm", "please let me",
            "which would you", "which one", "how would you", "what would you",
            "your call", "up to you", "or should", "go ahead and let",
        ]
        return askMarkers.contains(where: tail.contains) ? .awaitingInput : .completed
    }

    /// Whether an agent's final reply ends by declaring it will **wait for an external event**
    /// (a build, a background task/subagent, a timer, another agent) and be resumed *later* —
    /// as opposed to finishing, or asking the *user* something.
    ///
    /// This matters because Nucleic runs each Claude turn as a single foreground process with
    /// stdin closed (``ClaudeCodeBackend/Configuration/closeStdinAfterPrompt``): the CLI's own
    /// harness loop — the thing that would fire a `ScheduleWakeup`/`Monitor`/background-task
    /// notification and re-invoke the model on the next tick — does not outlive the turn. So a
    /// turn that ends in this posture *dead-ends*: nothing re-activates the agent. The caller
    /// uses this to inject one bounded automatic continuation instead of letting the chat sit
    /// idle forever (AppStore §classifyDisposition).
    ///
    /// Deliberately conservative about the *user*-directed case: a turn that waits on the user
    /// ("waiting for your confirmation") is ordinary `.awaitingInput` — the user will reply, and
    /// nudging it would be wrong. Those are excluded both by reusing ``classify(_:)`` (a
    /// user-facing ask lands as `.awaitingInput`) and by an explicit "…for you…" screen. A false
    /// positive costs at most one extra continuation (the caller bounds it to once per streak); a
    /// false negative just preserves today's dead-end, so the list leans inclusive.
    public static func isWaitingPosture(_ reply: String) -> Bool {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // A turn that ends by asking the user is ordinary awaiting-input, not a dead wait.
        if classify(reply) == .awaitingInput { return false }
        let tail = normalized(String(trimmed.suffix(400)))
        // Explicitly user-directed waits: the user is the trigger, so let it await them normally.
        let userDirected = [
            "wait for your", "waiting for you", "for your response", "for your confirmation",
            "for your approval", "for your go-ahead", "for your input", "for your reply",
            "for you to", "your input", "your confirmation", "your go-ahead",
        ]
        if userDirected.contains(where: tail.contains) { return false }
        // Self-declared, autonomous "I'll be resumed later" phrasings.
        let waitMarkers = [
            "i'll wait", "i will wait", "i'll be waiting", "i am waiting", "i'm waiting",
            "waiting for", "wait for the", "wait until", "once it's done", "once it finishes",
            "once it completes", "once the", "when it's done", "when it finishes",
            "when it completes", "as soon as", "i'll monitor", "i will monitor",
            "i'll keep monitoring", "i'll keep an eye", "i'll check back", "i'll circle back",
            "i'll follow up", "in the meantime", "standing by", "stand by", "i'll resume",
            "i'll continue once", "i'll proceed once", "i'll report back", "i'll poll",
            "i'll watch for", "watching for", "awaiting", "let it run", "i'll be here",
            "check back on", "circle back", "until it completes", "until it finishes",
        ]
        return waitMarkers.contains(where: tail.contains)
    }

    /// Whether an agent's reply is **only a preamble** — it announces the work it is about to do
    /// ("I'll start by reading the attached file.", "Let me check the tests.") and stops, without
    /// reporting anything done.
    ///
    /// The companion failure to ``isWaitingPosture(_:)`` and, like it, a consequence of the
    /// single-shot turn model (``ClaudeCodeBackend/Configuration/closeStdinAfterPrompt``): the
    /// model emits its opening line, yields the turn, and nothing runs the announced work
    /// afterwards. Worse, the prose carries no ask and no question, so ``classify(_:)`` reads it
    /// as `.completed` and the chat ships and tears down having done nothing — the user sees the
    /// agent "finish" after one line. The caller pairs this with hard evidence that the turn ran
    /// *no* tools before nudging (AppStore §classifyDisposition); prose alone would misjudge a
    /// reply that narrates work it actually performed.
    ///
    /// Screens, in order: an ask belongs to the user, a deferred wait belongs to the dead-wait
    /// continuation, and a long reply is a real answer rather than an opening line — a preamble is
    /// a sentence or two. What remains must *lead* with a first-person statement of intent, so
    /// prose that merely mentions a next step in passing ("The parser is the bug; I'll note that
    /// in the issue.") doesn't qualify.
    public static func isPreamblePosture(_ reply: String) -> Bool {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= preambleCharacterLimit else { return false }
        if classify(reply) == .awaitingInput { return false }
        if isWaitingPosture(reply) { return false }
        // The intent lands in the last thing said, so weigh that line rather than the whole reply.
        guard let last = trimmed.split(separator: "\n").last(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return false }
        var tail = normalized(last.trimmingCharacters(in: .whitespaces))
        // Strip list/quote/emphasis decoration, then any acknowledging opener, so "- Okay, let me
        // read it." is judged on "let me read it." Repeats: openers stack ("Okay, first, I'll…").
        tail = tail.drop(while: { "-*#>`0123456789. ".contains($0) })
            .trimmingCharacters(in: .whitespaces)
        var strippedOpener = true
        while strippedOpener {
            strippedOpener = false
            for opener in acknowledgingOpeners {
                let rest = tail.dropFirst(opener.count)
                // Whole-word only: "so" must not eat the head of "something", nor "then" of
                // "there" — the remainder has to begin at a boundary.
                guard tail.hasPrefix(opener),
                      rest.first.map({ !$0.isLetter && !$0.isNumber && $0 != "'" }) ?? true
                else { continue }
                tail = rest
                    .drop(while: { ",:—- ".contains($0) })
                    .trimmingCharacters(in: .whitespaces)
                strippedOpener = true
                break
            }
        }
        return intentLeads.contains(where: tail.hasPrefix)
    }

    /// A preamble is an opening line, not an answer. Past this much prose the reply is saying
    /// something substantive and a trailing "let me…" is a genuine next step, not a stall.
    private static let preambleCharacterLimit = 600

    /// Discourse openers an agent puts in front of its actual intent; stripped before the lead
    /// test so they don't hide it. Matched as whole words followed by punctuation or a space.
    private static let acknowledgingOpeners = [
        "first of all", "first off", "alright", "understood", "got it", "perfect", "great",
        "absolutely", "certainly", "of course", "sounds good", "makes sense", "okay", "sure",
        "right", "first", "next", "then", "now", "so", "ok",
    ]

    /// First-person declarations of imminent action. Required at the *start* of the trailing
    /// sentence: that placement is what distinguishes an announcement of the whole turn's work
    /// from an aside about what comes after work already reported.
    private static let intentLeads = [
        "i'll ", "i will ", "let me ", "let's ", "let us ", "i'm going to ", "i am going to ",
        "i'm about to ", "i am about to ", "i'd like to start", "starting with ", "starting by ",
        "to start", "to begin", "beginning with ", "time to ", "here goes",
    ]
}

/// Pure, local fallback — no model required.
public struct HeuristicIntelligence: IntelligenceProviding {
    public init() {}

    public func summarize(session: Session, events: [AgentEvent]) async -> String {
        HeuristicSummary.text(session: session, events: events)
    }

    public func sessionName(fromFirstMessage message: String) async -> String? {
        nil  // keep the existing name when there's no model to generate a better one
    }
}

/// Derives a readable title from a message without a model — the reliable fallback
/// when the model is off or returns something that isn't a title.
public enum HeuristicTitle {
    public static func fromMessage(_ message: String) -> String {
        let firstLine = message.split(whereSeparator: \.isNewline).first.map(String.init)
            ?? message
        let words = firstLine
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
            .prefix(6)
        guard !words.isEmpty else { return "New chat" }
        let cased = words.map { word -> String in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        let trimmed = cased.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,:;\"'`"))
        return trimmed.isEmpty ? "New chat" : clip(trimmed)
    }

    /// Truncate to `max` characters without splitting a word — drops the trailing
    /// partial word ("Fix The Authentication Middlewar" → "Fix The Authentication")
    /// rather than leaving a mangled fragment. Hard-cuts a single over-long word.
    public static func clip(_ raw: String, max: Int = 48) -> String {
        WordBoundaryClip.clip(raw, max: max)
    }

    /// Clean up a small model's raw title output: keep only the first line, strip the
    /// "Title:"/"Request:" scaffolding it echoes back (a mixed-version mesh peer may still be
    /// prompted with a few-shot it continues), strip surrounding quotes and ragged whitespace,
    /// space out a slug, and restore Title Case when the model shouted or whispered — while
    /// preserving interior apostrophes ("Don't", "User's") and truncating on a word boundary.
    /// Returns nil if nothing usable remains. Shared by the AFM provider and the delegated
    /// (mesh/agent) providers, whose executors run the same title templates.
    public static func sanitizeModelTitle(_ raw: String) -> String? {
        // First non-empty line only — the model's title sits on one line; anything after
        // a newline is the few-shot pattern continuing.
        var name = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        // Drop a "Request: …" continuation that landed on the title's own line.
        if let r = name.range(of: "Request:", options: .caseInsensitive) {
            name = String(name[..<r.lowerBound])
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop a leading "Title:" label the model sometimes repeats before its answer.
        if let r = name.range(of: "Title:", options: [.caseInsensitive, .anchored]) {
            name = String(name[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        // Wrapping quotes/backticks never belong in a title; an apostrophe mid-word does,
        // so only trim quote characters from the ends rather than stripping them globally.
        for quote in ["\"", "“", "”", "`"] { name = name.replacingOccurrences(of: quote, with: "") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " '"))
        // Collapse any internal whitespace runs the stripping left behind.
        name = name.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        name = unslug(name)
        name = normalizeCase(name)
        name = clip(name)
        return name.isEmpty ? nil : name
    }

    /// Words a small model ran together into a slug — "EXPORT_RATE_LIMITER",
    /// "SIDEBAR-Flicker-Project-Group" — spaced back out. Only fires when the title has no
    /// spaces at all, so a legitimately hyphenated one ("Fix Non-Blocking Read") is untouched.
    private static func unslug(_ name: String) -> String {
        guard !name.contains(" "), name.contains(where: { $0 == "_" || $0 == "-" }) else { return name }
        return name.split(whereSeparator: { $0 == "_" || $0 == "-" }).joined(separator: " ")
    }

    /// Title Case restored when the model shouted or whispered. The on-device model grounds a
    /// title's WORDS in the request reliably but honours "Title Case" only about half the time,
    /// answering "EXPORT ENDPOINT RATE LIMITER" or "sidebar flicker project group" — a real
    /// title either way, just mis-cased, so recasing it beats discarding it for the heuristic.
    /// Applied ONLY when the title is uniformly upper or lower case, which leaves anything
    /// carrying real casing exactly as written: an acronym ("Fix API Timeout"), a symbol
    /// ("SyncHostTests Failure"), a version ("v2.3 Release Notes").
    private static func normalizeCase(_ name: String) -> String {
        let letters = name.filter(\.isLetter)
        guard !letters.isEmpty else { return name }
        let uniform = !letters.contains(where: \.isLowercase) || !letters.contains(where: \.isUppercase)
        guard uniform else { return name }
        return name.split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }

    /// The first non-empty line of a model reply, stripped of leading list/bullet markers —
    /// the single glanceable line the collapsed summaries want. Shared by the AFM provider and
    /// the delegated (mesh/agent) providers so the marker set can't drift between them.
    public static func firstModelLine(of raw: String) -> String {
        // Defined in NucleicProtocol so the phone's own model-line parsing (the Intelligence
        // rail's purpose classifier) can't drift from the host's.
        ModelOutput.firstLine(of: raw)
    }

    /// Whether a model-produced string is plausibly a title (vs. a refusal/answer/gibberish).
    public static func looksLikeTitle(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else { return false }
        if trimmed.contains("\n") { return false }
        let words = trimmed.split(separator: " ")
        if words.count > 9 { return false }
        // Small models sometimes loop a token ("Login Login Button Button"); a run of
        // two identical adjacent words is the tell-tale, so reject it.
        let lowerWords = words.map { $0.lowercased() }
        if lowerWords.count >= 2 {
            for i in 1..<lowerWords.count where lowerWords[i] == lowerWords[i - 1] { return false }
        }
        let lowered = trimmed.lowercased()
        let badMarkers = [
            "not applicable", "cannot", "can't", "i'm sorry", "sorry", "as an ai",
            "i can", "unable", "n/a", "gpt", "language model", "apple",
            "title:", "request:",
            // Tool-calling scaffolding the seed narrates instead of answering — a last net
            // under `ModelOutput`, since a name is the one place it lands verbatim in the UI.
            "tool call", "tool_call", "tool results", "function call", "function_call",
        ]
        return !badMarkers.contains { lowered.contains($0) }
    }

    /// Whether a first message is too thin to name a session well — a one-liner, or a
    /// bare go-ahead like "continue" / "ok do it" that says nothing about the work. Such
    /// names are re-derived from the agent's actual actions once the first turn runs.
    public static func isWeakFirstMessage(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline })
        if words.count < 4 { return true }
        let lowered = trimmed.lowercased()
        let vagueOpeners = [
            "continue", "go ahead", "do it", "go for it", "keep going", "carry on",
            "ok", "okay", "yes", "yep", "sure", "please proceed", "proceed",
            "fix this", "fix it", "help me", "do the thing",
        ]
        return vagueOpeners.contains { lowered == $0 || lowered.hasPrefix("\($0) ") }
    }
}

/// Builds a glanceable summary string, grounded in the AGENT'S OWN ACTIONS in the
/// latest turn (the tools it ran, files it touched) rather than the prose it wrote —
/// otherwise a summary of e.g. "what's in this repo" reports the repo's contents as
/// if the agent accomplished them.
public enum HeuristicSummary {
    /// Display verb for a sub-agent spawn (`Task`/`Agent`) line. Exposed so the
    /// transcript can recognize the generic line for a block that *leads* with a
    /// sub-agent and replace it with an emphasized headline of the agent's purpose.
    public static let subagentVerb = "Ran a subagent"

    /// One turn's worth of grounded signal: the user's request, the agent's concrete
    /// actions, and the gist of its reply.
    public struct Turn: Sendable {
        public var request: String?
        public var actions: [String]
        public var reply: String?
    }

    /// Extracts the most recent turn (everything since the last user message).
    public static func lastTurn(_ events: [AgentEvent]) -> Turn {
        // Scan BACKWARDS to the last `.userText` and stop there, rather than forwards over the
        // whole transcript. Both find the same index, but this one is O(last turn) instead of
        // O(session): every classification used to re-walk every event the session had ever
        // produced, so the cost grew without bound as a chat went on, and in a debug build each
        // step of that walk pays an unspecialized generic-metadata lookup. This was the single
        // largest main-actor consumer in the test bundle.
        var start = events.startIndex
        var cursor = events.endIndex
        while cursor > events.startIndex {
            events.formIndex(before: &cursor)
            if case .userText = events[cursor].kind {
                start = cursor
                break
            }
        }
        var turn = Turn(request: nil, actions: [], reply: nil)
        var seen = Set<String>()
        // Backends that only stream a message as deltas (ACP: Gemini/Antigravity, Grok) never send
        // the finalized non-partial block Claude and Codex do, so the reply would otherwise stay
        // nil and an Orchestra supervisor would be told "Worker completed without a final reply"
        // while the text sat in the worker's transcript. A run of partial chunks for one message
        // is folded into a reply when something else ends it.
        var streamed: (messageID: String, text: String)?
        func closeStreamedMessage() {
            if let streamed { turn.reply = streamed.text }
            streamed = nil
        }
        for event in events[start...] {
            switch event.kind {
            case .userText(let chunk):
                closeStreamedMessage()
                turn.request = chunk.text
            case .toolCallStarted:
                closeStreamedMessage()
            case .toolCallCompleted(let call):
                closeStreamedMessage()
                if let action = actionDescription(call), seen.insert(action).inserted {
                    turn.actions.append(action)
                }
            case .fileChange(let change):
                closeStreamedMessage()
                let action = "\(change.kind.rawValue) \(change.path)"
                if seen.insert(action).inserted { turn.actions.append(action) }
            case .assistantText(let chunk) where !chunk.isPartial:
                streamed = nil
                turn.reply = chunk.text  // keep the last one
            case .assistantText(let chunk) where chunk.parentToolCallID == nil:
                if let open = streamed, open.messageID == chunk.messageID {
                    streamed = (open.messageID, open.text + chunk.text)
                } else {
                    closeStreamedMessage()
                    streamed = (chunk.messageID, chunk.text)
                }
            default:
                break
            }
        }
        closeStreamedMessage()
        return turn
    }

    /// Language-only inputs for Context Switch's settled-turn watcher. The request remains the
    /// user's authored prompt; the reply is derived solely from final assistant prose, so tool
    /// payload events never enter it, then fenced code is removed and the result is tail-biased to
    /// the place agents normally state what comes next. A question-ending reply is marked so
    /// "Should I also update the UI?" is not mistaken for work the agent has actually drifted into.
    public struct ContextSwitchTurnText: Sendable, Equatable {
        public var request: String
        public var replyProse: String?
        public var replyEndsInQuestion: Bool

        public init(request: String, replyProse: String?, replyEndsInQuestion: Bool) {
            self.request = request
            self.replyProse = replyProse
            self.replyEndsInQuestion = replyEndsInQuestion
        }
    }

    public static func contextSwitchTurnText(
        _ events: [AgentEvent], replyCharacterLimit: Int = 1_200
    ) -> ContextSwitchTurnText? {
        let turn = lastTurn(events)
        guard let request = turn.request?.trimmingCharacters(in: .whitespacesAndNewlines),
              !request.isEmpty
        else { return nil }
        let prose = turn.reply.flatMap {
            contextSwitchReplyProse($0, characterLimit: replyCharacterLimit)
        }
        return ContextSwitchTurnText(
            request: request,
            replyProse: prose,
            replyEndsInQuestion: prose?.hasSuffix("?") == true)
    }

    /// Strip Markdown fenced blocks before purpose classification. This intentionally removes an
    /// unclosed trailing fence too: half-streamed code is code, not evidence that the chat changed
    /// purpose. Outside-fence prose keeps its line structure so sentence boundaries survive.
    public static func contextSwitchReplyProse(
        _ reply: String, characterLimit: Int = 1_200
    ) -> String? {
        guard characterLimit > 0 else { return nil }
        var fence: Character?
        var proseLines: [Substring] = []
        for line in reply.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            let marker: Character? =
                trimmed.hasPrefix("```") ? "`" : (trimmed.hasPrefix("~~~") ? "~" : nil)
            if let active = fence {
                if marker == active { fence = nil }
                continue
            }
            if let marker {
                fence = marker
                continue
            }
            proseLines.append(line)
        }

        let prose = proseLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prose.isEmpty else { return nil }
        guard prose.count > characterLimit else { return prose }

        var tail = prose.suffix(characterLimit)
        // Prefer a whole-word start when the bounded suffix cut through one. If there is no
        // whitespace at all, retain the hard suffix rather than returning an empty signal.
        if let boundary = tail.firstIndex(where: { $0.isWhitespace }) {
            let afterBoundary = tail.index(after: boundary)
            if afterBoundary < tail.endIndex { tail = tail[afterBoundary...] }
        }
        let bounded = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? nil : bounded
    }

    /// Short, action-first description of a completed tool call.
    public static func actionDescription(_ call: ToolCall) -> String? {
        func path(_ key: String) -> String? { call.input[key]?.stringValue }
        switch call.name {
        case "Read": return path("file_path").map { "read \($0)" }
        case "Write": return path("file_path").map { "wrote \($0)" }
        case "Edit", "MultiEdit": return path("file_path").map { "edited \($0)" }
        case "NotebookEdit": return path("notebook_path").map { "edited \($0)" }
        case "Bash": return path("command").map { "ran `\($0.prefix(80))`" }
        case "Grep": return path("pattern").map { "searched for “\(naturalizeSearchPattern($0))”" }
        case "Glob": return path("pattern").map { "listed \(naturalizeGlobPattern($0))" }
        case "WebFetch": return path("url").map { "fetched \($0)" }
        case "WebSearch": return path("query").map { "web-searched “\($0)”" }
        case ToolSearchOutput.toolName:
            return path("query").map { "looked for tools matching “\($0)”" }
        case "Task": return "ran a subagent"
        case MCPApprovalServer.qualifiedHostExecToolName:
            return path("command").map { "ran `\($0.prefix(80))` on the host" }
        default:
            // "ran `swift build` on a macOS VM" — the sandbox tools say where they ran rather
            // than surfacing their `mcp__nucleic__…` wire name into a prose summary.
            if let family = SandboxToolDisplay.family(for: call.name) {
                let verb = family.verb.prefix(1).lowercased() + family.verb.dropFirst()
                guard let item = SandboxToolDisplay.summaryItem(for: call.name, input: call.input)
                else { return verb }
                return "\(verb) `\(item.prefix(80))`"
            }
            return call.name
        }
    }

    /// Buckets a run of events into task-level phrases ("explored the codebase",
    /// "edited 2 files") rather than literal commands, so the summary reads as an
    /// overview instead of a command log.
    public static func coarsePhrases(_ events: ArraySlice<AgentEvent>) -> [String] {
        var edited = Set<String>()
        var reads = 0, searches = 0, web = 0
        for event in events {
            switch event.kind {
            case .toolCallCompleted(let call):
                switch call.name {
                case "Write", "Edit", "MultiEdit", "NotebookEdit":
                    if let path = call.input["file_path"]?.stringValue
                        ?? call.input["notebook_path"]?.stringValue { edited.insert(fileName(path)) }
                case "Read": reads += 1
                case "Grep", "Glob": searches += 1
                case "WebFetch", "WebSearch": web += 1
                default: break
                }
            case .fileChange(let change):
                edited.insert(fileName(change.path))
            default:
                break
            }
        }
        var phrases: [String] = []
        if !edited.isEmpty {
            let names = edited.sorted().prefix(3).joined(separator: ", ")
            let extra = edited.count > 3 ? " +\(edited.count - 3) more" : ""
            phrases.append("edited \(edited.count) file\(edited.count == 1 ? "" : "s") (\(names)\(extra))")
        }
        if reads > 0 || searches > 0 { phrases.append("explored the codebase") }
        if web > 0 { phrases.append("looked things up online") }
        return phrases
    }

    /// A run of same-kind tool calls grouped under one verb ("Read", "Ran", …). The
    /// unit a tool-call block's headline is built from: each family becomes one line —
    /// either the deterministic merge (`line(for:relativeTo:)`) or, when the family is
    /// `aiEligible`, a model-written line in its place.
    public struct ToolFamily: Sendable {
        public let key: String
        public let verb: String
        public let calls: [ToolCall]
        public var isRead: Bool { key == "read" }
        public var isBash: Bool { key == "bash" }
        /// Families whose item is a file path (Read/Write/Edit/MultiEdit/NotebookEdit),
        /// so their line factors out a shared directory rather than listing it per file.
        public var isFileFamily: Bool { key == "read" || key == "write" || key == "edit" }

        /// Whether the model should rewrite this family's line. Read families never are
        /// (they read best as a plain merged list). Bash is summarized by PURPOSE rather
        /// than by merging redundant calls, so even a lone command qualifies — "Ran the
        /// test suite" beats echoing `swift test` — and it's allowed under both scopes.
        /// Every other family only benefits from the model when there's more than one
        /// call to merge, and only the broader "all tool calls" scope opts it in.
        public func aiEligible(scope: ToolSummaryScope) -> Bool {
            if isRead { return false }
            if isBash { return true }
            return calls.count > 1 && scope == .all
        }
    }

    /// The display verb for a tool's family, and the key that buckets calls into it
    /// (Edit/MultiEdit/NotebookEdit all share the "edit" family).
    private static func familyKind(_ name: String) -> (key: String, verb: String) {
        switch name {
        case "Read":              ("read", "Read")
        case "Write":             ("write", "Wrote")
        case "Edit", "MultiEdit": ("edit", "Edited")
        case "NotebookEdit":      ("edit", "Edited")
        case "Bash":              ("bash", "Ran")
        case "Grep":              ("grep", "Searched for")
        case "Glob":              ("glob", "Listed")
        case "WebFetch":          ("webfetch", "Fetched")
        case "WebSearch":         ("websearch", "Searched the web for")
        case ToolSearchOutput.toolName:
                                  ("toolsearch", "Looked for tools matching")
        case "Task", "Agent":     ("task", subagentVerb)
        case MCPApprovalServer.qualifiedHostExecToolName: ("hostexec", "Ran on host")
        // The VM/container tools read as where the work ran ("Ran on a macOS VM") rather than
        // as their `mcp__nucleic__…` wire name.
        default:                  SandboxToolDisplay.family(for: name) ?? (name, name)
        }
    }

    /// Buckets a run of tool calls into families, keeping them in the order each first
    /// appears so the headline reads in run order.
    public static func families(_ calls: [ToolCall]) -> [ToolFamily] {
        var order: [String] = []
        var verbs: [String: String] = [:]
        var grouped: [String: [ToolCall]] = [:]
        for call in calls {
            let kind = familyKind(call.name)
            if grouped[kind.key] == nil { order.append(kind.key); verbs[kind.key] = kind.verb }
            grouped[kind.key, default: []].append(call)
        }
        return order.map { ToolFamily(key: $0, verb: verbs[$0] ?? $0, calls: grouped[$0] ?? []) }
    }

    /// The most informative argument of a call, for a headline item: a working-dir-relative
    /// path for file tools, an ~40-char clip of the command/pattern/query for the rest.
    private static func itemLabel(_ call: ToolCall, relativeTo root: String?) -> String? {
        func arg(_ k: String) -> String? { call.input[k]?.stringValue }
        // Trim any worktree path mentioned in the command/pattern before clipping, so the
        // visible ~40 chars carry signal rather than a long absolute prefix.
        func clip(_ s: String) -> String { String(relativizePaths(s, relativeTo: root).prefix(40)) }
        switch call.name {
        case "Read", "Write", "Edit", "MultiEdit": return arg("file_path").map { displayPath($0, relativeTo: root) }
        case "NotebookEdit":                       return arg("notebook_path").map { displayPath($0, relativeTo: root) }
        case "Bash":                               return arg("command").map(clip)
        case "Grep":                               return arg("pattern").map { naturalizeSearchPattern(relativizePaths($0, relativeTo: root), limit: 40) }
        case "Glob":                               return arg("pattern").map { naturalizeGlobPattern(relativizePaths($0, relativeTo: root), limit: 40) }
        case "WebFetch":                           return arg("url").map(clip)
        case "WebSearch", ToolSearchOutput.toolName: return arg("query").map(clip)
        case MCPApprovalServer.qualifiedHostExecToolName: return arg("command").map(clip)
        // The parsed one-liner — a command, a computer-use step, a container op — following the
        // family's verb, which already says where it ran ("Ran on a macOS VM `swift build`").
        default:                                   return SandboxToolDisplay
                                                       .summaryItem(for: call.name, input: call.input)
                                                       .map { clip($0) }
        }
    }

    /// One family's deterministic line: its verb plus the deduped, order-preserving list
    /// of its calls' labels (clipped to the first four so it stays glanceable). File
    /// families additionally factor out a shared directory; the rest are a plain list.
    public static func line(for family: ToolFamily, relativeTo root: String? = nil) -> String {
        var seen = Set<String>(); var unique: [String] = []
        for call in family.calls {
            guard let label = itemLabel(call, relativeTo: root), !label.isEmpty,
                  seen.insert(label).inserted else { continue }
            unique.append(label)
        }
        guard !unique.isEmpty else { return family.verb }
        let body = family.isFileFamily ? mergeFilePaths(unique) : clipList(unique)
        return "\(family.verb) \(body)"
    }

    /// Whether a model-written summary line for a run of shell commands is really just
    /// those commands parroted back ("Ran swift build, swift test" for `swift build` +
    /// `swift test`) rather than a summary of what the run accomplished. Compared on the
    /// alphanumeric core — with an optional leading verb ("Ran") dropped — so backticks,
    /// commas, and the verb prefix can't hide a verbatim echo. Lets the AFM provider
    /// reject a regurgitation and fall back to the deterministic line instead of showing
    /// the raw command dressed up as an AI summary.
    public static func echoesCommands(_ line: String, commands: [String]) -> Bool {
        func core(_ string: String) -> String {
            var scalars = String.UnicodeScalarView()
            for scalar in string.lowercased().unicodeScalars
            where CharacterSet.alphanumerics.contains(scalar) { scalars.append(scalar) }
            return String(scalars)
        }
        let joined = core(commands.joined(separator: " "))
        guard !joined.isEmpty else { return false }
        if core(line) == joined { return true }
        // Drop a single leading word (the verb, e.g. "Ran") and compare the remainder.
        let afterVerb = line.drop { $0 != " " }.dropFirst()
        return core(String(afterVerb)) == joined
    }

    /// Whether a model-written summary line is grounded in the material it was asked to
    /// condense — i.e. it shares at least one significant content word with the input.
    ///
    /// A small on-device model, when the input doesn't strongly match anything it knows,
    /// regurgitates one of the instruction's *examples* verbatim — the merge of a run of
    /// `ls`/`find` came back as "Built and tested the app" (the first example in the merge
    /// prompt) rather than a summary of those inspections. Such a line shares no content
    /// word with the actual per-command gists, so `mergeBashSummaries` rejects it and falls
    /// back to the deterministic "Ran a, b, c" line. Verbs and stopwords still count as
    /// content, so a genuine "Built and tested the app" stays grounded in gists that mention
    /// building or testing; light suffix-stemming keeps test/tests/tested aligned.
    public static func isGrounded(_ line: String, in inputs: [String]) -> Bool {
        let lineWords = contentWords(line)
        guard !lineWords.isEmpty else { return false }
        let inputWords = inputs.reduce(into: Set<String>()) { $0.formUnion(contentWords($1)) }
        // Nothing to ground against (empty/degenerate input) — don't reject the model.
        guard !inputWords.isEmpty else { return true }
        return !lineWords.isDisjoint(with: inputWords)
    }

    /// The significant words of a summary line: lowercased alphanumeric tokens, light
    /// suffix-stemmed (drop a trailing -ing/-ed/-es/-s so test/tests/tested align), with
    /// connective stopwords removed. Verbs are kept — "built"/"staged" are exactly the
    /// signal that tells a grounded summary apart from a parroted example.
    private static func contentWords(_ string: String) -> Set<String> {
        let stopwords: Set<String> = [
            "the", "and", "for", "with", "into", "from", "its", "was", "were",
            "are", "then", "just", "that", "this", "all", "out", "any",
        ]
        var words = Set<String>()
        for rawToken in string.lowercased().split(whereSeparator: { !CharacterSet.alphanumerics.contains($0.unicodeScalars.first!) }) {
            var token = String(rawToken)
            for suffix in ["ing", "ed", "es", "s"] where token.count > suffix.count + 2 && token.hasSuffix(suffix) {
                token = String(token.dropLast(suffix.count)); break
            }
            guard token.count >= 3, !stopwords.contains(token) else { continue }
            words.insert(token)
        }
        return words
    }

    /// The model-free keyword set for a session's search index: the significant tokens of
    /// its `title` (first, so a title word always makes the cut) followed by those of the
    /// `digest` of what the agent did, lowercased, deduped in first-seen order, and capped.
    /// Splits on non-alphanumerics, drops connective stopwords and very short tokens, and
    /// keeps ordinary tokens verbatim (no stemming — a search matches by substring, so
    /// keeping "authentication" beats a stemmed "authent"). The fallback when Intelligence
    /// is off/unavailable, and the seed the model-backed provider refines.
    public static func keywords(title: String, digest: String, limit: Int = 12) -> [String] {
        let stopwords: Set<String> = [
            "the", "and", "for", "with", "into", "from", "its", "was", "were", "are",
            "then", "just", "that", "this", "all", "out", "any", "you", "your", "has",
            "have", "had", "will", "not", "but", "can", "did", "does", "how", "what",
            "why", "when", "where", "which", "who", "user", "agent", "asked", "ran",
        ]
        func tokens(_ string: String) -> [String] {
            string.lowercased()
                .split(whereSeparator: { !CharacterSet.alphanumerics.contains($0.unicodeScalars.first!) })
                .map(String.init)
        }
        var seen = Set<String>()
        var out: [String] = []
        for token in tokens(title) + tokens(digest) {
            guard token.count >= 3, !stopwords.contains(token), seen.insert(token).inserted
            else { continue }
            out.append(token)
            if out.count >= limit { break }
        }
        return out
    }

    /// Renders a Grep pattern for display: a top-level regex alternation reads as a
    /// natural list ("auth|login|session" → "auth, login, or session") so the headline
    /// isn't a wall of raw pipes. A pattern with a single top-level term is returned
    /// unchanged — only `|` that actually separate alternatives are rewritten.
    ///
    /// `limit` bounds the rendered width: the list is clipped on a *whole-term* boundary
    /// (with a trailing "…") rather than mid-term. Clipping the expanded comma list mid-term
    /// would strand a dangling "," that turns into doubled commas once `clipList` joins
    /// several pattern labels into one headline. A single-term pattern is clipped raw.
    static func naturalizeSearchPattern(_ pattern: String, limit: Int = .max) -> String {
        let parts = topLevelAlternatives(pattern).filter { !$0.isEmpty }
        guard parts.count > 1 else { return String(pattern.prefix(limit)) }
        // Keep whole alternatives until adding the next would exceed the budget.
        var kept: [String] = []
        for part in parts {
            if orList(kept + [part]).count > limit { break }
            kept.append(part)
        }
        if kept.count == parts.count { return orList(parts) }
        guard !kept.isEmpty else { return String(parts[0].prefix(limit)) }
        return kept.joined(separator: ", ") + ", …"
    }

    /// A glob extension token mapped to its human language/format name, so a "Listed
    /// *.swift" headline reads "Listed all Swift files". Extensions absent here fall back
    /// to the bare lowercased token ("proto" → "proto files"), which still reads naturally.
    private static let globExtensionNames: [String: String] = [
        "swift": "Swift",
        "ts": "TypeScript", "tsx": "TypeScript", "mts": "TypeScript", "cts": "TypeScript",
        "js": "JavaScript", "jsx": "JavaScript", "mjs": "JavaScript", "cjs": "JavaScript",
        "py": "Python", "rb": "Ruby", "go": "Go", "rs": "Rust", "php": "PHP",
        "java": "Java", "kt": "Kotlin", "kts": "Kotlin", "cs": "C#",
        "c": "C", "h": "C header", "hpp": "C++ header", "hh": "C++ header",
        "cpp": "C++", "cc": "C++", "cxx": "C++", "m": "Objective-C", "mm": "Objective-C++",
        "sh": "shell", "bash": "shell", "md": "Markdown", "markdown": "Markdown",
        "json": "JSON", "yaml": "YAML", "yml": "YAML", "toml": "TOML", "xml": "XML",
        "html": "HTML", "htm": "HTML", "css": "CSS", "scss": "Sass", "sass": "Sass",
        "sql": "SQL", "proto": "Protocol Buffer",
    ]

    /// Renders a glob pattern as a natural-language noun phrase so a "Listed" headline reads
    /// in plain language: `**/*.swift` → "all Swift files", `*.ts` → "TypeScript files",
    /// `Sources/**/*.py` → "all Python files in Sources", `**/*` → "all files". A recursive
    /// `**` segment reads as "all"; a trailing `*.ext` maps a known extension to its language
    /// name (unknown extensions keep the bare token); a `*.{a,b}` brace list naturalizes each
    /// extension and joins them ("all JavaScript or JSON files").
    ///
    /// Anything that doesn't fit this shape — a non-trivial filename glob like `test_*.py`, a
    /// glob other than `**` in the directory prefix, or no parseable `*` — returns the pattern
    /// clipped raw, so the caller still shows something faithful rather than a wrong guess.
    /// `limit` bounds the rendered width.
    static func naturalizeGlobPattern(_ pattern: String, limit: Int = .max) -> String {
        func raw() -> String { String(pattern.prefix(limit)) }
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return raw() }

        // Split into the directory prefix and the final segment (the filename glob).
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let file = segments.last else { return raw() }

        // The directory prefix may only contain plain names and `**` (recursion). Any other
        // glob there ("src-*/") is too complex to phrase cleanly, so fall back to raw.
        var recursive = false
        var plainDirs: [String] = []
        for seg in segments.dropLast() {
            if seg == "**" { recursive = true; continue }
            if seg.isEmpty { continue }
            if seg.contains(where: { "*?{[".contains($0) }) { return raw() }
            plainDirs.append(seg)
        }

        // A bare trailing `**` recurses over everything; otherwise parse the filename glob.
        let noun: String
        if file == "**" {
            recursive = true
            noun = "files"
        } else if let parsed = globFileNoun(file) {
            noun = parsed
        } else {
            return raw()
        }

        let prefix = recursive ? "all " : ""
        let suffix = plainDirs.isEmpty ? "" : " in \(plainDirs.joined(separator: "/"))"
        return String("\(prefix)\(noun)\(suffix)".prefix(limit))
    }

    /// The noun phrase for a glob's final segment: `*` → "files", `*.swift` → "Swift files",
    /// `*.{ts,tsx}` → "TypeScript files". Returns nil for any other shape (a literal name, a
    /// compound glob like `test_*.py`, a dotted `*.d.ts`) so the caller falls back to the raw
    /// pattern rather than mis-describing it.
    private static func globFileNoun(_ file: String) -> String? {
        if file == "*" { return "files" }
        guard file.hasPrefix("*.") else { return nil }
        let extPart = String(file.dropFirst(2))

        // Either a single extension token or a `{a,b,c}` brace list of them.
        let tokens: [String]
        if extPart.hasPrefix("{") && extPart.hasSuffix("}") {
            tokens = extPart.dropFirst().dropLast().split(separator: ",").map(String.init)
        } else {
            tokens = [extPart]
        }
        // Every token must be a plain alphanumeric extension — anything else (a nested glob,
        // the second dot in `*.d.ts`) isn't a clean "<lang> files" phrase.
        guard !tokens.isEmpty,
              tokens.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } })
        else { return nil }

        var names: [String] = []
        for token in tokens {
            let name = globExtensionNames[token.lowercased()] ?? token.lowercased()
            if !names.contains(name) { names.append(name) }
        }
        return "\(orList(names)) files"
    }

    /// Splits a regex pattern on its *top-level* `|` alternations only. Pipes that aren't
    /// separators are kept inside their segment: escaped (`\|`), inside a group (`(a|b)`),
    /// or inside a character class (`[a|b]`). A pattern with no top-level `|` comes back as
    /// a single element — this is what keeps a naive `split("|")` from mangling `(foo|bar)`.
    static func topLevelAlternatives(_ pattern: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var depth = 0          // unescaped `(` nesting outside a character class
        var inClass = false    // inside an unescaped `[ … ]`
        var escaped = false    // previous char was a backslash
        for ch in pattern {
            if escaped {
                current.append(ch); escaped = false; continue
            }
            switch ch {
            case "\\":
                current.append(ch); escaped = true
            case "[" where !inClass:
                inClass = true; current.append(ch)
            case "]" where inClass:
                inClass = false; current.append(ch)
            case "(" where !inClass:
                depth += 1; current.append(ch)
            case ")" where !inClass && depth > 0:
                depth -= 1; current.append(ch)
            case "|" where !inClass && depth == 0:
                segments.append(current); current = ""
            default:
                current.append(ch)
            }
        }
        segments.append(current)
        return segments
    }

    /// An Oxford-comma "or" list: "a", "a or b", "a, b, or c".
    static func orList(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) or \(items[1])"
        default: return "\(items.dropLast().joined(separator: ", ")), or \(items.last!)"
        }
    }

    /// A plain "a, b, c +N more" list, capped at four items. A trailing period is trimmed
    /// from each item so the inter-item commas don't inherit stray "a., b." dots — the one
    /// terminating period is added once, at the end of the whole line, by `terminated`.
    private static func clipList(_ items: [String]) -> String {
        let more = items.count > 4 ? " +\(items.count - 4) more" : ""
        let trimmed = items.prefix(4).map(stripTrailingPeriod)
        return trimmed.joined(separator: ", ") + more
    }

    /// Drops trailing period(s) from one list item. Only `.` is stripped — a meaningful
    /// `?`, `!`, or ellipsis on an item is left intact.
    private static func stripTrailingPeriod(_ item: String) -> String {
        var out = item
        while out.hasSuffix(".") { out.removeLast() }
        return out
    }

    /// The deterministic merge of a Bash block's per-command gists into one "Ran a, b, c"
    /// line — deduped (order-preserving) and capped at four with "+N more". The model-free
    /// reduce step (`mergeBashSummaries`), and the live placeholder before the model's
    /// condensed line lands.
    public static func joinBashSummaries(_ summaries: [String]) -> String {
        var seen = Set<String>(); var unique: [String] = []
        for summary in summaries {
            let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            unique.append(trimmed)
        }
        guard !unique.isEmpty else { return "Ran" }
        return "Ran " + clipList(unique)
    }

    /// Ensures a glanceable summary line reads as a finished sentence: appends a period
    /// unless the line already closes with terminal punctuation (`.`, `!`, `?`, or an
    /// ellipsis). Applied at display time so the deterministic merge and a model-written
    /// line — which may already punctuate — both end in a period without doubling one.
    public static func terminated(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return trimmed }
        return ".!?…".contains(last) ? trimmed : trimmed + "."
    }

    /// Splits a deterministic file-family summary line into its leading verb and the
    /// file-path body that follows ("Read a, b from src/" → ("Read", "a, b from src/"),
    /// "Read, Edited src/x.swift" → ("Read, Edited", "src/x.swift")), so the transcript
    /// can render the path portion in the same monospaced style the per-call rows use.
    /// Returns nil for lines that don't lead with a file verb — Ran/Searched/Fetched and
    /// any model-rewritten prose, whose body isn't a path to set apart.
    public static func filePathBody(of line: String) -> (verb: String, path: String)? {
        // Longest prefixes first so the "Read, Edited"/"Read, Wrote" folds win over "Read".
        for verb in ["Read, Edited", "Read, Wrote", "Read", "Wrote", "Edited"]
        where line.hasPrefix(verb + " ") {
            let path = String(line.dropFirst(verb.count + 1))
            return path.isEmpty ? nil : (verb, path)
        }
        return nil
    }

    /// Renders a run of relative file paths, factoring out a shared directory: a run of
    /// consecutive paths in the same directory collapses to "a, b, c from dir/" (directory
    /// shown once); a lone path in its own directory stays inline ("dir/a"); files at the
    /// worktree root list bare. Distinct path groups are separated by "; " so a trailing
    /// "from dir/" can't blur into the next group ("a, b from dir/; c, d from dir2/").
    /// Capped at four files, with "+N more" for the rest.
    private static func mergeFilePaths(_ paths: [String]) -> String {
        let shown = Array(paths.prefix(4))
        let more = paths.count > 4 ? " +\(paths.count - 4) more" : ""
        var groups: [(dir: String, files: [String])] = []
        for path in shown {
            let dir = (path as NSString).deletingLastPathComponent
            let file = (path as NSString).lastPathComponent
            if let last = groups.indices.last, groups[last].dir == dir {
                groups[last].files.append(file)
            } else {
                groups.append((dir, [file]))
            }
        }
        let parts = groups.map { group -> String in
            if group.dir.isEmpty { return group.files.joined(separator: ", ") }
            if group.files.count == 1 { return "\(group.dir)/\(group.files[0])" }
            return "\(group.files.joined(separator: ", ")) from \(group.dir)/"
        }
        return parts.joined(separator: "; ") + more
    }

    /// Merges a run of consecutive tool calls into a few glanceable action lines,
    /// collapsing redundant calls of the same kind into one ("Read x, y, z"). This is
    /// both the model-free fallback and the live placeholder a tool-call block shows
    /// before its AFM summary lands. `root`, when given, renders file paths relative to
    /// the project's working directory.
    ///
    /// A `Read` immediately followed by an edit of the *same* file is the one cross-tool
    /// fold: the read-then-edit pair reads as a single "Read, Edited <path>" line rather
    /// than a separate Read line and Edited line. Any other call — or a different path —
    /// between them breaks the pair; everything left over still buckets by family.
    public static func toolGroupLines(_ calls: [ToolCall], relativeTo root: String? = nil) -> [String] {
        var lines: [String] = []
        var pending: [ToolCall] = []  // unpaired calls awaiting family bucketing
        func flushPending() {
            guard !pending.isEmpty else { return }
            lines.append(contentsOf: families(pending).map { line(for: $0, relativeTo: root) })
            pending.removeAll(keepingCapacity: true)
        }
        var i = 0
        while i < calls.count {
            if i + 1 < calls.count, let merged = readEditPair(calls[i], calls[i + 1], relativeTo: root) {
                flushPending()
                lines.append(merged)
                i += 2
            } else {
                pending.append(calls[i])
                i += 1
            }
        }
        flushPending()
        return lines
    }

    /// One combined line for a `Read` of a file immediately followed by an edit of the
    /// *same* file (`Edit`/`MultiEdit`/`Write`/`NotebookEdit`) — "Read, Edited <path>"
    /// (or "Read, Wrote <path>" for `Write`). Returns nil unless `read` is a `Read` and
    /// `edit` modifies the identical path.
    private static func readEditPair(_ read: ToolCall, _ edit: ToolCall, relativeTo root: String?) -> String? {
        guard read.name == "Read", let readPath = read.input["file_path"]?.stringValue else { return nil }
        let verb: String
        switch edit.name {
        case "Edit", "MultiEdit", "NotebookEdit": verb = "Edited"
        case "Write": verb = "Wrote"
        default: return nil
        }
        let editPath = edit.input["file_path"]?.stringValue ?? edit.input["notebook_path"]?.stringValue
        guard let editPath, editPath == readPath else { return nil }
        return "Read, \(verb) \(displayPath(editPath, relativeTo: root))"
    }

    /// A file path trimmed to where it sits inside the project: the working-directory
    /// prefix removed ("/Users/me/proj/src/x.swift" → "src/x.swift"). Paths outside the
    /// worktree (or when no root is known) fall back to the bare filename.
    public static func displayPath(_ path: String, relativeTo root: String?) -> String {
        if let root, !root.isEmpty {
            for prefix in [root, GitWorktreeManager.canonical(root)] where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                let trimmed = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
                return trimmed.isEmpty ? fileName(path) : trimmed
            }
        }
        return fileName(path)
    }

    /// Trims the project working-directory prefix from every path embedded in a free-text
    /// string — a shell command, a search pattern — so "swift build /Users/me/proj/x.swift"
    /// reads "swift build x.swift". A no-op when no root is known or no path matches.
    public static func relativizePaths(_ text: String, relativeTo root: String?) -> String {
        guard let root, !root.isEmpty else { return text }
        var out = text
        for prefix in Set([root, GitWorktreeManager.canonical(root)]) {
            out = out.replacingOccurrences(of: prefix + "/", with: "")
        }
        return out
    }

    /// Abbreviates an absolute filesystem *directory* path for display in a tool card, anchoring
    /// it at the nearest meaningful directory so it reads with context yet sheds the noisy base
    /// above it — the rule behind every "cd /Users/me/…" a host card would otherwise print in full:
    ///  - a path inside a **worktree** (a sibling under the same base as `worktree`, the session's
    ///    own worktree root) trims to "&lt;worktree name&gt;/&lt;rest&gt;", so
    ///    "/Users/me/proj/.nucleic/worktrees/amber-koala/Sources" → "amber-koala/Sources": the
    ///    per-session worktree name is the anchor and the ".nucleic/worktrees/" plumbing is dropped;
    ///  - otherwise a path inside the **project** (`project`, the repo root) trims to
    ///    "&lt;project dir&gt;/&lt;rest&gt;", so "/Users/me/projects/proj1/subdir" → "proj1/subdir";
    ///  - otherwise a path under the user's home shortens to "~/&lt;rest&gt;";
    ///  - anything else (a path outside all of these, or one that's already relative) is unchanged.
    ///
    /// `worktree`/`project` are the same roots the tool rows already carry (the session's
    /// `worktreePath` and the project's `rootPath`); either may be nil, and a rule is skipped when
    /// its anchor is missing. The worktree rule is checked first so a worktree path anchors at its
    /// short name rather than the ".nucleic/worktrees/…" form the project rule would produce.
    public static func abbreviatePath(_ path: String, worktree: String?, project: String?) -> String {
        guard path.hasPrefix("/") else { return path }

        // A worktree lives at "<base>/<name>"; anchoring at that parent base catches the session's
        // own worktree *and* any sibling one, keeping "<name>/<rest>" while shedding the shared
        // ".nucleic/worktrees/" prefix above it.
        if let worktree, !worktree.isEmpty {
            for root in canonicalVariants(worktree) {
                if let rel = pathComponent(path, under: (root as NSString).deletingLastPathComponent) {
                    return rel
                }
            }
        }

        // A path inside the repo keeps the project's own folder name as its anchor.
        if let project, !project.isEmpty {
            for root in canonicalVariants(project) {
                if let rel = pathComponent(path, under: (root as NSString).deletingLastPathComponent) {
                    return rel
                }
            }
        }

        // Anything else under the user's home shortens to "~". The home prefix is derived from an
        // anchor (so it matches the *host* home the paths use, even when the app is itself sandboxed
        // under a different home) rather than the process's own `NSHomeDirectory()`.
        if let home = homePrefix(worktree ?? project), let rel = pathComponent(path, under: home) {
            return "~/" + rel
        }
        return path
    }

    /// The portion of `path` strictly inside directory `base` ("/base/a/b" under "/base" → "a/b"),
    /// or nil when `path` isn't within `base`. `base` must be an absolute directory; the root "/"
    /// and an empty base are rejected so they can't swallow every path into a bare component.
    private static func pathComponent(_ path: String, under base: String) -> String? {
        guard base.hasPrefix("/"), base != "/", !base.isEmpty else { return nil }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let rel = String(path.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    /// A path paired with its symlink-resolved form, deduped — so a prefix match holds whether the
    /// stored path is the symlinked or the real one (a worktree is reachable both ways).
    private static func canonicalVariants(_ path: String) -> [String] {
        let canonical = GitWorktreeManager.canonical(path)
        return canonical == path ? [path] : [path, canonical]
    }

    /// The user's home as "/Users/&lt;name&gt;" (or "/home/&lt;name&gt;"), read from `anchor`'s first two
    /// components rather than the process's `NSHomeDirectory()` — the displayed paths are *host*
    /// paths, and this app may itself run sandboxed under a different home. Nil when `anchor` (or
    /// nil) doesn't look like a per-user home path.
    private static func homePrefix(_ anchor: String?) -> String? {
        guard let anchor else { return nil }
        let comps = anchor.split(separator: "/", omittingEmptySubsequences: true)
        guard comps.count >= 2, comps[0] == "Users" || comps[0] == "home" else { return nil }
        return "/\(comps[0])/\(comps[1])"
    }

    /// The index of the last user message (start of the most recent turn).
    private static func lastTurnStart(_ events: [AgentEvent]) -> Int {
        var start = events.startIndex
        for index in events.indices { if case .userText = events[index].kind { start = index } }
        return start
    }

    private static func fileName(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Model-free fold of one newly-landed turn's `digest` into the running nvrsion trunk summary
    /// (NVRSION §6). Keeps a short, deduped, "; "-joined list of clauses — one per contributing
    /// turn — capped so the promotion commit message stays glanceable. The on-device provider
    /// replaces this with a rewritten summary; this is the fallback and the seed it refines.
    public static func foldTrunkSummary(previous: String, digest: String) -> String {
        // Parse the prior summary back into its named clauses plus any "+N more" overflow count, so
        // the count survives folds rather than resetting each time the tail is dropped.
        var kept: [String] = []
        var overflow = 0
        for raw in previous.split(separator: ";") {
            let part = raw.trimmingCharacters(in: .whitespaces)
            if part.isEmpty { continue }
            if part.hasPrefix("+"), part.hasSuffix("more"),
               let n = Int(part.dropFirst().split(separator: " ").first ?? "") {
                overflow += n
            } else {
                kept.append(part)
            }
        }
        let clause = trunkClause(digest)
        if !clause.isEmpty, !kept.contains(where: { $0.caseInsensitiveCompare(clause) == .orderedSame }) {
            // Keep up to six named clauses inline; anything beyond folds into the overflow count.
            if kept.count < 6 { kept.append(clause) } else { overflow += 1 }
        }
        let extra = overflow + max(0, kept.count - 6)
        let more = extra > 0 ? "; +\(extra) more" : ""
        return kept.prefix(6).joined(separator: "; ") + more
    }

    /// The short clause a model-free fold derives from a turn `digest` (see `nvrsionTurnDigest`):
    /// its "Goal:" line (else "Chat:" line, else the first non-empty line), clipped to a handful of
    /// words with surrounding punctuation removed.
    private static func trunkClause(_ digest: String) -> String {
        let lines = digest.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func value(_ prefix: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
                .flatMap { $0.isEmpty ? nil : $0 }
        }
        let base = value("goal:") ?? value("chat:") ?? lines.first(where: { !$0.isEmpty }) ?? ""
        let words = base.split(separator: " ").prefix(10).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,:;\"'`"))
    }

    /// A glanceable, model-free gist of a cluster of captured ideas: their count and
    /// the first few clipped to a clause each. The fallback for the to-do groups.
    public static func todoGist(_ items: [String]) -> String {
        let cleaned = items
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count == 1 { return clause(cleaned[0]) }
        let heads = cleaned.prefix(3).map(clause)
        let more = cleaned.count > 3 ? "; +\(cleaned.count - 3) more" : ""
        return "\(cleaned.count) ideas: " + heads.joined(separator: "; ") + more
    }

    /// A single-line clip of one idea (first line, first ~12 words, no trailing
    /// punctuation) — the model-free fallback for a per-item to-do summary. Short
    /// ideas come back unchanged; the caller treats "equals the original" as "no
    /// distinct summary".
    public static func todoLine(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let words = firstLine.split(separator: " ").prefix(12).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,:;\"'`"))
    }

    /// First ~8 words of an idea, lower-cased lead, no trailing punctuation.
    private static func clause(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let words = firstLine.split(separator: " ").prefix(8).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " .?!,:;\"'`"))
    }

    private static func capitalizingFirst(_ string: String) -> String {
        guard let first = string.first else { return string }
        return first.uppercased() + string.dropFirst()
    }

    /// A short suggested next step based purely on the session's current state.
    private static func suggestedNext(_ session: Session) -> String? {
        switch session.status {
        case .awaitingApproval: return "Approve or deny the pending action"
        case .awaitingInput, .finished: return "Send your next instruction"
        case .queued, .running, .provisioning: return "Wait for the current run to finish"
        case .interrupted: return "Resume or send a new message"
        case .error: return "Review the error and retry"
        case .idle: return nil
        }
    }

    /// A glanceable, sectioned (Markdown) heuristic summary: what's been done over
    /// the whole session, what the last run completed, and a suggested next step.
    public static func text(session: Session, events: [AgentEvent]) -> String {
        let userTurns = events.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        if userTurns == 0 {
            return "**New chat** — send a message to get started."
        }

        var lines: [String] = []
        // The whole-session "Done" overview only adds value once there's more than
        // one turn; on the first message it just duplicates "Just now", so skip it.
        let sessionPhrases = coarsePhrases(events[...])
        if userTurns > 1 && !sessionPhrases.isEmpty {
            lines.append("**Done:**")
            for phrase in sessionPhrases.prefix(4) { lines.append("- \(capitalizingFirst(phrase))") }
        }

        let lastPhrases = coarsePhrases(events[lastTurnStart(events)...])
        lines.append("**Just now:**")
        if lastPhrases.isEmpty {
            lines.append("- Replied to your message")
        } else {
            for phrase in lastPhrases.prefix(3) { lines.append("- \(capitalizingFirst(phrase))") }
        }
        if let diff = session.diffStat, diff.filesChanged > 0 {
            lines.append("- \(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") changed (+\(diff.added) −\(diff.removed))")
        }

        if let next = suggestedNext(session) {
            lines.append("**Next:**")
            lines.append("- \(next)")
        }
        return lines.joined(separator: "\n")
    }

    /// Collapses a sectioned status summary into a flat recap of accomplishments, for a
    /// finished session: merges the "Done" and "Just now" bullets (deduped), drops the
    /// forward-looking "Next" section, and strips the section headings (the card's own
    /// "Done" header replaces them). Deterministic — it never trusts the model to have
    /// produced the exact shape, so a stale cached summary reformats correctly too.
    public static func completedRecap(_ markdown: String) -> String {
        var kept: [String] = []
        var inNext = false
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            // A bold section heading (**Done:**, **Just now:**, **Next:**) — drop it,
            // and skip the bullets under a "Next" heading until the next heading.
            if line.hasPrefix("**"), !line.hasPrefix("- ") {
                inNext = line.lowercased().contains("next")
                continue
            }
            if inNext { continue }
            if !kept.contains(line) { kept.append(line) }  // merge Done + Just now, deduped
        }
        let recap = kept.joined(separator: "\n")
        return recap.isEmpty ? markdown : recap
    }

    /// A model-facing digest of the latest turn that foregrounds the agent's own
    /// actions, so the model summarizes what the agent DID, not what it talked about.
    public static func lastTurnDigest(_ events: [AgentEvent]) -> String {
        let turn = lastTurn(events)
        var lines: [String] = []
        if let request = turn.request {
            lines.append("The user asked: \(request.replacingOccurrences(of: "\n", with: " ").prefix(300))")
        }
        if turn.actions.isEmpty {
            lines.append("The agent took no tool actions this turn (text-only reply).")
        } else {
            lines.append("The agent's actions this turn (tools it ran / files it changed):")
            for action in turn.actions.prefix(20) { lines.append("- \(action)") }
        }
        if let reply = turn.reply {
            lines.append("The agent's reply (for context only, do not summarize its contents as work done): \(reply.replacingOccurrences(of: "\n", with: " ").prefix(400))")
        }
        return lines.joined(separator: "\n")
    }

    /// A model-facing digest spanning the WHOLE session (for the "Done" overview)
    /// plus the most recent run (for "Just now"). Phrased at a task level so the
    /// model writes an overview, not a command log.
    public static func sessionDigest(_ events: [AgentEvent]) -> String {
        var lines: [String] = []

        let requests = events.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text } else { return nil }
        }
        if !requests.isEmpty {
            lines.append("The user's requests so far (each is a task to account for):")
            for request in requests.prefix(12) {
                lines.append("- \(request.replacingOccurrences(of: "\n", with: " ").prefix(160))")
            }
        }

        let overall = coarsePhrases(events[...])
        if !overall.isEmpty {
            lines.append("Across the whole session the agent has: \(overall.joined(separator: "; ")).")
        }

        lines.append("")
        let start = lastTurnStart(events)
        let turn = lastTurn(events)
        if let request = turn.request {
            lines.append("Most recent request: \(request.replacingOccurrences(of: "\n", with: " ").prefix(200))")
        }
        let recent = coarsePhrases(events[start...])
        if recent.isEmpty {
            lines.append("In the most recent run the agent only replied (no tool actions).")
        } else {
            lines.append("In the most recent run the agent: \(recent.joined(separator: "; ")).")
        }
        if let reply = turn.reply {
            lines.append("Agent's latest reply (context only — describe what it DID, not the topic it discussed): \(reply.replacingOccurrences(of: "\n", with: " ").prefix(400))")
        }
        return lines.joined(separator: "\n")
    }
}
