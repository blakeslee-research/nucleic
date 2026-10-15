import Foundation
import HydrangeaProtocol

// The trace viewer's presentation model (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.2, task A4).
//
// Everything here is a pure, `Sendable` value type: the SwiftUI view in `Sources/NucleicApp/Panels/Trace`
// holds one `TraceViewerState`, feeds it what the node's query surface returns (`TraceViewerSource`,
// a thin seam over `node.trace`), and draws `TraceTimeline`, which is built from that state and
// nothing else. That keeps the questions worth testing — where an event lands in the step spine,
// how a live batch merges with the history already loaded, what a gap or an unknown does to the
// completeness line — out of the view.

// MARK: - Source seam

/// What the viewer reads, as `HydrangeaNodeTrace` answers it (N5). A protocol so the model's loader
/// and the live merge are testable without a node; the one production conformer is
/// `HydrangeaNodeTraceViewerSource` (AppStore+HydrangeaNode.swift).
public protocol TraceViewerSource: Sendable {
    /// Whether the node is recording a trace at all (`Configuration.traceEnabled`, set from the
    /// `hydrangeaTraceEnabled` default). Off, every read answers empty.
    var traceEnabled: Bool { get }
    func overview(sessionID: SessionID) async throws -> TraceViewerOverview
    func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage
    /// Subscribe *before* the history query; the subscription is on the node's actor, hence `async`.
    func liveEvents(sessionID: SessionID) async -> AsyncStream<[HydrangeaTraceEvent]>
}

public enum TraceViewerSourceError: Error, Equatable, Sendable {
    /// This host holds the session's chain but not the project key that decrypts it.
    case keyMissing(projectUUID: String)
}

/// `HydrangeaTraceOverview` as the viewer holds it. `HydrangeaTraceOverview` has no public
/// initializer, so the model carries its own copy of the fields the screen reads.
public struct TraceViewerOverview: Sendable, Equatable {
    public var steps: [HydrangeaTraceStepIndexEntry]
    public var coverage: [HydrangeaTraceEnvironmentCoverage]
    public var completeness: HydrangeaTraceCompleteness
    public var eventCount: Int
    public var gapCount: Int
    /// Segments written by a newer build, each shown as a `gap(newerFormat)` event.
    public var unreadableSegments: Int
    /// Whether the session's `nash_event` rows are in the trace yet (§3.8 dual-read).
    public var legacyImportComplete: Bool
    /// Whether this host is producing the session right now (versus holding a sealed replica).
    public var live: Bool

    public init(
        steps: [HydrangeaTraceStepIndexEntry] = [],
        coverage: [HydrangeaTraceEnvironmentCoverage] = [],
        completeness: HydrangeaTraceCompleteness = .sealedThrough(.init(generation: 0, seq: 0)),
        eventCount: Int = 0, gapCount: Int = 0, unreadableSegments: Int = 0,
        legacyImportComplete: Bool = true, live: Bool = false
    ) {
        self.steps = steps
        self.coverage = coverage
        self.completeness = completeness
        self.eventCount = eventCount
        self.gapCount = gapCount
        self.unreadableSegments = unreadableSegments
        self.legacyImportComplete = legacyImportComplete
        self.live = live
    }
}

// MARK: - Availability

/// Which of the viewer's screens applies.
public enum TraceViewerAvailability: Sendable, Equatable {
    /// No chat is open.
    case noSession
    /// The first load has not answered yet.
    case loading
    /// `Configuration.traceEnabled` is off: nothing is recorded, so there is nothing to draw.
    case traceDisabled
    /// The node has not started (or has been torn down).
    case nodeUnavailable
    /// This Mac holds the session's trace but not the project key that decrypts it.
    case keyMissing(projectUUID: String)
    case ready
    case failed(String)
}

// MARK: - Filter

/// The viewer's kind badge: one per body type the viewer draws as a row.
public enum TraceEventKind: String, Sendable, CaseIterable, Hashable {
    case command, shellActivity, exec, write, network, credential, environment, gap, dns, unknown

    public var label: String {
        switch self {
        case .command: "Commands"
        case .shellActivity: "Shell activity"
        case .exec: "Process execs"
        case .write: "File writes"
        case .network: "Network"
        case .credential: "Credential reads"
        case .environment: "Environments"
        case .gap: "Gaps"
        case .dns: "Name lookups"
        case .unknown: "Newer kinds"
        }
    }

    /// The row's compact tag, lowercase so a column of them reads as a gutter.
    public var badge: String {
        switch self {
        case .command: "run"
        case .shellActivity: "shell"
        case .exec: "exec"
        case .write: "write"
        case .network: "net"
        case .credential: "cred"
        case .environment: "env"
        case .gap: "gap"
        case .dns: "dns"
        case .unknown: "?"
        }
    }

    /// The row kind for a body, or nil for the agent's step markers, which are the spine rather
    /// than rows.
    public static func of(_ body: HydrangeaTraceBody) -> TraceEventKind? {
        switch body {
        case .agentStep: nil
        case .shellCommand: .command
        case .shellActivity: .shellActivity
        case .processExec: .exec
        case .fileWrite: .write
        case .networkConnect: .network
        case .credentialRead: .credential
        case .environment: .environment
        case .gap: .gap
        case .nameResolution: .dns
        case .unknown: .unknown
        }
    }
}

/// Narrows the loaded events client-side. Steps and gaps are never filtered out: the spine stays
/// whole so a filter reads as "nothing of this kind in step 3", not as step 3 vanishing.
public struct TraceViewerFilter: Sendable, Equatable {
    public var hiddenKinds: Set<TraceEventKind> = []
    /// Only rows the gate refused (`denied`) or would have refused (`wouldDeny`).
    public var refusalsOnly = false
    /// An environment id from the coverage list.
    public var environmentID: String?
    public var text = ""

    public init() {}

    public var isActive: Bool {
        !hiddenKinds.isEmpty || refusalsOnly || environmentID != nil
            || !text.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

// MARK: - Ledger: history and the live tail, merged by cursor

/// The events loaded so far for one session, keyed by cursor. History pages and live batches both
/// go through ``merge(_:)``, so the overlap between them (the live stream is opened *before* the
/// history query, §4.1) is dropped by identity rather than by guessing at a boundary.
public struct TraceEventLedger: Sendable, Equatable {
    /// Most events held; past this the oldest are dropped and ``olderCursor`` points at them.
    public static let capacity = 5_000

    private var byCursor: [HydrangeaTraceCursor: HydrangeaTraceEvent] = [:]
    /// The cursor to pass as `after` to a descending query for events older than what is held.
    /// nil once the oldest event has been reached.
    public private(set) var olderCursor: HydrangeaTraceCursor?
    /// Gap events the pages reported for ranges they covered (kept even when the page's own events
    /// were filtered or dropped). Keyed by cursor, so a gap that is also in `events` counts once.
    private var gapsByCursor: [HydrangeaTraceCursor: HydrangeaTraceEvent] = [:]

    public init(capacity: Int = TraceEventLedger.capacity) { self.limit = capacity }
    private let limit: Int

    public var count: Int { byCursor.count }

    /// Everything held, oldest first.
    public var events: [HydrangeaTraceEvent] {
        byCursor.values.sorted { $0.cursor < $1.cursor }
    }

    /// Gap events held or reported by a page, oldest first.
    public var gaps: [HydrangeaTraceEvent] {
        var merged = gapsByCursor
        for (cursor, event) in byCursor { if case .gap = event.body { merged[cursor] = event } }
        return merged.values.sorted { $0.cursor < $1.cursor }
    }

    public var newest: HydrangeaTraceCursor? { byCursor.keys.max() }
    public var oldest: HydrangeaTraceCursor? { byCursor.keys.min() }

    /// Add events (a history page or a live batch). Returns how many were new.
    @discardableResult
    public mutating func merge(_ incoming: [HydrangeaTraceEvent]) -> Int {
        var added = 0
        for event in incoming where byCursor.updateValue(event, forKey: event.cursor) == nil {
            added += 1
        }
        trimIfNeeded()
        return added
    }

    /// Add a history page: its events plus the gaps it says intersect its range.
    public mutating func merge(page: HydrangeaTracePage, descending: Bool) {
        merge(page.events)
        for gap in page.gaps { gapsByCursor[gap.cursor] = gap }
        // A descending page's cursor is the oldest event it returned; an ascending page says
        // nothing about older history.
        if descending { olderCursor = page.nextCursor }
    }

    private mutating func trimIfNeeded() {
        guard byCursor.count > limit else { return }
        let drop = byCursor.keys.sorted().prefix(byCursor.count - limit)
        for cursor in drop { byCursor[cursor] = nil }
        // Everything older than the oldest kept event is now "older history".
        if let oldest = byCursor.keys.min() { olderCursor = oldest }
    }
}

// MARK: - State

/// Everything the screen needs besides the events: availability, the overview, the ledger, the
/// filter. The reducers below are the only places they change, so the view object stays thin.
public struct TraceViewerState: Sendable, Equatable {
    public var availability: TraceViewerAvailability = .noSession
    public var overview = TraceViewerOverview()
    public var ledger = TraceEventLedger()
    public var filter = TraceViewerFilter()
    public var isLoadingOlder = false

    public init() {}

    public var hasOlderHistory: Bool { ledger.olderCursor != nil }

    /// A live batch: merged by cursor, so one that overlaps the history already loaded adds only
    /// what is new.
    public mutating func applyLive(_ batch: [HydrangeaTraceEvent]) {
        ledger.merge(batch)
    }

    public mutating func applyOverview(_ overview: TraceViewerOverview) {
        self.overview = overview
    }

    public mutating func applyHistory(_ page: HydrangeaTracePage, descending: Bool) {
        ledger.merge(page: page, descending: descending)
    }

    /// The timeline for what is loaded now. `legacyRows` is the Shell Viewer's ring, used only
    /// while the session's `nash_event` rows are not imported into the trace yet.
    public func timeline(legacyRows: [TraceLegacyRow] = []) -> TraceTimeline {
        TraceTimeline.build(
            overview: overview, events: ledger.events, gaps: ledger.gaps, filter: filter,
            olderNotLoaded: hasOlderHistory,
            legacyRows: overview.legacyImportComplete ? [] : legacyRows)
    }
}

// MARK: - Loader

/// Reads a session through a ``TraceViewerSource``: availability, the overview, and the newest
/// page of history. The live stream is opened by the caller *before* this runs.
public enum TraceViewerLoader {
    /// How much history the first load takes. The ledger pages older events on demand.
    public static let initialLimit = 1_000

    public static func load(
        source: any TraceViewerSource, sessionID: SessionID, into state: inout TraceViewerState
    ) async {
        guard source.traceEnabled else {
            state.availability = .traceDisabled
            return
        }
        do {
            state.applyOverview(try await source.overview(sessionID: sessionID))
            // Newest first: a long session shows its latest steps, and "Load older" continues from
            // the oldest event held.
            let page = try await source.query(HydrangeaTraceQuery(
                sessionID: sessionID, limit: initialLimit, order: .descending))
            state.applyHistory(page, descending: true)
            state.availability = .ready
        } catch let error as TraceViewerSourceError {
            if case .keyMissing(let project) = error {
                state.availability = .keyMissing(projectUUID: project)
            }
        } catch {
            state.availability = .failed(error.localizedDescription)
        }
    }

    /// One more page of older events. Does nothing when the oldest event is already loaded.
    public static func loadOlder(
        source: any TraceViewerSource, sessionID: SessionID, into state: inout TraceViewerState
    ) async {
        guard let cursor = state.ledger.olderCursor else { return }
        do {
            let page = try await source.query(HydrangeaTraceQuery(
                sessionID: sessionID, after: cursor, limit: initialLimit, order: .descending))
            state.applyHistory(page, descending: true)
        } catch {
            state.availability = .failed(error.localizedDescription)
        }
    }

    /// Refresh the step index, coverage and completeness (cheap: N5 folds cached events).
    public static func refreshOverview(
        source: any TraceViewerSource, sessionID: SessionID, into state: inout TraceViewerState
    ) async {
        guard let overview = try? await source.overview(sessionID: sessionID) else { return }
        state.applyOverview(overview)
    }
}

// MARK: - Rows

public struct TraceBadge: Sendable, Equatable, Hashable {
    public enum Tone: Sendable, Equatable, Hashable { case neutral, info, notice, warning, danger }
    public let text: String
    public let tone: Tone
    public init(_ text: String, _ tone: Tone = .neutral) {
        self.text = text
        self.tone = tone
    }
}

/// One event, ready to draw.
public struct TraceEventRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let cursor: HydrangeaTraceCursor
    public let atMs: UInt64
    public let kind: TraceEventKind
    public let title: String
    public let detail: String?
    public let verdict: HydrangeaTraceAttribution.Verdict?
    /// `kind · id` of the environment that observed it.
    public let environment: String
    public let environmentID: String
    /// Verdict, attribution (late, overlaps, shared identity), and process-role badges.
    public let badges: [TraceBadge]
    public var isGap: Bool { kind == .gap }
    public var isRefusal: Bool { verdict == .denied || verdict == .wouldDeny }
}

/// The shell rows the Shell Viewer holds, for the "before the import finished" band.
public struct TraceLegacyRow: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let atMs: UInt64
    public let badge: String
    public let text: String

    public init(id: UInt64, atMs: UInt64, badge: String, text: String) {
        self.id = id
        self.atMs = atMs
        self.badge = badge
        self.text = text
    }

    public init(_ event: HydrashellEvent) {
        self.init(
            id: event.seq, atMs: UInt64(max(0, event.at.timeIntervalSince1970 * 1_000)),
            badge: event.kind.badge, text: event.summary)
    }

    /// The newest `limit` rows, oldest first.
    public static func rows(from events: [HydrashellEvent], limit: Int = 200) -> [TraceLegacyRow] {
        events.suffix(limit).map(TraceLegacyRow.init)
    }
}

/// A run of events that belong to no step: a turn's preamble, the gap between two steps, or
/// everything outside any turn.
public struct TraceBand: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        case preamble(turn: Int)
        case betweenSteps(turn: Int, after: Int?)
        case outsideTurn
        /// Placed nowhere: a legacy import carries no step clock.
        case imported
    }

    public let kind: Kind
    public let title: String
    public let rows: [TraceEventRow]
    public var id: String {
        switch kind {
        case .preamble(let turn): "t\(turn).pre"
        case .betweenSteps(let turn, let after): "t\(turn).after\(after.map(String.init) ?? "-")"
        case .outsideTurn: "outside"
        case .imported: "imported"
        }
    }
}

/// One step: the spine entry (tool, flags, counts) and the rows charged to it.
public struct TraceStepRow: Sendable, Equatable, Identifiable {
    public let turn: Int
    public let index: Int
    public let title: String
    public let toolName: String?
    /// "3 commands · 2 writes", from the step index's counts (all events, not only the loaded ones).
    public let summary: String
    public let flags: HydrangeaTraceStepFlags
    /// The agent reported the step's tool result as an error.
    public let toolFailed: Bool
    /// Whether the step has not closed: the agent is still in it, or the tail was interrupted.
    public let isOpen: Bool
    /// Tool-call boundaries stood in for the A4 markers (B7 accepts only the A4 basis).
    public let basisIsToolCall: Bool
    /// Events the index counts for the step (excluding the agent's own markers).
    public let indexedEvents: Int
    public let rows: [TraceEventRow]
    /// Rows the filter removed from this step.
    public let hiddenByFilter: Int
    /// Indexed events that are older than what is loaded.
    public var unloadedEvents: Int { max(0, indexedEvents - rows.count - hiddenByFilter) }
    public var id: String { "t\(turn).s\(index)" }

    public var badges: [TraceBadge] {
        var out: [TraceBadge] = []
        if toolFailed { out.append(TraceBadge("tool error", .warning)) }
        if flags.refusal { out.append(TraceBadge("refusal", .danger)) }
        if flags.outsideWorktreeWrite { out.append(TraceBadge("outside worktree", .warning)) }
        if flags.credentialRead { out.append(TraceBadge("credential", .warning)) }
        if flags.network { out.append(TraceBadge("network", .notice)) }
        if flags.gap { out.append(TraceBadge("gap", .warning)) }
        if basisIsToolCall { out.append(TraceBadge("tool-call clock", .neutral)) }
        return out
    }
}

public struct TraceTurn: Sendable, Equatable, Identifiable {
    public enum Item: Sendable, Equatable, Identifiable {
        case band(TraceBand)
        case step(TraceStepRow)
        public var id: String {
            switch self {
            case .band(let band): band.id
            case .step(let step): step.id
            }
        }
    }

    public let turn: Int
    /// Preamble, steps and between-step bands in the order they happened.
    public let items: [Item]
    public var id: Int { turn }
    public var title: String { "Turn \(turn)" }
    public var steps: [TraceStepRow] {
        items.compactMap { if case .step(let step) = $0 { step } else { nil } }
    }
}

/// One environment's coverage line.
public struct TraceCoverageRow: Sendable, Equatable, Identifiable {
    public let environment: String
    public let environmentID: String
    public let level: HydrangeaTraceCoverage.Level
    public let levelLabel: String
    /// Facet names, for the tooltip: "shellCommands, processExec, …".
    public let facets: [String]
    public let sinceMs: UInt64
    public var id: String { environment }
}

/// The header: what the reader can vouch for, and how much of it is loaded.
public struct TraceHeader: Sendable, Equatable {
    public enum Tone: Sendable, Equatable { case complete, partial, incomplete }

    public let completeness: String
    public let tone: Tone
    public let live: Bool
    public let coverage: [TraceCoverageRow]
    public let stepCount: Int
    public let eventCount: Int
    public let loadedCount: Int
    public let gapCount: Int
    public let unreadableSegments: Int
    public let legacyImportComplete: Bool
}

// MARK: - Timeline

/// The screen: header, turns (each a spine of steps with bands between), and the events that
/// belong to no turn.
public struct TraceTimeline: Sendable, Equatable {
    public let header: TraceHeader
    public let turns: [TraceTurn]
    public let outside: TraceBand?
    public let imported: TraceBand?
    /// Shell Viewer rows from before the import finished (only while it has not).
    public let legacyRows: [TraceLegacyRow]
    /// Rows the filter removed, everywhere.
    public let hiddenByFilter: Int
    /// Whether older history exists that is not loaded.
    public let olderNotLoaded: Bool

    public var isEmpty: Bool {
        turns.isEmpty && outside == nil && imported == nil && legacyRows.isEmpty
    }

    /// The row count across the whole timeline (what "visible" means to a scroll-to-latest).
    public var rowCount: Int {
        turns.reduce(0) { total, turn in
            total + turn.items.reduce(0) { sum, item in
                switch item {
                case .band(let band): sum + band.rows.count
                case .step(let step): sum + step.rows.count
                }
            }
        } + (outside?.rows.count ?? 0) + (imported?.rows.count ?? 0)
    }

    // MARK: Build

    public static func build(
        overview: TraceViewerOverview, events: [HydrangeaTraceEvent],
        gaps: [HydrangeaTraceEvent] = [], filter: TraceViewerFilter = TraceViewerFilter(),
        olderNotLoaded: Bool = false, legacyRows: [TraceLegacyRow] = []
    ) -> TraceTimeline {
        // Gaps reported by a page and the same gaps inside `events` are one gap.
        var all: [HydrangeaTraceCursor: HydrangeaTraceEvent] = [:]
        for event in events { all[event.cursor] = event }
        for gap in gaps { all[gap.cursor] = gap }
        let ordered = all.values.sorted { $0.cursor < $1.cursor }

        var hidden = 0
        var perStep: [StepKey: [TraceEventRow]] = [:]
        var hiddenPerStep: [StepKey: Int] = [:]
        var preambles: [Int: [TraceEventRow]] = [:]
        var betweens: [BetweenKey: [TraceEventRow]] = [:]
        var outside: [TraceEventRow] = []
        var imported: [TraceEventRow] = []
        var turnsSeen: Set<Int> = []
        var stepErrors: Set<StepKey> = []

        for event in ordered {
            let placement = Placement.of(event)
            if case .agentStep(let marker) = event.body {
                // The agent's markers are the spine, not rows; only a failed tool result is worth
                // carrying over, as a mark on its step.
                if marker.isError == true, case .step(let key) = placement { stepErrors.insert(key) }
                if let turn = event.attribution.turn { turnsSeen.insert(turn) }
                continue
            }
            guard let row = TraceEventRow.make(event) else { continue }
            if let turn = event.attribution.turn { turnsSeen.insert(turn) }
            let shown = row.isGap || filter.allows(row, event: event)
            switch placement {
            case .step(let key):
                if shown { perStep[key, default: []].append(row) } else { hiddenPerStep[key, default: 0] += 1 }
            case .preamble(let turn):
                if shown { preambles[turn, default: []].append(row) }
            case .between(let key):
                if shown { betweens[key, default: []].append(row) }
            case .outside:
                if shown { outside.append(row) }
            case .imported:
                if shown { imported.append(row) }
            }
            if !shown { hidden += 1 }
        }

        // The spine: every step the index lists, plus any step an event names that the index does
        // not (a step still opening, or a page loaded before the overview refreshed).
        var entries: [StepKey: HydrangeaTraceStepIndexEntry] = [:]
        for entry in overview.steps {
            let key = StepKey(turn: entry.turn, index: entry.index)
            entries[key] = entry
            turnsSeen.insert(entry.turn)
        }
        for key in perStep.keys where entries[key] == nil { turnsSeen.insert(key.turn) }
        for key in hiddenPerStep.keys where entries[key] == nil { turnsSeen.insert(key.turn) }
        for turn in preambles.keys { turnsSeen.insert(turn) }
        for key in betweens.keys { turnsSeen.insert(key.turn) }

        var stepKeys = Set(entries.keys)
        stepKeys.formUnion(perStep.keys)
        stepKeys.formUnion(hiddenPerStep.keys)

        var turns: [TraceTurn] = []
        for turn in turnsSeen.sorted() {
            var items: [TraceTurn.Item] = []
            if let rows = preambles[turn], !rows.isEmpty {
                items.append(.band(TraceBand(
                    kind: .preamble(turn: turn), title: "Before the first step", rows: rows)))
            }
            let indices = stepKeys.filter { $0.turn == turn }.map(\.index).sorted()
            var placedBetween: Set<BetweenKey> = []
            for index in indices {
                let key = StepKey(turn: turn, index: index)
                items.append(.step(stepRow(
                    key: key, entry: entries[key], rows: perStep[key] ?? [],
                    hidden: hiddenPerStep[key] ?? 0, failed: stepErrors.contains(key))))
                let betweenKey = BetweenKey(turn: turn, after: index)
                if let rows = betweens[betweenKey], !rows.isEmpty {
                    placedBetween.insert(betweenKey)
                    items.append(.band(TraceBand(
                        kind: .betweenSteps(turn: turn, after: index),
                        title: "Between step \(index) and the next", rows: rows)))
                }
            }
            // A between-steps band whose preceding step is unknown still belongs to the turn.
            for (key, rows) in betweens.sorted(by: { ($0.key.turn, $0.key.after ?? -1) < ($1.key.turn, $1.key.after ?? -1) })
            where key.turn == turn && !placedBetween.contains(key) && !rows.isEmpty {
                items.append(.band(TraceBand(
                    kind: .betweenSteps(turn: turn, after: key.after), title: "Between steps",
                    rows: rows)))
            }
            turns.append(TraceTurn(turn: turn, items: items))
        }

        return TraceTimeline(
            header: header(overview: overview, loaded: ordered.count),
            turns: turns,
            outside: outside.isEmpty ? nil : TraceBand(
                kind: .outsideTurn, title: "Outside any turn", rows: outside),
            imported: imported.isEmpty ? nil : TraceBand(
                kind: .imported, title: "Imported history (no step clock)", rows: imported),
            legacyRows: legacyRows,
            hiddenByFilter: hidden,
            olderNotLoaded: olderNotLoaded)
    }

    // MARK: Pieces

    struct StepKey: Hashable { let turn: Int; let index: Int }
    struct BetweenKey: Hashable { let turn: Int; let after: Int? }

    enum Placement: Equatable {
        case step(StepKey)
        case preamble(Int)
        case between(BetweenKey)
        case outside
        case imported

        /// Where an event lands in the spine (§2.2): its phase decides, and a phase that needs a
        /// turn but has none falls to "outside".
        static func of(_ event: HydrangeaTraceEvent) -> Placement {
            let ref = event.attribution.step
            let turn = event.attribution.turn
            if ref.basis == .legacy { return .imported }
            switch ref.phase.known {
            case .inStep:
                if let turn, let index = ref.index { return .step(StepKey(turn: turn, index: index)) }
                return .outside
            case .beforeFirstStep:
                if let turn { return .preamble(turn) }
                return .outside
            case .betweenSteps:
                if let turn { return .between(BetweenKey(turn: turn, after: ref.after)) }
                return .outside
            case .outsideTurn: return .outside
            case .unknown: return .imported
            case nil: return .outside
            }
        }
    }

    private static func stepRow(
        key: StepKey, entry: HydrangeaTraceStepIndexEntry?, rows: [TraceEventRow], hidden: Int,
        failed: Bool
    ) -> TraceStepRow {
        let tool = entry?.toolName
        let counts = entry?.counts ?? [:]
        // The index counts the agent's own markers too; the rows never include them.
        let indexed = counts.filter { $0.key != "agentStep" }.values.reduce(0, +)
        return TraceStepRow(
            turn: key.turn, index: key.index,
            title: tool.map { "step \(key.index) · \($0)" } ?? "step \(key.index)",
            toolName: tool, summary: countsSummary(counts),
            flags: entry?.flags ?? HydrangeaTraceStepFlags(), toolFailed: failed,
            isOpen: entry.map { $0.end == nil } ?? true,
            basisIsToolCall: entry?.clock?.known == .toolCall,
            indexedEvents: indexed, rows: rows, hiddenByFilter: hidden)
    }

    /// "2 commands · 1 write · 3 connects", most numerous first, markers excluded.
    static func countsSummary(_ counts: [String: Int]) -> String {
        let named: [(String, Int, String, String)] = counts.compactMap { type, count in
            guard count > 0, let kind = HydrangeaTraceBody.Kind(rawValue: type),
                kind != .agentStep
            else { return nil }
            let (one, many) = noun(for: kind)
            return (type, count, one, many)
        }
        return named.sorted { ($1.1, $0.0) < ($0.1, $1.0) }
            .map { "\($0.1) \($0.1 == 1 ? $0.2 : $0.3)" }
            .joined(separator: " · ")
    }

    private static func noun(for kind: HydrangeaTraceBody.Kind) -> (String, String) {
        switch kind {
        case .agentStep: ("marker", "markers")
        case .shellCommand: ("command", "commands")
        case .shellActivity: ("shell event", "shell events")
        case .processExec: ("exec", "execs")
        case .fileWrite: ("write", "writes")
        case .networkConnect: ("connect", "connects")
        case .credentialRead: ("credential read", "credential reads")
        case .environment: ("environment change", "environment changes")
        case .gap: ("gap", "gaps")
        case .nameResolution: ("lookup", "lookups")
        }
    }

    // MARK: Header

    static func header(overview: TraceViewerOverview, loaded: Int) -> TraceHeader {
        let (text, tone) = completenessText(overview.completeness, live: overview.live)
        return TraceHeader(
            completeness: text, tone: tone, live: overview.live,
            coverage: overview.coverage.map(coverageRow),
            stepCount: overview.steps.count, eventCount: overview.eventCount, loadedCount: loaded,
            gapCount: overview.gapCount, unreadableSegments: overview.unreadableSegments,
            legacyImportComplete: overview.legacyImportComplete)
    }

    public static func completenessText(
        _ completeness: HydrangeaTraceCompleteness, live: Bool
    ) -> (String, TraceHeader.Tone) {
        switch completeness {
        case .liveThrough:
            ("Complete — this Mac is recording the session", .complete)
        case .sealedThrough(let cursor):
            cursor.seq == 0 && cursor.generation == 0
                ? ("Nothing sealed yet", .incomplete)
                : ("Sealed through g\(cursor.generation).\(cursor.seq) — a step in flight reads unknown",
                    .partial)
        case .openTail:
            ("Open tail — events after the last one held may never have arrived", .incomplete)
        }
    }

    static func coverageRow(_ entry: HydrangeaTraceEnvironmentCoverage) -> TraceCoverageRow {
        let kind = entry.environment.kind.rawValue
        return TraceCoverageRow(
            environment: "\(kind) · \(entry.environment.id)", environmentID: entry.environment.id,
            level: entry.coverage.level, levelLabel: levelLabel(entry.coverage.level),
            facets: (entry.coverage.facets ?? []).map(\.rawValue), sinceMs: entry.sinceMs)
    }

    public static func levelLabel(_ level: HydrangeaTraceCoverage.Level) -> String {
        switch level {
        case .full: "full"
        case .kernelOnly: "kernel only"
        case .shellOnly: "shell only"
        case .partial: "partial"
        case .none: "none"
        case .unknown: "unknown"
        }
    }
}

extension TraceViewerFilter {
    fileprivate func allows(_ row: TraceEventRow, event: HydrangeaTraceEvent) -> Bool {
        if hiddenKinds.contains(row.kind) { return false }
        if refusalsOnly, !row.isRefusal { return false }
        if let environmentID, row.environmentID != environmentID { return false }
        let needle = text.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return true }
        return row.title.localizedCaseInsensitiveContains(needle)
            || (row.detail?.localizedCaseInsensitiveContains(needle) ?? false)
    }
}

// MARK: - Event rows

extension TraceEventRow {
    /// A row for `event`; nil for the agent's step markers.
    static func make(_ event: HydrangeaTraceEvent) -> TraceEventRow? {
        guard let kind = TraceEventKind.of(event.body) else { return nil }
        let (title, detail) = describe(event.body)
        let verdict = event.attribution.verdict?.known
        let env = event.attribution.environment
        return TraceEventRow(
            id: event.id, cursor: event.cursor, atMs: event.atMs, kind: kind, title: title,
            detail: detail, verdict: verdict,
            environment: "\(env.kind.rawValue) · \(env.id)", environmentID: env.id,
            badges: badges(for: event, kind: kind))
    }

    static func badges(for event: HydrangeaTraceEvent, kind: TraceEventKind) -> [TraceBadge] {
        let attribution = event.attribution
        var out: [TraceBadge] = []
        switch attribution.verdict {
        case .known(.denied): out.append(TraceBadge("denied", .danger))
        case .known(.wouldDeny): out.append(TraceBadge("would deny", .warning))
        case .known(.observed): out.append(TraceBadge("observed", .neutral))
        case .unknown(let raw): out.append(TraceBadge(raw, .neutral))
        case nil: break
        }
        let ref = attribution.step
        if ref.basis == .late { out.append(TraceBadge("late", .notice)) }
        if let overlaps = ref.overlaps, !overlaps.isEmpty {
            out.append(TraceBadge("overlaps " + overlaps.map(String.init).joined(separator: ", "), .notice))
        }
        if attribution.subject?.precision == .lockIdentity {
            out.append(TraceBadge("shared identity", .warning))
        }
        if attribution.process?.role == .agentRuntime { out.append(TraceBadge("runtime", .info)) }
        if ref.basis == .shellLineage { out.append(TraceBadge("lineage", .info)) }
        if attribution.source == .legacy { out.append(TraceBadge("imported", .neutral)) }
        if attribution.coverage.level == .partial || attribution.coverage.level == .shellOnly
            || attribution.coverage.level == .kernelOnly
        {
            // Coverage on the event itself is only worth a badge when it is short of full.
            out.append(TraceBadge("\(levelLabel(attribution.coverage.level)) coverage", .neutral))
        }
        return out
    }

    private static func levelLabel(_ level: HydrangeaTraceCoverage.Level) -> String {
        TraceTimeline.levelLabel(level)
    }

    static func describe(_ body: HydrangeaTraceBody) -> (String, String?) {
        switch body {
        case .agentStep(let step):
            return ("agent \(step.phase.rawValue)", step.toolName)
        case .shellCommand(let command):
            var parts = [command.cwd]
            if let code = command.exitCode { parts.append("exit \(code)") }
            if let ms = command.durationMs { parts.append(durationText(ms)) }
            return (command.argv.joined(separator: " "), parts.joined(separator: " · "))
        case .shellActivity(let activity):
            let what = activity.activity.rawValue
            let flow = [activity.from, activity.to, activity.target, activity.op].compactMap { $0 }
            return (flow.isEmpty ? what : "\(what) \(flow.joined(separator: " → "))",
                activity.reason ?? activity.note)
        case .processExec(let exec):
            return (exec.path, "\(exec.comm) pid \(exec.pid)" + (exec.count.map { " · ×\($0)" } ?? ""))
        case .fileWrite(let write):
            var detail = write.scope.rawValue
            if write.count > 1 { detail += " · ×\(write.count)" }
            if write.aggregated { detail += " · directory" }
            return ("\(write.op.rawValue) \(write.path)", detail)
        case .networkConnect(let connect):
            let port = connect.port.map { ":\($0)" } ?? ""
            let host = connect.hostname ?? connect.address ?? connect.family.rawValue
            var detail = connect.scope.rawValue
            if connect.hostname != nil, let address = connect.address { detail += " · \(address)\(port)" }
            if connect.hostname != nil {
                detail += " · name \(connect.hostnameBasis.rawValue)"
            }
            return ("\(host)\(port)", detail)
        case .credentialRead(let read):
            return (read.path ?? read.label ?? "credential", "via \(read.via.rawValue)"
                + (read.path != nil ? read.label.map { " · \($0)" } ?? "" : ""))
        case .environment(let environment):
            let level = TraceTimeline.levelLabel(environment.coverage.level)
            return ("\(environment.environment.kind.rawValue) · \(environment.environment.id)",
                "\(level) coverage · gate \(environment.gate)")
        case .gap(let gap):
            var detail: [String] = []
            if let count = gap.count { detail.append("\(count) lost") }
            if let from = gap.fromMs, let to = gap.toMs, to > from {
                detail.append(durationText(Int(to - from)))
            }
            detail.append("from \(gap.source.rawValue)")
            return ("Gap — \(gapReason(gap.reason))", detail.joined(separator: " · "))
        case .nameResolution(let resolution):
            return (resolution.qname,
                resolution.answers.isEmpty ? "rcode \(resolution.rcode)" : resolution.answers.joined(separator: ", "))
        case .unknown(let type, _):
            return ("Unrecognized event (\(type))", "written by a newer build; kept as is")
        }
    }

    static func gapReason(_ reason: HydrangeaTraceOpen<HydrangeaTraceGap.Reason>) -> String {
        switch reason {
        case .known(.kernelRing): "kernel ring overflowed"
        case .known(.deliverySink): "delivery sink dropped events"
        case .known(.shellDropped): "shell dropped events"
        case .known(.ingestOverflow): "ingest queue overflowed"
        case .known(.producerCrash): "recorder stopped unexpectedly"
        case .known(.ownerChange): "session changed Macs"
        case .known(.newerFormat): "segment from a newer build"
        case .known(.truncated): "truncated"
        case .known(.sharedSubject): "kernel events filed under a shared identity"
        case .unknown(let raw): raw
        }
    }

    static func durationText(_ ms: Int) -> String {
        if ms < 1_000 { return "\(ms) ms" }
        let seconds = Double(ms) / 1_000
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        return "\(Int(seconds) / 60) min \(Int(seconds) % 60) s"
    }
}

// MARK: - Copy

/// The words the empty states use, in one place so the "how to turn it on" wording is testable.
public enum TraceViewerText {
    /// The user default that turns recording on (`AppStore.hydrangeaTraceEnabledKey`).
    public static let enableDefaultKey = "hydrangeaTraceEnabled"

    /// Dev-only: the trace is off by default until it ships (owner decision 2026-10-14).
    public static func enableInstructions(bundleIdentifier: String?) -> String {
        let domain = bundleIdentifier ?? "<bundle id>"
        return "defaults write \(domain) \(enableDefaultKey) -bool YES"
    }

    public static func disabledMessage(bundleIdentifier: String?) -> String {
        """
        The session trace is not recording. It is off by default while it is in development; \
        to turn it on for this build, set the \(enableDefaultKey) default and relaunch:
        """
        + "\n" + enableInstructions(bundleIdentifier: bundleIdentifier)
    }
}
