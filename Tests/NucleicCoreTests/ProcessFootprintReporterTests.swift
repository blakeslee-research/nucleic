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
        XCTAssertEqual(lines.all, [line])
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

/// 1036 launch soak: the growing `laneResets=[…]` list pushed `strictHeadsMemoMissBy`,
/// `footprintSplit`, `highWater` and `fdBreakdown` past the unified log's limit. It is capped, last,
/// and moves to a second line when the line would be long.
final class ProcessFootprintLaneResetsTests: XCTestCase {
    private func resets(_ count: Int) -> [HydrangeaLaneResetSnapshot] {
        (0..<count).map {
            HydrangeaLaneResetSnapshot(
                lane: "session:0000000\($0)", peer: "291d146de2c6b424", serving: true,
                resetsSent: 10 + $0)
        }
    }

    private func diagnostics(laneResets: [HydrangeaLaneResetSnapshot]) -> HydrangeaQueueDiagnostics {
        HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [],
            strictHeadsMemo: HydrangeaStrictHeadsMemoStats(missBy: ["noEntry": 3]),
            laneResets: laneResets)
    }

    private func sample(breakdown: String? = nil) -> ProcessFootprintSample {
        ProcessFootprintSample(
            footprintBytes: 2_000, residentBytes: 3_000, threadCount: 40, openDescriptors: 700,
            physFootprintBytes: 2_000, internalBytes: 1_500, externalBytes: 300,
            reusableBytes: 70, compressedBytes: 90, descriptorBreakdown: breakdown)
    }

    func testLaneResetsIsTheLastFieldAndEveryDiagnosticFieldComesBeforeIt() {
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(breakdown: "file=300 socket=200"),
            queues: diagnostics(laneResets: resets(3)), highWater: ProcessFootprintHighWater())
        let text = lines.joined(separator: "\n")
        func index(_ needle: String) -> Int? {
            text.range(of: needle).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
        }
        let missBy = index("strictHeadsMemoMissBy=[noEntry=3]")
        let split = index("footprintSplit ")
        let marks = index("| highWater ")
        let fds = index("| fdBreakdown file=300 socket=200")
        let lanes = index("laneResets=[")
        XCTAssertNotNil(missBy, text)
        XCTAssertNotNil(lanes, text)
        XCTAssertLessThan(missBy!, split!, text)
        XCTAssertLessThan(split!, marks!, text)
        XCTAssertLessThan(marks!, fds!, text)
        XCTAssertLessThan(fds!, lanes!, text)
        // The field names are the ones the soak greps for.
        XCTAssertTrue(text.contains("laneResets=[session:00000002>291d146d sent=12,"), text)
    }

    func testLaneResetsKeepsTheHeaviestFourAndCountsTheRest() {
        // `make` keeps five; the reporter shows the first four and says one more.
        let queues = diagnostics(laneResets: resets(9))
        XCTAssertEqual(queues.laneResets.count, 5)
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(), queues: queues, highWater: ProcessFootprintHighWater())
        let text = lines.joined(separator: "\n")
        XCTAssertTrue(text.contains("session:00000008>"), text)
        XCTAssertTrue(text.contains("session:00000005>"), text)
        XCTAssertFalse(text.contains("session:00000004>"), text)
        XCTAssertTrue(text.contains(",+1 more]"), text)
    }

    func testAShortLineKeepsLaneResetsInline() {
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: ProcessFootprintSample(footprintBytes: 1, residentBytes: 1),
            queues: HydrangeaQueueDiagnostics.make(
                outboxes: [], connections: [], laneResets: resets(1)),
            highWater: ProcessFootprintHighWater())
        XCTAssertEqual(lines.count, 1)
        XCTAssertLessThanOrEqual(lines[0].count, ProcessFootprintLineFormat.lineLimit)
        XCTAssertTrue(lines[0].hasSuffix("laneResets=[session:00000000>291d146d sent=10]"), lines[0])
    }

    func testALongLineMovesLaneResetsToASecondLine() {
        let long = String(repeating: "socket=1 ", count: 80)
        let lines = ProcessFootprintLineFormat.renderLines(
            sample: sample(breakdown: long), queues: diagnostics(laneResets: resets(5)),
            highWater: ProcessFootprintHighWater())
        XCTAssertEqual(lines.count, 2, lines.joined(separator: "\n"))
        XCTAssertFalse(lines[0].contains("laneResets"), lines[0])
        XCTAssertTrue(lines[0].contains("| fdBreakdown socket=1 "), lines[0])
        XCTAssertTrue(
            lines[1].hasPrefix("process footprint lanes: laneResets=[session:00000004>"), lines[1])
        XCTAssertTrue(lines[1].hasSuffix(",+1 more]"), lines[1])
    }

    func testTheReporterEmitsTheSecondLineAndReturnsTheMinuteLine() {
        let collected = Lines()
        let long = String(repeating: "socket=1 ", count: 80)
        let reporter = ProcessFootprintReporter(
            sampler: ScriptedSampler([sample(breakdown: long)]), emit: { collected.append($0) })
        let line = reporter.report(queues: diagnostics(laneResets: resets(5)))
        XCTAssertEqual(collected.all.count, 2)
        XCTAssertEqual(collected.all.first, line)
        XCTAssertTrue(collected.all[1].hasPrefix("process footprint lanes: "), collected.all[1])
    }

    func testASummaryWithoutLaneResetsComesBackUntouched() {
        let summary = "outboxes=0 queuedBytes=0 topLanes=[none]"
        let split = ProcessFootprintLineFormat.splitLaneResets(summary)
        XCTAssertEqual(split.rest, summary)
        XCTAssertNil(split.laneResets)
    }
}
