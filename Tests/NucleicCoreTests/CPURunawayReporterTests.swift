import XCTest
@testable import NucleicCore

final class CPURunawayReporterTests: XCTestCase {
    private func drive(
        _ policy: inout CPURunawayPolicy, cores: Double, from: TimeInterval, to: TimeInterval,
        step: TimeInterval = 5, responsive: Bool = true
    ) -> [TimeInterval] {
        var fired: [TimeInterval] = []
        var t = from
        while t <= to {
            if policy.observe(cores: cores, at: t, mainResponsive: responsive) { fired.append(t) }
            t += step
        }
        return fired
    }

    func testFiresOnlyAfterSustainedDuration() {
        var p = CPURunawayPolicy()
        XCTAssertEqual(drive(&p, cores: 10, from: 0, to: 55), [])
        XCTAssertEqual(drive(&p, cores: 10, from: 60, to: 60), [60])
    }

    func testThresholdIsExclusiveAndDipResetsStreak() {
        var p = CPURunawayPolicy()
        XCTAssertEqual(drive(&p, cores: 4.0, from: 0, to: 300), [])
        _ = drive(&p, cores: 9, from: 0, to: 55)
        _ = drive(&p, cores: 1, from: 60, to: 60)
        XCTAssertEqual(drive(&p, cores: 9, from: 65, to: 120), [])
        XCTAssertEqual(drive(&p, cores: 9, from: 125, to: 125), [125])
    }

    func testUnresponsiveMainThreadIsTheHangReportersCase() {
        var p = CPURunawayPolicy()
        XCTAssertEqual(drive(&p, cores: 12, from: 0, to: 600, responsive: false), [])
        XCTAssertNil(p.streak(at: 600))
    }

    func testCooldownGivesOneReportPerHourForSustainedRunaway() {
        var p = CPURunawayPolicy(maxReportsPerRun: 10)
        XCTAssertEqual(drive(&p, cores: 12, from: 0, to: 7300), [60, 3660, 7260])
    }

    func testQuotaCapsReportsPerRun() {
        var p = CPURunawayPolicy(cooldownSeconds: 100)
        XCTAssertEqual(drive(&p, cores: 12, from: 0, to: 2000).count, 3)
        XCTAssertEqual(p.reportsThisRun, 3)
    }

    func testCoresMeter() {
        var m = CPUCoresMeter()
        XCTAssertNil(m.cores(cpuSeconds: 10, at: 100))
        XCTAssertEqual(m.cores(cpuSeconds: 60, at: 105)!, 10, accuracy: 1e-9)
        XCTAssertNil(m.cores(cpuSeconds: 61, at: 105))
    }

    func testReportFormat() {
        let threads = (0..<3).map {
            CPUThreadSample(id: UInt64($0), name: "hydrangea.fsevents", cpuSeconds: 100, cores: 3)
        } + [CPUThreadSample(id: 9, name: "main", cpuSeconds: 4, cores: 0.1, backtrace: ["libx  spin + 4  (0x10)"])]
        let input = CPURunawayReportInput(
            date: Date(timeIntervalSince1970: 0), pid: 42, processCores: 9.1, processCPUSeconds: 1234.5,
            sustainedFor: 60, thresholdCores: 4, threads: threads,
            watcherCounts: "streams=53", activitySummary: "2 turns in flight")
        let text = CPURunawayReportFormat.render(input)
        XCTAssertTrue(text.hasPrefix("CPU runaway: 9.1 cores for 60s (threshold 4.0)\n"))
        XCTAssertTrue(text.contains("9.00 cores  ×3  hydrangea.fsevents"))
        XCTAssertTrue(text.contains("0  libx  spin + 4  (0x10)"))
        XCTAssertTrue(text.contains("Watcher counts: streams=53"))
        XCTAssertTrue(text.contains("Activity: 2 turns in flight"))
        XCTAssertEqual(
            CPURunawayReportFormat.notice(input, file: "cpu-x.txt"),
            "CPU runaway: 9.1 cores for 60s (threshold 4.0) — report saved to cpu-x.txt")
    }

    func testProcStatParsing() {
        let line = "123 (my (weird) name) S 1 2 3 4 5 6 7 8 9 10 500 250 0 0 20 0 1 0 100 1000 1 0"
        let r = ProcStat.parse(line)
        XCTAssertEqual(r?.name, "my (weird) name")
        XCTAssertEqual(r?.cpuSeconds ?? 0, 7.5, accuracy: 1e-9)
        XCTAssertNil(ProcStat.parse("garbage"))
    }
}
