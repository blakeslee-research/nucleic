import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy T4, part V-A: what the node view layer needs of `PeerClient`: unsubscribing one remote session, a correlated
/// diff fetch, the two presence marks (`dashboardReceived`, `canSyncTranscripts`). A real `PeerClient` dials a real
/// `SyncHost` over in-memory pipes; every wait is bounded (`poll`, or a timeout the call itself carries).
@Suite struct PeerClientViewTests {
    // MARK: Rig

    /// Counts the frames this side sends, so a test can tell one `.unsubscribe` from none or two.
    private final class CountingChannel: FrameChannel, @unchecked Sendable {
        private let inner: any FrameChannel
        private let lock = NSLock()
        private var count = 0

        init(_ inner: any FrameChannel) { self.inner = inner }

        var sentFrames: Int { lock.withLock { count } }
        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { inner.transport }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func close() { inner.close() }
        func send(_ frame: Data) {
            lock.withLock { count += 1 }
            inner.send(frame)
        }
    }

    private final class CountingDialer: PeerDialer, @unchecked Sendable {
        let inner = LoopbackPeerDialer()
        private let lock = NSLock()
        private var latest: CountingChannel?

        func route(host: String, to listener: ManualListener) { inner.route(host: host, to: listener) }

        /// Frames sent on the newest dialed connection.
        var sentFrames: Int { lock.withLock { latest?.sentFrames ?? 0 } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let channel = CountingChannel(try await inner.dial(endpoint))
            lock.withLock { latest = channel }
            return channel
        }
    }

    private struct Rig {
        let client: PeerClient
        let host: SyncHost
        let bridge: FakeSyncBridge
        let dialer: CountingDialer
        let hostID: String

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

    /// A node (`me`) that dials one host. `guestProjects` nil pins `me` there as a member; a list pins it as a guest
    /// holding `mesh.view` for those repo keys. The host serves `GuestMeshFixture`'s three sessions, its dashboard and its
    /// project keys.
    private static func rig(
        capabilities: WireCapabilities = GuestMeshFixture.hostCapabilities,
        guestProjects: [String]? = nil,
        prepare: (FakeSyncBridge) async -> Void = { _ in }
    ) async throws -> Rig {
        let bridge = FakeSyncBridge(
            capabilities: capabilities, sessions: GuestMeshFixture.sessions,
            snapshots: GuestMeshFixture.snapshots)
        await bridge.setGuestProjectKeys(GuestMeshFixture.projectKeys)
        await bridge.setDashboard(GuestMeshFixture.dashboard)
        await prepare(bridge)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        try await host.start(listener: listener)

        let me = DeviceIdentity()
        var trust: DeviceTrust?
        var grant: GuestGrant?
        var scope = DeviceScope.control
        if let guestProjects {
            let issued = try GuestGrant.issue(
                to: me.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: guestProjects),
                revision: 1, grantedAtMilliseconds: 1_001, by: hostIdentity)
            trust = .guest
            grant = issued
            scope = issued.scopeFloor
        }
        await store.upsert(PairedDevice(
            deviceID: me.hostID, label: "Viewer", staticPublicKey: me.staticPublicKey,
            signingPublicKey: me.signingPublicKey, scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents, trust: trust, grant: grant))

        let dialer = CountingDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let myStore = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: hostIdentity.hostID, label: "Host", staticPublicKey: hostIdentity.staticPublicKey,
            signingPublicKey: hostIdentity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.local:41000"))])
        let client = PeerClient(
            identity: me, store: myStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: me.hostID, deviceLabel: "Viewer",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        return Rig(
            client: client, host: host, bridge: bridge, dialer: dialer, hostID: hostIdentity.hostID)
    }

    private static func presence(_ rig: Rig) async -> PeerClient.PeerPresence? {
        await rig.client.presences().first { $0.deviceID == rig.hostID }
    }

    /// Waits until the host's session list and dashboard have both arrived on the current connection.
    private static func waitUntilViewed(_ rig: Rig) async {
        _ = await poll { () -> [Bool] in
            guard let p = await presence(rig), p.connected, p.sessionListReceived, p.dashboardReceived
            else { return [] }
            return [true]
        }
    }

    private static func diff(for session: SessionID) -> WireSessionDiff {
        WireSessionDiff(
            sessionID: session, stat: DiffStat(filesChanged: 1, added: 2, removed: 1),
            files: [WireFileDiff(path: "a.txt", oldPath: nil, status: "modified", added: 2, removed: 1)],
            patch: "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n-old\n+new\n+newer\n", truncated: false)
    }

    // MARK: closeRemoteSession(_:on:)

    // MARK: fetchDiff

    @Test func twoConcurrentCallsForOneKeyShareOneRequest() async throws {
        let session = GuestMeshFixture.grantedSession
        let diff = Self.diff(for: session)
        let rig = try await Self.rig {
            await $0.setSessionDiffToServe(diff)
            await $0.setSessionDiffDelay(.milliseconds(300))
        }
        await Self.waitUntilViewed(rig)

        async let first = rig.client.fetchDiff(session, on: rig.hostID)
        async let second = rig.client.fetchDiff(session, on: rig.hostID)
        let results = await [first, second]
        #expect(results == [.diff(diff), .diff(diff)])
        // One `fetchDiff` reached the host, not two.
        #expect(await rig.bridge.diffReads == [session])
        await rig.stop()
    }

    @Test func aGuestWhoseGrantDoesNotCoverTheSessionIsRefusedAsIfItDidNotExist() async throws {
        let diff = Self.diff(for: GuestMeshFixture.grantedSession)
        let rig = try await Self.rig(guestProjects: [GuestMeshFixture.grantedKey]) {
            await $0.setSessionDiffToServe(diff)
        }
        await Self.waitUntilViewed(rig)

        // Its granted session is served.
        #expect(await rig.client.fetchDiff(GuestMeshFixture.grantedSession, on: rig.hostID) == .diff(diff))
        // Another project's session, and one with no repo identity: `.unknownSession`, existence not disclosed.
        for hidden in [GuestMeshFixture.otherSession, GuestMeshFixture.unkeyedSession] {
            let result = await rig.client.fetchDiff(hidden, on: rig.hostID)
            guard case .refused(let wire) = result else {
                Issue.record("expected a refusal for \(hidden), got \(result)"); continue
            }
            #expect(wire.code == .unknownSession)
            #expect(wire.message == ConnectionHandler.noDiffMessage)
            #expect(wire.sessionID == hidden)
        }
        // The host's bridge was asked only about the session the guest may see.
        #expect(await rig.bridge.diffReads == [GuestMeshFixture.grantedSession])
        await rig.stop()
    }

    // MARK: Presence marks

}
