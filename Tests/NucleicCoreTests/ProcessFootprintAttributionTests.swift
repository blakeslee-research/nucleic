import HydrangeaCore
import XCTest
@testable import NucleicCore

/// A scripted process whose 1 s (`memorySample`) and minute (`sample`) reads pop from one list,
/// so a test says exactly which reading each call sees.
private final class ScriptedMemory: ProcessFootprintSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [ProcessFootprintSample]

    init(_ readings: [ProcessFootprintSample]) { self.readings = readings }

    private func next() -> ProcessFootprintSample {
        lock.withLock { readings.isEmpty ? ProcessFootprintSample() : readings.removeFirst() }
    }

    func sample() -> ProcessFootprintSample { next() }
    func memorySample() -> ProcessFootprintSample { next() }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var all: [String] { lock.withLock { storage } }
    func append(_ line: String) { lock.withLock { storage.append(line) } }
}

private let megabyte: UInt64 = 1024 * 1024

final class ProcessFootprintAttributionTests: XCTestCase {
    // MARK: Registry

    func testRegistryNamesTasksOldestFirstAndClearsOnEnd() {
        let registry = HydrangeaActiveTasks()
        XCTAssertEqual(registry.names, [])
        XCTAssertEqual(registry.summary, "none")

        let gc = registry.begin("gc project=39E59D6F")
        let fetch = registry.begin("transcript-fetch session=AB12CD34")
        XCTAssertEqual(registry.names, ["gc project=39E59D6F", "transcript-fetch session=AB12CD34"])
        XCTAssertEqual(registry.summary, "gc project=39E59D6F, transcript-fetch session=AB12CD34")

        registry.end(gc)
        XCTAssertEqual(registry.names, ["transcript-fetch session=AB12CD34"])
        // A second end of the same token clears nothing else.
        registry.end(gc)
        XCTAssertEqual(registry.names, ["transcript-fetch session=AB12CD34"])
        registry.end(fetch)
        XCTAssertEqual(registry.summary, "none")
    }

    func testRegistryKeepsDuplicateNamesAsSeparateEntries() {
        let registry = HydrangeaActiveTasks()
        let first = registry.begin("transcript-fetch session=AB12CD34")
        _ = registry.begin("transcript-fetch session=AB12CD34")
        registry.end(first)
        XCTAssertEqual(registry.names, ["transcript-fetch session=AB12CD34"])
    }

    func testRegistryNamesTasksCorrectlyUnderConcurrentEnterAndExit() async {
        let registry = HydrangeaActiveTasks()
        let resident = registry.begin("hydration chats=37")

        // 200 tasks enter, hold until released, then exit; odd ones leave first.
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    let token = registry.begin("task-\(index)")
                    await Task.yield()
                    if index % 2 == 1 { registry.end(token) }
                    await Task.yield()
                    if index % 2 == 0 { registry.end(token) }
                }
            }
        }
        // Everything entered has exited; only the resident task remains.
        XCTAssertEqual(registry.names, ["hydration chats=37"])

        // While 50 are held at once, all 50 and the resident one are named.
        let held = (0..<50).map { registry.begin("held-\($0)") }
        XCTAssertEqual(registry.names.count, 51)
        XCTAssertEqual(Set(registry.names), Set(["hydration chats=37"] + (0..<50).map { "held-\($0)" }))
        for token in held { registry.end(token) }
        registry.end(resident)
        XCTAssertEqual(registry.names, [])
    }

    func testScopedClearsOnReturnAndOnThrow() async {
        struct Boom: Error {}
        let registry = HydrangeaActiveTasks()
        let seen = await registry.scoped("gc project=1") { registry.names }
        XCTAssertEqual(seen, ["gc project=1"])
        XCTAssertEqual(registry.names, [])

        do {
            try await registry.scoped("gc project=2") { throw Boom() }
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(registry.names, [])
    }

    func testSummaryFoldsPastTheLimit() {
        let registry = HydrangeaActiveTasks()
        for index in 0..<(HydrangeaActiveTasks.summaryLimit + 3) { _ = registry.begin("t\(index)") }
        let summary = registry.summary
        XCTAssertTrue(summary.hasPrefix("t0, t1, t2"), summary)
        XCTAssertTrue(summary.hasSuffix(", +3 more"), summary)
        XCTAssertFalse(summary.contains("t\(HydrangeaActiveTasks.summaryLimit)"), summary)
    }

    // MARK: 1 s peak sampler

    private func makeReporter(
        _ readings: [ProcessFootprintSample], registry: HydrangeaActiveTasks = HydrangeaActiveTasks()
    ) -> (ProcessFootprintReporter, Collected) {
        let lines = Collected()
        let reporter = ProcessFootprintReporter(
            sampler: ScriptedMemory(readings), emit: { lines.append($0) }, activeTasks: registry)
        return (reporter, lines)
    }

    private func reading(footprint: UInt64, rss: UInt64 = 0) -> ProcessFootprintSample {
        ProcessFootprintSample(footprintBytes: footprint, residentBytes: rss)
    }

    func testPeakLogsOnlyWhenFootprintBeatsTheLastLoggedPeakBy64MB() {
        let registry = HydrangeaActiveTasks()
        let (reporter, lines) = makeReporter(
            [
                reading(footprint: 500 * megabyte, rss: 900 * megabyte),  // first reading: logs
                reading(footprint: 550 * megabyte),  // +50 MB: quiet
                reading(footprint: 563 * megabyte),  // +63 MB over the logged 500: quiet
                reading(footprint: 565 * megabyte),  // +65 MB: logs
                reading(footprint: 300 * megabyte),  // falls: quiet
                reading(footprint: 560 * megabyte),  // below the logged peak: quiet
                reading(footprint: 629 * megabyte),  // +64 MB over 565: logs
            ], registry: registry)

        XCTAssertNotNil(reporter.samplePeak())
        _ = registry.begin("gc project=39E59D6F")
        XCTAssertNil(reporter.samplePeak())
        XCTAssertNil(reporter.samplePeak())
        XCTAssertNotNil(reporter.samplePeak())
        XCTAssertNil(reporter.samplePeak())
        XCTAssertNil(reporter.samplePeak())
        XCTAssertNotNil(reporter.samplePeak())
        XCTAssertEqual(lines.all.count, 3)
    }

    func testPeakLineNamesTheActiveTasksAndFigures() {
        let registry = HydrangeaActiveTasks()
        let (reporter, lines) = makeReporter(
            [
                ProcessFootprintSample(
                    footprintBytes: 100 * megabyte, residentBytes: 200 * megabyte),
                ProcessFootprintSample(
                    footprintBytes: 2_350_000_000, residentBytes: 3_100_000_000,
                    internalBytes: 2_100_000_000, externalBytes: 150_000_000,
                    reusableBytes: 40_000_000, compressedBytes: 60_000_000),
            ], registry: registry)
        reporter.samplePeak()

        let gc = registry.begin("gc project=39E59D6F")
        let fetch = registry.begin("transcript-fetch session=AB12CD34")
        let hydration = registry.begin("hydration chats=37")
        let line = reporter.samplePeak()
        _ = (gc, fetch, hydration)

        XCTAssertEqual(
            line,
            "footprint peak: footprintBytes=2350000000 rssBytes=3100000000 "
                + "active=[gc project=39E59D6F, transcript-fetch session=AB12CD34, hydration chats=37] "
                + "prevPeakBytes=\(100 * megabyte) internalBytes=2100000000 externalBytes=150000000 "
                + "reusableBytes=40000000 compressedBytes=60000000")
        XCTAssertEqual(lines.all.last, line)
    }

    func testPeakLineWithNothingActiveHasAnEmptyList() {
        let (reporter, _) = makeReporter([reading(footprint: 200 * megabyte, rss: 300 * megabyte)])
        let line = reporter.samplePeak()
        XCTAssertTrue(line?.contains("active=[] ") == true, line ?? "nil")
    }

    func testPeakIgnoresAnUnreadableFootprint() {
        let (reporter, lines) = makeReporter([ProcessFootprintSample(threadCount: 3)])
        XCTAssertNil(reporter.samplePeak())
        XCTAssertEqual(lines.all, [])
    }

    // MARK: Minute line

    func testMinuteLineCarriesHighWaterByAndTheTaskVMInfoSplit() {
        let registry = HydrangeaActiveTasks()
        let gc = registry.begin("gc project=39E59D6F")
        let (reporter, lines) = makeReporter(
            [
                ProcessFootprintSample(
                    footprintBytes: 2_000, residentBytes: 3_000, threadCount: 40, openDescriptors: 120,
                    physFootprintBytes: 2_000, internalBytes: 1_500, externalBytes: 300,
                    reusableBytes: 70, compressedBytes: 90),
            ], registry: registry)
        let line = reporter.report(queues: nil)
        registry.end(gc)

        XCTAssertTrue(
            line.hasPrefix("process footprint: footprintBytes=2000 rssBytes=3000 threads=40 fds=120 | queues=unavailable"),
            line)
        // `highWaterBy` stays on the core line, just before the marks (1037 K).
        XCTAssertTrue(line.contains(" | highWaterBy=gc project=39E59D6F | highWater "), line)
        XCTAssertFalse(line.contains("footprintSplit"), line)
        // The existing marks stay the line's tail, byte for byte.
        XCTAssertTrue(
            line.hasSuffix(
                "| highWater footprintBytes=2000 rssBytes=3000 threads=40 fds=120 queuedBytes=0 "
                    + "outboxBytes=0 connBacklogBytes=0 transportBufferedBytes=0"), line)
        // The task-VM split moved to the detail line, which is always the second one.
        XCTAssertEqual(lines.all.count, 2, lines.all.joined(separator: "\n"))
        XCTAssertEqual(
            lines.all[1],
            "process footprint detail: footprintSplit physFootprintBytes=2000 internalBytes=1500 "
                + "externalBytes=300 reusableBytes=70 compressedBytes=90")
    }

    func testHighWaterByIsTheTaskActiveWhenTheMarkWasSetNotWhenItIsPrinted() {
        let registry = HydrangeaActiveTasks()
        let (reporter, _) = makeReporter(
            [
                reading(footprint: 1_000),  // 1 s sample, idle
                reading(footprint: 3_000),  // 1 s sample during the GC: the high-water
                reading(footprint: 800),  // minute sample after it ended
            ], registry: registry)
        reporter.samplePeak()
        let gc = registry.begin("gc project=39E59D6F")
        reporter.samplePeak()
        registry.end(gc)
        let line = reporter.report(queues: nil)

        XCTAssertEqual(reporter.currentHighWater.footprintBy, "gc project=39E59D6F")
        XCTAssertTrue(line.contains("highWaterBy=gc project=39E59D6F | highWater footprintBytes=3000"), line)
    }

    func testHighWaterByIsNoneWhenNothingWasActive() {
        let (reporter, _) = makeReporter([reading(footprint: 5_000)])
        let line = reporter.report(queues: nil)
        XCTAssertTrue(line.contains("highWaterBy=none | highWater footprintBytes=5000"), line)
    }

    func testSplitReadsZeroWhereThereIsNoTaskVMInfo() {
        let (reporter, lines) = makeReporter([reading(footprint: 1_000, rss: 900)])
        reporter.report(queues: nil)
        XCTAssertTrue(
            lines.all.last?.contains(
                "footprintSplit physFootprintBytes=0 internalBytes=0 externalBytes=0 "
                    + "reusableBytes=0 compressedBytes=0") == true, lines.all.joined(separator: "\n"))
    }

    // MARK: Malloc pressure relief

    func testReliefLogsFootprintBeforeAndAfter() {
        let readings = Collected()
        let values: [UInt64?] = [2_000_000_000, 1_500_000_000]
        let calls = Collected()
        var index = 0
        let result = HydrangeaMallocPressureRelief.run(
            reason: "gc project=39E59D6F", enabled: true,
            footprint: {
                defer { index += 1 }
                calls.append("footprint")
                return values[index]
            },
            relieve: { calls.append("relieve") },
            emit: { readings.append($0) }, gate: HydrangeaMallocReliefBackoff())

        // Ordering: read, relieve, read.
        XCTAssertEqual(calls.all, ["footprint", "relieve", "footprint"])
        XCTAssertEqual(result?.reclaimedBytes, 500_000_000)
        XCTAssertEqual(
            readings.all,
            [
                "malloc pressure relief: reason=gc project=39E59D6F footprintBeforeBytes=2000000000 "
                    + "footprintAfterBytes=1500000000 reclaimedBytes=500000000"
            ])
    }

    func testReliefIsANoOpWhenDisabled() {
        let calls = Collected()
        let result = HydrangeaMallocPressureRelief.run(
            reason: "hydration chats=3", enabled: false,
            footprint: { calls.append("footprint"); return 1 },
            relieve: { calls.append("relieve") },
            emit: { calls.append($0) })
        XCTAssertNil(result)
        XCTAssertEqual(calls.all, [])
    }

    func testReliefCountsAGrowingFootprintAsReclaimingNothing() {
        let result = HydrangeaMallocPressureRelief.Result(
            reason: "x", footprintBeforeBytes: 10, footprintAfterBytes: 30)
        XCTAssertEqual(result.reclaimedBytes, 0)
        XCTAssertTrue(result.line.hasSuffix("reclaimedBytes=0"), result.line)
    }

    func testRealReliefRunsOnThisPlatform() {
        // Darwin relieves and logs; elsewhere the default is a no-op returning nil.
        let result = HydrangeaMallocPressureRelief.run(
            reason: "test", emit: { _ in }, gate: HydrangeaMallocReliefBackoff())
        XCTAssertEqual(result != nil, HydrangeaMallocPressureRelief.isSupported)
    }

    // MARK: Malloc pressure relief back-off (1034 soak: 36 of 36 reliefs reclaimed 0)

    private let reliefStart = Date(timeIntervalSince1970: 1_700_000_000)

    /// One relief against `gate` at `offset` seconds, reading a footprint that drops by
    /// `reclaiming` bytes across the call. `calls` counts the reliefs that really ran.
    @discardableResult
    private func relief(
        _ gate: HydrangeaMallocReliefBackoff, at offset: TimeInterval, reclaiming: UInt64,
        calls: Collected, lines: Collected
    ) -> HydrangeaMallocPressureRelief.Result? {
        var reads: [UInt64?] = [5_000_000, 5_000_000 - reclaiming]
        return HydrangeaMallocPressureRelief.run(
            reason: "gc", enabled: true,
            footprint: { reads.removeFirst() },
            relieve: { calls.append("relieve") },
            emit: { lines.append($0) },
            gate: gate, now: { self.reliefStart.addingTimeInterval(offset) })
    }

    func testReliefBacksOffToHourlyAfterThreeZeroRuns() {
        let gate = HydrangeaMallocReliefBackoff()
        let calls = Collected()
        let lines = Collected()
        let limit = HydrangeaMallocReliefBackoff.consecutiveZeroLimit
        XCTAssertEqual(limit, 3)
        for step in 0..<limit {
            XCTAssertNotNil(
                relief(gate, at: TimeInterval(step) * 60, reclaiming: 0, calls: calls, lines: lines))
        }
        XCTAssertEqual(calls.all.count, 3)

        // Backed off: every call inside the hour is skipped, without reading the footprint.
        for offset in [300, 1_200, 3_000, 3_600 + 119] as [TimeInterval] {
            XCTAssertNil(relief(gate, at: offset, reclaiming: 0, calls: calls, lines: lines))
        }
        XCTAssertEqual(calls.all.count, 3)

        // An hour after the last run that happened, one probe runs; a zero keeps the back-off.
        XCTAssertNotNil(
            relief(gate, at: 120 + 3_600, reclaiming: 0, calls: calls, lines: lines))
        XCTAssertEqual(calls.all.count, 4)
        XCTAssertNil(relief(gate, at: 120 + 3_600 + 60, reclaiming: 0, calls: calls, lines: lines))
        XCTAssertEqual(calls.all.count, 4)
        XCTAssertNotNil(
            relief(gate, at: 120 + 7_200, reclaiming: 0, calls: calls, lines: lines))
        XCTAssertEqual(calls.all.count, 5)
    }

    func testReliefLogsOnlyTheFirstZeroAndEveryNonZero() {
        let gate = HydrangeaMallocReliefBackoff()
        let calls = Collected()
        let lines = Collected()
        relief(gate, at: 0, reclaiming: 0, calls: calls, lines: lines)
        relief(gate, at: 60, reclaiming: 0, calls: calls, lines: lines)
        relief(gate, at: 120, reclaiming: 0, calls: calls, lines: lines)
        // Three runs, one line: the first zero says "nothing to reclaim", the rest repeat it.
        XCTAssertEqual(calls.all.count, 3)
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all[0].hasSuffix("reclaimedBytes=0"), lines.all[0])

        // A run that reclaims logs, and ends the back-off; the zero after it logs again.
        relief(gate, at: 120 + 3_600, reclaiming: 700, calls: calls, lines: lines)
        XCTAssertEqual(gate.zeroStreak, 0)
        XCTAssertEqual(lines.all.count, 2)
        XCTAssertTrue(lines.all[1].hasSuffix("reclaimedBytes=700"), lines.all[1])
        relief(gate, at: 120 + 3_600 + 1, reclaiming: 0, calls: calls, lines: lines)
        XCTAssertEqual(lines.all.count, 3)
        relief(gate, at: 120 + 3_600 + 2, reclaiming: 0, calls: calls, lines: lines)
        XCTAssertEqual(lines.all.count, 3)
    }

    func testANonZeroRunBeforeTheLimitKeepsTheReliefOnEveryCall() {
        let gate = HydrangeaMallocReliefBackoff()
        let calls = Collected()
        let lines = Collected()
        relief(gate, at: 0, reclaiming: 0, calls: calls, lines: lines)
        relief(gate, at: 1, reclaiming: 0, calls: calls, lines: lines)
        relief(gate, at: 2, reclaiming: 1_000, calls: calls, lines: lines)
        relief(gate, at: 3, reclaiming: 0, calls: calls, lines: lines)
        relief(gate, at: 4, reclaiming: 0, calls: calls, lines: lines)
        // The streak restarted at the non-zero, so all five ran.
        XCTAssertEqual(calls.all.count, 5)
        XCTAssertEqual(gate.zeroStreak, 2)
    }

    func testAZoneReleasedFigureIsPrintedOnlyWhenKnown() {
        let known = HydrangeaMallocPressureRelief.Result(
            reason: "gc", footprintBeforeBytes: 10, footprintAfterBytes: 10, zoneReleasedBytes: 4_096)
        XCTAssertTrue(known.line.hasSuffix("reclaimedBytes=0 zoneReleasedBytes=4096"), known.line)
        let unknown = HydrangeaMallocPressureRelief.Result(
            reason: "gc", footprintBeforeBytes: 10, footprintAfterBytes: 10)
        XCTAssertFalse(unknown.line.contains("zoneReleasedBytes"), unknown.line)
    }
}
