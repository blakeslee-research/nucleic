import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy plan §7.1.1 N6 and §3.9 (Track S rules), part T-C. A guest that declares `mac` is never
/// sealed this Mac's logins, and a guest sender's credential traffic is dropped, whatever kind it
/// declares. The guest pin reaches `pairedDevices` through the node's own fold (a real
/// `.pairedDevicesChanged` event, so F1's conversion is on the path), both devices hold live
/// connections over a real `SyncHost` handshake, and the store is driven through its credential
/// sync entry points.
///
/// A test process holds no Managed Git identity or provider login, so nothing is actually sealed
/// to the member either. What is asserted instead is what the push decides: the recipients the
/// proactive push computes from the live connections (`managedCredentialRecipients`, the function
/// `syncManagedCredentialsToPeers` seals to) are exactly the member, so removing the guest filter
/// fails here; the guest's client receives no `credentialUpdate`; and the sender-attributed seal
/// and landing refuse a guest (and the seal an unknown requester) before reading any secret. The
/// seal itself is covered by `ManagedGitSyncTests`.
@MainActor
@Suite(
    "AppStore guest credentials", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreGuestCredentialTests {
    private let tick = Date(timeIntervalSince1970: 1_700_000_000)

    private nonisolated static func isOutcome(_ event: SyncClient.Event) -> Bool {
        if case .ready = event { return true }
        if case .wireError = event { return true }
        if case .closed = event { return true }
        return false
    }

    private func connect(
        _ identity: DeviceIdentity, kind: PeerKind,
        listener: ManualListener, hostIdentity: DeviceIdentity
    ) async -> (SyncClient, EventRecorder, SyncClient.Event) {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: identity,
            hostStaticKey: hostIdentity.staticPublicKey, mode: .reconnect,
            deviceID: identity.hostID, deviceLabel: "Device", deviceKind: kind.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return (client, recorder, await recorder.waitFor { Self.isOutcome($0) })
    }

    private func logged(_ store: AppStore, _ message: String) -> Bool {
        store.meshDiagnostics.events.contains { $0.message == message }
    }

    private func occurrences(_ store: AppStore, _ message: String) -> Int {
        store.meshDiagnostics.events.filter { $0.message == message }.count
    }

    @Test func guestDeclaringMacIsNeverASealTargetAndItsCredentialTrafficIsDropped()
        async throws
    {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let store = fixture.store
        let node = try #require(store.hydrangeaNode)
        let host = try #require(store.syncHost)

        let memberIdentity = DeviceIdentity()
        let memberID = memberIdentity.hostID
        let guestIdentity = DeviceIdentity()
        let guestID = guestIdentity.hostID
        let grant = try GuestGrant.issue(
            to: guestID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: memberID, label: "Member Mac",
            staticPublicKey: memberIdentity.staticPublicKey, scope: .control,
            pairedAt: tick, kind: .mac, capabilities: .hostAndAgents))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: guestID, label: "Guest declaring mac",
            staticPublicKey: guestIdentity.staticPublicKey, scope: grant.scopeFloor,
            pairedAt: tick, kind: .mac, trust: .guest, grant: grant))

        _ = await node.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.pairedDevices.contains { $0.deviceID == guestID && $0.isGuest }
                    && store.pairedDevices.contains { $0.deviceID == memberID && !$0.isGuest }
            }
        })

        let (memberClient, _, memberOutcome) = await connect(
            memberIdentity, kind: .mac, listener: listener, hostIdentity: runtime.identity)
        let (guestClient, guestEvents, guestOutcome) = await connect(
            guestIdentity, kind: .mac, listener: listener, hostIdentity: runtime.identity)
        guard case .ready = memberOutcome, case .ready = guestOutcome else {
            let outcomes = "member: \(memberOutcome), guest: \(guestOutcome)"
            Issue.record("both devices must be welcomed (\(outcomes))")
            await store.stopSyncServer()
            return
        }
        #expect(await hydrangeaEventually {
            let connected = await host.connectedDeviceIDs()
            return connected.contains(memberID) && connected.contains(guestID)
        })

        // Manifests: the member's is recorded (it becomes a seal target); the guest's is dropped
        // whole (G9), so its sealing key never becomes one and its tombstones delete nothing.
        let descriptor = { (device: String) in
            CredentialRecordDescriptor(
                kind: .gitCredentialBundle, updatedAt: self.tick, provenanceDeviceID: device)
        }
        await store.receiveCredentialManifest(
            CredentialManifest(
                records: [descriptor(memberID)],
                sealingPublicKey: Data(repeating: 0x11, count: 32)),
            from: memberID)
        await store.receiveCredentialManifest(
            CredentialManifest(
                records: [descriptor(guestID)],
                sealingPublicKey: Data(repeating: 0x22, count: 32)),
            from: guestID)
        #expect(store.credentialManifestStamp(of: .gitCredentialBundle, for: memberID) != nil)
        #expect(store.credentialManifestStamp(of: .gitCredentialBundle, for: guestID) == nil)
        #expect(logged(store, "credentials: dropped 1 record(s) from guest \(guestID.prefix(8))"))

        // The proactive push's recipients, from the live connections: exactly the member, with
        // the kind this Mac pinned. The guest is connected and declares `mac`, so without the
        // guest filter it would be here too.
        let connected = await host.connectedDeviceIDs()
        #expect(await store.managedCredentialRecipients(connectedIDs: connected, only: nil)
            == [memberID: .mac])
        #expect(await store.managedCredentialRecipients(connectedIDs: connected, only: guestID)
            .isEmpty)
        #expect(logged(store, "credentials: no seal to guest \(guestID.prefix(8))"))
        #expect(!logged(store, "credentials: no seal to guest \(memberID.prefix(8))"))

        // The push itself: the guest's client receives no credential update. (Nothing is sealed
        // to the member either in a test process; the recipients above are what decide it.)
        await store.syncManagedCredentialsToPeers()
        await store.syncManagedCredentialsToPeers(only: guestID)
        #expect(await !guestEvents.hasBuffered {
            if case .credentialUpdate = $0 { true } else { false }
        })

        // Answering a need, sender-attributed: refused before anything is read for a guest,
        // whether the transport's kind matches the pin (`.mac`) or not (`.cloud`, the case where
        // `projectKeyRecipient` finds nothing and `sealedEnvelope`'s guest test never ran).
        let need = WireCredentialNeed(
            kinds: [.gitCredentialBundle], sealingPublicKey: Data(repeating: 0x22, count: 32))
        let noSealToGuest = "credentials: no seal to guest \(guestID.prefix(8))"
        let beforeSeal = occurrences(store, noSealToGuest)
        #expect(await store.sealCredentials(
            for: need, requestedBy: guestID, kind: .mac, tombstones: []) == nil)
        #expect(await store.sealCredentials(
            for: need, requestedBy: guestID, kind: .cloud, tombstones: []) == nil)
        #expect(occurrences(store, noSealToGuest) == beforeSeal + 2)
        // The recipient a guest would be, were it asked: marked a guest, which
        // `ProjectKeyRecipient` refuses whatever the kind.
        #expect(store.projectKeyRecipient(for: guestID, authenticatedAs: .mac)?.isGuest == true)
        #expect(store.projectKeyRecipient(for: memberID, authenticatedAs: .mac)?.isGuest == false)

        // A pushed update from the guest lands nothing (Track S), though its pinned kind is
        // `mac`, the kind the Managed Git bundle test lets through.
        let dropped0 = "credentials: dropped 0 record(s) from guest \(guestID.prefix(8))"
        let landing = await store.landCredentialUpdate(
            SealedCredentialEnvelope(records: []), from: guestID, kind: .mac, tombstones: [])
        #expect(landing.landedKinds.isEmpty)
        #expect(occurrences(store, dropped0) == 1)

        // A provision from the guest is dropped before anything is opened or landed (G9).
        await store.receiveCredentialProvision(
            SealedCredentialEnvelope(records: []), from: guestID)
        #expect(occurrences(store, dropped0) == 2)

        // T3-9: the member turned guest by gossip. The authoritative store has the change before
        // the fold reaches `pairedDevices`; the push, the seal and the manifest all follow the
        // store.
        let memberGrant = try GuestGrant.issue(
            to: memberID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 2_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: memberID, label: "Member Mac",
            staticPublicKey: memberIdentity.staticPublicKey, scope: memberGrant.scopeFloor,
            pairedAt: tick, kind: .mac, trust: .guest, grant: memberGrant))
        #expect(store.pairedDevices.contains { $0.deviceID == memberID && !$0.isGuest })
        #expect(await store.managedCredentialRecipients(connectedIDs: [memberID], only: nil)
            .isEmpty)
        #expect(await store.sealCredentials(
            for: need, requestedBy: memberID, kind: .mac, tombstones: []) == nil)
        await store.receiveCredentialManifest(
            CredentialManifest(records: [], sealingPublicKey: Data(repeating: 0x33, count: 32)),
            from: memberID)
        #expect(logged(store, "credentials: dropped 0 record(s) from guest \(memberID.prefix(8))"))

        await memberClient.disconnect()
        await guestClient.disconnect()
        await store.stopSyncServer()
    }

    /// A requester with no pin is sealed nothing at all, not even the kinds other than project
    /// keys that `sealedEnvelope` would seal for a nil recipient.
    @Test func aRequesterWithNoPinIsSealedNothing() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let need = WireCredentialNeed(
            kinds: [.gitCredentialBundle], sealingPublicKey: Data(repeating: 0x44, count: 32))

        #expect(await store.sealCredentials(
            for: need, requestedBy: "nobody-1", kind: .cloud, tombstones: []) == nil)
        #expect(logged(store, "credentials: no seal to unknown requester nobody-1: no pin for it"))
        #expect(!logged(store, "credentials: no seal to guest nobody-1"))
    }
}
