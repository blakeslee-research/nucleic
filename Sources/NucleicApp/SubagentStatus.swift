import NucleicCore
import SwiftUI

// The shared status vocabulary for delegated work. The transcript's subagent cards spoke it
// first (Working / Done / Failed in the orchestra gold); the Subagents panel and the composer's
// working bar now say the same thing about the same workers, so the three surfaces can't drift
// into three different words for one state.

/// The lifecycle state of a spawned subagent — from its `Task`/`nucleic_subagent` tool result
/// inside a transcript card (see `SubagentRunState.init(result:)` in `TranscriptRow`), or from
/// the worker session's own summary anywhere the session is what we have.
enum SubagentRunState: Equatable {
    case running, done, failed

    /// A worker session's lifecycle mapped onto the three states. Subagents run one turn: once
    /// that turn stops at `.awaitingInput`, the worker is done rather than an interactive chat
    /// waiting for another prompt.
    init(summary: SessionSummary) {
        switch summary.status {
        case .error, .interrupted: self = .failed
        case .finished, .awaitingInput: self = .done
        default: self = .running
        }
    }

    var label: String {
        switch self {
        case .running: "Working"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    var isRunning: Bool { if case .running = self { true } else { false } }

    /// Status tint: done/failed reuse the shared palette so they match the rest of the app;
    /// a still-running subagent glows in the orchestra gold.
    func color(_ palette: AppPalette) -> Color {
        switch self {
        case .running: AppTheme.orchestra
        case .done: palette.success
        case .failed: palette.danger
        }
    }
}

/// A small leading status glyph for a subagent — a gold spinner while it works, a green
/// check or red cross once it settles.
struct SubagentStatusGlyph: View {
    @Environment(\.appPalette) private var palette
    let state: SubagentRunState

    var body: some View {
        Group {
            switch state {
            case .running: ProgressView().controlSize(.mini).tint(AppTheme.orchestra)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.success)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(palette.danger)
            }
        }
        .font(.caption)
        .frame(width: 16)
    }
}

/// A status pill (spinner / check / cross + word) for the header of a subagent card.
struct SubagentStatusChip: View {
    @Environment(\.appPalette) private var palette
    let state: SubagentRunState

    var body: some View {
        HStack(spacing: 4) {
            SubagentStatusGlyph(state: state).frame(width: 14)
            Text(state.label)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(state.color(palette))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(state.color(palette).opacity(0.14), in: Capsule())
    }
}

/// How a set of worker sessions is doing, as counts — what the Subagents panel puts in its
/// header and what the composer's working bar reports while a fan-out is in flight.
///
/// `Sendable`/`Equatable` so it can drive a SwiftUI `.animation(_:value:)` without re-deriving.
struct SubagentProgress: Equatable, Sendable {
    var running = 0
    var done = 0
    var failed = 0
    /// Workers blocked on the *user* — a pending approval or an unanswered question. They're
    /// counted in `running` as well (they haven't finished); this is the subset that won't move
    /// until someone looks at them, which is the one thing worth interrupting for.
    var blocked = 0

    var total: Int { running + done + failed }
    var settled: Int { done + failed }
    /// Whether anything is still in flight — the composer bar's whole reason to exist.
    var isActive: Bool { running > 0 }

    /// Completion as a 0…1 fraction for a determinate bar. Nil when there's nothing to report,
    /// so the caller shows a spinner rather than an empty bar.
    var fraction: Double? {
        guard total > 0 else { return nil }
        return Double(settled) / Double(total)
    }

    /// "3 working · 2 done" — only the non-zero parts, so a settled wave doesn't claim workers
    /// it doesn't have.
    var summary: String {
        var parts: [String] = []
        if running > 0 { parts.append("\(running) working") }
        if done > 0 { parts.append("\(done) done") }
        if failed > 0 { parts.append("\(failed) failed") }
        if parts.isEmpty { parts.append("no subagents") }
        return parts.joined(separator: " · ")
    }

    /// Every worker in the list, whenever it ran.
    init(_ summaries: [SessionSummary]) {
        for summary in summaries {
            switch SubagentRunState(summary: summary) {
            case .running:
                running += 1
                if summary.needsAttention { blocked += 1 }
            case .done: done += 1
            case .failed: failed += 1
            }
        }
    }

    private init() {}

    /// Just the wave still in flight: the workers created at or after the *earliest* one that's
    /// still running. A long-lived chat accumulates every worker it ever spawned, and counting
    /// those would report "2 working · 47 done" for a fan-out of three — a progress number that
    /// only ever goes up is no progress number at all.
    ///
    /// Returns an all-zero (inactive) progress when nothing is running.
    static func currentWave(_ summaries: [SessionSummary]) -> SubagentProgress {
        let running = summaries.filter { SubagentRunState(summary: $0).isRunning }
        guard let start = running.map(\.createdAt).min() else { return SubagentProgress() }
        return SubagentProgress(summaries.filter { $0.createdAt >= start })
    }
}

/// A worker whose persisted lock lifecycle still contains a `.waiting` path. Orchestra records
/// lock events in each worker transcript even though the supervisor owns the actual lock, so this
/// is a durable UI fallback when the lock queue's transient worker-keyed banner state is reconciled
/// under the supervisor id.
struct SubagentLockWaitPresentation: Equatable, Identifiable, Sendable {
    let id: SessionID
    let title: String
    let paths: [String]

    init?(summary: SessionSummary, lockEvents: [NoteLock]) {
        var waiting: Set<String> = []
        for event in lockEvents {
            switch event.state {
            case .waiting: waiting.formUnion(event.paths)
            case .acquired, .released: waiting.subtract(event.paths)
            }
        }
        guard !waiting.isEmpty else { return nil }
        id = summary.id
        title = summary.title
        paths = waiting.sorted()
    }
}
