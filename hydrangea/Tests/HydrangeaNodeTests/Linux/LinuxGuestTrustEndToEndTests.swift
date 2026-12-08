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
