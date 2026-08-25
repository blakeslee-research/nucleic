import NucleicCore
import SwiftUI

// The shared status vocabulary for delegated work. The transcript's worker cards spoke it
// first (Working / Done / Failed in the orchestra gold); the Workers panel and the composer's
// working bar now say the same thing about the same workers, so the three surfaces can't drift
// into three different words for one state.

/// The lifecycle state of a spawned worker — from its `nucleic_worker` tool result inside a
/// transcript card (see `WorkerRunState.init(result:)` in `TranscriptRow`), or from the worker
/// session's own summary anywhere the session is what we have.
///
/// The provider's own `Task`/`Agent` subagents borrow this vocabulary too. They aren't workers —
/// they have no session of ours to look at — but Working / Done / Failed is the same three-state
/// question about them, and one word per state across both card kinds is the point.
enum WorkerRunState: Equatable {
    case waiting, running, monitoring, done, failed

    /// A worker session's lifecycle mapped onto the states. Workers run one turn: once
    /// that turn stops at `.awaitingInput`, the worker is done rather than an interactive chat
    /// waiting for another prompt.
    ///
    /// The exception is a turn that ended with a `nucleic_monitor` watch armed
    /// (`TurnDisposition.waitingBackground`): the worker stopped *in order to* be re-invoked when
    /// the watch fires, so its answer is still being written. Reading that stop as "Done" told the
    /// panel — and, through the same vocabulary, the supervisor — that a worker had reported before
    /// it had, which is why `.monitoring` is its own state rather than a flavour of `.done`.
    ///
    /// `isQueued` is the store's answer to "has this worker's turn actually begun?"
    /// (`AppStore.orchestraQueuedWorkers`) and outranks the session's own status, because a
    /// prepared worker is stamped `.running` from creation — a sequence step gated on its
    /// predecessor and a spawn parked on the concurrency cap both look mid-turn otherwise. That
    /// map is in-memory, so it is empty after a relaunch; a worker the previous process left behind
    /// reads `.failed` instead, because `AppStore.isOrphanedOrchestraWorker` settles it
    /// `.interrupted` at launch rather than leaving it to masquerade as a finished run.
    init(summary: SessionSummary, isQueued: Bool = false) {
        if isQueued { self = .waiting; return }
        switch summary.status {
        case .error, .interrupted: self = .failed
        case .finished, .awaitingInput:
            self = summary.disposition == .waitingBackground ? .monitoring : .done
        default: self = .running
        }
    }

    var label: String {
        switch self {
        case .waiting: "Waiting"
        case .running: "Working"
        case .monitoring: "Monitoring"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    var isRunning: Bool { if case .running = self { true } else { false } }

    /// Queued: the worker exists and is going to run, but nothing of it is moving yet.
    var isWaiting: Bool { if case .waiting = self { true } else { false } }

    /// Between turns on a background watch it armed. Not running — nothing of it is executing —
    /// but emphatically not settled either: another turn is coming when the watch fires.
    var isMonitoring: Bool { if case .monitoring = self { true } else { false } }

    /// Whether the worker has reported back, either way — the counterpart to `isRunning` that a
    /// progress count wants, since a waiting worker is neither running nor settled.
    var isSettled: Bool {
        switch self {
        case .done, .failed: true
        case .waiting, .running, .monitoring: false
        }
    }

    /// Status tint: done/failed reuse the shared palette so they match the rest of the app;
    /// a still-running worker glows in the orchestra gold, and a queued one is muted — it is
    /// the one state where nothing is happening yet. Monitoring keeps the gold: it's a live
    /// worker mid-answer, and tinting it like a settled one is the confusion this state exists
    /// to prevent.
    func color(_ palette: AppPalette) -> Color {
        switch self {
        case .waiting: AppTheme.softText
        case .running, .monitoring: AppTheme.orchestra
        case .done: palette.success
        case .failed: palette.danger
        }
    }
}

/// A small leading status glyph for a worker — a muted hourglass while it waits its turn, a
/// gold spinner while it works, gold binoculars while it sits on a watch, a green check or red
/// cross once it settles.
struct WorkerStatusGlyph: View {
    @Environment(\.appPalette) private var palette
    let state: WorkerRunState

    var body: some View {
        Group {
            switch state {
            case .waiting: Image(systemName: "hourglass").foregroundStyle(AppTheme.softText)
            case .running: ProgressView().controlSize(.mini).tint(AppTheme.orchestra)
            // Static, unlike the working spinner: nothing is executing between watch events, and
            // a spinner would claim otherwise. The same glyph the monitor's own notes carry.
            case .monitoring: Image(systemName: "binoculars").foregroundStyle(AppTheme.orchestra)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.success)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(palette.danger)
            }
        }
        .font(.caption)
        .frame(width: 16)
    }
}

/// A status pill (spinner / check / cross + word) for the header of a worker card.
struct WorkerStatusChip: View {
    @Environment(\.appPalette) private var palette
    let state: WorkerRunState

    var body: some View {
        HStack(spacing: 4) {
            WorkerStatusGlyph(state: state).frame(width: 14)
            Text(state.label)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(state.color(palette))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(state.color(palette).opacity(0.14), in: Capsule())
    }
}

/// How a set of worker sessions is doing, as counts — what the Workers panel puts in its
/// header and what the composer's working bar reports while a fan-out is in flight.
///
/// `Sendable`/`Equatable` so it can drive a SwiftUI `.animation(_:value:)` without re-deriving.
struct WorkerProgress: Equatable, Sendable {
    var running = 0
    /// Workers that exist but haven't begun — a sequence step still gated on its predecessor, or
    /// a spawn parked on the concurrency cap. Kept apart from `running` because conflating the
    /// two is what made a chain of five with one step live report six workers in parallel.
    var waiting = 0
    /// Workers sitting between turns on a background watch they armed. Counted apart from both
    /// `running` (nothing of them is executing) and `done` (another turn is coming), because
    /// folding them into either is exactly the misreport this state exists to prevent.
    var monitoring = 0
    var done = 0
    var failed = 0
    /// Workers blocked on the *user* — a pending approval or an unanswered question. They're
    /// counted in `running` as well (they haven't finished); this is the subset that won't move
    /// until someone looks at them, which is the one thing worth interrupting for.
    var blocked = 0

    var total: Int { running + waiting + monitoring + done + failed }
    var settled: Int { done + failed }
    /// Whether anything is still in flight — the composer bar's whole reason to exist. A wave
    /// whose only un-settled workers are queued is still in flight: the turn is blocked on them,
    /// and the same goes for one parked on a watch.
    var isActive: Bool { running > 0 || waiting > 0 || monitoring > 0 }

    /// Completion as a 0…1 fraction for a determinate bar. Nil when there's nothing to report,
    /// so the caller shows a spinner rather than an empty bar.
    var fraction: Double? {
        guard total > 0 else { return nil }
        return Double(settled) / Double(total)
    }

    /// "3 working · 1 waiting · 2 done" — only the non-zero parts, so a settled wave doesn't
    /// claim workers it doesn't have.
    var summary: String {
        var parts: [String] = []
        if running > 0 { parts.append("\(running) working") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if monitoring > 0 { parts.append("\(monitoring) monitoring") }
        if done > 0 { parts.append("\(done) done") }
        if failed > 0 { parts.append("\(failed) failed") }
        if parts.isEmpty { parts.append("no workers") }
        return parts.joined(separator: " · ")
    }

    /// Every worker in the list, whenever it ran. `queued` is `AppStore.orchestraQueuedWorkers` —
    /// the workers whose turn hasn't started yet, which their session status alone can't reveal.
    init(_ summaries: [SessionSummary], queued: Set<SessionID> = []) {
        for summary in summaries {
            switch WorkerRunState(summary: summary, isQueued: queued.contains(summary.id)) {
            case .running:
                running += 1
                if summary.needsAttention { blocked += 1 }
            case .waiting: waiting += 1
            case .monitoring: monitoring += 1
            case .done: done += 1
            case .failed: failed += 1
            }
        }
    }

    private init() {}

    /// Just the wave still in flight: the trailing run of workers whose activity chains together
    /// without a quiet gap, ending at whichever workers are still running. A long-lived chat
    /// accumulates every worker it ever spawned, and counting those would report "2 working · 47
    /// done" for a fan-out of three — a progress number that only ever goes up is no progress
    /// number at all.
    ///
    /// This is deliberately *not* "workers created at or after the earliest still-running one":
    /// under a concurrency cap, siblings spawned in the same burst settle out of order, and once
    /// the earliest-launched among them finishes, that boundary would slide past its already-done
    /// siblings and silently drop them from the count — a fan-out of five reporting "2 of 5" would
    /// reset to "0 of 2" the moment a third worker landed, with nothing having actually changed.
    /// Chaining on temporal proximity instead keeps a finished sibling in the wave as long as
    /// nothing went quiet before the next one picked up.
    ///
    /// Returns an all-zero (inactive) progress when nothing is running or queued.
    static func currentWave(_ summaries: [SessionSummary], queued: Set<SessionID> = [])
        -> WorkerProgress
    {
        let sorted = summaries.sorted { $0.createdAt < $1.createdAt }
        // A queued worker keeps the wave alive as much as a running one: a chain whose live step
        // has just reported, with the next not yet started, is still a wave in flight. So does one
        // parked on a watch — it hasn't reported, it's waiting to be woken.
        guard !sorted.isEmpty,
            sorted.contains(where: {
                let state = WorkerRunState(summary: $0, isQueued: queued.contains($0.id))
                return state.isRunning || state.isWaiting || state.isMonitoring
            })
        else { return WorkerProgress() }

        // A worker starts a new wave once its launch trails every worker seen so far by more than
        // this grace period — i.e. the fan-out went quiet before picking back up. Comfortably
        // longer than any real concurrency-queue delay between siblings spawned in one burst, but
        // short enough to still separate a genuinely later, unrelated fan-out.
        let grace: TimeInterval = 60
        var waveStart = sorted.startIndex
        var waveEnd = sorted[waveStart].updatedAt
        for index in sorted.indices.dropFirst() {
            let worker = sorted[index]
            if worker.createdAt > waveEnd.addingTimeInterval(grace) {
                waveStart = index
                waveEnd = worker.updatedAt
            } else {
                waveEnd = max(waveEnd, worker.updatedAt)
            }
        }
        return WorkerProgress(Array(sorted[waveStart...]), queued: queued)
    }
}

/// A worker whose persisted lock lifecycle still contains a `.waiting` path. Orchestra records
/// lock events in each worker transcript even though the supervisor owns the actual lock, so this
/// is a durable UI fallback when the lock queue's transient worker-keyed banner state is reconciled
/// under the supervisor id.
struct WorkerLockWaitPresentation: Equatable, Identifiable, Sendable {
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
