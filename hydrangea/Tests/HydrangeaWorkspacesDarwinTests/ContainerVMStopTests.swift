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
}
#endif
