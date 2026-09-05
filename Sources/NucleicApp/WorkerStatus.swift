import NucleicCore
import NucleicProjection
import SwiftUI

// The shared status vocabulary for delegated work. The transcript's worker cards spoke it
// first (Working / Done / Failed in the orchestra gold); the Workers panel and the composer's
// working bar now say the same thing about the same workers, so the three surfaces can't drift
// into three different words for one state.

/// The lifecycle state of a spawned worker — from its `nucleic_worker` tool result inside a
/// transcript card (see `WorkerRunState.init(result:)` in `TranscriptRow`), or from the worker
/// session's projected row anywhere the session is what we have.
///
/// This is the *presentation* spelling of `NucleicWorkerRunState`: the derivation itself lives in
/// the projection, once, so every surface — this Mac's chats and a peer's alike — reads the same
/// state for the same worker. Only the glyphs, words and colours are here.
///
/// The provider's own `Task`/`Agent` subagents borrow this vocabulary too. They aren't workers —
/// they have no session of ours to look at — but Working / Done / Failed is the same three-state
/// question about them, and one word per state across both card kinds is the point.
enum WorkerRunState: Equatable {
    case waiting, running, monitoring, done, failed
    /// No projected row for this worker at all — a plan card naming a worker the projection
    /// doesn't carry (never spawned, already deleted, or on a Mac that isn't reporting). Distinct
    /// from every live state on purpose: reading "no row" as `.running` is what left a plan card
    /// claiming "Working" forever for a worker that was never going to report.
    case unknown

    /// The projection's derivation, mapped onto the presentation states.
    ///
    /// `.blocked` — a worker stopped on a question or an approval — folds into `.running` here:
    /// it hasn't reported, and the cards that read this vocabulary ask "is this worker still
    /// working?". The *reason* it isn't moving is carried separately, by
    /// `NucleicWorkerNode.statusLabel`, which the Workers panel shows instead of the bare word.
    init(_ projected: NucleicWorkerRunState) {
        switch projected {
        case .queued: self = .waiting
        case .running, .blocked: self = .running
        case .monitoring: self = .monitoring
        case .done: self = .done
        case .failed: self = .failed
        }
    }

    /// A worker session's lifecycle, straight from its projected row. Workers run one turn: once
    /// that turn stops at `.awaitingInput`, the worker is done rather than an interactive chat
    /// waiting for another prompt.
    ///
    /// The exception is a turn that ended with a `nucleic_monitor` watch armed
    /// (`TurnDisposition.waitingBackground`): the worker stopped *in order to* be re-invoked when
    /// the watch fires, so its answer is still being written. Reading that stop as "Done" told the
    /// panel — and, through the same vocabulary, the supervisor — that a worker had reported before
    /// it had, which is why `.monitoring` is its own state rather than a flavour of `.done`.
    ///
    /// "Hasn't begun yet" no longer needs an in-memory queue map from this side: the owner stamps
    /// `SessionStatus.queued` into every prepared or parked worker it publishes (design §10.3), so
    /// a sequence step gated on its predecessor reads `.waiting` on a viewer too.
    init(row: NucleicSessionRow) {
        self.init(NucleicWorkerRunState(row: row))
    }

    var label: String {
        switch self {
        case .waiting: "Waiting"
        case .running: "Working"
        case .monitoring: "Monitoring"
        case .done: "Done"
        case .failed: "Failed"
        case .unknown: "Unknown"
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
        // An unknown worker isn't settled either — nothing has reported about it at all, and
        // counting it as finished would be the same lie in the other direction.
        case .waiting, .running, .monitoring, .unknown: false
        }
    }

    /// Status tint: done/failed reuse the shared palette so they match the rest of the app;
    /// a still-running worker glows in the orchestra gold, and a queued one is muted — it is
    /// the one state where nothing is happening yet. Monitoring keeps the gold: it's a live
    /// worker mid-answer, and tinting it like a settled one is the confusion this state exists
    /// to prevent.
    func color(_ palette: AppPalette) -> Color {
        switch self {
        case .waiting, .unknown: AppTheme.softText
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
            // Nothing is known about this worker — say so, rather than borrowing a live glyph.
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(AppTheme.softText)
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
/// The counting, the current-wave chaining and the "3 working · 1 waiting · 2 done" line all
/// live in `NucleicWorkerProgress` now: derived once, in the projection, from the same worker
/// nodes these surfaces draw, so a peer's fan-out is counted exactly like this Mac's. Kept under
/// the Mac-side name so the panel header and the composer bar read as they did.
///
/// "Hasn't begun yet" no longer needs `AppStore.orchestraQueuedWorkers` passed in beside the
/// workers: the owner stamps `SessionStatus.queued` into every prepared or parked worker it
/// publishes (design §10.3), so the state is in the row a viewer already has.
typealias WorkerProgress = NucleicWorkerProgress

/// A worker whose persisted lock lifecycle still contains a `.waiting` path. Orchestra records
/// lock events in each worker transcript even though the supervisor owns the actual lock, so this
/// is a durable UI fallback when the lock queue's transient worker-keyed banner state is reconciled
/// under the supervisor id.
struct WorkerLockWaitPresentation: Equatable, Identifiable, Sendable {
    let id: SessionID
    let title: String
    let paths: [String]

    /// Keyed off the worker's projected row — the same node the panel and the composer bar draw
    /// — so the banner names the worker from one place. The events themselves stay a local read
    /// (`AppStore.workerLockEvents`): lock lifecycle isn't published on the mesh, so a peer's
    /// worker simply has none and this returns nil.
    init?(row: NucleicSessionRow, lockEvents: [NoteLock]) {
        var waiting: Set<String> = []
        for event in lockEvents {
            switch event.state {
            case .waiting: waiting.formUnion(event.paths)
            case .acquired, .released: waiting.subtract(event.paths)
            }
        }
        guard !waiting.isEmpty else { return nil }
        id = row.sessionID
        title = row.title
        paths = waiting.sorted()
    }
}
