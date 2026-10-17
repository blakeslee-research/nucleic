import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

@testable import HydrangeaNode

#if !canImport(Network)
/// Two real nodes in one process on a platform without Network.framework (D1, 2026-10-16): the
/// production listener factory (NIO), the production peer dialer (`MacPeerDialer` → NIO), real TCP
/// over loopback, the real Noise ceremony. Nothing on the wire is faked; only discovery is off
/// (no Bonjour here, and the rendezvous client would reach the network), so each node publishes
/// the loopback address its LAN listener is configured to advertise.
@Suite("Linux node pairing over loopback TCP", .serialized)
struct LinuxNodePairingEndToEndTests {
    @Test("Pair over the NIO listener, reconnect with IK, and sync one session summary")
    func pairAndSyncSessionSummary() async throws {
        let summary = WireSessionSummary(
            sessionID: SessionID(rawValue: "linux-e2e-session"), projectID: "project",
            projectName: "Project", backend: .claudeCode, status: .running,
            title: "Linux pairing e2e", branch: "work/linux-e2e", lastSeq: 7, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let accepting = LinuxNodeEndpoint(name: "Accepting Linux", sessions: [summary])
        let joining = LinuxNodeEndpoint(name: "Joining Linux", sessions: [])
        let acceptingNode = accepting.makeNode()
        let joiningNode = joining.makeNode()
        defer { _ = (acceptingNode, joiningNode) }

        await acceptingNode.start()
        await joiningNode.start()
        do {
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                let a = await acceptingNode.diagnostics.serverSnapshot()
                let j = await joiningNode.diagnostics.serverSnapshot()
                return a.state == .running && j.state == .running
                    && a.activeTransports.contains(.lan) && j.activeTransports.contains(.lan)
            })

            let window = try await acceptingNode.openPairingWindow()
            let payload = try PairingPayload(qrString: window.qrString)
            let candidate = try #require(payload.lanCandidates?.first)
            #expect(candidate.host == "127.0.0.1")
            #expect(candidate.port != 0)
            #expect(payload.hostStaticKey == accepting.identity.staticPublicKey)

            let join = Task { try await joiningNode.joinMesh(with: window.qrString) }
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await accepting.control.requests().count == 1
            })
            let request = try #require(await accepting.control.requests().first)
            #expect(request.deviceID == joining.identity.hostID)
            await acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(requestID: request.requestID, approved: true))

            let welcome = try await join.value
            #expect(welcome.deviceID == accepting.identity.hostID)

            // Both sides pinned each other's static key over the real wire.
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await accepting.store.all().contains {
                    $0.deviceID == joining.identity.hostID
                        && $0.staticPublicKey == joining.identity.staticPublicKey
                }
            })
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await joining.store.all().contains {
                    $0.deviceID == accepting.identity.hostID
                        && $0.staticPublicKey == accepting.identity.staticPublicKey
                }
            })

            // The managed pinned-key (IK) connection carries the accepting node's session list.
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                await joiningNode.diagnostics.peers.contains {
                    $0.deviceID == accepting.identity.hostID && $0.connected
                        && $0.transport == .lan
                        && $0.sessions.map(\.sessionID) == [summary.sessionID]
                }
            })
            let synced = try #require(await joiningNode.diagnostics.peers.first {
                $0.deviceID == accepting.identity.hostID
            }?.sessions.first)
            #expect(synced == summary)

            // And the accepting node dials back to the joiner's published loopback address.
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                await acceptingNode.diagnostics.peers.contains {
                    $0.deviceID == joining.identity.hostID && $0.connected
                }
            })
        } catch {
            await joiningNode.stop()
            await acceptingNode.stop()
            throw error
        }
        await joiningNode.stop()
        await acceptingNode.stop()
    }
}

private final class LinuxNodeEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let control = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true))
    let observation: LinuxNodeObservation
    let name: String

    init(name: String, sessions: [WireSessionSummary]) {
        self.name = name
        self.observation = LinuxNodeObservation(base: control, sessions: sessions)
    }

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

        return HydrangeaNode(
            uncheckedForTesting: HydrangeaNode.Configuration(
                hostName: name,
                selfKind: .mac,
                transports: TransportSelection(
                    enabled: [.lan], directPathEnabled: false,
                    lanListener: LANListenerConfiguration(
                        bindHost: "127.0.0.1", port: 0, advertisedHosts: ["127.0.0.1"])),
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: FileManager.default.temporaryDirectory
                    .appendingPathComponent("linux-pairing-e2e-\(UUID().uuidString)"),
                profile: .headless),
            delegates: HydrangeaNode.Delegates(
                hostObservation: observation, hostControl: control,
                durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil),
            serverDependencies: dependencies)
    }
}

/// The node-test host's observation scope with a fixed session list.
private struct LinuxNodeObservation: HydrangeaHostObservationDelegate {
    let base: NodeTestHostDelegate
    let sessions: [WireSessionSummary]

    func hostSnapshot() async -> HydrangeaHostSnapshot { await base.hostSnapshot() }
    func sessionSummaries() async -> [WireSessionSummary] { sessions }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    func transcriptBatch(
        _ id: SessionID, afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? { nil }
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> { AsyncStream { _ in } }
}
#endif
