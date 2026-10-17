import Foundation
import HydrangeaProtocol
import NucleicCore
import Observation

/// Drives one trace timeline: the `TraceViewerState` plus the timeline built from it.
///
/// Thin on purpose. What to load, how a live batch merges with the history, and what the screen
/// says all live in `TraceViewerModel.swift`; this class only runs the sequence the plan asks for
/// (subscribe to the live stream *first*, then query the history, then merge what streams in by
/// cursor) and republishes the timeline.
@MainActor
@Observable
final class TraceTimelineController {
    private(set) var state = TraceViewerState()
    private(set) var timeline = TraceTimeline.build(overview: TraceViewerOverview(), events: [])

    /// Shell Viewer rows to show while the session's `nash_event` rows are not imported yet.
    @ObservationIgnored var legacyRows: () -> [TraceLegacyRow] = { [] }
    @ObservationIgnored private var source: (any TraceViewerSource)?
    @ObservationIgnored private var sessionID: SessionID?
    @ObservationIgnored private var overviewDirty = false

    var filter: TraceViewerFilter {
        get { state.filter }
        set {
            state.filter = newValue
            rebuild()
        }
    }

    /// Open `sessionID` and follow it until the surrounding task is cancelled.
    func run(sessionID: SessionID?, source: (any TraceViewerSource)?) async {
        self.sessionID = sessionID
        self.source = source
        var fresh = TraceViewerState()
        fresh.filter = state.filter
        guard let sessionID else {
            fresh.availability = .noSession
            publish(fresh)
            return
        }
        guard let source else {
            fresh.availability = .nodeUnavailable
            publish(fresh)
            return
        }
        fresh.availability = .loading
        publish(fresh)

        // The live stream first, so nothing recorded while the history query runs is lost; the
        // ledger drops the overlap by cursor.
        let stream = source.traceEnabled ? await source.liveEvents(sessionID: sessionID) : nil
        var loaded = fresh
        await TraceViewerLoader.load(source: source, sessionID: sessionID, into: &loaded)
        guard !Task.isCancelled else { return }
        publish(loaded)
        guard let stream, loaded.availability == .ready else { return }

        let refresher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await self?.refreshOverviewIfNeeded()
            }
        }
        defer { refresher.cancel() }
        for await batch in stream {
            guard !Task.isCancelled else { break }
            state.applyLive(batch)
            overviewDirty = true
            rebuild()
        }
    }

    /// Reload everything (the toolbar's refresh): history and overview, keeping the filter.
    func reload() async {
        guard let source, let sessionID else { return }
        var reloaded = TraceViewerState()
        reloaded.filter = state.filter
        await TraceViewerLoader.load(source: source, sessionID: sessionID, into: &reloaded)
        publish(reloaded)
    }

    func loadOlder() async {
        guard let source, let sessionID, !state.isLoadingOlder else { return }
        state.isLoadingOlder = true
        var next = state
        await TraceViewerLoader.loadOlder(source: source, sessionID: sessionID, into: &next)
        next.isLoadingOlder = false
        // Live batches that arrived while the page loaded are already in `state`; merge both.
        next.applyLive(state.ledger.events)
        publish(next)
    }

    private func refreshOverviewIfNeeded() async {
        guard overviewDirty, let source, let sessionID else { return }
        overviewDirty = false
        var next = state
        await TraceViewerLoader.refreshOverview(source: source, sessionID: sessionID, into: &next)
        state.applyOverview(next.overview)
        rebuild()
    }

    private func publish(_ next: TraceViewerState) {
        state = next
        rebuild()
    }

    private func rebuild() {
        timeline = state.timeline(legacyRows: legacyRows())
    }
}
