import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaMesh
@testable import HydrangeaNode

private struct PairingMintFailure: LocalizedError, Sendable {
    var errorDescription: String? { "relay mint rejected" }
}

private actor PairingRelayMinter {
    let membership: WireRelayMembership
    private var shouldFail = false

    init(membership: WireRelayMembership) {
        self.membership = membership
    }

    func fail() {
        shouldFail = true
    }

    func mint(_ deviceID: String) throws -> WireRelayMembership {
        _ = deviceID
        if shouldFail { throw PairingMintFailure() }
        return membership
    }
}

@Suite("HydrangeaNode pairing viability")
struct HydrangeaNodePairingViabilityTests {

    @Test("Failed replacement preserves the original window and secret")
    func failedReplacementPreservesOriginalWindowAndSecret() async throws {
        let membership = WireRelayMembership(
            roomID: "relay-room", token: "relay-token", url: "https://relay.example")
        let minter = PairingRelayMinter(membership: membership)
        let runtime = NodeTestRuntime(
            relayMembershipMinter: { deviceID in try await minter.mint(deviceID) },
            lanCandidateHost: nil,
            tailnetAddresses: nil)
        let node = runtime.makeNode(enabled: [.relay])
        await node.start()
        defer { Task { await node.stop() } }

        let original = try await node.openPairingWindow()
        let payload = try PairingPayload(qrString: original.qrString)
        await minter.fail()

        await #expect(throws: HydrangeaPairingWindowError.noUsableCandidates) {
            try await node.openPairingWindow()
        }

        let projected = (await node.diagnostics.serverSnapshot()).pairingWindow
        let activeSecret = await runtime.host(generation: 1).activePairingSecret()
        #expect(projected?.id == original.id)
        #expect(projected?.qrString == original.qrString)
        #expect(activeSecret == payload.pairingSecret)
    }

}
