import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

@testable import HydrangeaNode

#if !canImport(Network)
/// Guest trust (tenancy plan §3.3–§4) over real loopback TCP: the production NIO listener and
/// dialer, the real Noise ceremony, real nodes on both ends. Only discovery is off (no Bonjour
/// here), so each node publishes the loopback address its LAN listener advertises.
@Suite("Linux guest trust over loopback TCP", .serialized)
struct LinuxGuestTrustEndToEndTests {
    private static let viewTerms = GuestGrantTerms(
        grants: [.meshView], projects: [GuestGrant.allProjects])

    @Test("A Mac pairs a guest and returns the signed grant in Welcome")
    func macPairsGuestAndReturnsSignedGrantInWelcome() async throws {
        let granter = GuestTrustEndpoint(name: "Granting Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless, persistent: true)
        let granterNode = granter.makeNode()
        let guestNode = guest.makeNode()
        defer { guest.removePersistenceRoot() }

        try await withRunning([granterNode, guestNode]) {
            let join = try await beginJoin(
                joiner: guestNode, host: granterNode, hostEndpoint: granter,
                requestedGrants: [.meshView], requireGuestHolder: true)
            // The accepting side learns the declared kind and the requested rights.
            #expect(join.request.kind == .headless)
            #expect(join.request.requestedGrants == [.meshView])
            #expect(join.request.deviceID == guest.identity.hostID)

            await granterNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: join.request.requestID, approved: true,
                trust: .guest, guestTerms: Self.viewTerms))
            let peer = try await join.task.value
            #expect(peer.deviceID == granter.identity.hostID)

            // The granting Mac pinned a guest at the grant's floor, holding a grant it signed.
            let pin = try #require(await granter.store.device(guest.identity.hostID))
            #expect(pin.isGuest)
            #expect(pin.scope == .view)
            let grant = try #require(pin.grant)
            #expect(grant.revision == 1)
            #expect(grant.deviceID == guest.identity.hostID)
            #expect(grant.grantedBy == granter.identity.hostID)
            #expect(grant.grants == [.meshView])
            #expect(grant.verify(signingPublicKey: granter.identity.signingPublicKey))

            // The public projection says so too.
            let projected = try #require(await granterNode.pairedDevices().first {
                $0.deviceID == guest.identity.hostID
            })
            #expect(projected.isGuest)
            #expect(projected.grant == grant)

            // The guest learned its rights from Welcome and kept them in the local file.
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await guestNode.receivedGrants() == [grant]
            })
            let file = try #require(guest.persistenceRoot)
                .appendingPathComponent(HydrangeaReceivedGrantStore.fileName)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            // A new store over the same file reads the grant back.
            let reread = HydrangeaReceivedGrantStore(url: file)
            #expect(await reread.grant(from: granter.identity.hostID) == grant)
        }
    }

    @Test("A guest is gossiped only to peers that advertise canHoldGuests")
    func guestGossipedOnlyToCanHoldGuestsPeers() async throws {
        let granter = GuestTrustEndpoint(name: "Granting Mac", kind: .mac)
        let holder = GuestTrustEndpoint(name: "Guest-aware Mac", kind: .mac)
        // Stands in for build 1041: advertises no canHoldGuests on Welcome or on Hello.
        let legacy = GuestTrustEndpoint(name: "Legacy Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let granterNode = granter.makeNode()
        let holderNode = holder.makeNode()
        let legacyNode = legacy.makeNode()
        let guestNode = guest.makeNode()
        await legacyNode.setAdvertisesCanHoldGuestsForTesting(false)
        // 1041 predates `canEnforceGuests` too, the bit the roster filter reads since T3.
        await legacyNode.setAdvertisesCanEnforceGuestsForTesting(false)

        try await withRunning([granterNode, holderNode, legacyNode, guestNode]) {
            for (node, endpoint) in [(holderNode, holder), (legacyNode, legacy)] {
                let join = try await beginJoin(
                    joiner: node, host: granterNode, hostEndpoint: granter)
                await granterNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                    requestID: join.request.requestID, approved: true))
                _ = try await join.task.value
                #expect(await nodeTestEventually(timeout: .seconds(10)) {
                    await granter.store.device(endpoint.identity.hostID) != nil
                })
            }

            let join = try await beginJoin(
                joiner: guestNode, host: granterNode, hostEndpoint: granter,
                requestedGrants: [.meshView])
            await granterNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: join.request.requestID, approved: true,
                trust: .guest, guestTerms: Self.viewTerms))
            _ = try await join.task.value
            let grant = try #require(await granter.store.device(guest.identity.hostID)?.grant)

            // The guest-aware Mac learns the guest through the roster, with the grant intact.
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                guard let pin = await holder.store.device(guest.identity.hostID) else {
                    return false
                }
                return pin.isGuest && pin.grant == grant && pin.scope == .view
            })
            // The Mac without the bit never receives it, over either direction of the mesh.
            try await Task.sleep(for: .seconds(1))
            #expect(await legacy.store.device(guest.identity.hostID) == nil)
            // And no one outside the granting pair auto-pinned the guest at control scope.
            #expect(await holder.store.device(guest.identity.hostID)?.scope != .control)
        }
    }

    @Test("Updating a guest grant bumps the revision and gossips it")
    func updateGuestGrantBumpsRevisionAndGossips() async throws {
        let granter = GuestTrustEndpoint(name: "Granting Mac", kind: .mac)
        let holder = GuestTrustEndpoint(name: "Guest-aware Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let granterNode = granter.makeNode()
        let holderNode = holder.makeNode()
        let guestNode = guest.makeNode()

        try await withRunning([granterNode, holderNode, guestNode]) {
            let memberJoin = try await beginJoin(
                joiner: holderNode, host: granterNode, hostEndpoint: granter)
            await granterNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: memberJoin.request.requestID, approved: true))
            _ = try await memberJoin.task.value

            let guestJoin = try await beginJoin(
                joiner: guestNode, host: granterNode, hostEndpoint: granter,
                requestedGrants: [.meshView, .meshDispatch])
            await granterNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: guestJoin.request.requestID, approved: true,
                trust: .guest, guestTerms: Self.viewTerms))
            _ = try await guestJoin.task.value
            let first = try #require(await granter.store.device(guest.identity.hostID)?.grant)
            #expect(first.revision == 1)
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await holder.store.device(guest.identity.hostID)?.grant == first
            })

            // Edit: add dispatch. Revision 2, signed by the granter, floor raised to control.
            let widened = GuestGrantTerms(
                grants: [.meshView, .meshDispatch], projects: [GuestGrant.allProjects])
            let second = try await granterNode.updateGuestGrant(
                deviceID: guest.identity.hostID, terms: widened)
            #expect(second.revision == 2)
            // Normalized: sorted by UTF-8 bytes, so dispatch comes before view.
            #expect(second.grants == [.meshDispatch, .meshView])
            #expect(second.verify(signingPublicKey: granter.identity.signingPublicKey))
            let pin = try #require(await granter.store.device(guest.identity.hostID))
            #expect(pin.grant == second)
            #expect(pin.scope == .control)

            // It gossips: the other Mac replaces the lower revision and recomputes the floor.
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                guard let held = await holder.store.device(guest.identity.hostID) else {
                    return false
                }
                return held.grant == second && held.scope == .control
            })

            // Only a pinned guest can be edited.
            await #expect(throws: HydrangeaGuestGrantError.notAPairedGuest) {
                try await granterNode.updateGuestGrant(
                    deviceID: holder.identity.hostID, terms: widened)
            }
            await #expect(throws: HydrangeaGuestGrantError.notAPairedGuest) {
                try await granterNode.updateGuestGrant(deviceID: "unknown", terms: widened)
            }
        }
    }

    @Test("Joining with grants refuses a host without canHoldGuests and pins nothing locally")
    func joinWithGrantsRefusesHostWithoutCanHoldGuestsAndPinsNothingLocally() async throws {
        // Stands in for build 1041 as the accepting Mac.
        let legacy = GuestTrustEndpoint(name: "Legacy Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless, persistent: true)
        let legacyNode = legacy.makeNode()
        let guestNode = guest.makeNode()
        defer { guest.removePersistenceRoot() }
        await legacyNode.setAdvertisesCanHoldGuestsForTesting(false)

        try await withRunning([legacyNode, guestNode]) {
            let join = try await beginJoin(
                joiner: guestNode, host: legacyNode, hostEndpoint: legacy,
                requestedGrants: [.meshView], requireGuestHolder: true)
            // The host asks about the headless device before Welcome; a build that predates
            // guests can only pin it as a member, which is the gap the refusal exists for.
            await legacyNode.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: join.request.requestID, approved: true))

            do {
                _ = try await join.task.value
                Issue.record("Pairing with grants unexpectedly succeeded")
            } catch {
                #expect(error as? PeerPairError == .hostCannotHoldGuests)
            }
            // Nothing was stored on the joining side, and no grant was kept.
            #expect(await guest.store.all().isEmpty)
            #expect(await guestNode.receivedGrants().isEmpty)
            #expect(await guestNode.pairedDevices().isEmpty)
        }
    }

    // MARK: T3 (tenancy plan §7.1.4, part T-B)

    @Test("T3: revoking a guest closes its live connection within 5 s, and its redial fails")
    func revokingAGuestClosesItsConnection() async throws {
        let granter = GuestTrustEndpoint(name: "Granting Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let granterNode = granter.makeNode()
        let guestNode = guest.makeNode()
        let guestID = guest.identity.hostID

        try await withRunning([granterNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: granterNode, hostEndpoint: granter,
                terms: Self.viewTerms)
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await guestTrustInbound(granterNode).contains(guestID)
            })

            #expect(await granterNode.revokePairedDevice(id: guestID))

            // `refreshPairedDevices` reauthorizes: the connection closes (G3) within 5 s.
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await !guestTrustInbound(granterNode).contains(guestID)
            })
            // And its redials are refused: it never comes back.
            #expect(await guestTrustStaysAway(guestID, from: granterNode, for: .seconds(3)))
            #expect(await granter.store.isTombstoned(guestID))
        }
    }

    @Test("T3: a grant revision closes the guest's connection; it reconnects holding the new one")
    func grantRevisionClosesAndTheGuestLearnsTheNewRevision() async throws {
        let granter = GuestTrustEndpoint(name: "Granting Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless, persistent: true)
        let granterNode = granter.makeNode()
        let guestNode = guest.makeNode()
        defer { guest.removePersistenceRoot() }
        let guestID = guest.identity.hostID

        try await withRunning([granterNode, guestNode]) {
            let first = try await pairGuest(
                guestNode, guestEndpoint: guest, host: granterNode, hostEndpoint: granter,
                terms: Self.viewTerms)
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await guestNode.receivedGrants().map(\.revision) == [first.revision]
            })
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await guestTrustInbound(granterNode).contains(guestID)
            })
            let watch = GuestTrustConnectionWatch(guestID, on: granterNode)

            let second = try await granterNode.updateGuestGrant(
                deviceID: guestID,
                terms: GuestGrantTerms(
                    grants: [.meshView, .meshDispatch], projects: [GuestGrant.allProjects]))
            #expect(second.revision == 2)

            // The welcomed revision no longer matches: the connection is closed (G3)…
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await watch.sawDrop() || guestTrustLoggedClose(
                    guestID, reason: "grant revised r\(first.revision) to r\(second.revision)")
            })
            // …and the guest learns r2 only from the next `Welcome`.
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                await guestNode.receivedGrants() == [second]
            })
            await watch.stop()
        }
    }

    @Test("T3: a guest's opens of the lease and retention views answer .forbidden")
    func guestOpensOfSDKViewsAreForbidden() async throws {
        let granter = GuestTrustEndpoint(
            name: "Granting Mac", kind: .mac, servesLiveViews: true)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let granterNode = granter.makeNode()
        let guestNode = guest.makeNode()
        let granterID = granter.identity.hostID

        try await withRunning([granterNode, guestNode]) {
            // The strongest T3 guest: `mesh.dispatch` pins it at control, the SDK views' floor.
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: granterNode, hostEndpoint: granter,
                terms: GuestGrantTerms(
                    grants: [.meshView, .meshDispatch], projects: [GuestGrant.allProjects]))
            #expect(await granter.store.device(guest.identity.hostID)?.scope == .control)
            for namespace in [
                WorkspaceLeaseChannel.namespace, HydrangeaRetentionRootsChannel.namespace,
            ] {
                let reason = await guestTrustOpenReason(
                    guestNode, namespace: namespace, on: granterID)
                #expect(reason == .forbidden, "\(namespace)")
            }
        }
    }

    @Test("T3-11: a guest's live connection to a node that leaves the mesh closes within 5 s")
    func leavingTheMeshClosesTheGuestsConnection() async throws {
        let granter = GuestTrustEndpoint(name: "Leaving Mac", kind: .mac)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let granterNode = granter.makeNode()
        let guestNode = guest.makeNode()
        let guestID = guest.identity.hostID

        try await withRunning([granterNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: granterNode, hostEndpoint: granter,
                terms: Self.viewTerms)
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await guestTrustInbound(granterNode).contains(guestID)
            })

            let left = await granterNode.leaveMesh()

            #expect(left.contains(guestID))
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await !guestTrustInbound(granterNode).contains(guestID)
            })
            #expect(await guestTrustStaysAway(guestID, from: granterNode, for: .seconds(3)))
            #expect(await granter.store.isTombstoned(guestID))
            #expect(await granterNode.diagnostics.logSnapshot().map(\.message).contains(
                "mesh: leaving the mesh tombstoned 1 guest(s)"))
        }
    }
}

// MARK: - Harness

/// One in-process node on real loopback TCP, with its own identity and in-memory pin store.
/// Internal (not private) so the three-node suite (`LinuxGuestThreeNodeTests.swift`) builds its
/// arrangement from the same fixture.
final class GuestTrustEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let control = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true))
    let name: String
    let kind: PeerKind
    /// Where the node keeps its local-only files (the received-grant store); nil keeps them in
    /// memory.
    let persistenceRoot: URL?
    /// When true the node has a live-view delegate (one that refuses every app namespace), so
    /// its `Welcome` advertises `canServeLiveViews` and a peer can open its SDK views at all.
    let servesLiveViews: Bool

    init(name: String, kind: PeerKind, persistent: Bool = false, servesLiveViews: Bool = false) {
        self.name = name
        self.kind = kind
        self.servesLiveViews = servesLiveViews
        self.persistenceRoot = persistent
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("guest-trust-e2e-\(UUID().uuidString)", isDirectory: true)
            : nil
    }

    func removePersistenceRoot() {
        if let persistenceRoot { try? FileManager.default.removeItem(at: persistenceRoot) }
    }

    /// `control`, declaring this endpoint's own kind in its `Welcome` (`NodeTestHostDelegate` always
    /// says `mac`; a production host such as hydrangead states its own).
    var observation: GuestTrustHostObservation { GuestTrustHostObservation(base: control, kind: kind) }

    func makeNode() -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: observation, hostControl: control)
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
            })
        dependencies.pairedStoreURL = nil
        dependencies.persistenceRuntime = .nodeTest
        dependencies.durabilityRuntimeFactory = .nodeTestInert
        // `listenerFactory` and the peer runtime stay `.live`: the NIO listener and dialer.
        var client = dependencies.clientDependencies
        client.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
        client.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
        dependencies.clientDependencies = client

        var configuration = HydrangeaNode.Configuration(
            hostName: name,
            selfKind: kind,
            transports: TransportSelection(
                enabled: [.lan], directPathEnabled: false,
                lanListener: LANListenerConfiguration(
                    bindHost: "127.0.0.1", port: 0, advertisedHosts: ["127.0.0.1"])),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("guest-trust-e2e-durability-\(UUID().uuidString)"),
            profile: .headless)
        configuration.persistenceRoot = persistenceRoot
        var delegates = HydrangeaNode.Delegates(
            hostObservation: observation, hostControl: control,
            durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
        if servesLiveViews { delegates.liveViews = GuestTrustRefusingLiveViews() }
        return HydrangeaNode(
            uncheckedForTesting: configuration,
            delegates: delegates,
            serverDependencies: dependencies)
    }
}

/// `NodeTestHostDelegate`'s observation scope with `hostKind` set to the endpoint's kind, so the
/// `Welcome` a runner endpoint sends says `cloud`, as its `Hello` does. With `mac` there, a Mac that
/// pairs with the runner's code pinned it as a Mac until the runner's first `Hello` corrected the
/// kind, and a roster the runner sent first introduced its members as a member Mac's would (the
/// T3-13 test failed once in three Linux runs on that race).
struct GuestTrustHostObservation: HydrangeaHostObservationDelegate {
    let base: NodeTestHostDelegate
    let kind: PeerKind

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        let snapshot = await base.hostSnapshot()
        return HydrangeaHostSnapshot(
            hostInfo: snapshot.hostInfo, hostKind: kind, capabilities: snapshot.capabilities,
            modelCatalog: snapshot.modelCatalog,
            intelligenceCatalog: snapshot.intelligenceCatalog,
            releaseChannel: snapshot.releaseChannel)
    }
    func sessionSummaries() async -> [WireSessionSummary] { await base.sessionSummaries() }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await base.sessionSnapshot(id, sinceSeq: sinceSeq)
    }
    func dashboardSnapshot() async -> DashboardSnapshot { await base.dashboardSnapshot() }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { await base.sessionDiff(id) }
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        await base.transcriptBatch(id, afterSeq: afterSeq)
    }
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> { await base.hostEvents() }
}

/// Answers every app namespace `.unsupported`; present only so the node advertises live views.
struct GuestTrustRefusingLiveViews: HydrangeaLiveViewDelegate {
    func openLiveView(
        _ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink
    ) async throws -> any HydrangeaLiveViewProducer {
        throw LiveViewTerminated(reason: .unsupported)
    }
}

struct GuestTrustJoin {
    let task: Task<MeshPeer, Error>
    let request: HydrangeaInboundPairingRequest
}

/// Starts every node, waits until each serves on LAN, runs `body`, and stops them all.
func withRunning(
    _ nodes: [HydrangeaNode], _ body: () async throws -> Void
) async throws {
    for node in nodes { await node.start() }
    do {
        for node in nodes {
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                let snapshot = await node.diagnostics.serverSnapshot()
                return snapshot.state == .running && snapshot.activeTransports.contains(.lan)
            })
        }
        try await body()
    } catch {
        for node in nodes.reversed() { await node.stop() }
        throw error
    }
    for node in nodes.reversed() { await node.stop() }
}

/// Opens a pairing window on `host`, starts `joiner` joining it, and returns once the host's
/// delegate holds the new confirmation request for the caller to answer.
func beginJoin(
    joiner: HydrangeaNode,
    host: HydrangeaNode,
    hostEndpoint: GuestTrustEndpoint,
    requestedGrants: [DeviceGrant]? = nil,
    requireGuestHolder: Bool = false
) async throws -> GuestTrustJoin {
    let before = await hostEndpoint.control.requests().count
    let window = try await host.openPairingWindow()
    let task = Task {
        try await joiner.joinMesh(
            with: window.qrString,
            requestedGrants: requestedGrants,
            requireGuestHolder: requireGuestHolder)
    }
    let arrived = await nodeTestEventually(timeout: .seconds(10)) {
        await hostEndpoint.control.requests().count > before
    }
    guard arrived, let request = await hostEndpoint.control.requests().last else {
        task.cancel()
        throw GuestTrustHarnessError.noPairingRequest
    }
    return GuestTrustJoin(task: task, request: request)
}

enum GuestTrustHarnessError: Error { case noPairingRequest }
#endif
