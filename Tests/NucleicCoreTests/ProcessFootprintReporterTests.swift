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
