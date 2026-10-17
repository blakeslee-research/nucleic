import Foundation
import HydrangeaNode
import HydrangeaProtocol

/// The two trace reads the shell live view needs (C3 N5). `HydrangeaNodeTrace` is the production
/// reader; tests supply a fake.
protocol ShellViewTraceReading: Sendable {
    func liveEvents(sessionID: SessionID) async -> AsyncStream<[HydrangeaTraceEvent]>
    func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage
}

extension HydrangeaNodeTrace: ShellViewTraceReading {}

/// The shell live view's rows from the node's trace (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §4.1: "a remote viewer of a live session uses the existing live view; the app feeds it from
/// the tail instead of the ring"). Each viewer row is a trace event through the same projection
/// hydration uses (``HydrangeaTraceHydration``), so it renders as the ring's row for the same
/// emission did.
///
/// Opening takes `liveEvents` first, then pages the session's viewer rows newest first: the newest
/// ``capacity`` are kept (the ring's bound), every page counts toward the totals. Live batches
/// past the newest cursor then land as `upserted`. A row's `seq` is its trace cursor, so it is
/// stable for the life of the view and `launchID` (a fresh epoch per source) scopes it.
///
/// One source per view: it stops following the trace when its last observer leaves.
@MainActor
final class ShellViewTraceSource: ShellViewSource {
    static let capacity = 1_000
    static let pipelineCapacity = 256

    let launchID: String
    let sessionID: SessionID
    private var rows: [HydrashellEvent] = []
    private var totals: [HydrashellEvent.Kind: Int] = [:]
    private var environmentSet: Set<HydrashellEnvironment> = []
    private var pipelines: [HydrashellPipelineKey: [Int: HydrashellPipelineStage]] = [:]
    private var pipelineOrder: [HydrashellPipelineKey] = []
    private var newest: HydrangeaTraceCursor?
    private var observers: [UUID: @MainActor (HydrashellEventLog.Change) -> Void] = [:]
    private var liveTask: Task<Void, Never>?

    /// Sources with a view open, by epoch, so a payload fetch naming one reads its rows.
    private static var openSources: [String: ShellViewTraceSource] = [:]

    static func open(epoch: String) -> ShellViewTraceSource? { openSources[epoch] }

    private init(sessionID: SessionID) {
        self.sessionID = sessionID
        self.launchID = "trace-" + UUID().uuidString
    }

    /// The source for `sessionID`, loaded and following the trace; throws what the query threw.
    static func make(
        trace: any ShellViewTraceReading, sessionID: SessionID
    ) async throws -> ShellViewTraceSource {
        let source = ShellViewTraceSource(sessionID: sessionID)
        let live = await trace.liveEvents(sessionID: sessionID)
        var history: [HydrangeaTraceEvent] = []
        var after: HydrangeaTraceCursor?
        while true {
            let page = try await trace.query(HydrangeaTraceQuery(
                sessionID: sessionID, kinds: HydrangeaTraceHydration.viewerKinds, after: after,
                limit: HydrangeaTraceQuery.maxLimit, order: .descending))
            history += page.events
            guard let next = page.nextCursor else { break }
            after = next
        }
        source.load(history.reversed())
        openSources[source.launchID] = source
        source.liveTask = Task { @MainActor [weak source] in
            for await batch in live {
                guard let source else { return }
                source.receive(batch)
            }
        }
        return source
    }

    /// A row's `seq`: its cursor, generation in the high bits.
    static func seq(_ cursor: HydrangeaTraceCursor) -> UInt64 {
        (cursor.generation << 40) | (cursor.seq & ((1 << 40) - 1))
    }

    // MARK: Loading

    private func load(_ events: [HydrangeaTraceEvent]) {
        var kept: [HydrashellEvent] = []
        for event in events {
            guard let row = row(for: event) else { continue }
            count(row)
            kept.append(row)
        }
        rows = Array(kept.suffix(Self.capacity))
        newest = events.last?.cursor
    }

    /// A live batch: the events past what is held, as rows, then `upserted`.
    func receive(_ batch: [HydrangeaTraceEvent]) {
        var landed: [HydrashellEvent] = []
        for event in batch.sorted(by: { $0.cursor < $1.cursor }) {
            if let newest, event.cursor <= newest { continue }
            newest = event.cursor
            guard let row = row(for: event) else { continue }
            count(row)
            rows.append(row)
            landed.append(row)
        }
        guard !landed.isEmpty else { return }
        if rows.count > Self.capacity { rows.removeFirst(rows.count - Self.capacity) }
        for handler in observers.values { handler(.upserted(landed)) }
    }

    private func row(for event: HydrangeaTraceEvent) -> HydrashellEvent? {
        HydrangeaTraceHydration.record(from: event)?.event(seq: Self.seq(event.cursor))
    }

    private func count(_ row: HydrashellEvent) {
        totals[row.kind, default: 0] += 1
        environmentSet.insert(row.environment)
        guard case .command(let argv, _, let exitCode, _, .some(let slot)) = row.details,
            let key = row.pipelineKey
        else { return }
        if pipelines[key] == nil {
            pipelines[key] = [:]
            pipelineOrder.append(key)
            if pipelineOrder.count > Self.pipelineCapacity {
                pipelines.removeValue(forKey: pipelineOrder.removeFirst())
            }
        }
        if pipelines[key]?[slot.index] == nil {
            pipelines[key]?[slot.index] = HydrashellPipelineStage(
                command: argv.joined(separator: " "), exitCode: exitCode, length: slot.length)
        }
    }

    // MARK: ShellViewSource

    func events(for sessionID: SessionID) -> [HydrashellEvent] {
        sessionID == self.sessionID ? rows : []
    }

    func environments(for sessionID: SessionID) -> [HydrashellEnvironment] {
        guard sessionID == self.sessionID else { return [] }
        return environmentSet.sorted { $0.sortKey < $1.sortKey }
    }

    func total(for sessionID: SessionID, kind: HydrashellEvent.Kind) -> Int {
        sessionID == self.sessionID ? totals[kind] ?? 0 : 0
    }

    func stages(
        for sessionID: SessionID, pipeline: HydrashellPipelineKey
    ) -> [Int: HydrashellPipelineStage] {
        sessionID == self.sessionID ? pipelines[pipeline] ?? [:] : [:]
    }

    @discardableResult
    func addObserver(
        for sessionID: SessionID, _ handler: @escaping @MainActor (HydrashellEventLog.Change) -> Void
    ) -> UUID {
        let token = UUID()
        if sessionID == self.sessionID { observers[token] = handler }
        return token
    }

    func removeObserver(_ token: UUID, for sessionID: SessionID) {
        observers.removeValue(forKey: token)
        guard observers.isEmpty else { return }
        liveTask?.cancel()
        liveTask = nil
        Self.openSources[launchID] = nil
    }
}

extension AppStore {
    /// The shell live view's source when the node's trace speaks for the session: recording is on,
    /// this host is producing the session's trace now (so its tail holds everything it received),
    /// and the session's legacy rows are imported (§3.8's dual-read switch). Nil otherwise, and on
    /// any read error: the view then reads the ring, exactly as before.
    func shellViewTraceSource(for sessionID: SessionID) async -> ShellViewTraceSource? {
        guard let trace = hydrangeaNode?.trace, trace.configuration.enabled,
            await trace.legacyImportComplete(sessionID: sessionID),
            let overview = try? await trace.overview(sessionID: sessionID), overview.live
        else { return nil }
        return try? await ShellViewTraceSource.make(trace: trace, sessionID: sessionID)
    }
}
