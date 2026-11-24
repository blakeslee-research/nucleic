import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy plan §7.1.1 N5, part T-C: `reconcileSupersededMacIdentities` tombstones an offline
/// paired Mac whose label matches a connected session-owning device. A guest that declares `mac`
/// and names itself after one of the user's Macs must not get that Mac revoked while it is offline:
/// guests neither supersede nor are superseded. Driven through `meshPeersChanged()`, the store's
/// own entry point, with the pins folded from the node and both live devices connected over a real
/// `SyncHost` handshake.
@MainActor
@Suite(
    "AppStore guest identity sweep", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreGuestIdentityTests {
    private let longAgo = Date(timeIntervalSince1970: 1_600_000_000)

    private nonisolated static func isOutcome(_ event: SyncClient.Event) -> Bool {
        if case .ready = event { return true }
        if case .wireError = event { return true }
        if case .closed = event { return true }
        return false
    }

    /// Reconnect `identity` over IK through `listener` and wait for the handshake's outcome.
    private func connect(
        _ identity: DeviceIdentity, label: String, kind: PeerKind,
        listener: ManualListener, hostIdentity: DeviceIdentity
    ) async -> (SyncClient, EventRecorder, SyncClient.Event) {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: identity,
            hostStaticKey: hostIdentity.staticPublicKey, mode: .reconnect,
            deviceID: identity.hostID, deviceLabel: label, deviceKind: kind.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome = await recorder.waitFor { Self.isOutcome($0) }
        return (client, recorder, outcome)
    }

    @Test func guestNamedLikeAnOfflineMacSupersedesNothing() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let node = try #require(fixture.store.hydrangeaNode)
        let host = try #require(fixture.store.syncHost)

        // The user's Mac "Studio", offline, and a guest that declares `mac` and calls itself
        // "Studio" too.
        let offlineStudioID = "offline-studio-mac"
        let guestIdentity = DeviceIdentity()
        let guestID = guestIdentity.hostID
        let grant = try GuestGrant.issue(
            to: guestID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: offlineStudioID, label: "Studio",
            staticPublicKey: Data(offlineStudioID.utf8), scope: .control,
            pairedAt: longAgo, lastSeenAt: longAgo, kind: .mac, capabilities: .hostAndAgents))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: guestID, label: "Studio", staticPublicKey: guestIdentity.staticPublicKey,
            scope: grant.scopeFloor, pairedAt: longAgo, lastSeenAt: longAgo, kind: .mac,
            trust: .guest, grant: grant))

        // Positive control: the user's re-keyed "Laptop", live under its new identity, with its
        // old identity offline. The sweep must still collapse that pair, which proves it ran.
        let staleLaptopID = "stale-laptop-mac"
        let laptopIdentity = DeviceIdentity()
        let laptopID = laptopIdentity.hostID
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: staleLaptopID, label: "Laptop",
            staticPublicKey: Data(staleLaptopID.utf8), scope: .control,
            pairedAt: longAgo, lastSeenAt: longAgo, kind: .mac, capabilities: .hostAndAgents))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: laptopID, label: "Laptop", staticPublicKey: laptopIdentity.staticPublicKey,
            scope: .control, pairedAt: longAgo, lastSeenAt: longAgo, kind: .mac,
            capabilities: .hostAndAgents))

        _ = await node.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pairedDevices.count == 4
                    && fixture.store.pairedDevices.contains { $0.deviceID == guestID && $0.isGuest }
            }
        })

        let (guestClient, _, guestOutcome) = await connect(
            guestIdentity, label: "Studio", kind: .mac,
            listener: listener, hostIdentity: runtime.identity)
        let (laptopClient, _, laptopOutcome) = await connect(
            laptopIdentity, label: "Laptop", kind: .mac,
            listener: listener, hostIdentity: runtime.identity)
        guard case .ready = guestOutcome, case .ready = laptopOutcome else {
            let outcomes = "guest: \(guestOutcome), laptop: \(laptopOutcome)"
            Issue.record("both devices must be welcomed (\(outcomes))")
            await fixture.store.stopSyncServer()
            return
        }
        #expect(await hydrangeaEventually {
            let connected = await host.connectedDeviceIDs()
            return connected.contains(guestID) && connected.contains(laptopID)
        })

        await fixture.store.meshPeersChanged()

        #expect(await hydrangeaEventually {
            await runtime.pairedStore.isTombstoned(staleLaptopID)
        })
        #expect(await !runtime.pairedStore.isTombstoned(offlineStudioID))
        #expect(await !runtime.pairedStore.isTombstoned(guestID))
        #expect(fixture.store.pairedDevices.contains { $0.deviceID == offlineStudioID })

        await guestClient.disconnect()
        await laptopClient.disconnect()
        await fixture.store.stopSyncServer()
    }
}
