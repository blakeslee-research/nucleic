// The host file-table relief policy: spacing by level, the faster polling cadence while the table is
// past the relief threshold, and the settled after-relief reading. All driven by a fake sampler and
// clock; nothing here reads the host or touches a guest.
#if os(macOS)
import Foundation
import Testing

@testable import HydrangeaWorkspacesDarwin

/// A scripted sampler, a clock that only moves when told to (or when the monitor sleeps), and a
/// record of everything the monitor did, in order.
private final class FileTableHarness: @unchecked Sendable {
    enum Step: Equatable {
        case sample
        case relieve
        case sleep(Duration)
    }

    private let lock = NSLock()
    private let origin = ContinuousClock.now
    private var offset: Duration = .zero
    private var readings: [HostFileTableSample?]
    private(set) var steps: [Step] = []
    private(set) var events: [FileTablePressureMonitor.Event] = []

    /// Each `sampler()` call consumes the next reading; the last one repeats.
    init(readings: [HostFileTableSample?]) { self.readings = readings }

    func script(_ readings: [HostFileTableSample?]) {
        lock.withLock { self.readings = readings }
    }

    func advance(_ by: Duration) { lock.withLock { offset += by } }

    var now: ContinuousClock.Instant { lock.withLock { origin + offset } }

    func monitor(governor: FileTableReliefGovernor = FileTableReliefGovernor())
        -> FileTablePressureMonitor
    {
        FileTablePressureMonitor(
            governor: governor,
            sampler: { [self] in
                lock.withLock {
                    steps.append(.sample)
                    return readings.count > 1 ? readings.removeFirst() : readings.first ?? nil
                }
            },
            clock: { [self] in now },
            sleep: { [self] duration in
                lock.withLock {
                    steps.append(.sleep(duration))
                    offset += duration
                }
            },
            relieve: { [self] in
                lock.withLock { steps.append(.relieve) }
                return "guest:200000->900"
            },
            emit: { [self] event in lock.withLock { events.append(event) } })
    }

    func clearRecords() {
        lock.withLock {
            steps = []
            events = []
        }
    }
}

private let maxFiles = 245_760

private func sample(open: Int, vms: [Int] = [1_000]) -> HostFileTableSample {
    HostFileTableSample(openFiles: open, maxFiles: maxFiles, vmProcessDescriptors: vms)
}

/// 20%: under every threshold.
private let calm = sample(open: 50_000)
/// ~57%: past the relief threshold, under critical.
private let warm = sample(open: 140_000, vms: [38_000])
/// ~95%: critical, the 2026-10-25 reading.
private let critical = sample(open: 233_000, vms: [100_000, 99_000])

@Suite("File-table relief spacing and cadence")
struct FileTableReliefGovernorTests {
    private typealias Engine = ContainerizationWorkspaceEngine

    @Test("the constants are the documented policy")
    func constants() {
        #expect(Engine.fileTableReliefSpacing == .seconds(60))
        #expect(Engine.fileTableCriticalReliefSpacing == .seconds(10))
        #expect(Engine.fileTablePressureCadence == .seconds(15))
        #expect(Engine.fileTablePressureFastCadence == .seconds(3))
        #expect(Engine.fileTableReliefSettleDelay == .seconds(2))
        #expect(Engine.fileTableCriticalReliefSpacing < Engine.fileTableReliefSpacing)
        #expect(Engine.fileTablePressureFastCadence < Engine.fileTablePressureCadence)
    }

    @Test("critical level is relieved again after the 10 s floor while warning waits the full 60 s")
    func spacingByLevel() {
        let start = ContinuousClock.now
        var governor = FileTableReliefGovernor()
        #expect(governor.decide(level: .normal, now: start) == nil)
        #expect(governor.decide(level: .critical, now: start) == .relieve)
        governor.recordRelief(at: start)

        #expect(
            governor.decide(level: .critical, now: start + .seconds(9))
                == .skipped(remaining: .seconds(1)))
        #expect(governor.decide(level: .critical, now: start + .seconds(10)) == .relieve)
        #expect(governor.decide(level: .critical, now: start + .seconds(11)) == .relieve)

        #expect(
            governor.decide(level: .relieve, now: start + .seconds(10))
                == .skipped(remaining: .seconds(50)))
        #expect(
            governor.decide(level: .relieve, now: start + .seconds(59))
                == .skipped(remaining: .seconds(1)))
        #expect(governor.decide(level: .relieve, now: start + .seconds(60)) == .relieve)
    }

    @Test("polling is fast while the reading is past the relief threshold and normal under it")
    func cadenceFollowsReading() {
        let governor = FileTableReliefGovernor()
        #expect(governor.nextCadence(after: calm) == .seconds(15))
        #expect(governor.nextCadence(after: warm) == .seconds(3))
        #expect(governor.nextCadence(after: critical) == .seconds(3))
        // One VM process past the relief descriptor count is enough, whatever the system fraction.
        #expect(governor.nextCadence(after: sample(open: 40_000, vms: [26_389])) == .seconds(3))
        #expect(governor.nextCadence(after: nil) == .seconds(15))
    }

    @Test("passes engage the fast cadence past the threshold and drop back under it")
    func passCadenceEngagesAndDisengages() async {
        let harness = FileTableHarness(readings: [calm])
        var monitor = harness.monitor()
        #expect(await monitor.pass() == .seconds(15))

        // Warm: relieves, and the settled reading is still warm, so keep polling fast.
        harness.script([warm])
        #expect(await monitor.pass() == .seconds(3))

        // Back under the threshold: normal cadence again, and no relief is attempted.
        harness.clearRecords()
        harness.script([calm])
        #expect(await monitor.pass() == .seconds(15))
        #expect(!harness.steps.contains(.relieve))
        #expect(harness.events.isEmpty)

        // An unreadable table is not pressure.
        harness.script([nil])
        #expect(await monitor.pass() == .seconds(15))
    }

    @Test("the settled reading, not the immediate one, decides the cadence and the critical report")
    func settledReadingDecides() async {
        // The 2026-10-25 shape: right after the drop the host still shows the full table; once
        // Virtualization has closed the descriptors it is back under the threshold.
        let harness = FileTableHarness(readings: [critical, critical, calm])
        var monitor = harness.monitor()
        #expect(await monitor.pass() == .seconds(15))

        // Pre-relief reading, relief, immediate reading, the settle delay, then the settled reading.
        #expect(
            harness.steps == [.sample, .relieve, .sample, .sleep(.seconds(2)), .sample])
        #expect(harness.events.count == 2)
        guard case .pressure(let level, _) = harness.events[0] else {
            Issue.record("expected the pressure event first")
            return
        }
        #expect(level == .critical)
        guard case .relieved(let guests, let immediate, let settled) = harness.events[1] else {
            Issue.record("expected the relieved event")
            return
        }
        #expect(guests == "guest:200000->900")
        #expect(immediate == critical)
        #expect(settled == calm)
        // Settled is calm, so no still-critical report even though the immediate reading was critical.
        #expect(
            !harness.events.contains {
                if case .stillCritical = $0 { return true } else { return false }
            })

        // And the other way: calm immediately, critical once settled.
        let again = FileTableHarness(readings: [critical, calm, critical])
        var next = again.monitor()
        #expect(await next.pass() == .seconds(3))
        #expect(again.events.last == .stillCritical(immediate: calm, settled: critical))
    }

    @Test("a relief is spaced from when it finished, at 10 s for critical")
    func criticalRepeatsAtTheFloor() async {
        let harness = FileTableHarness(readings: [critical])
        var monitor = harness.monitor()
        _ = await monitor.pass()  // relieves; the 2 s settle delay moves the clock
        harness.clearRecords()

        harness.advance(.seconds(9))
        _ = await monitor.pass()
        #expect(!harness.steps.contains(.relieve))

        harness.advance(.seconds(1))
        _ = await monitor.pass()
        #expect(harness.steps.contains(.relieve))
    }

    @Test("warning-level relief still waits 60 s")
    func warningKeepsTheLongSpacing() async {
        let harness = FileTableHarness(readings: [warm])
        var monitor = harness.monitor()
        _ = await monitor.pass()
        harness.clearRecords()

        harness.advance(.seconds(30))
        _ = await monitor.pass()
        #expect(!harness.steps.contains(.relieve))

        harness.advance(.seconds(30))
        _ = await monitor.pass()
        #expect(harness.steps.contains(.relieve))
    }

    @Test("a skipped relief logs the time remaining and the current percentage, once per skip")
    func skipLogsRemainingTime() async {
        let harness = FileTableHarness(readings: [critical])
        var monitor = harness.monitor()
        _ = await monitor.pass()
        harness.clearRecords()

        // 3 s after the relief finished: 7 s of the 10 s floor remain.
        harness.advance(.seconds(3))
        let cadence = await monitor.pass()
        #expect(cadence == .seconds(3))
        #expect(
            harness.events == [
                .skipped(level: .critical, remaining: .seconds(7), sample: critical)
            ])

        // Another skip is another single line, with the shorter remainder.
        harness.advance(.seconds(3))
        _ = await monitor.pass()
        #expect(harness.events.count == 2)
        #expect(
            harness.events.last
                == .skipped(level: .critical, remaining: .seconds(4), sample: critical))

        // The sample the line reports is the current one: 233,000 of 245,760 is 95%.
        #expect(Int((critical.systemFraction * 100).rounded()) == 95)

        // A warm table skipped for the long spacing reports its own remainder.
        let warmHarness = FileTableHarness(readings: [warm])
        var warmMonitor = warmHarness.monitor()
        _ = await warmMonitor.pass()
        warmHarness.clearRecords()
        warmHarness.advance(.seconds(10))
        _ = await warmMonitor.pass()
        #expect(
            warmHarness.events == [
                .skipped(level: .relieve, remaining: .seconds(50), sample: warm)
            ])
    }
}
#endif
