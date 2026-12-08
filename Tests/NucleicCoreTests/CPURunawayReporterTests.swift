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

    func testCooldownGivesOneReportPerHourForSustainedRunaway() {
        var p = CPURunawayPolicy(maxReportsPerRun: 10)
        XCTAssertEqual(drive(&p, cores: 12, from: 0, to: 7300), [60, 3660, 7260])
    }

    func testQuotaCapsReportsPerRun() {
        var p = CPURunawayPolicy(cooldownSeconds: 100)
        XCTAssertEqual(drive(&p, cores: 12, from: 0, to: 2000).count, 3)
        XCTAssertEqual(p.reportsThisRun, 3)
    }

    func testProcStatParsing() {
        let line = "123 (my (weird) name) S 1 2 3 4 5 6 7 8 9 10 500 250 0 0 20 0 1 0 100 1000 1 0"
        let r = ProcStat.parse(line)
        XCTAssertEqual(r?.name, "my (weird) name")
        XCTAssertEqual(r?.cpuSeconds ?? 0, 7.5, accuracy: 1e-9)
        XCTAssertNil(ProcStat.parse("garbage"))
    }
}
