import Foundation
import Testing

@testable import HydrangeaMesh

/// The host's pacing for direct-upgrade offers on one connection (bridged-direct plan D2).
/// Before 2026-12-06 a connection got one offer, ever; now every offer is admitted unless it
/// arrives within `minimumInterval` of the last one.
struct DirectOfferAdmissionTests {
    @Test func offersAreNumberedAndPaced() {
        var admission = DirectOfferAdmission()
        let t0 = ContinuousClock.now
        #expect(admission.admit(at: t0) == 1)
        #expect(admission.admit(at: t0 + .seconds(1)) == nil)
        #expect(admission.admit(at: t0 + .seconds(4)) == nil)
        #expect(admission.admit(at: t0 + .seconds(5)) == 2)
        #expect(admission.admit(at: t0 + .seconds(70)) == 3)
        #expect(admission.admitted == 3)
    }

    @Test func aRefusedOfferDoesNotMoveTheWindow() {
        var admission = DirectOfferAdmission()
        let t0 = ContinuousClock.now
        #expect(admission.admit(at: t0) == 1)
        #expect(admission.admit(at: t0 + .seconds(3)) == nil)
        // Measured from the last *admitted* offer, not the refused one.
        #expect(admission.admit(at: t0 + .seconds(5)) == 2)
    }
}
