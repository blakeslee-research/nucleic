import Foundation
import HydrangeaProtocol

/// Small seam between the routing surfaces and the bundled task-specific Core ML model. The
/// implementation lives in the app layer (Core ML is an app dependency); Core holds the protocol so
/// both the Mac composer's `PromptPurposeService` and the host-side remote send path can be handed
/// the same classifier. Tests inject a deterministic stand-in without loading Core ML.
public protocol PurposeModelClassifying: Sendable {
    func classify(prompt: String) async -> PurposeVerdict?
}

/// The purpose classifier's layering — the accuracy/cost contract every routing surface shares.
///
/// **Local (the default, nothing leaves the machine):**
/// 1. `HeuristicPurposeClassifier` — a HIGH-confidence keyword verdict is final; no model runs.
/// 2. `PurposeMLClassifier` — the bundled task-specific Core ML model; accepted when calibrated
///    HIGH/MEDIUM, or LOW-but-agreeing with the heuristic guardrail.
/// 3. `AppleIntelligenceProvider.classifyPromptPurpose` — AFM guided generation; accepted when
///    confident (or LOW-but-agreeing).
/// 4. One-shot small-SKU escalation (`claude -p` on haiku) — only when AFM couldn't or wouldn't.
/// 5. The heuristic's best guess (ultimately `PurposeVerdict.general`, routed mid-tier).
///
/// **With the cloud lane on** (Settings → Agents → Intelligence, off by default):
/// 1. `HeuristicPurposeClassifier` — unchanged: a HIGH keyword verdict is still final, and no
///    model runs. The lane spawns a CLI per settled draft, which is orders of magnitude slower
///    than a keyword match; on prompts this unambiguous the round trip buys no better label, and
///    the wait is the one thing the user notices.
/// 2. `PurposeMLClassifier` — still preferred over the lane: it is faster, free, private, and
///    trained for exactly this label set. But only a HIGH verdict is final now.
/// 3. The cloud model — everything neither local layer could call with high confidence. It stands
///    in for the heuristic's *uncertain* verdicts, AFM, *and* the one-shot escalation, all of
///    which the user has effectively said they'd rather not decide routing with.
/// 4. AFM and the escalation remain only as the offline fallback, for when the lane can't serve.
///
/// The damage bound is unchanged in both modes: a misroute can still never cross more than one
/// cost tier (`IntelligenceRoutingTests`), because that invariant lives in the routing matrix
/// rather than in any classifier.
public enum LayeredPurposeClassifier {
    /// Drafts shorter than this carry too little signal to spend a model call on — the heuristic
    /// (which handles the "fix typo"-sized prompts well) answers alone.
    public static let minModelLength = 12

    /// Classify `text`. Every layer is optional: nil `modelClassifier`/`cloud`/`intelligence`/
    /// `escalation` simply removes that rung, and the ladder still terminates on the heuristic.
    public static func classify(
        _ text: String,
        modelClassifier: (any PurposeModelClassifying)?,
        cloud: (any CloudPurposeClassifying)? = nil,
        intelligence: (any IntelligenceProviding)?,
        escalation: (any IntelligenceProviding)?
    ) async -> PurposeVerdict {
        let heuristic = HeuristicPurposeClassifier.classify(text)
        // An unambiguous keyword verdict is final in every mode, and no model runs at all.
        // Locally that is a cost argument; with the cloud lane on it is a latency one — the lane
        // spawns a CLI per settled draft, and on a prompt this definite that wait buys no better
        // label than the match already in hand. What the lane is *for* is everything below HIGH.
        //
        // An explicitly adversarial framing rides the same rule and needs it most: no layer below
        // can answer with `adversarialReview` (it's outside `classifiable`), so deferring to one
        // wouldn't be a second opinion — it would silently drop the stance the user stated and
        // route the pass as an ordinary review. Any future re-demotion of the heuristic under the
        // cloud lane has to carve that case back out.
        if heuristic.confidence == .high { return heuristic }
        guard text.count >= minModelLength else { return heuristic }

        let local = await modelClassifier?.classify(prompt: text)
        if let local, accepts(local, heuristic: heuristic, cloudEnabled: cloud != nil) {
            return local
        }
        if let cloud, let verdict = await cloud.classify(prompt: text) { return verdict }

        // Cloud off, or the lane couldn't serve (not installed, signed out, offline, past its
        // deadline). The local model layers answer, exactly as they did before the lane existed.
        guard let intelligence else { return heuristic }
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

    /// Whether the bundled model's verdict is final. With the cloud lane on the bar rises to a
    /// calibrated HIGH, because what sits behind it is a real model rather than keyword matching;
    /// locally the looser calibrated-or-agreeing rule stands, since the layers behind it are
    /// weaker and slower than this one.
    private static func accepts(
        _ local: PurposeVerdict, heuristic: PurposeVerdict, cloudEnabled: Bool
    ) -> Bool {
        if cloudEnabled { return local.confidence == .high }
        return local.confidence >= .medium || local.purpose == heuristic.purpose
    }
}

/// Context Switch's zero-network classifier lane for **user text** — the draft-time watcher and the
/// user-prompt half of the turn-end watcher (CONTEXT_SWITCH §3.2). Deterministic heuristic plus the
/// bundled local model, and nothing else. Reusing the shared layering preserves its short-prompt and
/// calibration rules while nil AFM/escalation/cloud arguments make the no-network/no-CLI contract
/// explicit.
///
/// Agent *reply* prose does not come through here — see `ContextSwitchReplyClassifier`.
public enum ContextSwitchPurposeClassifier {
    public static func classify(
        _ text: String, modelClassifier: (any PurposeModelClassifying)?
    ) async -> PurposeVerdict {
        await LayeredPurposeClassifier.classify(
            text, modelClassifier: modelClassifier, cloud: nil,
            intelligence: nil, escalation: nil)
    }
}

/// Context Switch's classifier lane for the **agent's reply prose** — the other half of the
/// turn-end watcher, and a deliberately different ladder from the one above.
///
/// The bundled purpose-lite model is trained on short user prompts; reply prose is up to 1,200
/// characters in an entirely different register, so it is not consulted here at all. Neither is the
/// keyword heuristic: agent prose is thick with the vocabulary of the work it just *finished*, so a
/// keyword read would return HIGH nearly every turn on precisely the wrong signal — and HIGH is the
/// bar `ContextSwitchTurnVerdict.select` offers a switch on. Both come back once the assistant-prose
/// dataset slice ships a purpose-lite that can read this register (PURPOSE_CLASSIFIER §4.1).
///
/// Until then: AFM answers, and only when AFM is unsure does the opt-in cloud model (Settings ›
/// Agents › Intelligence › Classify with a cloud model) get asked. That ordering inverts
/// `LayeredPurposeClassifier`'s — where opting into cloud *replaces* AFM — because this path fires
/// on every settled turn rather than on a settled draft, and a CLI spawn per turn is a materially
/// different cost than an ANE call. With neither lane available the answer is nil, which `select`
/// already reads as "no reply-side signal"; prompt-triggered offers are unaffected.
public enum ContextSwitchReplyClassifier {
    /// Reply prose shorter than this can't carry drift worth a model call — "Done, tests pass."
    /// names no next move. Well above `minModelLength`, which sizes a *draft*.
    public static let minReplyLength = 80

    public static func classify(
        _ prose: String,
        intelligence: (any IntelligenceProviding)?,
        cloud: (any CloudPurposeClassifying)?
    ) async -> PurposeVerdict? {
        guard prose.count >= minReplyLength else { return nil }
        let local = await intelligence?.classifyReplyPurpose(reply: prose)
        if let local, local.confidence > .low { return local }
        if let cloud, let verdict = await cloud.classifyReply(prose: prose) { return verdict }
        // A LOW AFM verdict survives for the diagnostics trail rather than being flattened to
        // nil; `select` requires HIGH, so it can't produce an offer either way.
        return local
    }
}
