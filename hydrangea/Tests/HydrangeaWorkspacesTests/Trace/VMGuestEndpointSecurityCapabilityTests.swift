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

    @Test func activeIsPartialAndNeverClaimsTheNetwork() {
        let verdict = capability.evaluate(Self.status(.known(.active)))
        #expect(verdict.coverage == .macGuestEndpointSecurity)
        #expect(verdict.coverage.level == .partial)
        #expect(verdict.coverage.has(.shellCommands))
        #expect(verdict.coverage.has(.processExec))
        #expect(verdict.coverage.has(.fileWrites))
        #expect(!verdict.coverage.has(.network))
        #expect(!verdict.coverage.has(.dns))
        #expect(!verdict.coverage.has(.credentialReads))
    }

    @Test func aVersion3PingWithNoEsObjectIsAbsent() throws {
        let ping = try JSONValue(parsing: #"{"ok":true,"version":3}"#)
        let status = VMGuestEndpointSecurityStatus(pingReply: ping)
        #expect(status.state == .known(.absent))
        #expect(status.agentWireVersion == 3)
        let verdict = capability.evaluate(status)
        #expect(!verdict.facetsOn)
        #expect(verdict.gate == "es:absent")
        #expect(verdict.coverage == .macGuestShell)
    }

    @Test func aVersion4PingWithoutEsIsAbsentToo() throws {
        let status = VMGuestEndpointSecurityStatus(
            pingReply: try JSONValue(parsing: #"{"ok":true,"version":4}"#))
        #expect(status.state == .known(.absent))
        #expect(capability.evaluate(status).gate == "es:absent")
    }

    @Test func anOldAgentIsAbsentEvenWhenItsStatusClaimsActive() {
        let verdict = capability.evaluate(Self.status(.known(.active), version: 3))
        #expect(!verdict.facetsOn)
        #expect(verdict.gate == "es:absent")
    }

    @Test func aNilStatusIsAbsentAndShellOnly() {
        let verdict = capability.evaluate(nil)
        #expect(!verdict.facetsOn)
        #expect(verdict.gate == "es:absent")
        #expect(verdict.coverage == .macGuestShell)
    }

    @Test func anExtensionIDMismatchIsOff() {
        for id in [nil, "", "com.example.other.es", Self.expectedID.uppercased()] {
            let verdict = capability.evaluate(Self.status(.known(.active), id: id))
            #expect(!verdict.facetsOn, "\(String(describing: id))")
            #expect(verdict.gate == "es:mismatch")
            #expect(verdict.coverage == .macGuestShell)
        }
    }

    @Test func anUnknownStateStringIsOff() {
        let verdict = capability.evaluate(Self.status(HydrangeaTraceOpen(rawValue: "quarantined")))
        #expect(!verdict.facetsOn)
        #expect(verdict.gate == "es:unknown")
        #expect(verdict.coverage == .macGuestShell)
    }

    @Test func anUnhealthyDrainTurnsActiveOffWithFailed() {
        let verdict = capability.evaluate(Self.status(.known(.active)), drainHealthy: false)
        #expect(!verdict.facetsOn)
        #expect(verdict.gate == "es:failed")
        #expect(verdict.coverage == .macGuestShell)
    }

    @Test func anImageWithoutTheShellDropsShellCommands() {
        let on = capability.evaluate(Self.status(.known(.active)), hasShell: false)
        #expect(on.facetsOn)
        #expect(on.coverage.has(.processExec) && on.coverage.has(.fileWrites))
        #expect(!on.coverage.has(.shellCommands))
        #expect(on.coverage.level == .partial)
        let off = capability.evaluate(Self.status(.known(.notInstalled)), hasShell: false)
        #expect(!off.facetsOn)
        #expect(off.coverage == HydrangeaTraceCoverage.none)
        #expect(off.coverage.level == .none)
    }

    @Test func theMinimumWireVersionIsFourAndOverridable() {
        #expect(capability.minimumAgentWireVersion == 4)
        let lenient = VMGuestEndpointSecurityCapability(
            expectedExtensionID: Self.expectedID, minimumAgentWireVersion: 3)
        #expect(lenient.evaluate(Self.status(.known(.active), version: 3)).facetsOn)
    }

    @Test func theStatusReadsEveryFieldFromThePing() throws {
        let ping = try JSONValue(
            parsing: """
                {"ok":true,"version":4,"es":{"state":"notPermitted","extensionID":"x.y","extensionVersion":"1.2","reason":"no grant"}}
                """)
        let status = VMGuestEndpointSecurityStatus(pingReply: ping)
        #expect(status.state == .known(.notPermitted))
        #expect(status.extensionID == "x.y")
        #expect(status.extensionVersion == "1.2")
        #expect(status.reason == "no grant")
        #expect(status.agentWireVersion == 4)
        #expect(VMGuestEndpointSecurityStatus(esObject: status.esObject, agentWireVersion: 4) == status)
    }

    @Test func anEsObjectWithoutAStateIsAbsent() throws {
        let object = try JSONValue(parsing: #"{"extensionID":"x"}"#)
        #expect(VMGuestEndpointSecurityStatus(esObject: object, agentWireVersion: 4).state == .known(.absent))
        #expect(VMGuestEndpointSecurityStatus(esObject: .string("active"), agentWireVersion: 4).state == .known(.absent))
    }

    @Test func theEndpointSecurityCoverageEncodesSortedFacets() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(
            decoding: try encoder.encode(HydrangeaTraceCoverage.macGuestEndpointSecurity), as: UTF8.self)
        #expect(json == #"{"facets":["fileWrites","processExec","shellCommands"]}"#)
        #expect(HydrangeaTraceCoverage.macGuestShell == .shellOnly)
    }
}
