import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaMesh
@testable import HydrangeaNode

#if !canImport(Network)
/// T3 (tenancy plan §7.1.4, part T-B) across three and four real nodes over loopback TCP, built
/// from the `GuestTrustEndpoint` fixture of `LinuxGuestTrustEndToEndTests.swift`. Gossip, the
/// roster filters, the merge rules (T3-9, T3-10) and reauthorization all run on their production
/// paths; nothing is handed a value built by the test except the pairing answers a user would give.
@Suite("Linux guests across three nodes over loopback TCP", .serialized)
struct LinuxGuestThreeNodeTests {

    @Test("T3-10: a device first introduced by a member runner is held on the Mac as a grantless guest")
    func runnerIntroducedDeviceIsHeldAsGrantlessGuest() async throws {
        let macA = GuestTrustEndpoint(name: "Mac A", kind: .mac)
        let runner = GuestTrustEndpoint(name: "Runner", kind: .cloud)
        let newcomer = GuestTrustEndpoint(name: "New Headless", kind: .headless)
        let nodeA = macA.makeNode()
        let runnerNode = runner.makeNode()
        let newcomerNode = newcomer.makeNode()
        let newcomerID = newcomer.identity.hostID

        try await withRunning([nodeA, runnerNode, newcomerNode]) {
            // The runner is a member of A; the newcomer is admitted as a member on the runner only.
            try await pairMember(runnerNode, host: nodeA, hostEndpoint: macA)
            #expect(await macA.store.device(runner.identity.hostID)?.kind == .cloud)
            try await pairMember(newcomerNode, host: runnerNode, hostEndpoint: runner)
            #expect(await runner.store.device(newcomerID)?.isGuest == false)

            // The runner gossips it to A. A runner cannot choose trust for the user (G13 on A):
            // the newcomer is pinned as a guest with no grant, at view scope.
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                guard let pin = await macA.store.device(newcomerID) else { return false }
                return pin.isGuest && pin.grant == nil && pin.scope == .view
            })
            // Never served while grantless: no connection from it is registered on A.
            #expect(await guestTrustStaysAway(newcomerID, from: nodeA, for: .seconds(2)))

            // Confirm on A makes it a guest at revision 1 (a member takes a fresh pairing).
            let confirmed = try await nodeA.updateGuestGrant(
                deviceID: newcomerID, terms: GuestGrantTerms(grants: [.meshView]))
            #expect(confirmed.revision == 1)
            #expect(confirmed.grantedBy == macA.identity.hostID)
            let pin = try #require(await macA.store.device(newcomerID))
            #expect(pin.isGuest)
            #expect(pin.grant == confirmed)
        }
    }

}

// MARK: - Helpers shared with `LinuxGuestTrustEndToEndTests`

/// The device IDs registered on `node`'s server right now (its live inbound connections).
func guestTrustInbound(_ node: HydrangeaNode) async -> Set<String> {
    guard let server = await node.currentCommittedServer() else { return [] }
    return await server.host.connectedDeviceIDs()
}

/// True when `deviceID` is never registered on `node`'s server during `duration`.
func guestTrustStaysAway(
    _ deviceID: String, from node: HydrangeaNode, for duration: Duration
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: duration)
    while ContinuousClock.now < deadline {
        if await guestTrustInbound(node).contains(deviceID) { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// Pairs `joiner` with `host`, answered Member on the host.
func pairMember(
    _ joiner: HydrangeaNode, host: HydrangeaNode, hostEndpoint: GuestTrustEndpoint
) async throws {
    let join = try await beginJoin(joiner: joiner, host: host, hostEndpoint: hostEndpoint)
    await host.respondToInboundPairing(HydrangeaInboundPairingResponse(
        requestID: join.request.requestID, approved: true))
    _ = try await join.task.value
}

/// Pairs `guest` with `host` asking for `terms.grants`, answered Guest with `terms` on the host,
/// and returns the grant the host pinned.
func pairGuest(
    _ guest: HydrangeaNode, guestEndpoint: GuestTrustEndpoint,
    host: HydrangeaNode, hostEndpoint: GuestTrustEndpoint, terms: GuestGrantTerms
) async throws -> GuestGrant {
    let join = try await beginJoin(
        joiner: guest, host: host, hostEndpoint: hostEndpoint,
        requestedGrants: terms.grants, requireGuestHolder: true)
    await host.respondToInboundPairing(HydrangeaInboundPairingResponse(
        requestID: join.request.requestID, approved: true, trust: .guest, guestTerms: terms))
    _ = try await join.task.value
    return try #require(await hostEndpoint.store.device(guestEndpoint.identity.hostID)?.grant)
}

#endif
