import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// The macOS-guest coverage verdict (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6): shell only
/// unless an entitled, healthy Endpoint Security client of the expected identity is active.
@Suite struct VMGuestEndpointSecurityCapabilityTests {
    static let expectedID = "com.example.guest.es"
    let capability = VMGuestEndpointSecurityCapability(expectedExtensionID: expectedID)

    static func status(
        _ state: HydrangeaTraceOpen<VMGuestEndpointSecurityState>, id: String? = expectedID,
        version: Int = 4
    ) -> VMGuestEndpointSecurityStatus {
        VMGuestEndpointSecurityStatus(state: state, extensionID: id, agentWireVersion: version)
    }

    @Test func everyStateButActiveIsShellOnly() {
        for state in VMGuestEndpointSecurityState.allCases {
            let verdict = capability.evaluate(Self.status(.known(state)))
            if state == .active {
                #expect(verdict.facetsOn)
                #expect(verdict.gate == "es:active")
            } else {
                #expect(!verdict.facetsOn, "\(state)")
                #expect(verdict.coverage == .macGuestShell, "\(state)")
                #expect(verdict.coverage.level == .shellOnly)
                #expect(verdict.gate == "es:\(state.rawValue)", "\(state)")
            }
        }
    }

    @Test func anExtensionIDMismatchIsOff() {
        for id in [nil, "", "com.example.other.es", Self.expectedID.uppercased()] {
            let verdict = capability.evaluate(Self.status(.known(.active), id: id))
            #expect(!verdict.facetsOn, "\(String(describing: id))")
            #expect(verdict.gate == "es:mismatch")
            #expect(verdict.coverage == .macGuestShell)
        }
    }
}
