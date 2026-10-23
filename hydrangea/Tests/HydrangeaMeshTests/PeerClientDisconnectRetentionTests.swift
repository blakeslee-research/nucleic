import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// A peer whose connection drops keeps its last-known sessions and dashboard on its (now
/// `connected == false`) presence for `Config.disconnectRetention`, so a viewer rendering from the
/// roster holds the chats through a redial instead of flashing them away. The reconnect backoff is
/// untouched; only what the drop clears, and when, changes.
@Suite struct PeerClientDisconnectRetentionTests {
    /// A loopback dialer that can be told to refuse, so the peer stays down for as long as a test
    /// needs and comes back the moment it is allowed to.
    private final class GatedDialer: PeerDialer, @unchecked Sendable {
        let inner = LoopbackPeerDialer()
        private let lock = NSLock()
        private var refusing = false

        func route(host: String, to listener: ManualListener) {
            inner.route(host: host, to: listener)
        }

        func setRefusing(_ value: Bool) { lock.withLock { refusing = value } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            if lock.withLock({ refusing }) { throw PeerDialError.unreachable("gated") }
            return try await inner.dial(endpoint)
        }
    }

    private func summary(_ id: String) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running, title: "chat-\(id)", branch: "nucleic/\(id)",
            lastSeq: 5, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private let dashboard = DashboardSnapshot(
        counts: DashboardCounts(
            projects: 2, chats: 2, activeChats: 1, messages: 20, activeDays: 3, tokens: 1000),
        activity: [], projects: [], todos: [], usage: nil, statusFeeds: [])

    private struct Rig {
        let client: PeerClient
        let host: SyncHost
        let bridge: FakeSyncBridge
        let dialer: GatedDialer
        let dialedChannel: @Sendable () -> MemoryChannel?
        let hostID: String
    }

    /// Pair a client with a host that serves two sessions and a dashboard, and wait for both to
    /// land in the client's presence.
    private func pairedRig(retention: Duration) async throws -> Rig {
        let bridge = FakeSyncBridge(
            sessions: [summary("s1"), summary("s2")],
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setDashboard(dashboard)
        let hostIdentity = DeviceIdentity()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(),
            dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)

        let dialer = GatedDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let identity = DeviceIdentity()
        let client = PeerClient(
            identity: identity, store: InMemoryPairedDeviceStore(), dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Mac B",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                disconnectRetention: retention, directEnabled: false))
        _ = await client.start()
        try await client.pair(
            with: (await host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
        let synced = await poll {
            (await client.presences()).filter {
                $0.connected && $0.sessions.count == 2 && $0.dashboard != nil
            }
        }
        #expect(!synced.isEmpty)
        return Rig(
            client: client, host: host, bridge: bridge, dialer: dialer,
            dialedChannel: { dialer.inner.lastChannel }, hostID: hostIdentity.hostID)
    }

    private func presence(_ rig: Rig) async -> PeerClient.PeerPresence? {
        await rig.client.presences().first { $0.deviceID == rig.hostID }
    }

    @Test func theRetentionDefaultMatchesTheSidebarsReconnectGrace() {
        #expect(
            PeerClient.Config(deviceID: "d", deviceLabel: "l").disconnectRetention == .seconds(15))
    }

    @Test func aDroppedPeerKeepsItsLastKnownSessionsAndDashboardWhileItRedials() async throws {
        let rig = try await pairedRig(retention: .seconds(30))
        rig.dialer.setRefusing(true)
        rig.dialedChannel()?.close()

        let dropped = await poll { await presence(rig).map { $0.connected ? [] : [$0] } ?? [] }
        let down = try #require(dropped.first)
        #expect(down.connected == false)
        #expect(down.transport == nil)
        #expect(Set(down.sessions.map(\.sessionID.rawValue)) == ["s1", "s2"])
        #expect(down.dashboard?.counts.chats == 2)

        // Still held after several failed redials, not just in the instant of the drop.
        try await Task.sleep(for: .milliseconds(300))
        let later = try #require(await presence(rig))
        #expect(later.connected == false)
        #expect(later.sessions.count == 2)
        #expect(later.dashboard != nil)

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func aRedialInsideTheWindowReplacesTheHeldRowsWithoutEverEmptyingThem() async throws {
        let rig = try await pairedRig(retention: .seconds(30))
        rig.dialer.setRefusing(true)
        rig.dialedChannel()?.close()
        _ = await poll { await presence(rig).map { $0.connected ? [] : [$0] } ?? [] }

        // The host's list changes while the link is down; the fresh snapshot must replace the
        // held one wholesale, and no sample between drop and replacement may be empty.
        await rig.bridge.setSessions([summary("s2"), summary("s3"), summary("s4")])
        rig.dialer.setRefusing(false)

        var sawEmpty = false
        var replaced = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline, !replaced {
            if let current = await presence(rig) {
                if current.sessions.isEmpty { sawEmpty = true }
                replaced =
                    current.connected
                    && Set(current.sessions.map(\.sessionID.rawValue)) == ["s2", "s3", "s4"]
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(replaced)
        #expect(!sawEmpty)

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func theHeldRowsClearOnceTheRetentionWindowLapses() async throws {
        let rig = try await pairedRig(retention: .milliseconds(300))
        rig.dialer.setRefusing(true)
        rig.dialedChannel()?.close()

        let cleared = await poll(timeout: .seconds(5)) {
            await presence(rig).map { !$0.connected && $0.sessions.isEmpty ? [$0] : [] } ?? []
        }
        let gone = try #require(cleared.first)
        #expect(gone.dashboard == nil)
        #expect(gone.connected == false)

        await rig.client.stop()
        await rig.host.stop()
    }

    /// The window lapsing inside a single backoff sleep must clear then, not at the next redial —
    /// the backoff here is long enough that waiting for it would overshoot the assertion deadline.
    @Test func aWindowShorterThanTheBackoffClearsAtItsOwnEnd() async throws {
        let bridge = FakeSyncBridge(
            sessions: [summary("s1")],
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let listener = ManualListener()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)
        let dialer = GatedDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let identity = DeviceIdentity()
        let client = PeerClient(
            identity: identity, store: InMemoryPairedDeviceStore(), dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Mac B",
                maxReconnectDelay: .seconds(30), idleRecheckDelay: .milliseconds(50),
                disconnectRetention: .milliseconds(200), directEnabled: false))
        _ = await client.start()
        try await client.pair(
            with: (await host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await client.presences()).filter { $0.connected && $0.sessions.count == 1 } }

        dialer.setRefusing(true)
        dialer.inner.lastChannel?.close()
        // The first backoff is 1.5 s; the held rows must be gone well before it ends.
        let cleared = await poll(timeout: .seconds(1)) {
            (await client.presences()).filter { !$0.connected && $0.sessions.isEmpty }
        }
        #expect(!cleared.isEmpty)

        await client.stop()
        await host.stop()
    }

    @Test func unpairingStillRemovesThePeerAndItsHeldRowsAtOnce() async throws {
        let rig = try await pairedRig(retention: .seconds(30))
        rig.dialer.setRefusing(true)
        rig.dialedChannel()?.close()
        _ = await poll { await presence(rig).map { $0.connected ? [] : [$0] } ?? [] }
        #expect(await presence(rig)?.sessions.count == 2)

        await rig.client.unpair(rig.hostID)
        let gone = await poll { (await rig.client.presences()).isEmpty ? ["gone"] : [] }
        #expect(gone == ["gone"])

        await rig.client.stop()
        await rig.host.stop()
    }
}
