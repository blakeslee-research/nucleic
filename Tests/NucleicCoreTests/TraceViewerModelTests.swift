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

    @Test func eventsLandInTheirStepAndTheSpineKeepsStepsWithoutEvents() {
        let timeline = build(
            [
                event(2, step: ref(0), body: command(["ls"])),
                event(3, step: ref(0), body: write("/wt/a.txt")),
                event(12, step: ref(2), body: connect("example.com")),
            ],
            steps: [
                stepEntry(1, 0, tool: "Bash"), stepEntry(1, 1, tool: "Read"),
                stepEntry(1, 2, tool: "WebFetch"),
            ])
        #expect(timeline.turns.count == 1)
        let steps = timeline.turns[0].steps
        #expect(steps.map(\.index) == [0, 1, 2])
        #expect(steps[0].rows.count == 2)
        #expect(steps[1].rows.isEmpty)
        #expect(steps[2].rows.map(\.kind) == [.network])
        #expect(steps[0].title == "step 0 · Bash")
    }

    @Test func preambleAndBetweenStepBandsSitAroundTheSteps() {
        let timeline = build(
            [
                event(1, step: ref(nil, phase: .beforeFirstStep, basis: .none), body: command(["git", "status"])),
                event(2, step: ref(0), body: command(["ls"])),
                event(3, step: ref(nil, phase: .betweenSteps, basis: .none, after: 0), body: write("/wt/b")),
                event(4, step: ref(1), body: command(["pwd"])),
            ],
            steps: [stepEntry(1, 0), stepEntry(1, 1)])
        let kinds = timeline.turns[0].items.map { item -> String in
            switch item {
            case .band(let band):
                switch band.kind {
                case .preamble: "preamble"
                case .betweenSteps: "between"
                default: "other"
                }
            case .step(let step): "step\(step.index)"
            }
        }
        #expect(kinds == ["preamble", "step0", "between", "step1"])
    }

    @Test func eventsOutsideATurnAndLegacyImportsGetTheirOwnBands() {
        let outside = event(
            1, turn: nil, step: ref(nil, phase: .outsideTurn, basis: .none), body: command(["cron"]))
        let imported = event(
            2, generation: 0, turn: nil, step: .legacy, source: .legacy, body: command(["old"]))
        let timeline = build([outside, imported])
        #expect(timeline.turns.isEmpty)
        #expect(timeline.outside?.rows.map(\.title) == ["cron"])
        #expect(timeline.imported?.rows.map(\.title) == ["old"])
        #expect(timeline.imported?.rows.first?.badges.contains(TraceBadge("imported")) == true)
    }

    @Test func aStepAnEventNamesButTheIndexDoesNotStillGetsARow() {
        let timeline = build([event(5, step: ref(7), body: command(["x"]))], steps: [])
        #expect(timeline.turns[0].steps.map(\.index) == [7])
        #expect(timeline.turns[0].steps[0].isOpen)
    }

    @Test func agentMarkersAreTheSpineNotRowsAndAFailedToolMarksItsStep() {
        let started = event(
            1, step: ref(0), source: .agent,
            body: .agentStep(HydrangeaTraceAgentStep(phase: .known(.stepStarted), stepIndex: 0)))
        let failed = event(
            2, step: ref(0), source: .agent,
            body: .agentStep(HydrangeaTraceAgentStep(
                phase: .known(.toolResult), stepIndex: 0, toolName: "Bash", isError: true)))
        let timeline = build([started, failed, event(3, step: ref(0), body: command(["false"]))],
            steps: [stepEntry(1, 0, tool: "Bash")])
        let step = timeline.turns[0].steps[0]
        #expect(step.rows.count == 1)
        #expect(step.toolFailed)
        #expect(step.badges.contains(TraceBadge("tool error", .warning)))
        #expect(timeline.rowCount == 1)
    }

    // MARK: Spine details

    @Test func stepFlagsCountsAndClockBecomeBadgesAndASummary() {
        let entry = stepEntry(
            1, 0, tool: "Bash", closed: false,
            counts: ["shellCommand": 3, "fileWrite": 1, "agentStep": 4],
            flags: .init(refusal: true, network: true, outsideWorktreeWrite: true, gap: true),
            clock: .toolCall)
        let step = build([], steps: [entry]).turns[0].steps[0]
        #expect(step.summary == "3 commands · 1 write")
        #expect(step.isOpen)
        #expect(step.basisIsToolCall)
        #expect(step.indexedEvents == 4)
        let texts = Set(step.badges.map(\.text))
        #expect(texts == ["refusal", "outside worktree", "network", "gap", "tool-call clock"])
        #expect(step.badges.first { $0.text == "refusal" }?.tone == .danger)
    }

    @Test func stepsOfSeveralTurnsComeOutInOrder() {
        let timeline = build(
            [event(1, turn: 3, step: ref(0), body: command(["a"]))],
            steps: [stepEntry(2, 0), stepEntry(1, 1), stepEntry(1, 0)])
        #expect(timeline.turns.map(\.turn) == [1, 2, 3])
        #expect(timeline.turns[0].steps.map(\.index) == [0, 1])
        #expect(timeline.turns[0].title == "Turn 1")
    }

    // MARK: Row text and badges

    @Test func attributionBecomesBadges() {
        let late = event(1, step: ref(0, basis: .late), body: write("/wt/x"))
        let overlap = event(2, step: ref(0, overlaps: [0, 1]), body: write("/wt/y"))
        let shared = event(
            3, step: ref(0),
            subject: HydrangeaTraceSubject(id: 9, precision: .known(.lockIdentity)),
            body: write("/wt/z"))
        let denied = event(
            4, step: ref(0), verdict: .denied,
            process: HydrangeaTraceProcess(pid: 4, comm: "claude", role: .known(.agentRuntime)),
            body: connect("evil.example"))
        let step = build([late, overlap, shared, denied], steps: [stepEntry(1, 0)]).turns[0].steps[0]
        let byTitle = Dictionary(uniqueKeysWithValues: step.rows.map { ($0.title, $0) })
        #expect(byTitle["create /wt/x"]?.badges.contains(TraceBadge("late", .notice)) == true)
        #expect(byTitle["create /wt/y"]?.badges.contains(TraceBadge("overlaps 0, 1", .notice)) == true)
        #expect(byTitle["create /wt/z"]?.badges.contains(TraceBadge("shared identity", .warning)) == true)
        let refused = byTitle["evil.example:443"]
        #expect(refused?.isRefusal == true)
        #expect(refused?.badges.contains(TraceBadge("denied", .danger)) == true)
        #expect(refused?.badges.contains(TraceBadge("runtime", .info)) == true)
        #expect(refused?.detail?.contains("internet") == true)
    }

    @Test func rowTitlesAndDetailsReadForEveryKind() {
        func describe(_ body: HydrangeaTraceBody) -> (String, String?) { TraceEventRow.describe(body) }
        #expect(describe(command(["git", "status"])).0 == "git status")
        #expect(describe(command(["git", "status"])).1 == "/wt · exit 0 · 1.5 s")
        #expect(describe(.processExec(.init(path: "/bin/sh", comm: "sh", pid: 7))).0 == "/bin/sh")
        #expect(describe(.credentialRead(.init(path: "/root/.netrc", via: .known(.kernel)))).1 == "via kernel")
        let env = HydrangeaTraceEnvironment(
            environment: box, coverage: HydrangeaTraceCoverage([.shellCommands]), gate: "enforcing")
        #expect(describe(.environment(env)).0 == "container · box")
        #expect(describe(.environment(env)).1 == "shell only coverage · gate enforcing")
        #expect(describe(.nameResolution(.init(qname: "a.test", answers: ["1.2.3.4"], rcode: 0))).1 == "1.2.3.4")
        #expect(describe(.unknown(type: "future", raw: [:])).0 == "Unrecognized event (future)")
        #expect(describe(gap(.ownerChange)).0 == "Gap — session changed Macs")
        #expect(describe(gap()).1 == "12 lost · 3.0 s · from kernel")
    }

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

    @Test func aGapTheEventsLackIsDrawnFromThePage() {
        let page = event(9, step: ref(0), body: gap(.shellDropped))
        let timeline = build([event(8, step: ref(0), body: command(["ls"]))], steps: [stepEntry(1, 0)], gaps: [page])
        #expect(timeline.turns[0].steps[0].rows.map(\.kind) == [.command, .gap])
    }

    // MARK: Filter

    @Test func filtersNarrowRowsButKeepTheSpineAndCountWhatTheyHide() {
        let events = [
            event(1, step: ref(0), body: command(["ls"])),
            event(2, step: ref(0), env: vm, body: write("/wt/a")),
            event(3, step: ref(0), verdict: .wouldDeny, body: connect("evil.example")),
        ]
        let steps = [stepEntry(1, 0, counts: ["shellCommand": 1, "fileWrite": 1, "networkConnect": 1])]

        var kinds = TraceViewerFilter()
        kinds.hiddenKinds = [.command]
        #expect(build(events, steps: steps, filter: kinds).turns[0].steps[0].rows.count == 2)

        var refusals = TraceViewerFilter()
        refusals.refusalsOnly = true
        let refused = build(events, steps: steps, filter: refusals)
        #expect(refused.turns[0].steps[0].rows.map(\.kind) == [.network])
        #expect(refused.turns[0].steps[0].hiddenByFilter == 2)
        #expect(refused.hiddenByFilter == 2)

        var environment = TraceViewerFilter()
        environment.environmentID = "vm1"
        #expect(build(events, steps: steps, filter: environment).turns[0].steps[0].rows.map(\.kind) == [.write])

        var text = TraceViewerFilter()
        text.text = "EVIL"
        let found = build(events, steps: steps, filter: text)
        #expect(found.turns[0].steps[0].rows.map(\.kind) == [.network])
        #expect(found.turns[0].steps.count == 1)
        #expect(refusals.isActive && text.isActive && !TraceViewerFilter().isActive)
    }

    @Test func eventsThatAreIndexedButNotLoadedAreCountedAsOlder() {
        let step = build(
            [event(2, step: ref(0), body: command(["ls"]))],
            steps: [stepEntry(1, 0, counts: ["shellCommand": 5])]).turns[0].steps[0]
        #expect(step.unloadedEvents == 4)
    }

    // MARK: Header

    @Test func completenessAndCoverageReadFromTheOverview() {
        #expect(TraceTimeline.completenessText(.liveThrough(ms: 5), live: true).1 == .complete)
        let sealed = TraceTimeline.completenessText(.sealedThrough(.init(generation: 2, seq: 40)), live: false)
        #expect(sealed.1 == .partial)
        #expect(sealed.0.hasPrefix("Sealed through g2.40"))
        #expect(TraceTimeline.completenessText(.sealedThrough(.init(generation: 0, seq: 0)), live: false).1 == .incomplete)
        #expect(TraceTimeline.completenessText(.openTail(lastMs: 5), live: false).1 == .incomplete)

        let overview = TraceViewerOverview(
            steps: [stepEntry(1, 0)],
            coverage: [
                HydrangeaTraceEnvironmentCoverage(
                    environment: box,
                    coverage: HydrangeaTraceCoverage([.shellCommands, .processExec, .fileWrites, .network]),
                    sinceMs: 10),
                HydrangeaTraceEnvironmentCoverage(
                    environment: vm, coverage: HydrangeaTraceCoverage([.shellCommands]), sinceMs: 20),
            ],
            completeness: .liveThrough(ms: 9), eventCount: 40, gapCount: 2, unreadableSegments: 1,
            legacyImportComplete: false, live: true)
        let header = build([], overview: overview).header
        #expect(header.coverage.map(\.environment) == ["container · box", "macVM · vm1"])
        #expect(header.coverage.map(\.level) == [.full, .shellOnly])
        #expect(header.coverage[1].facets == ["shellCommands"])
        #expect(header.stepCount == 1 && header.eventCount == 40 && header.gapCount == 2)
        #expect(header.unreadableSegments == 1)
        #expect(!header.legacyImportComplete)
    }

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

    @Test func aLegacyGenerationSortsBeforeLiveEvents() {
        var ledger = TraceEventLedger()
        ledger.merge([
            event(1, generation: 2, step: ref(0), body: command(["new"])),
            event(1, generation: 0, turn: nil, step: .legacy, source: .legacy, body: command(["old"])),
        ])
        #expect(ledger.events.map(\.generation) == [0, 2])
    }

    @Test func theLedgerDropsTheOldestPastItsCapacityAndPointsAtThem() {
        var ledger = TraceEventLedger(capacity: 3)
        ledger.merge((1...5).map { event(UInt64($0), step: ref(0), body: command(["c\($0)"])) })
        #expect(ledger.events.map(\.seq) == [3, 4, 5])
        #expect(ledger.olderCursor == HydrangeaTraceCursor(generation: 1, seq: 3))
    }

    @Test func aDescendingPageSetsTheOlderCursorAndKeepsItsGaps() {
        var ledger = TraceEventLedger()
        let marker = event(2, step: ref(0), body: gap())
        let page = HydrangeaTracePage(
            events: [event(5, step: ref(0), body: command(["a"]))],
            nextCursor: .init(generation: 1, seq: 5), gaps: [marker])
        ledger.merge(page: page, descending: true)
        #expect(ledger.olderCursor == .init(generation: 1, seq: 5))
        #expect(ledger.gaps.map(\.seq) == [2])
        ledger.merge(page: HydrangeaTracePage(events: [], nextCursor: nil, gaps: []), descending: true)
        #expect(ledger.olderCursor == nil)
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

    @Test func aDisabledTraceIsReportedAndNeverQueried() async {
        let source = FakeSource(enabled: false)
        var state = TraceViewerState()
        await TraceViewerLoader.load(source: source, sessionID: session, into: &state)
        #expect(state.availability == .traceDisabled)
        #expect(source.queries.isEmpty)
        #expect(state.timeline().isEmpty)
    }

    @Test func aMissingProjectKeyIsItsOwnState() async {
        var state = TraceViewerState()
        await TraceViewerLoader.load(
            source: FakeSource(keyMissing: true), sessionID: session, into: &state)
        #expect(state.availability == .keyMissing(projectUUID: "proj"))
    }

    @Test func theFirstLoadReadsTheNewestHistoryAndOlderPagesContinueFromIt() async {
        let events = (1...2_500).map { event(UInt64($0), step: ref(0), body: command(["c\($0)"])) }
        let source = FakeSource(events: events, overview: TraceViewerOverview(steps: [stepEntry(1, 0)]))
        var state = TraceViewerState()
        await TraceViewerLoader.load(source: source, sessionID: session, into: &state)
        #expect(state.availability == .ready)
        #expect(state.ledger.count == 1_000)
        #expect(state.ledger.oldest?.seq == 1_501)
        #expect(state.hasOlderHistory)
        #expect(source.queries.first?.order == .descending)

        await TraceViewerLoader.loadOlder(source: source, sessionID: session, into: &state)
        #expect(state.ledger.count == 2_000)
        await TraceViewerLoader.loadOlder(source: source, sessionID: session, into: &state)
        #expect(state.ledger.count == 2_500)
        #expect(!state.hasOlderHistory)
        // Nothing older: no further query.
        let before = source.queries.count
        await TraceViewerLoader.loadOlder(source: source, sessionID: session, into: &state)
        #expect(source.queries.count == before)
    }

    @Test func aLiveBatchThatOverlapsTheHistoryMergesWithoutDuplicates() async {
        let history = (1...3).map { event(UInt64($0), step: ref(0), body: command(["h\($0)"])) }
        var state = TraceViewerState()
        await TraceViewerLoader.load(
            source: FakeSource(events: history, overview: TraceViewerOverview(steps: [stepEntry(1, 0)])),
            sessionID: session, into: &state)
        state.applyLive([history[2], event(4, step: ref(0), body: command(["live"]))])
        let rows = state.timeline().turns[0].steps[0].rows
        #expect(rows.map(\.title) == ["h1", "h2", "h3", "live"])
    }

    // MARK: Dual-read fallback

    @Test func shellLogRowsAppearOnlyWhileTheLegacyImportIsIncomplete() {
        let rows = [TraceLegacyRow(id: 1, atMs: 5, badge: "run", text: "git status")]
        var state = TraceViewerState()
        state.applyOverview(TraceViewerOverview(legacyImportComplete: false))
        #expect(state.timeline(legacyRows: rows).legacyRows == rows)
        #expect(!state.timeline(legacyRows: rows).isEmpty)
        state.applyOverview(TraceViewerOverview(legacyImportComplete: true))
        #expect(state.timeline(legacyRows: rows).legacyRows.isEmpty)
    }

    @Test func legacyRowsAreTheNewestSliceOldestFirst() {
        let log = HydrashellEventLog()
        let id = session
        _ = log.record(
            sessionID: id,
            calls: (0..<5).map { _ in .init(kind: .cd(from: "/", to: "/wt"), sessionID: id.rawValue) })
        let rows = TraceLegacyRow.rows(from: log.events(for: id), limit: 3)
        #expect(rows.count == 3)
        #expect(rows.map(\.id) == rows.map(\.id).sorted())
    }

    // MARK: Words

    @Test func theDisabledMessageNamesTheDefaultAndHowToSetIt() {
        let command = TraceViewerText.enableInstructions(bundleIdentifier: "me.example.nucleic-local")
        #expect(command == "defaults write me.example.nucleic-local hydrangeaTraceEnabled -bool YES")
        #expect(TraceViewerText.enableDefaultKey == AppStore.hydrangeaTraceEnabledKey)
        #expect(TraceViewerText.enableInstructions(bundleIdentifier: nil).contains("<bundle id>"))
        let message = TraceViewerText.disabledMessage(bundleIdentifier: "x")
        #expect(message.contains("off by default"))
        #expect(message.contains("hydrangeaTraceEnabled"))
    }

    @Test func everyKindHasALabelAndADistinctBadge() {
        #expect(Set(TraceEventKind.allCases.map(\.badge)).count == TraceEventKind.allCases.count)
        for kind in HydrangeaTraceBody.Kind.allCases where kind != .agentStep {
            #expect(TraceEventKind.of(.unknown(type: kind.rawValue, raw: [:])) == .unknown)
        }
        #expect(TraceEventKind.of(command(["x"])) == .command)
        #expect(TraceEventKind.of(.agentStep(.init(phase: .known(.turnStarted)))) == nil)
    }
}
