// The parts of unexpected-VM-stop handling and the host file-table guardrail that run without a VM:
// the stop latch's report-once and settle handshake, and the pressure thresholds.
#if os(macOS)
import Foundation
import Testing

@testable import HydrangeaWorkspacesDarwin

@Suite("Container VM stop latch and file-table pressure")
struct ContainerVMStopTests {
    @Test("a stop is recorded once, and only while armed")
    func recordsOnceWhileArmed() {
        let latch = ContainerVMStopLatch()
        #expect(latch.isArmed && latch.stopReason == nil)
        #expect(latch.record("crashed"))
        #expect(!latch.record("again"))
        #expect(latch.stopReason == "crashed")

        let disarmed = ContainerVMStopLatch()
        disarmed.disarm()
        #expect(!disarmed.record("host stop"))
        #expect(disarmed.stopReason == nil && !disarmed.isArmed)
    }

    @Test("a held exit is released by settle, by disarm, or by its timeout")
    func waitersRelease() async {
        let settled = ContainerVMStopLatch()
        settled.record("crashed")
        async let held: Void = settled.waitSettled(timeout: .seconds(30))
        try? await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        settled.settle()
        await held
        #expect(ContinuousClock.now - start < .seconds(5))
        // Already settled: returns at once.
        await settled.waitSettled(timeout: .seconds(30))

        let disarmed = ContainerVMStopLatch()
        async let released: Void = disarmed.waitSettled(timeout: .seconds(30))
        try? await Task.sleep(for: .milliseconds(50))
        disarmed.disarm()
        await released

        let abandoned = ContainerVMStopLatch()
        abandoned.record("crashed")
        let begin = ContinuousClock.now
        await abandoned.waitSettled(timeout: .milliseconds(100))
        #expect(ContinuousClock.now - begin >= .milliseconds(90))
    }

    @Test("pressure levels follow the system fraction and the largest VM process")
    func pressureLevels() {
        func sample(open: Int, vms: [Int]) -> HostFileTableSample {
            HostFileTableSample(openFiles: open, maxFiles: 245_760, vmProcessDescriptors: vms)
        }
        #expect(HostFileTablePressure.level(of: sample(open: 40_000, vms: [85, 27])) == .normal)
        // The 2026-10-17 reading: 57% of the table, VM processes up to 38k descriptors.
        #expect(HostFileTablePressure.level(of: sample(open: 140_927, vms: [38_464, 35_908])) == .relieve)
        #expect(HostFileTablePressure.level(of: sample(open: 40_000, vms: [26_389])) == .relieve)
        #expect(HostFileTablePressure.level(of: sample(open: 180_000, vms: [10_000])) == .critical)
        #expect(HostFileTablePressure.level(of: sample(open: 40_000, vms: [70_000])) == .critical)
        #expect(
            HostFileTablePressure.level(
                of: HostFileTableSample(openFiles: 5, maxFiles: 0, vmProcessDescriptors: [])) == .normal)
    }

    @Test("the host file table reads back plausibly")
    func samplesTheHost() throws {
        let sample = try #require(HostFileTablePressure.sample())
        #expect(sample.maxFiles > 0 && sample.openFiles > 0 && sample.openFiles <= sample.maxFiles)
        #expect(sample.vmProcessDescriptors == sample.vmProcessDescriptors.sorted(by: >))
    }

    @Test("the guest relief script drops only above the threshold and reports both counts")
    func reliefScript() {
        let script = ContainerizationWorkspaceEngine.guestInodeReliefScript
        #expect(script.contains("-gt \(ContainerizationWorkspaceEngine.guestInodeReliefThreshold)"))
        #expect(script.contains("echo 2 > /proc/sys/vm/drop_caches"))
        #expect(!script.contains(">>") && !script.contains("&"))
    }
}
#endif
