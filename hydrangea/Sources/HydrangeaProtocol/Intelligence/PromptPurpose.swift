import Foundation

// The Intelligence rail's shared vocabulary: the level ladder, what a prompt is *for*, and the
// deterministic classifier that answers without a model. Lives in NucleicProtocol because BOTH
// surfaces need it — the Mac host (NucleicCore's `IntelligenceRouter`, which owns the routing
// matrix) and the iOS remote (which links only this package and renders its own rail, previewing
// a route from the host-projected `WireIntelligenceCatalog`). NucleicCore re-exports every type
// here under its old name, so host call sites are unchanged.

/// The Intelligence slider's discrete stops. Level is *ambition/budget* — how much
/// capability (and therefore cost) a prompt deserves — not an API effort: the router
/// (`IntelligenceRouter`) combines a level with the prompt's classified purpose to pick a
/// concrete (model, effort) pair, so the same level can mean "Sonnet at low" for a typo fix
/// and "Sol at high" for a backend feature. Five stops so the ladder reads like the familiar
/// effort range without being it.
public enum IntelligenceLevel: Int, CaseIterable, Codable, Sendable, Comparable, Identifiable {
    case quick = 1
    case light = 2
    case balanced = 3
    case deep = 4
    case max = 5

    public var id: Int { rawValue }

    /// The stop's short display name (slider caption, Settings picker, session info).
    public var displayName: String {
        switch self {
        case .quick: return "Quick"
        case .light: return "Light"
        case .balanced: return "Balanced"
        case .deep: return "Deep"
        case .max: return "Max"
        }
    }

    /// Position along the slider, 0 (Quick) … 1 (Max) — drives the intensity visuals
    /// (fill length, shimmer speed, glow) so they scale continuously with the level.
    public var fraction: Double { Double(rawValue - 1) / Double(IntelligenceLevel.allCases.count - 1) }

    /// The stop new chats start on: mid-tier work on a mid-tier model. Matches the
    /// `general` routing row's center cell, so an untouched slider is never a surprise bill.
    public static let fallback = IntelligenceLevel.balanced

    /// The effort-ladder token an agent names this stop by. A level is *not* an API effort
    /// (see the type comment) — but the two ladders have the same five rungs and mean the same
    /// thing to a model asked "how much should this subtask get", so an Orchestra supervisor
    /// states a delegated task's ambition in the effort vocabulary every provider already
    /// speaks and Nucleic reads it back as a level. That indirection is deliberate: the
    /// supervisor says how much the work deserves, the router alone says which model that buys.
    /// `IntelligenceLevelEffortTokenTests` pins these to `EffortLadder.efforts`.
    public var effortToken: String {
        switch self {
        case .quick: return "low"
        case .light: return "medium"
        case .balanced: return "high"
        case .deep: return "xhigh"
        case .max: return "max"
        }
    }

    /// Parse an agent-supplied effort token back into a level (forgiving about case and
    /// surrounding whitespace). Nil for anything off-ladder, so callers fall back explicitly
    /// rather than silently landing on a stop the agent didn't ask for.
    public static func fromEffortToken(_ raw: String) -> IntelligenceLevel? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allCases.first { $0.effortToken == token }
    }

    public static func < (lhs: IntelligenceLevel, rhs: IntelligenceLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// What a prompt is *for* — the routing key the purpose classifier produces. The eight
/// `classifiable` cases are the bundled Core ML model's trained labels; `modelLabels` adds the
/// two purposes split out in December 2026 (`analysis`, `mathScience`), which the keyword layer
/// and the language-model layers can name but the Core ML model cannot. The remaining two are
/// reachable only from the deterministic heuristic, at opposite ends of the ladder. `general` is the conservative fallback bucket
/// whose routing row is deliberately mid-tier, so a failed classification can never mean
/// "Fable at max" or "Haiku on a hard task". `adversarialReview` is the opposite case: an
/// explicit, unambiguous framing whose row is deliberately top-tier at every stop.
public enum PromptPurpose: String, CaseIterable, Codable, Sendable {
    /// Architecture, design docs, migration strategy, multi-step project planning.
    case planning
    /// Server/API/data/algorithm/system implementation work.
    case backendImpl
    /// UI, views, styling, components, layout, animation work.
    case frontendImpl
    /// Typo, one-liner, config tweak, small contained bugfix.
    case quickFix
    /// Restructuring without behavior change (rename, extract, reorganize).
    case refactor
    /// Diagnosing a failure: crash, stack trace, regression, "why does this break".
    case debugging
    /// Reviewing/explaining/answering questions about existing code.
    case review
    /// A review asked to *attack*: adversarial review, red-teaming, poking holes, refuting a
    /// design. Split out from `review` because the work is different in kind — the failure
    /// mode is a weaker model confidently reporting "looks fine", which no amount of effort
    /// on that model recovers — so its routing row is the strongest analytical lane at every
    /// stop. Heuristic-only, like `general` (see type comment).
    case adversarialReview
    /// Docs, commit messages, extraction, formatting — prose over code.
    case writing
    /// Fallback only — not a classifier label (see type comment).
    case general
    /// Working *with data and documents* to reach findings: a CSV or spreadsheet, metrics,
    /// survey or log data treated as data, financial or business reports, charts. Split out of
    /// `review` (which reads code) and `writing` (which produces prose) in December 2026 because
    /// the independent evidence ranks models differently here (AutomationBench-AA, GDP.pdf,
    /// AA-Omniscience; see docs/research/GEMINI4_ROUTING_2026-12.md). Not a trained label of the
    /// bundled Core ML model (see `classifiable`); the keyword layer and the LLM layers name it.
    case analysis
    /// Math and science reasoning: proofs and derivations, numerical methods, statistics theory,
    /// physics or chemistry problems, scientific computing. Split out of `planning` and `backendImpl`
    /// in December 2026 because independent science evals (HLE-Diamond, Terminal-Bench-Science,
    /// CritPt) rank models differently from the agentic-coding rows. Same reachability as
    /// `analysis`.
    case mathScience

    /// The labels the bundled Core ML purpose classifier was trained on, in its logit order.
    /// `PurposeMLClassifier` refuses to load unless its calibration labels equal this list
    /// exactly, so a new purpose must NOT be added here until the model is retrained with it;
    /// add it to `modelLabels` instead. (`general` is excluded because it exists so "no idea"
    /// routes conservatively, not so a model can shrug; `adversarialReview` because it is an
    /// explicit framing the keyword layer reads directly, and a false positive spends the top
    /// tier.)
    public static let classifiable: [PromptPurpose] = [
        .planning, .backendImpl, .frontendImpl, .quickFix,
        .refactor, .debugging, .review, .writing,
    ]

    /// The labels the language-model layers (Apple Intelligence, the delegated and cloud
    /// classifiers, an Orchestra supervisor) may answer with: the trained labels plus the purposes
    /// added since, which those layers can name from their descriptions alone.
    public static let modelLabels: [PromptPurpose] = classifiable + [.analysis, .mathScience]

    /// The purposes that name the work definitely enough to *act* on — a route worth offering,
    /// a switch worth proposing. That is a different question from `modelLabels`, which is the
    /// model layers' menu: `general` is off this list because it means "we couldn't tell", while
    /// `adversarialReview` is on it because the user said so in as many words.
    public static let actionable: [PromptPurpose] = modelLabels + [.adversarialReview]

    /// Human-readable noun phrase for the resolved-chip tooltip and session info.
    public var displayName: String {
        switch self {
        case .planning: return "Planning"
        case .backendImpl: return "Backend implementation"
        case .frontendImpl: return "Frontend implementation"
        case .quickFix: return "Quick fix"
        case .refactor: return "Refactor"
        case .debugging: return "Debugging"
        case .review: return "Review / explain"
        case .adversarialReview: return "Adversarial review"
        case .writing: return "Writing / docs"
        case .general: return "General"
        case .analysis: return "Data analysis"
        case .mathScience: return "Math & science"
        }
    }

    /// The single-word uppercase token the model layers emit (`PLANNING`, `BACKEND`, …) —
    /// shared by the AFM guided-generation guide and the delegated `claude -p` template so
    /// the two prompt twins can't drift (see `IntelligenceDelegate`).
    public var classifierToken: String {
        switch self {
        case .planning: return "PLANNING"
        case .backendImpl: return "BACKEND"
        case .frontendImpl: return "FRONTEND"
        case .quickFix: return "QUICKFIX"
        case .refactor: return "REFACTOR"
        case .debugging: return "DEBUGGING"
        case .review: return "REVIEW"
        // Not in `classifiable`, so `fromClassifierToken` never returns it — the token exists
        // only so a routing note can name the purpose in the same vocabulary as its siblings.
        case .adversarialReview: return "ADVERSARIAL"
        case .writing: return "WRITING"
        case .general: return "GENERAL"
        case .analysis: return "ANALYSIS"
        case .mathScience: return "MATHSCIENCE"
        }
    }

    /// Parse a model layer's token back into a purpose (forgiving about case/whitespace).
    /// `GENERAL`/unknown → nil, so callers fall back explicitly rather than silently.
    public static func fromClassifierToken(_ raw: String) -> PromptPurpose? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return modelLabels.first { $0.classifierToken == token }
    }
}

/// One classification outcome: the label, how sure the classifying layer was, which layer
/// produced it, and a short human-readable reason (surfaced in the resolved chip's tooltip
/// and the session's routing note).
public struct PurposeVerdict: Sendable, Equatable {
    public enum Confidence: String, Sendable, Comparable {
        case low, medium, high
        private var rank: Int { self == .low ? 0 : self == .medium ? 1 : 2 }
        public static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rank < rhs.rank }
    }

    /// Which layer answered — recorded so the routing note can say "keyword match" vs
    /// "on-device model" vs "haiku", and so tests can assert the layering.
    public enum Source: String, Sendable {
        /// Deterministic keyword/shape analysis (`HeuristicPurposeClassifier`).
        case heuristic
        /// The bundled, task-specific Core ML purpose classifier.
        case custom
        /// A trusted product entry point whose intent is explicit, bypassing classification.
        case explicit
        /// Apple Foundation Models guided generation.
        case afm
        /// One-shot agent CLI escalation (`claude -p` on a small SKU).
        case agent
        /// The opt-in cloud lane — a small cloud SKU (`gpt-6-luna`/`claude-haiku-5-5`) asked
        /// directly, standing in for the local layers the user chose to route around.
        case cloud
        /// Every layer failed or declined — the conservative `general` bucket.
        case fallback
    }

    public var purpose: PromptPurpose
    public var confidence: Confidence
    public var source: Source
    public var reason: String

    public init(purpose: PromptPurpose, confidence: Confidence, source: Source, reason: String) {
        self.purpose = purpose
        self.confidence = confidence
        self.source = source
        self.reason = reason
    }

    /// The verdict when nothing could classify the prompt: `general` routes mid-tier.
    public static let general = PurposeVerdict(
        purpose: .general, confidence: .low, source: .fallback,
        reason: "No clear purpose signal — using the balanced general lane")

    /// Parse a model layer's strict `LABEL|CONFIDENCE|reason` line (the delegated template's
    /// output contract — see `IntelligenceDelegate`). Nil when the label is off-menu or the
    /// line is garbled, so callers fall back to the heuristic verdict rather than guessing.
    public static func fromModelLine(_ raw: String, source: Source) -> PurposeVerdict? {
        let line = ModelOutput.firstLine(of: raw)
        guard !line.isEmpty else { return nil }
        let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let purpose = PromptPurpose.fromClassifierToken(parts[0]) else { return nil }
        let confidence = parts.count > 1
            ? (Confidence(rawValue: parts[1].lowercased()) ?? .low) : .low
        return PurposeVerdict(
            purpose: purpose, confidence: confidence, source: source,
            reason: parts.count > 2 ? parts[2] : "")
    }
}

/// Decides — without a model — what a prompt is for, from keyword buckets plus structural
/// signals (pasted-error shape, question form, size). The fallback when Intelligence is
/// off/unavailable, the fast path that skips the model entirely on unambiguous prompts,
/// and the guardrail a low-confidence model verdict is checked against.
///
/// Bias notes (mirrors `HeuristicTurnClassifier`'s discipline): a HIGH-confidence verdict
/// here is accepted outright and skips the model, so `high` requires *exactly one* bucket
/// with at least two independent hits and no structural contradiction — a false HIGH
/// misroutes a whole chat, while a false MEDIUM/LOW merely costs one model call. Ties and
/// thin signals therefore lean toward `low`, which routes through the model layers.
///
/// The one documented exception is `adversarialReview`, which a single explicit phrase carries
/// to HIGH: it is a stance the user states in so many words ("red team this", "poke holes in
/// this design"), no model layer can answer with that label, and the cost of missing it — a
/// weaker model reporting "looks fine" on work asked to find what's wrong — is the failure the
/// label exists to prevent. The trigger list is kept tight instead (see `adversarialWords`).
public enum HeuristicPurposeClassifier {
    /// Keyword buckets per purpose. Multi-word phrases are matched as substrings of the
    /// lowered prompt; single words are matched against the tokenized word set, so "api"
    /// can't fire inside "rapid". Listed roughly most- to least-diagnostic.
    static let buckets: [(purpose: PromptPurpose, words: [String], phrases: [String])] = [
        (.planning,
         ["plan", "architecture", "architect", "roadmap", "rfc", "strategy", "spec", "design-doc"],
         ["design doc", "come up with a plan", "migration plan", "how should we structure",
          "high-level design", "break down", "project plan", "implementation plan"]),
        (.backendImpl,
         ["endpoint", "api", "schema", "database", "migration", "server", "backend", "queue",
          "cache", "webhook", "auth", "grpc", "sql", "daemon", "cli", "algorithm", "parser"],
         ["rest api", "background job", "rate limit", "data model", "business logic"]),
        (.frontendImpl,
         ["ui", "view", "component", "css", "swiftui", "layout", "animation", "button",
          "toolbar", "sidebar", "frontend", "styling", "theme", "react", "html", "screen"],
         ["dark mode", "design system", "user interface", "hover state", "empty state"]),
        (.quickFix,
         ["typo", "tweak", "bump", "one-liner", "rename"],
         ["quick fix", "small fix", "one line", "fix typo", "fix the typo",
          "update the version", "change the default", "flip the flag"]),
        (.refactor,
         ["refactor", "restructure", "reorganize", "extract", "dedupe", "cleanup", "simplify",
          "consolidate", "decouple", "modularize"],
         ["clean up", "split out", "pull out", "tidy up", "reduce duplication"]),
        (.debugging,
         ["crash", "bug", "regression", "stacktrace", "traceback", "exception", "segfault",
          "hang", "leak", "flaky", "broken", "error", "fails", "failing"],
         ["stack trace", "doesn't work", "does not work", "why does", "root cause",
          "stopped working", "reproduce the"]),
        (.review,
         ["review", "explain", "understand", "audit", "compare", "evaluate", "assess"],
         ["what does", "how does", "walk me through", "code review", "look over",
          "is it safe", "any issues", "what's the difference"]),
        (.writing,
         ["readme", "docs", "documentation", "changelog", "comment", "docstring", "blog",
          "summarize", "summary", "translate", "reword", "proofread"],
         ["commit message", "release notes", "write up", "doc comment", "pull request description"]),
        // Data and documents as the subject, not code. Deliberately no bare "analyze"/"analysis"
        // (people "analyze this function", which is review), no "regression" (a debugging word),
        // and no file formats such as "csv" ("implement the CSV export" is backend work); the words
        // below rarely mean anything but data work.
        (.analysis,
         ["dataset", "datasets", "spreadsheet", "spreadsheets", "dataframe", "pandas",
          "statistics", "statistical", "cohort", "cohorts", "kpi", "kpis", "survey", "pivot",
          "forecast", "churn", "retention", "revenue"],
         ["data analysis", "analyze the data", "analyse the data", "analyze this data",
          "exploratory analysis", "summary statistics", "find trends", "find patterns",
          "a/b test", "conversion rate", "time series", "pivot table", "financial report",
          "quarterly report", "what does the data"]),
        // Mathematics and science as the subject. "prove" alone is excluded (adversarial phrases
        // like "prove me wrong" are matched before this bucket is read anyway), as are words code
        // uses constantly ("matrix", "optimize").
        (.mathScience,
         ["theorem", "lemma", "proof", "proofs", "derive", "derivation", "integral", "integrals",
          "eigenvalue", "eigenvalues", "calculus", "probability", "physics", "chemistry",
          "quantum", "differential", "stochastic", "combinatorics", "topology", "thermodynamics"],
         ["prove that", "show that", "closed form", "closed-form", "numerical method",
          "finite element", "monte carlo", "solve for", "partial differential", "linear algebra",
          "error bound", "convergence rate", "big-o proof", "expected value"]),
    ]

    /// Framings that ask a review to *attack* rather than describe. Multi-word and idiomatic:
    /// each one names the adversarial stance outright, which is why a single hit is enough for
    /// HIGH here while an ordinary bucket needs two (see the bias note) — there is no second
    /// reading of "poke holes in this" to weigh against.
    static let adversarialPhrases: [String] = [
        "adversarial review", "adversarial pass", "red team", "red-team", "poke holes",
        "devil's advocate", "devils advocate", "argue against", "argue the other side",
        "tear it apart", "tear this apart", "rip it apart", "pick this apart",
        "try to break", "try and break", "prove me wrong", "prove this wrong",
        "worst-case analysis", "find every flaw", "find the flaws", "what could go wrong",
        "attack this design", "attack the design", "steelman", "steel-man",
        "stress-test the argument", "convince me this is wrong",
    ]

    /// Single words that *name* the adversarial stance but can also appear innocently ("an
    /// adversarial-example dataset", "refute the paper"). They reach HIGH only alongside a real
    /// review keyword; alone they merely add weight to the review bucket, which routes normally
    /// and — at MEDIUM — still gets a model layer's opinion.
    static let adversarialWords: [String] = [
        "adversarial", "adversarially", "redteam", "refute", "disprove", "falsify", "debunk",
    ]

    /// Classify `prompt`. Deterministic and cheap (<1 ms) — safe to call synchronously at
    /// send time when the model layers haven't answered yet.
    public static func classify(_ prompt: String) -> PurposeVerdict {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .general }
        // Classification signals live in how the user frames the ask, which fronts the
        // prompt; a pasted log/diff tail would swamp the buckets, so weigh the head.
        let head = String(trimmed.prefix(2000)).lowercased()
        let words = Set(
            head.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" })
                .map(String.init))

        var hits: [PromptPurpose: Int] = [:]
        var matched: [PromptPurpose: [String]] = [:]
        for bucket in buckets {
            var count = 0
            var terms: [String] = []
            for word in bucket.words where words.contains(word) {
                count += 1
                terms.append(word)
            }
            for phrase in bucket.phrases where head.contains(phrase) {
                count += 1
                terms.append(phrase)
            }
            if count > 0 {
                hits[bucket.purpose] = count
                matched[bucket.purpose] = terms
            }
        }

        // An explicit adversarial framing settles the question before the structural signals
        // get a vote: this is the one label the user states outright rather than implies, and
        // it decides the routing row rather than a position within one.
        let statedPhrases = adversarialPhrases.filter { head.contains($0) }
        let adversarialHits = statedPhrases + adversarialWords.filter { words.contains($0) }
        if !statedPhrases.isEmpty || (!adversarialHits.isEmpty && matched[.review] != nil) {
            return PurposeVerdict(
                purpose: .adversarialReview, confidence: .high, source: .heuristic,
                reason: "Matched \(adversarialHits.prefix(2).joined(separator: ", "))")
        }
        // A bare adversarial word with nothing to corroborate it is still review-shaped, but
        // only as much as any other keyword — it can't spend the top tier on its own.
        if !adversarialHits.isEmpty { hits[.review, default: 0] += 1 }

        // Structural signals — they nudge or veto, never outweigh a strong bucket alone.
        let wordCount = trimmed.split(whereSeparator: { $0 == " " || $0.isNewline }).count
        let looksLikePastedError =
            head.contains("error:") || head.contains("exception") || head.contains("traceback")
            || head.contains("stack trace") || head.contains("assertion failed")
            || head.range(of: #"at .+:\d+"#, options: .regularExpression) != nil
        if looksLikePastedError { hits[.debugging, default: 0] += 2 }
        // A short imperative micro-edit reads as a quick fix even without bucket words.
        if wordCount <= 8, hits.isEmpty || (hits.count == 1 && hits.keys.first == .quickFix) {
            hits[.quickFix, default: 0] += 1
        }
        // A pure question with no implementation signal reads as review/explain — unless it is
        // a question about data or about mathematics, which those buckets already name.
        if trimmed.hasSuffix("?"), hits[.backendImpl] == nil, hits[.frontendImpl] == nil,
            hits[.debugging] == nil, hits[.analysis] == nil, hits[.mathScience] == nil {
            hits[.review, default: 0] += 1
        }

        let ranked = hits.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key.rawValue < rhs.key.rawValue
        }
        guard let leader = ranked.first else { return .general }
        let runnerUp = ranked.dropFirst().first?.value ?? 0
        let terms = matched[leader.key, default: []].prefix(3).joined(separator: ", ")
        let reason = terms.isEmpty
            ? "Prompt shape suggests \(leader.key.displayName.lowercased())"
            : "Matched \(terms)"

        // HIGH only on an unambiguous single leader: ≥2 hits and a ≥2 lead (see bias note).
        if leader.value >= 2, leader.value - runnerUp >= 2 {
            return PurposeVerdict(
                purpose: leader.key, confidence: .high, source: .heuristic, reason: reason)
        }
        if leader.value > runnerUp {
            return PurposeVerdict(
                purpose: leader.key, confidence: .medium, source: .heuristic, reason: reason)
        }
        return PurposeVerdict(
            purpose: leader.key, confidence: .low, source: .heuristic, reason: reason)
    }
}
