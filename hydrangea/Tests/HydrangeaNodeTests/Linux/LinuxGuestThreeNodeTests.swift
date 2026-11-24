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
    private static let viewTerms = GuestGrantTerms(
        grants: [.meshView], projects: [GuestGrant.allProjects])

    @Test("A guest is served by an enforcing member Mac, never learned by one that does not enforce; a revoke closes it everywhere")
    func guestServedByEnforcingMacNeverLearnedByLegacyMac() async throws {
        let macA = GuestTrustEndpoint(name: "Mac A", kind: .mac)
        let macB = GuestTrustEndpoint(name: "Mac B", kind: .mac)
        // Stands in for build 1042: holds guests, does not enforce them.
        let macC = GuestTrustEndpoint(name: "Mac C", kind: .mac)
        let daemon = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let nodeA = macA.makeNode()
        let nodeB = macB.makeNode()
        let nodeC = macC.makeNode()
        let daemonNode = daemon.makeNode()
        await nodeC.setAdvertisesCanEnforceGuestsForTesting(false)
        let daemonID = daemon.identity.hostID

        try await withRunning([nodeA, nodeB, nodeC, daemonNode]) {
            try await pairMember(nodeB, host: nodeA, hostEndpoint: macA)
            try await pairMember(nodeC, host: nodeA, hostEndpoint: macA)
            let grant = try await pairGuest(
                daemonNode, guestEndpoint: daemon, host: nodeA, hostEndpoint: macA,
                terms: Self.viewTerms)

            // B learns the guest by gossip, holding A's grant at its floor.
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                guard let pin = await macB.store.device(daemonID) else { return false }
                return pin.isGuest && pin.grant == grant && pin.scope == .view
            })
            // And serves it: A's roster to the guest names B, the guest dials B, B admits it.
            #expect(await nodeTestEventually(timeout: .seconds(45)) {
                await guestTrustInbound(nodeB).contains(daemonID)
            })
            // C, which does not advertise canEnforceGuests, never receives the guest (G5 on A).
            try await Task.sleep(for: .seconds(2))
            #expect(await macC.store.device(daemonID) == nil)

            // Revoked on A: A closes its own connection (G3), and B closes its own once the
            // tombstone reaches it by gossip and its `refreshPairedDevices` reauthorizes.
            #expect(await nodeA.revokePairedDevice(id: daemonID))
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await !guestTrustInbound(nodeA).contains(daemonID)
            })
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                await !guestTrustInbound(nodeB).contains(daemonID)
            })
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                await macB.store.isTombstoned(daemonID)
            })
            #expect(await guestTrustStaysAway(daemonID, from: nodeB, for: .seconds(3)))
            #expect(await macC.store.device(daemonID) == nil)
        }
    }

    @Test("T3-9: a member pin that learns a verified guest entry becomes that guest and is closed")
    func guestWinsOverAnEarlierMemberPin() async throws {
        let macA = GuestTrustEndpoint(name: "Mac A", kind: .mac)
        let macB = GuestTrustEndpoint(name: "Mac B", kind: .mac)
        let daemon = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let nodeA = macA.makeNode()
        let nodeB = macB.makeNode()
        let daemonNode = daemon.makeNode()
        let daemonID = daemon.identity.hostID

        try await withRunning([nodeA, nodeB, daemonNode]) {
            // B pins the daemon as a member first (answered Member on B, as a 1042-era or
            // phone-approved pin would be), and the daemon is connected to B.
            try await pairMember(daemonNode, host: nodeB, hostEndpoint: macB)
            #expect(await macB.store.device(daemonID)?.isGuest == false)
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await guestTrustInbound(nodeB).contains(daemonID)
            })
            let watch = GuestTrustConnectionWatch(daemonID, on: nodeB)

            // A, not yet linked to B, pairs the same daemon as a guest.
            let grant = try await pairGuest(
                daemonNode, guestEndpoint: daemon, host: nodeA, hostEndpoint: macA,
                terms: Self.viewTerms)
            // Then B joins A, and A's roster carries the guest entry with A's grant to B.
            try await pairMember(nodeB, host: nodeA, hostEndpoint: macA)

            // Guest wins (G14 on B): B's pin becomes the guest at the grant's floor, kind kept.
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                guard let pin = await macB.store.device(daemonID) else { return false }
                return pin.isGuest && pin.grant == grant && pin.scope == grant.scopeFloor
                    && pin.kind == .headless
            })
            // And B closed the connection it had welcomed as a member (G3).
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await watch.sawDrop() || guestTrustLoggedClose(
                    daemonID, reason: "grant revised r0 to r\(grant.revision)")
            })
            await watch.stop()
            // A member entry never turns A's guest back into a member (rule 4).
            #expect(await macA.store.device(daemonID)?.isGuest == true)
        }
    }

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

    /// T3 review finding 1, case one, on three real nodes: Mac M joins by pasting runner R's code. R's gossip makes A
    /// hold M and M hold A (a runner introduces no member), and the hold is never served. M then pairs with A directly:
    /// A asks the user as for a new device (T3-13: a hold is not the user's decision), Member is answered, and each
    /// Mac ends up pinning the other as a member; R's later gossip changes neither.
    @Test("T3-13: a Mac held through a runner's code becomes a member once it pairs with a member Mac")
    func macHeldThroughARunnerBecomesAMemberByPairingWithAMac() async throws {
        let macA = GuestTrustEndpoint(name: "Mac A", kind: .mac)
        let runner = GuestTrustEndpoint(name: "Runner", kind: .cloud)
        let macM = GuestTrustEndpoint(name: "Mac M", kind: .mac)
        let nodeA = macA.makeNode()
        let runnerNode = runner.makeNode()
        let nodeM = macM.makeNode()
        let aID = macA.identity.hostID
        let mID = macM.identity.hostID

        try await withRunning([nodeA, runnerNode, nodeM]) {
            try await pairMember(runnerNode, host: nodeA, hostEndpoint: macA)
            try await pairMember(nodeM, host: runnerNode, hostEndpoint: runner)

            // Each Mac holds the other: introduced by a runner, not by a member Mac.
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                guard let pin = await macA.store.device(mID) else { return false }
                return pin.isGuest && pin.grant == nil && pin.scope == .view
            })
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                guard let pin = await macM.store.device(aID) else { return false }
                return pin.isGuest && pin.grant == nil
            })
            #expect(await guestTrustStaysAway(mID, from: nodeA, for: .seconds(2)))

            // M pairs with A: asked on A, answered Member.
            try await pairMember(nodeM, host: nodeA, hostEndpoint: macA)
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                guard let pin = await macA.store.device(mID) else { return false }
                return !pin.isGuest && pin.grant == nil && pin.kind == .mac
            })
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                guard let pin = await macM.store.device(aID) else { return false }
                return !pin.isGuest && pin.kind == .mac
            })
            // The runner's gossip keeps arriving and changes neither pin.
            try await Task.sleep(for: .seconds(2))
            #expect(await macA.store.device(mID)?.isGuest == false)
            #expect(await macM.store.device(aID)?.isGuest == false)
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

/// Opens `namespace` on `deviceID` from `node`'s client and returns the reason it closed with,
/// retrying while the client has no live connection to `deviceID` yet; nil if none arrives.
func guestTrustOpenReason(
    _ node: HydrangeaNode, namespace: String, on deviceID: String
) async -> LiveViewCloseReason? {
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < deadline {
        guard let generation = await node.currentCommittedClient()?.generationID else {
            try? await Task.sleep(for: .milliseconds(100))
            continue
        }
        let view: LiveView
        do {
            view = try await node.openLiveView(
                namespace: namespace, sessionID: nil, params: .null, resume: nil,
                paused: false, on: deviceID, generationID: generation)
        } catch let terminated as LiveViewTerminated {
            return terminated.reason
        } catch {
            // Not connected yet, or live views not negotiated yet: try again.
            try? await Task.sleep(for: .milliseconds(100))
            continue
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            await view.close()
        }
        defer { watchdog.cancel() }
        do {
            for try await _ in view.frames {}
            return nil
        } catch let terminated as LiveViewTerminated {
            return terminated.reason
        } catch {
            return nil
        }
    }
    return nil
}

/// Whether a server logged closing `deviceID`'s connection for `reason` (G3). `reauthorize` writes
/// the line as it closes the connection, so this sees a close that the guest's reconnect hid from
/// `GuestTrustConnectionWatch`: on two loaded cores both can land between two of its polls.
func guestTrustLoggedClose(_ deviceID: String, reason: String) -> Bool {
    !MeshLifecycleLogLines.shared.lines(
        containing: "mesh: guest \(deviceID.prefix(8)) connection closed: \(reason)").isEmpty
}

/// Watches one device's registration on a node's server and records whether it was ever seen
/// absent after the watch began (the watch starts while the device is connected).
final class GuestTrustConnectionWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var dropped = false
    private var task: Task<Void, Never>?

    init(_ deviceID: String, on node: HydrangeaNode) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                if await !guestTrustInbound(node).contains(deviceID) { self?.markDropped() }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        lock.withLock { self.task = task }
    }

    private func markDropped() { lock.withLock { dropped = true } }

    func sawDrop() async -> Bool { lock.withLock { dropped } }

    func stop() async {
        let task = lock.withLock { self.task }
        task?.cancel()
        await task?.value
    }
}
#endif
