import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The trace viewer's presentation model (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.2, A4):
/// where an event lands in the step spine, how a live batch merges with loaded history, what the
/// filter hides, and what each empty state says. No node, no SwiftUI.
@MainActor
@Suite struct TraceViewerModelTests {
    private let session = SessionID(rawValue: "trace-viewer")
    private let box = HydrangeaTraceEnvironmentRef(.container, id: "box")
    private let vm = HydrangeaTraceEnvironmentRef(.macVM, id: "vm1")

    // MARK: Builders

    private func ref(
        _ index: Int?, phase: HydrangeaTraceStepRef.Phase = .inStep,
        basis: HydrangeaTraceStepRef.Basis = .window, overlaps: [Int]? = nil, after: Int? = nil
    ) -> HydrangeaTraceStepRef {
        HydrangeaTraceStepRef(
            index: index, phase: .known(phase), basis: .known(basis), clock: .known(.a4),
            overlaps: overlaps, after: after)
    }

    private func event(
        _ seq: UInt64, generation: UInt64 = 1, at: UInt64? = nil, turn: Int? = 1,
        step: HydrangeaTraceStepRef, env: HydrangeaTraceEnvironmentRef? = nil,
        verdict: HydrangeaTraceAttribution.Verdict? = nil,
        subject: HydrangeaTraceSubject? = nil, process: HydrangeaTraceProcess? = nil,
        source: HydrangeaTraceAttribution.Source = .kernel, body: HydrangeaTraceBody
    ) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: at ?? 1_790_000_000_000 + seq * 1_000,
            sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: turn, step: step, host: "mac", environment: env ?? box, subject: subject,
                process: process, source: .known(source),
                coverage: HydrangeaTraceCoverage([.shellCommands, .processExec]),
                verdict: verdict.map { .known($0) }),
            body: body)
    }

    private func write(_ path: String, scope: HydrangeaTraceFileWrite.Scope = .worktree)
        -> HydrangeaTraceBody
    {
        .fileWrite(HydrangeaTraceFileWrite(
            path: path, op: .known(.create), scope: .known(scope)))
    }

    private func command(_ argv: [String]) -> HydrangeaTraceBody {
        .shellCommand(HydrangeaTraceShellCommand(
            argv: argv, cwd: "/wt", exitCode: 0, durationMs: 1_500, shellID: "sh1"))
    }

    private func connect(_ host: String) -> HydrangeaTraceBody {
        .networkConnect(HydrangeaTraceNetworkConnect(
            family: .known(.tcp4), address: "93.184.216.34", port: 443, hostname: host,
            hostnameBasis: .known(.exactAnswer), scope: .known(.internet)))
    }

    private func gap(
        _ reason: HydrangeaTraceGap.Reason = .kernelRing
    ) -> HydrangeaTraceBody {
        .gap(HydrangeaTraceGap(
            source: .known(.kernel), reason: .known(reason), count: 12,
            fromMs: 1_790_000_001_000, toMs: 1_790_000_004_000))
    }

    private func stepEntry(
        _ turn: Int, _ index: Int, tool: String? = nil, closed: Bool = true,
        counts: [String: Int] = [:], flags: HydrangeaTraceStepFlags = .init(),
        clock: HydrangeaTraceStepRef.Clock = .a4
    ) -> HydrangeaTraceStepIndexEntry {
        HydrangeaTraceStepIndexEntry(
            turn: turn, index: index, clock: .known(clock), toolName: tool, toolCallID: nil,
            start: .init(generation: 1, seq: UInt64(index) * 10 + 1),
            end: closed ? .init(generation: 1, seq: UInt64(index) * 10 + 9) : nil,
            counts: counts, flags: flags)
    }

    private func build(
        _ events: [HydrangeaTraceEvent], steps: [HydrangeaTraceStepIndexEntry] = [],
        gaps: [HydrangeaTraceEvent] = [], filter: TraceViewerFilter = .init(),
        overview: TraceViewerOverview? = nil
    ) -> TraceTimeline {
        var overview = overview ?? TraceViewerOverview()
        if overview.steps.isEmpty { overview.steps = steps }
        return TraceTimeline.build(overview: overview, events: events, gaps: gaps, filter: filter)
    }

    // MARK: Placement

    // MARK: Spine details

    // MARK: Row text and badges

    // MARK: Gaps

    @Test func aGapReportedByThePageAndHeldAsAnEventIsOneGapAndNeverFilteredOut() {
        let marker = event(5, step: ref(0), body: gap())
        var filter = TraceViewerFilter()
        filter.hiddenKinds = [.gap, .command]
        let timeline = build(
            [event(4, step: ref(0), body: command(["ls"])), marker], steps: [stepEntry(1, 0)],
            gaps: [marker], filter: filter)
        let rows = timeline.turns[0].steps[0].rows
        #expect(rows.map(\.kind) == [.gap])
        #expect(rows[0].isGap)
        #expect(timeline.hiddenByFilter == 1)
    }

    // MARK: Filter

    // MARK: Header

    // MARK: Ledger

    @Test func liveEventsOverlappingLoadedHistoryAreDroppedByCursor() {
        var ledger = TraceEventLedger()
        let history = (1...5).map { event(UInt64($0), step: ref(0), body: command(["h\($0)"])) }
        ledger.merge(history)
        let live = (4...7).map { event(UInt64($0), step: ref(0), body: command(["l\($0)"])) }
        #expect(ledger.merge(live) == 2)
        #expect(ledger.count == 7)
        #expect(ledger.newest == HydrangeaTraceCursor(generation: 1, seq: 7))
        #expect(ledger.events.map(\.seq) == [1, 2, 3, 4, 5, 6, 7])
    }

    // MARK: Loader (against a fake source)

    private final class FakeSource: TraceViewerSource, @unchecked Sendable {
        let traceEnabled: Bool
        let events: [HydrangeaTraceEvent]
        let overviewResult: TraceViewerOverview
        let keyMissing: Bool
        private let lock = NSLock()
        private var _queries: [HydrangeaTraceQuery] = []
        var queries: [HydrangeaTraceQuery] { lock.withLock { _queries } }

        init(
            enabled: Bool = true, events: [HydrangeaTraceEvent] = [],
            overview: TraceViewerOverview = .init(), keyMissing: Bool = false
        ) {
            self.traceEnabled = enabled
            self.events = events
            self.overviewResult = overview
            self.keyMissing = keyMissing
        }

        func overview(sessionID: SessionID) async throws -> TraceViewerOverview {
            if keyMissing { throw TraceViewerSourceError.keyMissing(projectUUID: "proj") }
            return overviewResult
        }

        func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage {
            lock.withLock { _queries.append(query) }
            if keyMissing { throw TraceViewerSourceError.keyMissing(projectUUID: "proj") }
            var matching = events.sorted { $0.cursor < $1.cursor }
            if query.order == .descending { matching.reverse() }
            if let after = query.after {
                matching = matching.filter {
                    query.order == .ascending ? $0.cursor > after : $0.cursor < after
                }
            }
            let page = Array(matching.prefix(query.limit))
            let more = matching.count > query.limit
            return HydrangeaTracePage(
                events: page, nextCursor: more ? page.last?.cursor : nil, gaps: [])
        }

        func liveEvents(sessionID: SessionID) async -> AsyncStream<[HydrangeaTraceEvent]> {
            AsyncStream { $0.finish() }
        }
    }

    // MARK: Dual-read fallback

    // MARK: Words

}
