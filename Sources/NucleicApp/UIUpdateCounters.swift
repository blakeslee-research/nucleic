import Foundation
import NucleicCore
import Observation
import os

/// Body-evaluation and cell-update counters for the main-thread saturation investigation.
///
/// `MainThreadSaturationReporter` says the main thread is busy; it cannot say *which* SwiftUI
/// bodies are re-running per published fold. These counters can: each hook site (root, sidebar
/// tree and rows, session detail, transcript segment/row bodies, the AppKit transcript table's
/// cell updates and root replacements) bumps one counter, and every ``summaryInterval`` seconds a
/// single `.notice` line under `com.nucleic` / `ui-counters` logs the deltas next to the store's
/// fold generation and sidebar-snapshot assignments, so
///
///     log show --predicate 'subsystem == "com.nucleic" AND category == "ui-counters"'
///
/// reads as "N sidebar row bodies and M segment bodies per K folds".
///
/// Off by default and free when off: ``enabled`` is a `static let` read from the
/// `NucleicUIUpdateCounters` user default exactly once, and every ``hit(_:)`` is that one
/// Bool test. Turn it on with
/// `defaults write <bundle id> NucleicUIUpdateCounters -bool YES` and relaunch.
///
/// Counters are bumped from SwiftUI body evaluation and AppKit callbacks (all on the main
/// thread in practice, but `body` is nonisolated in places), so storage is lock-protected rather
/// than assumed main-actor.
enum UIUpdateCounters {
    /// One monotonic counter per instrumented site. The raw value indexes the storage array;
    /// ``label`` is the key in the log line.
    enum Counter: Int, CaseIterable {
        /// `RootView.body`.
        case rootBody
        /// The sidebar's `projectTree` builder.
        case projectTree
        /// `RootView.sessionRow(_:)` invocations — one per row per tree pass.
        case sidebarRowBuild
        /// `SidebarEquatableRow.body` — rows whose equality key actually changed.
        case sidebarRowBody
        /// `SessionRow.body`.
        case sessionRowBody
        /// `SessionDetailView.body`.
        case sessionDetailBody
        /// `TranscriptRenderSegmentView.body` (eager/short-history path and table cell content).
        case transcriptSegmentBody
        /// `TranscriptRow.body`.
        case transcriptRowBody
        /// `TranscriptTableView.updateNSView` calls (every SwiftUI update of the representable).
        case tableUpdate
        /// `Coordinator.apply` passes that got past the unchanged-ids/unchanged-revision early
        /// return.
        case tableApply
        /// Hosted cell root replacements (`HostingCell.present` that rebuilt the root view).
        case tableCellReplace
        /// `HostingCell.present` calls skipped because the row's identity and revision matched.
        case tableCellSkip
        /// A geometry/preference callback that assigned a changed value.
        case geometryWrite
        /// A geometry/preference callback whose value already matched state, so no write happened.
        case geometryWriteSkipped
        /// `SidebarSessionContextMenu.body` — a row's context menu being built. The row builder only
        /// constructs the (lazy) view; this should stay near zero unless the user right-clicks.
        case sidebarMenuBody
        // Dependency probe (see ``watchRootDependencies(store:panels:)``): how many times each
        // observable input of `RootView` changed in the window. Compare with `root` and `tree`: a
        // dependency whose count tracks them is what re-runs the window.
        /// `AppStore.openSession` — replaced on every streamed event (`Session.lastSeq`).
        case rootDepOpenSession
        /// `AppStore.summaries` — rewritten on every transcript event.
        case rootDepSummaries
        /// `AppStore.projection` — replaced by every accepted fold.
        case rootDepProjection
        /// `AppStore.meshPeers` — a peer's presence card.
        case rootDepMeshPeers
        /// `AppStore.projects`.
        case rootDepProjects
        /// The selection: `openSessionID`, `openHostID`, `openProjectID`, the pending chats, the
        /// project and pull-request pages.
        case rootDepNav
        /// `AppStore.sidebarPresentation` — a snapshot assignment (the window title/accent ride on it).
        case rootDepSnapshot
        /// The banners and sheets: `lastError`, the read-only notice, the conflict and key-sharing
        /// prompts, the quick to-do sheets.
        case rootDepNotices
        /// The sidebar header's badges: `deadlockedSessions`, `needsAttentionBadgeCount`.
        case rootDepBadges
        /// `AppStore.sessionsWaitingForAccess` — each row's hourglass reads it.
        case rootDepLocks
        /// `PanelLayoutStore.hasVMMonitor` — the panel layout changing.
        case rootDepPanels
        /// The 60 s collapse tick assigning `sidebarCollapseNow`.
        case rootDepTick

        var label: String {
            switch self {
            case .rootBody: "root"
            case .projectTree: "tree"
            case .sidebarRowBuild: "rowBuild"
            case .sidebarRowBody: "rowBody"
            case .sessionRowBody: "sessionRow"
            case .sessionDetailBody: "detail"
            case .transcriptSegmentBody: "segment"
            case .transcriptRowBody: "row"
            case .tableUpdate: "tableUpdate"
            case .tableApply: "tableApply"
            case .tableCellReplace: "cellReplace"
            case .tableCellSkip: "cellSkip"
            case .geometryWrite: "geoWrite"
            case .geometryWriteSkipped: "geoSkip"
            case .sidebarMenuBody: "menuBody"
            case .rootDepOpenSession: "root_dep_openSession"
            case .rootDepSummaries: "root_dep_summaries"
            case .rootDepProjection: "root_dep_projection"
            case .rootDepMeshPeers: "root_dep_meshPeers"
            case .rootDepProjects: "root_dep_projects"
            case .rootDepNav: "root_dep_nav"
            case .rootDepSnapshot: "root_dep_snapshot"
            case .rootDepNotices: "root_dep_notices"
            case .rootDepBadges: "root_dep_badges"
            case .rootDepLocks: "root_dep_locks"
            case .rootDepPanels: "root_dep_panels"
            case .rootDepTick: "root_dep_tick"
            }
        }
    }

    /// The user default that turns the counters on. Read once, at first use.
    static let defaultsKey = "NucleicUIUpdateCounters"

    /// Seconds between summary lines.
    static let summaryInterval: TimeInterval = 10

    /// Whether counting is on. A `static let`, so the read happens once per process and every
    /// hook is a single Bool test when it is off.
    static let enabled: Bool = UserDefaults.standard.bool(forKey: defaultsKey)

    /// Counts one occurrence. Call at the top of a `body` as `let _ = UIUpdateCounters.hit(.x)`
    /// (a bare call is a `Void` expression a `@ViewBuilder` rejects).
    @inline(__always)
    @discardableResult
    static func hit(_ counter: Counter) -> Bool {
        guard enabled else { return false }
        storage.increment(counter)
        return true
    }

    /// Whether a geometry or preference callback's `new` value differs from the state it would
    /// overwrite — the compare-before-assign guard (`if UIUpdateCounters.changed(h, new) { h = new }`),
    /// so an unchanged width or height writes no `@State` and invalidates nothing. Counts the
    /// outcome (`geometryWrite` / `geometryWriteSkipped`) when counting is on; the comparison itself
    /// runs either way, because it is the containment.
    @inline(__always)
    static func changed<Value: Equatable>(_ current: Value, _ new: Value) -> Bool {
        let differs = current != new
        hit(differs ? .geometryWrite : .geometryWriteSkipped)
        return differs
    }

    // MARK: RootView dependency probe

    /// Names what re-runs `RootView.body`, and the sidebar tree it hosts.
    ///
    /// `root` and `tree` say *how often* the window's body ran; they cannot say *why*. SwiftUI
    /// re-runs a body when any observable property it read changes, and `RootView` reads a long
    /// tail of them directly and through helpers (`windowTitle`, `palette`, `projectSummary`,
    /// `openSessionHasWorkers`, the row builders). This registers one Observation one-shot per
    /// input, over the same accessor the view reads, and bumps that input's `root_dep_*` counter
    /// each time it changes (re-armed after every change, so a hot input costs one hop per change
    /// and a quiet one costs nothing).
    ///
    /// Read the line as a comparison, not a sum: `root=+18 root_dep_projection=+13` says the
    /// projection's fold is what runs the window; `root=+1 root_dep_projection=+13` says it no
    /// longer does. An input that changes a lot without `root` moving is read by no body that
    /// matters. `root_dep_tick` counts the 60 s `@State` write directly, since that one is not an
    /// observable.
    ///
    /// Idempotent and a no-op when counting is off. Arming is deferred a couple of seconds so the
    /// first reads (the sidebar snapshot's lazy derivation among them) are not counted as changes.
    @MainActor
    @discardableResult
    static func watchRootDependencies(store: AppStore, panels: PanelLayoutStore) -> Bool {
        guard enabled, !rootProbeStarted else { return false }
        rootProbeStarted = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            rootProbeReaders = [
                .rootDepOpenSession: { _ = store.openSession },
                .rootDepSummaries: { _ = store.summaries },
                .rootDepProjection: { _ = store.projection },
                .rootDepMeshPeers: { _ = store.meshPeers },
                .rootDepProjects: { _ = store.projects },
                .rootDepNav: {
                    _ = store.openSessionID
                    _ = store.openHostID
                    _ = store.openProjectID
                    _ = store.openPendingNewChat
                    _ = store.openPendingHydrangea
                    _ = store.openProjectPullRequests
                    _ = store.openPullRequestDetail
                },
                .rootDepSnapshot: { _ = store.sidebarPresentation },
                .rootDepNotices: {
                    _ = store.lastError
                    _ = store.dataRootReadOnlyNotice
                    _ = store.pendingConflict
                    _ = store.projectKeySharingRequest
                    _ = store.quickTodoPresented
                    _ = store.editingTodoID
                },
                .rootDepBadges: {
                    _ = store.deadlockedSessions
                    _ = store.needsAttentionBadgeCount
                },
                .rootDepLocks: { _ = store.sessionsWaitingForAccess },
                .rootDepPanels: { _ = panels.hasVMMonitor },
            ]
            for counter in Array(rootProbeReaders.keys) { armRootProbe(counter) }
        }
        return true
    }

    /// One probe's registration: read the input under Observation tracking, count its next change,
    /// and register again. The change callback runs where the mutation does, so it only counts and
    /// hops; the re-read (which sees the new value, as it must) happens on the main actor.
    @MainActor
    private static func armRootProbe(_ counter: Counter) {
        guard let read = rootProbeReaders[counter] else { return }
        withObservationTracking {
            read()
        } onChange: {
            hit(counter)
            Task { @MainActor in armRootProbe(counter) }
        }
    }

    @MainActor private static var rootProbeStarted = false
    @MainActor private static var rootProbeReaders: [Counter: @MainActor () -> Void] = [:]

    // MARK: Summary

    /// Starts the periodic summary line. Idempotent, and a no-op when counting is off.
    ///
    /// - Parameter publishState: the store's `(foldGeneration, sidebarAssignments)` — read on the
    ///   main actor at each tick, so a line correlates body counts with how many folds and sidebar
    ///   snapshot assignments the same window saw.
    @MainActor
    static func start(publishState: @escaping @MainActor () -> (foldGeneration: Int, sidebarAssignments: Int)) {
        guard enabled, summaryTask == nil else { return }
        let log = Logger(subsystem: "com.nucleic", category: "ui-counters")
        log.notice("ui-counters enabled; one summary line every \(Int(summaryInterval), privacy: .public)s")
        summaryTask = Task { @MainActor in
            var previous = storage.snapshot()
            var previousPublish = publishState()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(summaryInterval))
                let current = storage.snapshot()
                let publish = publishState()
                let line = summaryLine(
                    previous: previous, current: current,
                    previousPublish: previousPublish, publish: publish)
                log.notice("\(line, privacy: .public)")
                previous = current
                previousPublish = publish
            }
        }
    }

    /// `ui-counters 10s fold=4210(+37) sidebarAssign=812(+1) root=…(+…) …` — absolute value, then
    /// the delta over the window in parentheses. Pure, so the format is checkable without a run
    /// loop.
    static func summaryLine(
        previous: [Int], current: [Int],
        previousPublish: (foldGeneration: Int, sidebarAssignments: Int),
        publish: (foldGeneration: Int, sidebarAssignments: Int)
    ) -> String {
        var parts = [
            "ui-counters \(Int(summaryInterval))s",
            "fold=\(publish.foldGeneration)(+\(publish.foldGeneration - previousPublish.foldGeneration))",
            "sidebarAssign=\(publish.sidebarAssignments)(+\(publish.sidebarAssignments - previousPublish.sidebarAssignments))",
        ]
        for counter in Counter.allCases {
            let now = current[counter.rawValue]
            parts.append("\(counter.label)=\(now)(+\(now - previous[counter.rawValue]))")
        }
        return parts.joined(separator: " ")
    }

    @MainActor private static var summaryTask: Task<Void, Never>?

    private static let storage = Storage()

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var values = [Int](repeating: 0, count: Counter.allCases.count)

        func increment(_ counter: Counter) {
            lock.lock()
            values[counter.rawValue] &+= 1
            lock.unlock()
        }

        func snapshot() -> [Int] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }
}
