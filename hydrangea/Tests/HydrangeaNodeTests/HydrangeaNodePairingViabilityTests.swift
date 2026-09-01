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
    @Test("Relay-only pairing publishes a minted Relay candidate")
    func relayOnlyMintSucceeds() async throws {
        let membership = WireRelayMembership(
            roomID: "relay-room", token: "relay-token", url: "https://relay.example")
        let runtime = NodeTestRuntime(relayMembershipMinter: { _ in membership })
        let node = runtime.makeNode(enabled: [.relay])
        await node.start()
        defer { Task { await node.stop() } }

        let window = try await node.openPairingWindow()
        let payload = try PairingPayload(qrString: window.qrString)

        #expect(payload.relayRoomID == membership.roomID)
        #expect(payload.relayMembershipToken == membership.token)
        #expect(payload.relayURL == membership.url)
        #expect((await node.diagnostics.serverSnapshot()).pairingWindow?.id == window.id)
    }

    @Test("Relay-only mint failure returns a typed error and publishes no code")
    func relayOnlyMintFailureHasNoWindow() async throws {
        let runtime = NodeTestRuntime(relayMembershipMinter: { _ in
            throw PairingMintFailure()
        })
        let node = runtime.makeNode(enabled: [.relay])
        await node.start()
        defer { Task { await node.stop() } }

        await #expect(throws: HydrangeaPairingWindowError.noUsableCandidates) {
            try await node.openPairingWindow()
        }
        #expect((await node.diagnostics.serverSnapshot()).pairingWindow == nil)
    }

    @Test("Relay mint failure degrades a viable LAN pairing window")
    func relayFailureWithLANStillProducesUsableCode() async throws {
        let runtime = NodeTestRuntime(relayMembershipMinter: { _ in
            throw PairingMintFailure()
        })
        let node = runtime.makeNode(enabled: [.lan, .relay])
        await node.start()
        defer { Task { await node.stop() } }

        let window = try await node.openPairingWindow()
        let payload = try PairingPayload(qrString: window.qrString)

        #expect(payload.lanHost == "127.0.0.1")
        #expect(payload.lanPort == 9_443)
        #expect(payload.lanCandidates == [
            WireLANEndpoint(host: "127.0.0.1", port: 9_443),
        ])
        #expect(payload.relayMembershipToken == nil)
        let log = await node.diagnostics.logSnapshot()
        #expect(log.contains { entry in
            entry.subsystem == .server
                && entry.message.contains("pairing window degraded")
                && entry.message.contains("relay mint rejected")
        })
    }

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

    @Test("Transport restart invalidates the old pairing window")
    func restartInvalidatesPairingWindow() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        defer { Task { await node.stop() } }

        let oldWindow = try await node.openPairingWindow()
        await node.restartTransports(NodeTestRuntime.selection([.tailnet]))

        #expect((await node.diagnostics.serverSnapshot()).pairingWindow == nil)
        let replacement = try await node.openPairingWindow()
        #expect(replacement.id != oldWindow.id)
    }
}
