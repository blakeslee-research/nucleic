import Foundation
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
