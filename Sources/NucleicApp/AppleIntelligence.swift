import Foundation
import NucleicCore

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Which model backs the soft-AI features. Persisted in UserDefaults; read live by
/// the provider and bound by the Settings picker.
enum IntelligenceChoice: String, CaseIterable, Identifiable {
    case onDevice
    case privateCloudCompute
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .onDevice: "Apple On-Device"
        case .privateCloudCompute: "Private Cloud Compute"
        case .off: "Off (local summary)"
        }
    }

    var detail: String {
        switch self {
        case .onDevice: "Runs entirely on this Mac. Private and offline."
        case .privateCloudCompute: "Apple's server models with the same privacy guarantees; needs a network connection."
        case .off: "No model — a quick locally-assembled summary, and randomly named chats."
        }
    }

    static let storageKey = "nucleic.intelligenceModel"

    static var current: IntelligenceChoice {
        IntelligenceChoice(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .onDevice
    }
}

/// `IntelligenceProviding` backed by Apple Foundation Models, routing to the
/// on-device or Private Cloud Compute model per the user's setting and falling
/// back to the local heuristic when the model is off / unavailable / errors.
struct AppleIntelligenceProvider: IntelligenceProviding {
    func summarize(session: Session, events: [AgentEvent]) async -> String {
        let digest = HeuristicSummary.sessionDigest(events)
        guard events.contains(where: { if case .userText = $0.kind { return true } else { return false } })
        else {
            return HeuristicSummary.text(session: session, events: events)
        }
        let instructions = """
            You write a glanceable status summary of a coding session, for someone \
            switching between many sessions. The digest is your only source of truth. \
            Describe work at the level of TASKS and OUTCOMES — never quote raw shell \
            commands, flags, or file-by-file steps (say "explored the project structure", \
            not "ran cd"). The agent's reply is context only; describe what it DID, not \
            the topic it discussed or work done by anyone else. Output ONLY this Markdown, \
            omitting any section with nothing to say:

            **Done:**
            - <tasks completed across the whole session>
            **Just now:**
            - <what the agent completed in its most recent run>
            **Next:**
            - <pending or clearly-suggested next steps>

            Keep every bullet under ~12 words. Be concrete but high-level. No preamble, \
            no code fences. If the whole-session work is the same as the most recent run \
            (e.g. only one turn so far), omit **Done:** and show only **Just now:** and \
            **Next:**.
            """
        if let text = await generate(instructions: instructions, prompt: digest) {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return HeuristicSummary.text(session: session, events: events)
    }

    func sessionName(fromFirstMessage message: String) async -> String? {
        let instructions = """
            You generate chat titles. Given a user's request, reply with ONLY a 2–5 word \
            Title Case label naming the task. No quotes, no punctuation, no explanation, \
            no sentences. Never answer the request itself.
            """
        // Few-shot the format inline; small on-device models otherwise tend to answer
        // the request instead of titling it.
        let prompt = """
            Request: "Fix the login button not responding"
            Title: Fix Login Button
            Request: "what's in this repo"
            Title: Explore Repository Contents
            Request: "\(message)"
            Title:
            """
        if let raw = await generate(instructions: instructions, prompt: prompt),
            let name = Self.sanitizeName(raw), HeuristicTitle.looksLikeTitle(name) {
            return name
        }
        // The model refused or rambled — derive a title from the message instead.
        return HeuristicTitle.fromMessage(message)
    }

    func summarizeTodos(_ items: [String]) async -> String {
        let cleaned = items
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        // One idea needs no summary — show it verbatim (matches the heuristic).
        guard cleaned.count > 1 else { return HeuristicSummary.todoGist(cleaned) }
        let instructions = """
            You summarize a developer's short list of captured to-do ideas into ONE \
            glanceable sentence (max ~18 words) naming the common themes. The list is \
            your only source of truth — never invent work. No preamble, no bullet list, \
            no quotes — just the sentence.
            """
        let prompt = cleaned.map { "- \($0)" }.joined(separator: "\n")
        if let text = await generate(instructions: instructions, prompt: prompt) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return HeuristicSummary.todoGist(cleaned)
    }

    func summarizeTodo(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Already short — no summary adds value (the caller folds an unchanged result
        // into "no distinct summary").
        guard trimmed.split(whereSeparator: { $0 == " " || $0.isNewline }).count > 8 else {
            return HeuristicSummary.todoLine(trimmed)
        }
        let instructions = """
            You compress a developer's to-do note into a SHORT imperative title \
            (max ~10 words) naming the core task. The note is your only source of \
            truth — never invent detail. No quotes, no preamble, no trailing \
            punctuation — output only the title.
            """
        if let out = await generate(instructions: instructions, prompt: trimmed) {
            let line = out.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            if !line.isEmpty { return line }
        }
        return HeuristicSummary.todoLine(trimmed)
    }

    func classifyTurn(lastReply: String) async -> TurnDisposition {
        let trimmed = lastReply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .completed }
        // The ask, if any, lands at the end — show the model just the tail, both to
        // focus it and to keep the prompt small for the on-device model.
        let tail = String(trimmed.suffix(600))
        let instructions = """
            A coding agent just finished a turn. From the END of its message, decide \
            whether it is WAITING on the user or DONE. Reply with exactly one word: \
            AWAITING or DONE.
            AWAITING — it asks a question, offers options, or needs the user to \
            confirm, decide, or answer before it can continue.
            DONE — it reports completed work or gives a final answer and needs nothing \
            back from the user.
            If you are genuinely unsure, answer DONE.
            """
        if let raw = await generate(instructions: instructions, prompt: tail) {
            let upper = raw.uppercased()
            if upper.contains("AWAIT") { return .awaitingInput }
            if upper.contains("DONE") { return .completed }
        }
        // Off / unavailable / ambiguous — fall back to the shape-based heuristic.
        return HeuristicTurnClassifier.classify(lastReply)
    }

    func triageTodos(_ items: [TriageInput]) async -> [TriageItem] {
        guard !items.isEmpty else { return [] }
        // One idea has nothing to rank against — skip the model, just label it.
        guard items.count > 1 else { return HeuristicTriage.triage(items) }
        let instructions = """
            You triage a developer's backlog of captured ideas. Rank them by IMPACT — \
            how much lasting value finishing the work delivers — NOT by how recent, \
            easy, or small it is. But push genuinely urgent or risky work (crashes, \
            data loss, security holes, outages, hard blockers) to the very top even \
            when its scope is tiny. Assign each idea ONE level: CRITICAL, HIGH, MEDIUM, \
            or LOW.
            Levels are RELATIVE to THIS list: spread them across the range so the \
            most-impactful idea sits clearly above the least, even when the whole \
            backlog is small or similar — do NOT give everything the same level. \
            Reserve CRITICAL for genuinely urgent or risky work.
            Output ONE line per idea, MOST important first, in EXACTLY this form:
            <number>|<LEVEL>|<reason in 6 words or fewer>
            Use only the numbers given, each exactly once. No headers, no preamble, no \
            blank lines, no extra commentary.
            """
        let prompt = items.enumerated()
            .map { "\($0.offset + 1). \($0.element.text)" }
            .joined(separator: "\n")
        guard let raw = await generate(instructions: instructions, prompt: prompt) else {
            return HeuristicTriage.triage(items)
        }
        let parsed = Self.parseTriage(raw, items: items)
        // The model returned nothing we could use — fall back to the heuristic.
        return parsed.isEmpty ? HeuristicTriage.triage(items) : parsed
    }

    /// Parses the model's `number|LEVEL|reason` lines into ranked verdicts (line order =
    /// rank). Tolerates leading list markers and stray text; ignores bad/duplicate
    /// numbers. Any ideas the model dropped are appended in heuristic order so every
    /// idea still gets a verdict.
    static func parseTriage(_ raw: String, items: [TriageInput]) -> [TriageItem] {
        var seen = Set<Int>()
        var result: [TriageItem] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2 else { continue }
            let digits = parts[0].drop { !$0.isNumber }.prefix { $0.isNumber }
            guard let n = Int(digits), n >= 1, n <= items.count, !seen.contains(n) else { continue }
            guard let level = TriageLevel(token: parts[1]) else { continue }
            seen.insert(n)
            let reason = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil
            result.append(TriageItem(id: items[n - 1].id, level: level, rank: result.count, reason: reason))
        }
        guard !result.isEmpty else { return [] }
        // Append ideas the model skipped, in heuristic order, after the ranked ones.
        let missing = items.enumerated().filter { !seen.contains($0.offset + 1) }.map(\.element)
        for extra in HeuristicTriage.triage(missing) {
            result.append(TriageItem(id: extra.id, level: extra.level, rank: result.count, reason: extra.reason))
        }
        // Safety net for the user-visible "everything is Low" failure: if the model
        // bunched every non-critical idea at one level, re-spread them across the
        // range by rank so the badges always show a relative spectrum.
        let nonCrit = result.indices.filter { result[$0].level != .critical }
        if nonCrit.count >= 2, Set(nonCrit.map { result[$0].level }).count <= 1 {
            let levels = HeuristicTriage.gradient(count: nonCrit.count)
            for (k, idx) in nonCrit.enumerated() {
                let r = result[idx]
                result[idx] = TriageItem(id: r.id, level: levels[k], rank: r.rank, reason: r.reason)
            }
        }
        return result
    }

    /// Runs one prompt through the selected Foundation Models model. Returns nil if
    /// off, unavailable, or on any error (callers fall back to the heuristic).
    private func generate(instructions: String, prompt: String) async -> String? {
        #if canImport(FoundationModels)
        switch IntelligenceChoice.current {
        case .onDevice:
            // SystemLanguageModel is available from macOS 26.
            if #available(macOS 26, *) {
                let model = SystemLanguageModel.default
                guard model.isAvailable else { return nil }
                return try? await LanguageModelSession(model: model, instructions: instructions)
                    .respond(to: prompt).content
            }
        case .privateCloudCompute:
            // Private Cloud Compute (and the generic session init) need macOS 27.
            if #available(macOS 27, *) {
                let model = PrivateCloudComputeLanguageModel()
                guard model.isAvailable else { return nil }
                return try? await LanguageModelSession(model: model, instructions: instructions)
                    .respond(to: prompt).content
            }
        case .off:
            return nil
        }
        #endif
        return nil
    }

    static func sanitizeName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for quote in ["\"", "“", "”", "'", "`"] { name = name.replacingOccurrences(of: quote, with: "") }
        if let firstLine = name.split(separator: "\n").first { name = String(firstLine) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 48 { name = String(name.prefix(48)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }
}

/// Availability helpers for the Settings UI (macOS 26+).
enum IntelligenceAvailability {
    static func status(for choice: IntelligenceChoice) -> String {
        #if canImport(FoundationModels)
        switch choice {
        case .onDevice:
            if #available(macOS 26, *) {
                return SystemLanguageModel.default.isAvailable ? "Available" : "Unavailable"
            }
            return "Requires macOS 26+"
        case .privateCloudCompute:
            if #available(macOS 27, *) {
                return PrivateCloudComputeLanguageModel().isAvailable ? "Available" : "Unavailable"
            }
            return "Requires macOS 27+"
        case .off:
            return "—"
        }
        #else
        return "Unavailable"
        #endif
    }
}
