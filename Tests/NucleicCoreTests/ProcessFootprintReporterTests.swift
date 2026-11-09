import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode
import XCTest
@testable import NucleicCore

/// A scripted process: each `sample()` pops the next reading. No real clock, no real process.
private final class ScriptedSampler: ProcessFootprintSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [ProcessFootprintSample]

    init(_ readings: [ProcessFootprintSample]) { self.readings = readings }

    func sample() -> ProcessFootprintSample {
        lock.withLock { readings.isEmpty ? ProcessFootprintSample() : readings.removeFirst() }
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var all: [String] = []
    func append(_ line: String) { lock.withLock { all.append(line) } }
}

final class ProcessFootprintReporterTests: XCTestCase {
    private func makeReporter(
        _ readings: [ProcessFootprintSample]
    ) -> (ProcessFootprintReporter, Lines) {
        let lines = Lines()
        let reporter = ProcessFootprintReporter(
            sampler: ScriptedSampler(readings), emit: { lines.append($0) })
        return (reporter, lines)
    }

    private func queues(outboxBytes: Int, peak: Int, backlog: Int, buffered: Int) -> HydrangeaQueueDiagnostics {
        HydrangeaQueueDiagnostics.make(
            outboxes: [HydrangeaLaneOutboxSnapshot(
                lane: "session:ABCD1234", peer: "peer-one", pendingFrames: 3,
                pendingBytes: outboxBytes, peakPendingBytes: peak)],
            connections: [ConnectionBacklogSnapshot(
                peer: "ef01 (lan)", backlogBytes: backlog, diagnosticBufferedBytes: nil,
                bytesByKind: ["laneFrame": backlog])])
            .withTransportBuffered(buffered)
    }

    func testLineCarriesProcessFiguresQueueTotalsAndHighWater() {
        let (reporter, lines) = makeReporter([
            ProcessFootprintSample(
                footprintBytes: 1_000, residentBytes: 900, threadCount: 40, openDescriptors: 120),
        ])
        let line = reporter.report(
            queues: queues(outboxBytes: 5_000, peak: 8_000, backlog: 700, buffered: 0))
        // The core line, then the always-present detail line (no laneResets, so no third).
        XCTAssertEqual(lines.all.first, line)
        XCTAssertEqual(lines.all.count, 2)
        XCTAssertTrue(lines.all[1].hasPrefix("process footprint detail: "), lines.all[1])
        XCTAssertTrue(
            line.hasPrefix("process footprint: footprintBytes=1000 rssBytes=900 threads=40 fds=120 | "),
            line)
        XCTAssertTrue(line.contains("outboxes=1 outboxFrames=3 outboxBytes=5000 outboxPeakBytes=8000"), line)
        XCTAssertTrue(line.contains("conns=1 connBacklogBytes=700"), line)
        XCTAssertTrue(line.contains("queuedBytes=5700"), line)
        XCTAssertTrue(line.contains("topLanes=[session:ABCD1234>peer-one:5000B/3f]"), line)
        XCTAssertTrue(line.contains("topPeers=[ef01 (lan):700B]"), line)
        XCTAssertTrue(line.contains("kinds=[laneFrame=700]"), line)
        XCTAssertTrue(
            line.hasSuffix(
                "| highWater footprintBytes=1000 rssBytes=900 threads=40 fds=120 queuedBytes=5700 "
                    + "outboxBytes=8000 connBacklogBytes=700 transportBufferedBytes=0"), line)
    }

    func testHighWaterMarksOnlyRiseAcrossSamples() {
        let (reporter, _) = makeReporter([
            ProcessFootprintSample(footprintBytes: 2_000, residentBytes: 1_500, threadCount: 50, openDescriptors: 200),
            ProcessFootprintSample(footprintBytes: 1_000, residentBytes: 800, threadCount: 60, openDescriptors: 100),
            ProcessFootprintSample(footprintBytes: 3_000, residentBytes: 700, threadCount: 10, openDescriptors: 50),
        ])
        reporter.report(queues: queues(outboxBytes: 9_000, peak: 9_000, backlog: 100, buffered: 0))
        reporter.report(queues: queues(outboxBytes: 0, peak: 9_000, backlog: 400, buffered: 0))
        let third = reporter.report(queues: nil)

        let marks = reporter.currentHighWater
        XCTAssertEqual(marks.footprintBytes, 3_000)
        XCTAssertEqual(marks.residentBytes, 1_500)
        XCTAssertEqual(marks.threadCount, 60)
        XCTAssertEqual(marks.openDescriptors, 200)
        XCTAssertEqual(marks.laneOutboxBytes, 9_000)
        XCTAssertEqual(marks.connectionBacklogBytes, 400)
        XCTAssertEqual(marks.queuedBytes, 9_100)
        // Queue figures from an earlier sample survive a sample taken before the node was up.
        XCTAssertTrue(third.contains("queues=unavailable"), third)
        XCTAssertTrue(third.hasSuffix("outboxBytes=9000 connBacklogBytes=400 transportBufferedBytes=0"), third)
    }

    func testUnreadableFiguresPrintAsNotAvailable() {
        let (reporter, _) = makeReporter([ProcessFootprintSample(threadCount: 7)])
        let line = reporter.report(queues: nil)
        XCTAssertTrue(
            line.hasPrefix("process footprint: footprintBytes=n/a rssBytes=n/a threads=7 fds=n/a | queues=unavailable"),
            line)
    }

    func testEmptyQueuesNameNoTopEntries() {
        let (reporter, _) = makeReporter([ProcessFootprintSample(footprintBytes: 1)])
        let line = reporter.report(queues: HydrangeaQueueDiagnostics.make(outboxes: [], connections: []))
        XCTAssertTrue(line.contains("outboxes=0 outboxFrames=0 outboxBytes=0"), line)
        XCTAssertTrue(line.contains("topLanes=[none] topPeers=[none] kinds=[none]"), line)
    }

    // MARK: Lifecycle log rate limit

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: TimeInterval = 1_000
        var value: TimeInterval { lock.withLock { now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
    }

    func testLifecycleLogLimitsEachSiteAndCountsWhatItSwallowed() {
        let clock = Clock()
        let lines = Lines()
        let log = LifecycleLog(
            category: "test", burst: 2, window: 60, clock: { clock.value }, sink: { lines.append($0) })

        for index in 0..<5 { log.notice(site: "accept", "connection \(index)") }
        log.notice(site: "reject-503", "refused")
        XCTAssertEqual(lines.all, ["[accept] connection 0", "[accept] connection 1", "[reject-503] refused"])

        // Inside the window nothing more gets through; the next window reports the three it ate.
        clock.advance(59)
        log.notice(site: "accept", "still limited")
        XCTAssertEqual(lines.all.count, 3)
        clock.advance(1)
        log.notice(site: "accept", "connection 5")
        XCTAssertEqual(
            lines.all.last, "[accept] connection 5 (+4 similar suppressed in the previous 60s)")
        // A quiet site starts clean.
        clock.advance(120)
        log.notice(site: "accept", "connection 6")
        XCTAssertEqual(lines.all.last, "[accept] connection 6")
    }

    func testLifecycleLogDoesNotBuildAMessageItWillNotLog() {
        let log = LifecycleLog(category: "test", burst: 1, window: 60, clock: { 0 }, sink: { _ in })
        let built = Lines()
        func message(_ text: String) -> String {
            built.append(text)
            return text
        }
        log.notice(site: "site", message("first"))
        log.notice(site: "site", message("second"))
        XCTAssertEqual(built.all, ["first"])
    }

    func testSystemSamplerReadsThisProcess() {
        let sample = SystemProcessFootprintSampler().sample()
        XCTAssertGreaterThan(sample.footprintBytes ?? 0, 0)
        XCTAssertGreaterThan(sample.residentBytes ?? 0, 0)
        XCTAssertGreaterThan(sample.threadCount ?? 0, 0)
        XCTAssertGreaterThan(sample.openDescriptors ?? 0, 0)
    }
}

private extension HydrangeaQueueDiagnostics {
    func withTransportBuffered(_ bytes: Int) -> HydrangeaQueueDiagnostics {
        var copy = self
        copy.transportBufferedBytes = bytes
        return copy
    }
}

/// The footprint line is three lines (1037 K): `process footprint:` (the core process fields),
/// `process footprint detail:` (memo and diagnostic fields, always) and `process footprint lanes:`
/// (`laneResets`, when a lane reset). 1036 had one line that the unified log cut at `<…>`; 1037 had
/// it cut again whenever `highWaterBy` named two tasks. Each line is under the limit by construction.
final class ProcessFootprintLaneResetsTests: XCTestCase {
    private func resets(_ count: Int) -> [HydrangeaLaneResetSnapshot] {
        (0..<count).map {
            HydrangeaLaneResetSnapshot(
                lane: "session:0000000\($0)", peer: "291d146de2c6b424", serving: true,
                resetsSent: 10 + $0)
        }
    }

    private func diagnostics(
        laneResets: [HydrangeaLaneResetSnapshot], closureMemo: HydrangeaValidatedClosureMemo.Stats? = nil,
        missBy: [String: Int] = ["noEntry": 3]
    ) -> HydrangeaQueueDiagnostics {
        HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], closureMemo: closureMemo,
            strictHeadsMemo: HydrangeaStrictHeadsMemoStats(missBy: missBy),
            laneResets: laneResets)
    }

    private func sample(breakdown: String? = nil) -> ProcessFootprintSample {
        ProcessFootprintSample(
            footprintBytes: 2_000, residentBytes: 3_000, threadCount: 40, openDescriptors: 700,
            physFootprintBytes: 2_000, internalBytes: 1_500, externalBytes: 300,
            reusableBytes: 70, compressedBytes: 90, descriptorBreakdown: breakdown)
    }

    func testTheCoreLineHoldsTheProcessFieldsAndTheDetailLineTheMemoFields() {
        var memo = HydrangeaValidatedClosureMemo.Stats()
        memo.memoHits = 7
        memo.missBy.keyMiss = 2
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(breakdown: "file=300 socket=200"),
            queues: diagnostics(laneResets: resets(3), closureMemo: memo),
            highWater: ProcessFootprintHighWater())
        XCTAssertEqual(lines.count, 3, lines.joined(separator: "\n"))
        let (core, detail, lanes) = (lines[0], lines[1], lines[2])

        XCTAssertTrue(core.hasPrefix("process footprint: footprintBytes=2000 rssBytes=3000 threads=40 fds=700 | "), core)
        for key in ["outboxes=", "queuedBytes=", "connBacklogBytes=", "paused=", "shed=", "highWaterBy=", "| highWater "] {
            XCTAssertTrue(core.contains(key), "\(key) in \(core)")
        }
        for key in ["closureMemo", "strictHeadsMemoMissBy", "headsCommits", "ledgerWrites", "fdBreakdown",
                    "footprintSplit", "laneResets"] {
            XCTAssertFalse(core.contains(key), "\(key) in \(core)")
        }

        XCTAssertTrue(detail.hasPrefix(ProcessFootprintLineFormat.detailLinePrefix + " "), detail)
        // memo fields, then fdBreakdown, then the split; closure memo before strict-heads.
        let order = ["closureMemoHits=7", "closureMemoMissBy=[keyMiss=2]", "strictHeadsMemoMissBy=[noEntry=3]",
                     "| fdBreakdown file=300 socket=200", "| footprintSplit physFootprintBytes=2000"]
        var cursor = detail.startIndex
        for needle in order {
            guard let found = detail.range(of: needle, range: cursor..<detail.endIndex) else {
                return XCTFail("\(needle) missing or out of order in \(detail)")
            }
            cursor = found.upperBound
        }
        XCTAssertFalse(detail.contains("laneResets"), detail)

        XCTAssertTrue(
            lanes.hasPrefix(
                ProcessFootprintLineFormat.lanesLinePrefix
                    + " laneResets=[session:00000002>291d146d sent=12,"), lanes)
    }

    func testTheDetailLineCarriesTheHeadsCommitAndLedgerWriteCounters() {
        let stats = HydrangeaStrictHeadsMemoStats(
            missBy: ["noEntry": 1], headsCommits: 10, headsCoalesced: 4, snapshotMemoHits: 9,
            ledgerWrites: 3)
        let queues = HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], strictHeadsMemo: stats)
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: queues, highWater: ProcessFootprintHighWater())
        XCTAssertEqual(lines.count, 2, lines.joined(separator: "\n"))
        XCTAssertTrue(
            lines[1].contains(
                "strictHeadsMemoMissBy=[noEntry=1] headsCommits=10 headsCoalesced=4 snapshotMemoHits=9 ledgerWrites=3"),
            lines[1])
        XCTAssertFalse(lines[0].contains("ledgerWrites"), lines[0])
    }

    func testTwoLinesAreAlwaysEmittedAndTheLanesLineOnlyWhenALaneReset() {
        let none = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: nil, highWater: ProcessFootprintHighWater())
        XCTAssertEqual(none.count, 2)
        XCTAssertTrue(none[0].contains("queues=unavailable"), none[0])
        XCTAssertTrue(none[1].hasPrefix("process footprint detail: footprintSplit "), none[1])

        let quiet = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: HydrangeaQueueDiagnostics.make(outboxes: [], connections: []),
            highWater: ProcessFootprintHighWater())
        XCTAssertEqual(quiet.count, 2)

        let lane = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: diagnostics(laneResets: resets(1)),
            highWater: ProcessFootprintHighWater())
        XCTAssertEqual(lane.count, 3)
        XCTAssertEqual(
            lane[2], "process footprint lanes: laneResets=[session:00000000>291d146d sent=10]")
    }

    func testLaneResetsKeepsTheFirstFourAndCountsTheRest() {
        // `make` keeps twelve; the lanes line shows the first four in the order it is given and
        // says how many more.
        let queues = diagnostics(laneResets: resets(9))
        XCTAssertEqual(queues.laneResets.count, 9)
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: queues, highWater: ProcessFootprintHighWater())
        let lanes = lines[2]
        XCTAssertTrue(lanes.contains("session:00000008>"), lanes)
        XCTAssertTrue(lanes.contains("session:00000005>"), lanes)
        XCTAssertFalse(lanes.contains("session:00000004>"), lanes)
        XCTAssertTrue(lanes.hasSuffix(",+5 more]"), lanes)
    }

    func testEveryLineStaysUnderTheLimitWhateverIsLongAndTheCoreFieldsSurvive() {
        // Eight long task names, a huge descriptor breakdown, dozens of memo miss reasons, full
        // top lists and lane resets with long causes.
        var highWater = ProcessFootprintHighWater()
        highWater.footprintBy = (0..<8).map { "transcript-fetch session=AB12CD3\($0) project=39E59D6F-aaaa" }
            .joined(separator: ", ")
        highWater.footprintBytes = 123_456_789
        let outboxes = (0..<8).map {
            HydrangeaLaneOutboxSnapshot(
                lane: "session:ABCDEF0\($0)", peer: "peer-device-number-\($0)", pendingFrames: 3 + $0,
                pendingBytes: 100_000 + $0)
        }
        let connections = (0..<8).map {
            ConnectionBacklogSnapshot(
                peer: "device-\($0) (lan)", backlogBytes: 1_000 + $0, diagnosticBufferedBytes: nil,
                bytesByKind: ["laneFrame\($0)": 1_000 + $0])
        }
        var memo = HydrangeaValidatedClosureMemo.Stats()
        memo.missBy.keyMiss = 11
        memo.missBy.removalStale = 12
        let missBy = Dictionary(uniqueKeysWithValues: (0..<40).map { ("dropped:manifestPut\($0)", $0 + 1) })
        let long = (0..<6).map {
            HydrangeaLaneResetSnapshot(
                lane: "session:CAAF084\($0)", peer: "291d146de2c6b424", serving: false,
                resetsRejected: 3, reattaches: 4, lastReattachReason: "stall", ended: 2, refused: 1,
                lastEnd: "refused:notDesignated:standby", lastAttach: "reset:first-attach")
        }
        let queues = HydrangeaQueueDiagnostics.make(
            outboxes: outboxes, connections: connections, closureMemo: memo,
            strictHeadsMemo: HydrangeaStrictHeadsMemoStats(
                missBy: missBy, headsCommits: 5, headsCoalesced: 6, snapshotMemoHits: 7, ledgerWrites: 8),
            laneResets: long)
        let breakdown = "fdKinds=[vnode=300 socket=200 pipe=10 kqueue=4 other=2] vnodeSampled=300 vnodeTop=["
            + (0..<60).map { "/Users/x/dir\($0):\($0)" }.joined(separator: ", ") + "]"
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(breakdown: breakdown), queues: queues, highWater: highWater)

        XCTAssertEqual(lines.count, 3)
        for line in lines {
            XCTAssertLessThan(line.count, ProcessFootprintLineFormat.lineLimit, line)
        }
        // Core: every scalar field and the marks' tail intact, `highWaterBy` capped to whole names.
        let core = lines[0]
        XCTAssertTrue(core.hasPrefix("process footprint: footprintBytes=2000 rssBytes=3000 threads=40 fds=700 | outboxes=8 "), core)
        XCTAssertTrue(core.contains(" paused=0 queuedBytes="), core)
        XCTAssertTrue(core.contains(" shed=0 "), core)
        XCTAssertTrue(core.contains("highWaterBy=transcript-fetch session=AB12CD30 project=39E59D6F-aaaa, "), core)
        XCTAssertTrue(core.contains(", +"), core)
        XCTAssertTrue(
            core.hasSuffix("| highWater footprintBytes=123456789 rssBytes=0 threads=0 fds=0 queuedBytes=0 outboxBytes=0 connBacklogBytes=0 transportBufferedBytes=0"),
            core)
        // Detail: lists give up entries; the fixed fields are all still there.
        let detail = lines[1]
        XCTAssertTrue(detail.contains("closureMemoMissBy=[keyMiss=11,removalStale=12]"), detail)
        XCTAssertTrue(detail.contains("strictHeadsMemoMissBy=["), detail)
        XCTAssertTrue(detail.contains(" more] headsCommits=5 headsCoalesced=6 snapshotMemoHits=7 ledgerWrites=8"), detail)
        XCTAssertTrue(detail.contains("| footprintSplit physFootprintBytes=2000 "), detail)
        XCTAssertTrue(detail.contains("| fdBreakdown fdKinds=[vnode=300 socket=200 pipe=10 kqueue=4 other=2]"), detail)
        XCTAssertTrue(lines[2].hasPrefix("process footprint lanes: laneResets=["), lines[2])
    }

    func testHighWaterByKeepsWholeNamesWithinTheLimitAndFoldsTheRest() {
        XCTAssertEqual(ProcessFootprintLineFormat.cappedHighWaterBy("none"), "none")
        XCTAssertEqual(
            ProcessFootprintLineFormat.cappedHighWaterBy("gc project=39E59D6F, transcript-fetch session=AB12"),
            "gc project=39E59D6F, transcript-fetch session=AB12")
        let name = String(repeating: "x", count: 70)
        // Two 70-character names fit in 160; the third (and the node's own `+2 more`) fold.
        XCTAssertEqual(
            ProcessFootprintLineFormat.cappedHighWaterBy("\(name), \(name), \(name), +2 more"),
            "\(name), \(name), +3 more")
        // One name longer than the limit is cut, never dropped.
        let huge = String(repeating: "y", count: 400)
        let capped = ProcessFootprintLineFormat.cappedHighWaterBy(huge)
        XCTAssertEqual(capped.count, ProcessFootprintLineFormat.highWaterByLimit)
        XCTAssertTrue(capped.hasSuffix("…"), capped)
    }

    func testShortenListsFoldsTheLongestListFirstAndMergesAnExistingMoreEntry() {
        let line = "a=[x1,x2,x3] b=[" + (0..<20).map { "long-entry-\($0)" }.joined(separator: ",") + "] c=[solo]"
        let shorter = ProcessFootprintLineFormat.shortenLists(line, to: 120)
        XCTAssertLessThan(shorter.count, 120, shorter)
        XCTAssertTrue(shorter.hasPrefix("a=[x1,x2,x3] b=[long-entry-0,"), shorter)
        XCTAssertTrue(shorter.hasSuffix(" more] c=[solo]"), shorter)
        // An existing `+N more` is added to, not repeated.
        XCTAssertEqual(
            ProcessFootprintLineFormat.shortenLists("k=[a,b,c,+4 more]", to: 16), "k=[a,b,+5 more]")
        // A line that fits is untouched; one with nothing to fold is cut, ellipsis last, and is
        // still under the limit.
        XCTAssertEqual(ProcessFootprintLineFormat.shortenLists("k=[a,b]", to: 50), "k=[a,b]")
        let hopeless = ProcessFootprintLineFormat.shortenLists(String(repeating: "z", count: 100), to: 40)
        XCTAssertEqual(hopeless.count, 39)
        XCTAssertTrue(hopeless.hasSuffix(" …"), hopeless)
    }

    func testASummaryWithoutLaneResetsComesBackUntouched() {
        let summary = "outboxes=0 queuedBytes=0 topLanes=[none]"
        let split = ProcessFootprintLineFormat.splitLaneResets(summary)
        XCTAssertEqual(split.rest, summary)
        XCTAssertNil(split.laneResets)
    }

    // MARK: Recency (1037 K)

    private final class FakeDate: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var value: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private func sticky(_ id: String) -> HydrangeaLaneResetSnapshot {
        HydrangeaLaneResetSnapshot(
            lane: "session:\(id)", peer: "291d146de2c6b424", serving: true, refused: 40,
            lastEnd: "refused:notDesignated:standby")
    }

    private func live(sent: Int, ended: Int = 0) -> HydrangeaLaneResetSnapshot {
        HydrangeaLaneResetSnapshot(
            lane: "session:CAAF084B", peer: "291d146de2c6b424", serving: true, resetsSent: sent,
            ended: ended, lastEnd: ended > 0 ? "sink-closed" : nil)
    }

    func testTheEntryThatChangedMostRecentlyComesFirstWhateverItWeighs() {
        var recency = ProcessFootprintLaneResetRecency()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let heavy = HydrangeaLaneResetSnapshot(
            lane: "session:HEAVY001", peer: "291d146de2c6b424", serving: true, resetsSent: 900)
        // First sight: equal times, so heaviest first.
        XCTAssertEqual(
            recency.rank([live(sent: 1), heavy], now: start).map(\.lane),
            ["session:HEAVY001", "session:CAAF084B"])
        // Only the light lane's counters move: it is now the most recent.
        XCTAssertEqual(
            recency.rank([live(sent: 2), heavy], now: start.addingTimeInterval(60)).map(\.lane),
            ["session:CAAF084B", "session:HEAVY001"])
        // Unchanged counters do not refresh a lane: the order holds a minute later.
        XCTAssertEqual(
            recency.rank([live(sent: 2), heavy], now: start.addingTimeInterval(120)).map(\.lane),
            ["session:CAAF084B", "session:HEAVY001"])
        // A new cause on the heavy lane (same counters) counts as a change.
        var retold = heavy
        retold.lastEnd = "stop-sent:unwanted"
        XCTAssertEqual(
            recency.rank([live(sent: 2), retold], now: start.addingTimeInterval(180)).map(\.lane),
            ["session:HEAVY001", "session:CAAF084B"])
    }

    func testALaunchTimeRefusalDropsOutTenMinutesAfterItLastChanged() {
        var recency = ProcessFootprintLaneResetRecency()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = sticky("11111111")
        // Seen at launch: still shown while it is fresh.
        XCTAssertEqual(recency.rank([stale], now: start).count, 1)
        XCTAssertEqual(recency.rank([stale], now: start.addingTimeInterval(599)).count, 1)
        // Ten minutes with no change: gone, and the live lane is what is left.
        XCTAssertEqual(
            recency.rank([stale, live(sent: 3)], now: start.addingTimeInterval(600)).map(\.lane),
            ["session:CAAF084B"])
        // A refusal that changes again comes back.
        var refused = stale
        refused.refused = 41
        XCTAssertEqual(recency.rank([refused], now: start.addingTimeInterval(660)).count, 1)
        // A lane with any other content is never pruned for being quiet.
        XCTAssertEqual(
            recency.rank([live(sent: 3)], now: start.addingTimeInterval(7_200)).map(\.lane),
            ["session:CAAF084B"])
        var endedToo = stale
        endedToo.ended = 1
        XCTAssertEqual(recency.rank([endedToo], now: start.addingTimeInterval(7_300)).count, 1)
        XCTAssertEqual(recency.rank([endedToo], now: start.addingTimeInterval(9_000)).count, 1)
    }

    func testTheReporterShowsTheLiveLaneAheadOfStickyLaunchRefusals() {
        let clock = FakeDate()
        let collected = Lines()
        let reporter = ProcessFootprintReporter(
            sampler: ScriptedSampler([sample(), sample(), sample()]),
            emit: { collected.append($0) }, now: { clock.value })
        let stickies = (0..<5).map { sticky("1111111\($0)") }

        // Launch minute: only the stickies exist.
        reporter.report(queues: HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], laneResets: stickies))
        XCTAssertTrue(
            collected.all.last?.hasPrefix("process footprint lanes: laneResets=[session:1111111") == true,
            collected.all.joined(separator: "\n"))

        // Eleven minutes on, the live lane has attached and ended; the stickies never changed.
        clock.advance(660)
        var mark = collected.all.count
        reporter.report(queues: HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], laneResets: stickies + [live(sent: 2, ended: 1)]))
        var minute = Array(collected.all[mark...])
        XCTAssertEqual(minute.count, 3, minute.joined(separator: "\n"))
        XCTAssertEqual(
            minute[2],
            "process footprint lanes: laneResets=[session:CAAF084B>291d146d sent=2 ended=1 refused=0 end=sink-closed]")

        // The live lane moves again a minute later: it stays first.
        clock.advance(60)
        mark = collected.all.count
        reporter.report(queues: HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], laneResets: stickies + [live(sent: 5, ended: 2)]))
        minute = Array(collected.all[mark...])
        XCTAssertTrue(
            minute[2].hasPrefix("process footprint lanes: laneResets=[session:CAAF084B>291d146d sent=5"),
            minute.joined(separator: "\n"))
    }

    func testTheReporterEmitsCoreDetailAndLanesAndReturnsTheCoreLine() {
        let collected = Lines()
        let reporter = ProcessFootprintReporter(
            sampler: ScriptedSampler([sample(breakdown: String(repeating: "socket=1 ", count: 80))]),
            emit: { collected.append($0) })
        let line = reporter.report(queues: diagnostics(laneResets: resets(5)))
        XCTAssertEqual(collected.all.count, 3)
        XCTAssertEqual(collected.all.first, line)
        XCTAssertTrue(collected.all[1].hasPrefix("process footprint detail: "), collected.all[1])
        XCTAssertTrue(collected.all[1].contains("| fdBreakdown socket=1 "), collected.all[1])
        XCTAssertTrue(collected.all[1].contains(" more | footprintSplit "), collected.all[1])
        XCTAssertTrue(collected.all[2].hasPrefix("process footprint lanes: "), collected.all[2])
        for emitted in collected.all {
            XCTAssertLessThan(emitted.count, ProcessFootprintLineFormat.lineLimit, emitted)
        }
    }
}
