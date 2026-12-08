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
/// ~95%: critical, the 2026-10-25 reading.
private let critical = sample(open: 233_000, vms: [100_000, 99_000])

@Suite("File-table relief spacing and cadence")
struct FileTableReliefGovernorTests {
    private typealias Engine = ContainerizationWorkspaceEngine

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
}
#endif
