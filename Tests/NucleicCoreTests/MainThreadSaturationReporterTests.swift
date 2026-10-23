import XCTest
@testable import NucleicCore

/// A scripted main thread: the test says how busy it was over each interval and the sampler
/// reports the cumulative CPU that implies. No real clock, no real thread.
private final class FakeSampler: MainThreadSaturationSampling, @unchecked Sendable {
    var mainCPU: TimeInterval = 0
    var processCPU: TimeInterval = 0
    var detailCalls = 0

    func mainThreadCPUSeconds() -> TimeInterval? { mainCPU }
    func processCPUSeconds() -> TimeInterval? { processCPU }
    func detail() -> MainThreadSaturationDetail {
        detailCalls += 1
        return MainThreadSaturationDetail(
            residentBytes: 512 * 1_048_576, threadCount: 40,
            stackSamples: [["App  render + 4  (0x1)", "App  layout + 8  (0x2)"]],
            stackSampleInterval: 0.02)
    }
}

final class MainThreadSaturationReporterTests: XCTestCase {
    private func drive(
        _ policy: inout MainThreadSaturationPolicy, utilisation: Double, from: TimeInterval,
        to: TimeInterval, step: TimeInterval = 5
    ) -> [TimeInterval] {
        var fired: [TimeInterval] = []
        var t = from
        while t <= to {
            if policy.observe(utilisation: utilisation, at: t) { fired.append(t) }
            t += step
        }
        return fired
    }

    // MARK: Policy

    func testFiresOnlyAfterSustainedWindow() {
        var p = MainThreadSaturationPolicy()
        XCTAssertEqual(drive(&p, utilisation: 0.9, from: 0, to: 25), [])
        XCTAssertEqual(drive(&p, utilisation: 0.9, from: 30, to: 30), [30])
    }

    func testThresholdIsInclusiveAndDipResetsStreak() {
        var p = MainThreadSaturationPolicy()
        XCTAssertEqual(drive(&p, utilisation: 0.79, from: 0, to: 300), [])
        XCTAssertEqual(drive(&p, utilisation: 0.8, from: 305, to: 330), [])
        // 25 s in, a dip below the threshold restarts the clock.
        _ = drive(&p, utilisation: 0.5, from: 335, to: 335)
        XCTAssertNil(p.streak(at: 335))
        XCTAssertEqual(drive(&p, utilisation: 0.95, from: 340, to: 365), [])
        XCTAssertEqual(drive(&p, utilisation: 0.95, from: 370, to: 370), [370])
    }

    func testCooldownGivesOneReportPerHourForSustainedSaturation() {
        var p = MainThreadSaturationPolicy(maxReportsPerRun: 10)
        XCTAssertEqual(drive(&p, utilisation: 1, from: 0, to: 7300), [30, 3630, 7230])
    }

    func testQuotaCapsReportsPerRun() {
        var p = MainThreadSaturationPolicy(cooldownSeconds: 100)
        XCTAssertEqual(drive(&p, utilisation: 1, from: 0, to: 2000).count, 3)
        XCTAssertEqual(p.reportsThisRun, 3)
        // The streak survives the exhausted quota, but nothing more fires.
        XCTAssertNotNil(p.streak(at: 2000))
        XCTAssertEqual(drive(&p, utilisation: 1, from: 2005, to: 9000), [])
    }

    func testDefaultsMatchTheRunawayReportersQuota() {
        let saturation = MainThreadSaturationPolicy()
        let runaway = CPURunawayPolicy()
        XCTAssertEqual(saturation.maxReportsPerRun, runaway.maxReportsPerRun)
        XCTAssertEqual(saturation.cooldownSeconds, runaway.cooldownSeconds)
        XCTAssertEqual(saturation.threshold, 0.8)
        XCTAssertEqual(saturation.sustainedSeconds, 30)
    }

    // MARK: Tracker

    func testTrackerTurnsCumulativeCPUIntoUtilisationAndSkipsTheFirstReading() {
        var tracker = MainThreadSaturationTracker()
        XCTAssertNil(tracker.record(mainCPUSeconds: 0, processCPUSeconds: 0, at: 0))
        XCTAssertTrue(tracker.series.isEmpty)
        // 4.5 s of main-thread CPU and 12 s of process CPU over 5 s.
        XCTAssertNil(tracker.record(mainCPUSeconds: 4.5, processCPUSeconds: 12, at: 5))
        XCTAssertEqual(tracker.series.count, 1)
        XCTAssertEqual(tracker.series[0].utilisation, 0.9, accuracy: 1e-9)
        XCTAssertEqual(tracker.series[0].processCores ?? 0, 2.4, accuracy: 1e-9)
    }

    func testTrackerClampsGranularityOvershootAndCapsRetainedSeries() {
        var tracker = MainThreadSaturationTracker(policy: MainThreadSaturationPolicy(threshold: 2))
        var cpu = 0.0
        for i in 0..<(MainThreadSaturationTracker.maxSeries + 40) {
            _ = tracker.record(mainCPUSeconds: cpu, processCPUSeconds: nil, at: TimeInterval(i * 5))
            cpu += 5.2
        }
        XCTAssertEqual(tracker.series.count, MainThreadSaturationTracker.maxSeries)
        XCTAssertEqual(tracker.series.last?.utilisation, 1)
        XCTAssertNil(tracker.series.last?.processCores)
    }

    // MARK: Reporter on a fake sampler

    /// A reporter on the production default policy whose `tick` the test drives by hand.
    private func reporter(
        sampler: FakeSampler, sink: @escaping @Sendable (MainThreadSaturationReportInput) -> Void
    ) -> MainThreadSaturationReporter {
        MainThreadSaturationReporter(sampler: sampler, emit: sink, now: { Date(timeIntervalSince1970: 1_000) })
    }

    private final class Sink: @unchecked Sendable {
        var inputs: [MainThreadSaturationReportInput] = []
    }

    /// Advances the fake by `seconds` at `utilisation` and ticks the reporter.
    private func step(
        _ r: MainThreadSaturationReporter, _ s: FakeSampler, utilisation: Double, at wall: TimeInterval,
        interval: TimeInterval = 5
    ) {
        s.mainCPU += utilisation * interval
        s.processCPU += (utilisation + 0.5) * interval
        r.tick(at: wall)
    }

    func testReporterWritesOneReportAfterTheSustainedWindow() {
        let sampler = FakeSampler()
        let sink = Sink()
        let r = reporter(sampler: sampler) { sink.inputs.append($0) }
        r.tick(at: 0)   // primes the meters
        for t in stride(from: 5.0, through: 30.0, by: 5) { step(r, sampler, utilisation: 0.92, at: t) }
        XCTAssertTrue(sink.inputs.isEmpty, "30 s of 92% from the first full sample is only 25 s sustained")
        XCTAssertEqual(sampler.detailCalls, 0, "the expensive detail is gathered only at fire time")
        step(r, sampler, utilisation: 0.92, at: 35)
        XCTAssertEqual(sink.inputs.count, 1)
        XCTAssertEqual(sampler.detailCalls, 1)

        let input = sink.inputs[0]
        XCTAssertEqual(input.trigger.sustainedFor, 30)
        XCTAssertEqual(input.trigger.series.count, 7)
        XCTAssertEqual(input.threshold, 0.8)
        XCTAssertEqual(MainThreadSaturationReportFormat.windowUtilisation(input.trigger), 0.92, accuracy: 1e-9)
    }

    func testReporterStaysQuietBelowThreshold() {
        let sampler = FakeSampler()
        let sink = Sink()
        let r = reporter(sampler: sampler) { sink.inputs.append($0) }
        r.tick(at: 0)
        for t in stride(from: 5.0, through: 600.0, by: 5) { step(r, sampler, utilisation: 0.6, at: t) }
        XCTAssertTrue(sink.inputs.isEmpty)
    }

    func testReporterRespectsCooldownAndQuotaAcrossAnEpisode() {
        let sampler = FakeSampler()
        let sink = Sink()
        let r = reporter(sampler: sampler) { sink.inputs.append($0) }
        r.tick(at: 0)
        // Saturated for just over two hours: first report at 35 s, the next one an hour later.
        for t in stride(from: 5.0, through: 7300.0, by: 5) { step(r, sampler, utilisation: 1, at: t) }
        XCTAssertEqual(sink.inputs.count, 3)
        XCTAssertEqual(sink.inputs.map(\.trigger.wall), [35, 3635, 7235])
        // The default quota is three per run: a fourth hour of saturation stays silent.
        for t in stride(from: 7305.0, through: 11000.0, by: 5) { step(r, sampler, utilisation: 1, at: t) }
        XCTAssertEqual(sink.inputs.count, 3)
    }

    // MARK: Report text

    func testReportRendersSeriesProcessFactsStackProfileAndSampleInstruction() {
        let series = [
            MainThreadUtilisationSample(wall: 5, utilisation: 0.85, processCores: 1.2),
            MainThreadUtilisationSample(wall: 35, utilisation: 0.95, processCores: 1.6),
        ]
        let input = MainThreadSaturationReportInput(
            date: Date(timeIntervalSince1970: 0), pid: 4242,
            trigger: MainThreadSaturationTrigger(wall: 35, sustainedFor: 30, series: series),
            threshold: 0.8, processCPUSeconds: 321.5,
            detail: MainThreadSaturationDetail(
                residentBytes: 2 * 1_073_741_824, threadCount: 77,
                hottestThreads: [CPUThreadSample(id: 1, name: "main", cpuSeconds: 200)],
                stackSamples: [
                    ["App  render + 4  (0x1)", "App  layout + 8  (0x2)"],
                    ["App  render + 12  (0x3)", "App  layout + 8  (0x2)", "App  main + 1  (0x4)"],
                ],
                stackSampleInterval: 0.02))
        let text = MainThreadSaturationReportFormat.render(input)
        XCTAssertTrue(text.hasPrefix("Main thread saturated: 90% busy for 30s (threshold 80%)"))
        XCTAssertTrue(text.contains("PID: 4242"))
        XCTAssertTrue(text.contains("RSS 2048 MB"))
        XCTAssertTrue(text.contains("77 threads"))
        XCTAssertTrue(text.contains("-30s  85%  process 1.20 cores"))
        XCTAssertTrue(text.contains("-0s  95%  process 1.60 cores"))
        XCTAssertTrue(text.contains("2/2  App  render"))
        XCTAssertTrue(text.contains("2/2  App  layout"))
        XCTAssertTrue(text.contains("1/2  App  main"))
        XCTAssertTrue(text.contains("sample 4242 5 -file"))
        XCTAssertEqual(
            MainThreadSaturationReportFormat.notice(input, file: "f.txt"),
            "Main thread saturated: 90% busy for 30s (threshold 80%) — report saved to f.txt")
    }

    func testReportWithoutStackSamplesSaysSoAndStillCarriesTheInstruction() {
        let input = MainThreadSaturationReportInput(
            date: Date(timeIntervalSince1970: 0), pid: 1,
            trigger: MainThreadSaturationTrigger(
                wall: 10, sustainedFor: 30,
                series: [MainThreadUtilisationSample(wall: 10, utilisation: 0.9)]),
            threshold: 0.8, processCPUSeconds: nil, detail: MainThreadSaturationDetail())
        let text = MainThreadSaturationReportFormat.render(input)
        XCTAssertTrue(text.contains("No in-process stack samples"))
        XCTAssertTrue(text.contains("sample 1 5 -file"))
    }

    func testStackProfileStripsOffsetsAndCountsInclusiveFramesOncePerStack() {
        XCTAssertEqual(MainThreadStackProfile.symbol(of: "App  f + 16  (0xabc)"), "App  f")
        XCTAssertEqual(MainThreadStackProfile.symbol(of: "0xabc"), "0xabc")
        let lines = MainThreadStackProfile.render(
            [["A  f + 1  (0x1)", "A  g + 1  (0x2)", "A  g + 9  (0x3)"]], interval: 0.02)
        XCTAssertEqual(lines.filter { $0.contains("1/1  A  g") }.count, 1)
        XCTAssertTrue(MainThreadStackProfile.render([], interval: 0.02).isEmpty)
    }

    #if !os(macOS)
    func testLinuxSamplerReadsTheMainThreadAndProcessCPU() {
        let sampler = SystemMainThreadSampler()
        XCTAssertNotNil(sampler.mainThreadCPUSeconds())
        XCTAssertNotNil(sampler.processCPUSeconds())
        XCTAssertNotNil(sampler.detail().residentBytes)
    }
    #endif
}
