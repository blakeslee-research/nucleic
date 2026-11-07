import XCTest
@testable import NucleicCore

/// The low CPU tier: more than 0.5 core, unbroken for 10 minutes, with an idle mesh, reported once
/// per process run as a notice. Canary 1032 burned ~0.9 core for 17 hours under the high tier's
/// 4-core threshold and never said a word.
final class CPUSustainedIdleNoticeTests: XCTestCase {
    private func drive(
        _ policy: inout CPUSustainedIdleNoticePolicy, cores: Double, from: TimeInterval,
        to: TimeInterval, step: TimeInterval = 5, idle: Bool = true
    ) -> [TimeInterval] {
        var fired: [TimeInterval] = []
        var t = from
        while t <= to {
            if policy.observe(cores: cores, at: t, meshIdle: idle) { fired.append(t) }
            t += step
        }
        return fired
    }

    // MARK: - Policy (virtual clock)

    func testDefaultsAreHalfACoreForTenMinutes() {
        let p = CPUSustainedIdleNoticePolicy()
        XCTAssertEqual(p.thresholdCores, 0.5)
        XCTAssertEqual(p.sustainedSeconds, 600)
    }

    func testSixTenthsOfACoreForTenIdleMinutesFiresExactlyOnce() {
        var p = CPUSustainedIdleNoticePolicy()
        XCTAssertEqual(drive(&p, cores: 0.6, from: 0, to: 595), [])
        // Hours more of the same burn: one notice, ever.
        XCTAssertEqual(drive(&p, cores: 0.6, from: 600, to: 17 * 3600), [600])
        XCTAssertTrue(p.hasFired)
    }

    func testSixTenthsWithTrafficNeverFires() {
        var p = CPUSustainedIdleNoticePolicy()
        XCTAssertEqual(drive(&p, cores: 0.6, from: 0, to: 6 * 3600, idle: false), [])
        XCTAssertFalse(p.hasFired)
        XCTAssertNil(p.streak(at: 6 * 3600))
    }

    func testThreeTenthsNeverFires() {
        var p = CPUSustainedIdleNoticePolicy()
        XCTAssertEqual(drive(&p, cores: 0.3, from: 0, to: 6 * 3600), [])
        XCTAssertFalse(p.hasFired)
    }

    func testThresholdIsExclusive() {
        var p = CPUSustainedIdleNoticePolicy()
        XCTAssertEqual(drive(&p, cores: 0.5, from: 0, to: 3600), [])
    }

    func testADipOrABurstOfTrafficRestartsTheStreak() {
        var p = CPUSustainedIdleNoticePolicy()
        _ = drive(&p, cores: 0.6, from: 0, to: 590)
        // One tick of traffic: the 590 s already served do not count.
        XCTAssertEqual(drive(&p, cores: 0.6, from: 595, to: 595, idle: false), [])
        XCTAssertEqual(drive(&p, cores: 0.6, from: 600, to: 1190), [])
        // A dip below the threshold restarts it too.
        XCTAssertEqual(drive(&p, cores: 0.1, from: 1195, to: 1195), [])
        XCTAssertEqual(drive(&p, cores: 0.6, from: 1200, to: 1795), [])
        XCTAssertEqual(drive(&p, cores: 0.6, from: 1800, to: 1800), [1800])
    }

    // MARK: - Reporter (fake sampler)

    private final class FakeProcess: @unchecked Sendable {
        private let lock = NSLock()
        private var cpu = 0.0
        private var lockReconcile = 0.0
        private var git = 0.0
        private var idleThread = 0.0
        private var meshIdle = true

        /// Burn `cores` for `seconds`, two-thirds on the lock-reconcile thread, one third on a
        /// git waiter; one more thread sleeps.
        func advance(cores: Double, seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            cpu += cores * seconds
            lockReconcile += cores * seconds * 2 / 3
            git += cores * seconds / 3
        }

        func setMeshIdle(_ idle: Bool) {
            lock.lock()
            meshIdle = idle
            lock.unlock()
        }

        var isMeshIdle: Bool {
            lock.lock()
            defer { lock.unlock() }
            return meshIdle
        }

        func snapshot() -> CPUSnapshot? {
            lock.lock()
            defer { lock.unlock() }
            return CPUSnapshot(
                processCPUSeconds: cpu,
                threads: [
                    CPUThreadSample(id: 1, name: "nucleic.lock-reconcile", cpuSeconds: lockReconcile),
                    CPUThreadSample(id: 2, name: "hydrangea.gitrunner.waitpid", cpuSeconds: git),
                    CPUThreadSample(id: 3, name: "com.apple.main-thread", cpuSeconds: idleThread),
                ])
        }
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) {
            lock.lock()
            stored.append(line)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private func makeReporter(
        process: FakeProcess, lines: Lines, directory: URL
    ) -> CPURunawayReporter {
        CPURunawayReporter(
            directory: directory, meshIdle: { process.isMeshIdle },
            snapshotProvider: { process.snapshot() }, noticeSink: { lines.add($0) })
    }

    /// Runs the reporter for `seconds` of virtual time at the 5 s cadence, burning `cores`.
    private func run(
        _ reporter: CPURunawayReporter, process: FakeProcess, cores: Double,
        from start: TimeInterval, seconds: TimeInterval
    ) {
        var t = start
        while t <= start + seconds {
            process.advance(cores: cores, seconds: 5)
            reporter.tickForTesting(at: t)
            t += 5
        }
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cpu-notice-\(UUID().uuidString)", isDirectory: true)
    }

    func testReporterSaysItOnceWithTopThreadNamesAndNoCapture() throws {
        let process = FakeProcess()
        let lines = Lines()
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = makeReporter(process: process, lines: lines, directory: directory)

        // First reading only seeds the meter; the streak starts on the second.
        run(reporter, process: process, cores: 0.6, from: 100, seconds: 595)
        XCTAssertEqual(lines.all, [])
        run(reporter, process: process, cores: 0.6, from: 700, seconds: 3 * 3600)

        XCTAssertEqual(lines.all.count, 1, "once per process run")
        let line = try XCTUnwrap(lines.all.first)
        XCTAssertTrue(line.hasPrefix("CPU sustained: 0.6 cores for 600s with idle mesh"), line)
        XCTAssertTrue(line.contains("(threshold 0.5)"), line)
        XCTAssertTrue(line.contains("nucleic.lock-reconcile×1:0.40"), line)
        XCTAssertTrue(line.contains("hydrangea.gitrunner.waitpid×1:0.20"), line)
        // The hottest group leads.
        let reconcile = try XCTUnwrap(line.range(of: "nucleic.lock-reconcile"))
        let git = try XCTUnwrap(line.range(of: "hydrangea.gitrunner.waitpid"))
        XCTAssertLessThan(reconcile.lowerBound, git.lowerBound)
        // A notice, never a capture: no report file, not even the directory.
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testReporterStaysQuietWithMeshTraffic() {
        let process = FakeProcess()
        process.setMeshIdle(false)
        let lines = Lines()
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = makeReporter(process: process, lines: lines, directory: directory)
        run(reporter, process: process, cores: 0.6, from: 100, seconds: 3 * 3600)
        XCTAssertEqual(lines.all, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testReporterStaysQuietBelowThreshold() {
        let process = FakeProcess()
        let lines = Lines()
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = makeReporter(process: process, lines: lines, directory: directory)
        run(reporter, process: process, cores: 0.3, from: 100, seconds: 3 * 3600)
        XCTAssertEqual(lines.all, [])
    }

    func testTrafficMidStreakDelaysTheNotice() {
        let process = FakeProcess()
        let lines = Lines()
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = makeReporter(process: process, lines: lines, directory: directory)
        run(reporter, process: process, cores: 0.6, from: 100, seconds: 500)
        process.setMeshIdle(false)
        run(reporter, process: process, cores: 0.6, from: 605, seconds: 5)
        process.setMeshIdle(true)
        run(reporter, process: process, cores: 0.6, from: 615, seconds: 590)
        XCTAssertEqual(lines.all, [], "the earlier 500 s must not count after traffic")
        run(reporter, process: process, cores: 0.6, from: 1210, seconds: 20)
        XCTAssertEqual(lines.all.count, 1)
    }
}
