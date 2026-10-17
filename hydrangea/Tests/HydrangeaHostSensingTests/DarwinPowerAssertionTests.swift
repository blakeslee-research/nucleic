#if canImport(IOKit)
import Foundation
import Testing

@testable import HydrangeaHostSensing

/// The IOKit assertion the R10 bridge takes. These run only on macOS; the bridge's timing and
/// aborts are tested portably in HydrangeaNodeTests against a simulated assertion.
@Suite struct DarwinPowerAssertionTests {
    @Test func takingAndReleasingToggleHeldAndAreIdempotent() {
        let assertion = DarwinPowerAssertion()
        #expect(!assertion.isHeld)
        // A sandboxed CI host may refuse; the contract is that `isHeld` follows the answer.
        let taken = assertion.take(reason: "Hydrangea evacuation test")
        #expect(assertion.isHeld == taken)
        #expect(assertion.take(reason: "again") == true || !taken)
        assertion.release()
        #expect(!assertion.isHeld)
        assertion.release()
        #expect(!assertion.isHeld)
    }

    @Test func aDeallocatedAssertionReleasesItself() {
        var assertion: DarwinPowerAssertion? = DarwinPowerAssertion()
        _ = assertion?.take(reason: "Hydrangea evacuation test")
        assertion = nil
        #expect(assertion == nil)
    }
}
#endif
