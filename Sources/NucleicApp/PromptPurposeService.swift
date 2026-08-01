import Foundation
import NucleicCore
import Observation

/// Classifies the composer's draft prompt as the user types, so the Intelligence slider's
/// router already knows the purpose by the time they hit send. One instance per composer.
///
/// Layering (the accuracy/cost contract):
/// 1. `HeuristicPurposeClassifier` — a HIGH-confidence keyword verdict is final; no model.
/// 2. `PurposeMLClassifier` — the bundled task-specific Core ML model; accepted when
///    calibrated HIGH/MEDIUM, or LOW-but-agreeing with the heuristic guardrail.
/// 3. `AppleIntelligenceProvider.classifyPromptPurpose` — AFM guided generation; accepted
///    when confident (or LOW-but-agreeing). Returns the heuristic verdict otherwise.
/// 4. One-shot small-SKU escalation (`DelegatedIntelligenceProvider.agent()`, `claude -p`
///    on haiku) — only when the AFM layer couldn't or wouldn't answer.
/// 5. The heuristic's best guess (ultimately `PurposeVerdict.general`, whose routing row
///    is deliberately mid-tier).
///
/// Latency contract: classification is *debounced draft work* — the send path never blocks
/// on a model. `resolveForSend` returns a cached verdict instantly, grace-waits at most
/// 400 ms on an in-flight classification, and otherwise answers with the synchronous
/// heuristic (<1 ms).
@MainActor
@Observable
final class PromptPurposeService {
    enum PreviewState: Equatable {
        case idle
        case pending
        case classifying
        case resolved

        var isPending: Bool { self == .pending || self == .classifying }
    }

    /// The newest completed verdict — drives the resolved chip and model/effort sublabel. The
    /// preview state hides it while a materially changed draft waits for a new verdict; retaining
    /// it privately lets a user undo that edit without paying for another classification.
    private(set) var verdict: PurposeVerdict?
    private(set) var previewState: PreviewState = .idle

    /// The primary (AFM-backed) provider. A value, not a factory: the provider itself reads
    /// `IntelligenceChoice.current` live, so a mid-session Settings change still applies.
    private let intelligence: any IntelligenceProviding
    /// The local task-specific Core ML layer. Nil disables it (primarily for tests); the
    /// production actor also honors the defaults-backed kill switch and model pin.
    private let modelClassifier: (any PurposeModelClassifying)?
    /// The escalation provider — nil disables Layer 4 (tests, or a Mac with no agent CLI;
    /// the call itself also degrades to nil harmlessly if the CLI is missing).
    private let escalation: (any IntelligenceProviding)?

    /// Verdicts keyed by normalized draft hash, so backspacing to a prior draft (or the
    /// send following the last debounce tick) never re-classifies. Bounded — drafts churn,
    /// and retaining eight full pasted prompts just for cache keys would waste memory.
    private var cache: [Int: PurposeVerdict] = [:]
    private var cacheOrder: [Int] = []
    private var inFlight: Task<PurposeVerdict, Never>?
    private var inFlightDraft: String?
    /// The normalized prompt that produced `verdict`. Small edits keep using that verdict; a
    /// meaningful change clears it and starts another debounced classification.
    private var classifiedDraft: String?

    /// Drafts shorter than this carry too little signal to spend a model call on — the
    /// heuristic (which handles the "fix typo"-sized prompts well) answers alone.
    private static let minModelLength = 12
    /// How long the send path is willing to wait on an in-flight classification. Users
    /// pause before hitting send, so this rarely triggers — and `createSession` does its
    /// own async work after, so the wait is imperceptible when it does.
    private static let sendGraceSeconds: TimeInterval = 0.4

    init(
        intelligence: any IntelligenceProviding,
        modelClassifier: (any PurposeModelClassifying)? = PurposeMLClassifier.shared,
        escalation: (any IntelligenceProviding)? = DelegatedIntelligenceProvider.agent()
    ) {
        self.intelligence = intelligence
        self.modelClassifier = modelClassifier
        self.escalation = escalation
    }

    /// Registers an immediate text edit, before the composer's debounce. Returns true only when
    /// the caller should schedule classification after its quiet interval. Exact cache hits land
    /// immediately, while punctuation/whitespace-sized edits retain the previous decision and
    /// avoid waking AFM or the escalation agent.
    @discardableResult
    func prepareDraftChange(_ text: String) -> Bool {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else {
            inFlight?.cancel()
            inFlight = nil
            inFlightDraft = nil
            verdict = nil
            classifiedDraft = nil
            previewState = .idle
            return false
        }
        if let cached = cache[normalized.hashValue] {
            inFlight?.cancel()
            inFlight = nil
            inFlightDraft = nil
            verdict = cached
            classifiedDraft = normalized
            previewState = .resolved
            return false
        }
        if let classifiedDraft, let verdict,
           !Self.isSubstantialChange(from: classifiedDraft, to: normalized)
        {
            // Keep the resolved label stable through typo fixes and punctuation changes. The
            // send path uses the same test, so the visible choice and the actual route agree.
            inFlight?.cancel()
            inFlight = nil
            inFlightDraft = nil
            self.verdict = verdict
            previewState = .resolved
            return false
        }
        inFlight?.cancel()
        inFlight = nil
        inFlightDraft = nil
        previewState = .pending
        return true
    }

    /// Called from the composer's debounced `.task(id:)` whenever the draft has materially
    /// changed. Cheap on cache hits; otherwise kicks off (and publishes) a classification.
    @discardableResult
    func draftChanged(_ text: String) async -> PurposeVerdict? {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else {
            verdict = nil
            classifiedDraft = nil
            previewState = .idle
            return nil
        }
        if let cached = cache[normalized.hashValue] {
            verdict = cached
            classifiedDraft = normalized
            previewState = .resolved
            return cached
        }
        if let inFlight, inFlightDraft == normalized {
            let result = await inFlight.value
            guard !Task.isCancelled, self.inFlightDraft == normalized else { return nil }
            remember(draft: normalized, verdict: result)
            verdict = result
            classifiedDraft = normalized
            self.inFlight = nil
            inFlightDraft = nil
            previewState = .resolved
            return result
        }
        inFlight?.cancel()
        inFlightDraft = normalized
        previewState = .classifying
        let task = Task { [intelligence, modelClassifier, escalation] in
            await Self.classifyLayered(
                normalized, modelClassifier: modelClassifier,
                intelligence: intelligence, escalation: escalation)
        }
        inFlight = task
        let result = await task.value
        guard !Task.isCancelled, inFlightDraft == normalized else { return nil }
        remember(draft: normalized, verdict: result)
        verdict = result
        classifiedDraft = normalized
        inFlight = nil
        inFlightDraft = nil
        previewState = .resolved
        return result
    }

    /// The verdict to route the send on — never blocks perceptibly (see latency contract).
    func resolveForSend(_ text: String) async -> PurposeVerdict {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else { return .general }
        if let cached = cache[normalized.hashValue] { return cached }
        if let classifiedDraft, let verdict,
           !Self.isSubstantialChange(from: classifiedDraft, to: normalized)
        {
            return verdict
        }
        if let task = inFlight, inFlightDraft == normalized {
            if let result = await withTimeout(Self.sendGraceSeconds, { await task.value }) {
                remember(draft: normalized, verdict: result)
                return result
            }
        }
        // No classification in time — the deterministic layer answers instantly.
        return HeuristicPurposeClassifier.classify(normalized)
    }

    // MARK: - Internals

    /// Layers 0–4. Kept internal so the app tests can pin the acceptance/fallback contract
    /// without loading Core ML or waiting through the composer's debounce.
    static func classifyLayered(
        _ text: String,
        modelClassifier: (any PurposeModelClassifying)?,
        intelligence: any IntelligenceProviding,
        escalation: (any IntelligenceProviding)?
    ) async -> PurposeVerdict {
        let heuristic = HeuristicPurposeClassifier.classify(text)
        if heuristic.confidence == .high { return heuristic }
        guard text.count >= minModelLength else {
            return heuristic
        }
        if let local = await modelClassifier?.classify(prompt: text),
           local.confidence >= .medium || local.purpose == heuristic.purpose {
            return local
        }
        let primary = await intelligence.classifyPromptPurpose(prompt: text)
        // A model answer, or an unambiguous heuristic one, is final.
        if primary.source != .heuristic || primary.confidence == .high { return primary }
        // The AFM layer couldn't (off/unavailable) or wouldn't (low + disagreeing) answer —
        // one bounded small-SKU shot before settling for the uncertain heuristic.
        if let escalation {
            let escalated = await escalation.classifyPromptPurpose(prompt: text)
            if escalated.source == .agent { return escalated }
        }
        return primary
    }

    private func remember(draft: String, verdict: PurposeVerdict) {
        let hash = draft.hashValue
        if cache[hash] == nil {
            cacheOrder.append(hash)
            if cacheOrder.count > 8 { cache[cacheOrder.removeFirst()] = nil }
        }
        cache[hash] = verdict
    }

    /// A bounded, linear edit test used between classifier runs. Three changed words is always
    /// meaningful; short prompts also rerun when a single word changes at least a quarter of the
    /// request ("fix this" → "review this"). Long prose needs a larger edit, keeping pasted
    /// prompts and one-character corrections from repeatedly invoking the expensive layers.
    nonisolated static func isSubstantialChange(from previous: String, to current: String) -> Bool {
        let oldWords = words(in: normalize(previous))
        let newWords = words(in: normalize(current))
        guard oldWords != newWords else { return false }
        guard !oldWords.isEmpty, !newWords.isEmpty else { return true }

        var prefix = 0
        while prefix < min(oldWords.count, newWords.count),
              oldWords[prefix] == newWords[prefix]
        {
            prefix += 1
        }
        var suffix = 0
        while suffix < min(oldWords.count, newWords.count) - prefix,
              oldWords[oldWords.count - 1 - suffix] == newWords[newWords.count - 1 - suffix]
        {
            suffix += 1
        }
        let oldChanged = oldWords.count - prefix - suffix
        let newChanged = newWords.count - prefix - suffix
        let changed = max(oldChanged, newChanged)
        let relativeChange = Double(changed) / Double(max(oldWords.count, newWords.count))
        return changed >= 3 || relativeChange >= 0.25
    }

    /// Whitespace-collapsed draft text, so a re-wrap or trailing newline doesn't read as a
    /// materially different prompt. The composer keys its debounce `.task(id:)` on the same
    /// normalization (`normalizedHash`).
    nonisolated private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Word comparison ignores case and surrounding punctuation; those edits do not alter the
    /// router's purpose signal and should not trigger another model pass.
    nonisolated private static func words(in text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The debounce key for the composer's `.task(id:)`.
    nonisolated static func normalizedHash(_ text: String) -> Int { normalize(text).hashValue }
}
