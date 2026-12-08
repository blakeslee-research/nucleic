import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

@Suite struct HydrangeaDrillControllerTests {

    private func configuration(
        drills: HydrangeaNode.DrillOptions? = nil
    ) -> HydrangeaNode.Configuration {
        HydrangeaNode.Configuration(
            hostName: "Drill Test",
            selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/drill-tests", isDirectory: true),
            drills: drills)
    }

    // MARK: I6

    @Test func drillsAreOffUnlessTheHostOptsIn() throws {
        #expect(configuration().drills == nil)
        #expect(HydrangeaDrillController(configuration: configuration()) == nil)
        let options = HydrangeaNode.DrillOptions(controlEndpointPath: "/tmp/drill.sock")
        let controller = try #require(
            HydrangeaDrillController(configuration: configuration(drills: options)))
        #expect(controller.options.defaultExpirySeconds == 600)
        // Opted in but idle: every fault point answers nil.
        #expect(controller.current == nil)
        #expect(controller.faultPoint(.cutAt) == nil)
        #expect(!controller.isBlackedOut)
    }

    // MARK: I4

    // MARK: One clock

}
