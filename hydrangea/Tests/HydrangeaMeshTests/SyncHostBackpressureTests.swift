import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Outbound backpressure on the host side: a peer that keeps pinging but drains slower than the
/// host writes (the 2026-10-19 AWDL phone that grew the canary to a 99 GiB footprint) must not
/// make the host queue without bound. Wholesale snapshots the host pushes wait for the backlog and
/// go out once as a current copy, while an explicit `listSessions` is answered at once; bulk
/// streams pause above high water; past the limit the connection is closed only when nothing of
/// the backlog is written for the stall window (the 2026-10-22 backlog-shed reconnect loop), and
/// past the hard ceiling regardless.
@Suite struct SyncHostBackpressureTests {
    /// The server end of a `MemoryChannel` pair whose reported write backlog the test sets. With
    /// `countsSends`, every frame sent also adds to it, as a stalled transport's queue would.
    private final class BackloggedChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let countsSends: Bool
        private let lock = NSLock()
        private var backlog = 0
        private var closed = false

        init(_ inner: MemoryChannel, countsSends: Bool = false) {
            self.inner = inner
            self.countsSends = countsSends
        }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { lock.withLock { backlog } }
        var isClosed: Bool { lock.withLock { closed } }
        func setBacklog(_ bytes: Int) { lock.withLock { backlog = bytes } }

        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            if countsSends { lock.withLock { backlog += frame.count } }
            inner.send(frame)
        }
        func close() {
            lock.withLock { closed = true }
            inner.close()
        }
    }

    private func summary(_ id: String) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running, title: id, branch: "nucleic/\(id)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func connect(
        host: SyncHost, deviceID: String, countsSends: Bool = false
    ) async throws -> (SyncClient, BackloggedChannel, EventRecorder) {
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let server = BackloggedChannel(serverCh, countsSends: countsSends)
        try await host.start(listener: OneShotListener(server))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: "Phone",
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (client, server, recorder)
    }

    /// Frames arrive in order, so once a directly-sent `sessionUpdated` lands, anything the host
    /// queued before it has landed too.
    private func flush(
        _ bridge: FakeSyncBridge, _ recorder: EventRecorder, marker: WireSessionSummary
    ) async {
        await bridge.push(.sessionUpdated(marker))
        _ = await recorder.waitFor {
            if case .sessionUpdated(let value) = $0 { return value.sessionID == marker.sessionID }
            return false
        }
    }

    private static func isSessionList(_ event: SyncClient.Event) -> Bool {
        if case .sessionList = event { return true } else { return false }
    }
    private static func isDashboard(_ event: SyncClient.Event) -> Bool {
        if case .dashboard = event { return true } else { return false }
    }

    @Test func snapshotsWaitForTheBacklogThenSendOneCurrentCopy() async throws {
        let first = summary("s1")
        let second = summary("s2")
        let bridge = FakeSyncBridge(sessions: [first])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (client, server, recorder) = try await connect(host: host, deviceID: "iphone-slow")

        // The link falls behind. The viewer's own `listSessions` is still answered at once.
        server.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        await client.send(.listSessions)
        let answered = await recorder.waitFor(Self.isSessionList)
        guard case .sessionList(let current) = answered else { Issue.record("not a list"); return }
        #expect(current.map(\.sessionID.rawValue) == ["s1"])

        // A burst of the host's own wholesale snapshots (and a dashboard request) waits.
        await bridge.push(.sessionList([first]))
        await bridge.push(.sessionList([first]))
        await bridge.push(.dashboard(.empty))
        await client.send(.listDashboard)
        await bridge.setSessions([first, second])
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 3)
        await flush(bridge, recorder, marker: first)
        #expect(await recorder.hasBuffered(Self.isSessionList) == false)
        #expect(await recorder.hasBuffered(Self.isDashboard) == false)

        // It drains: exactly one list goes out, re-read from the bridge rather than the stale copy.
        server.setBacklog(0)
        let list = await recorder.waitFor(Self.isSessionList)
        guard case .sessionList(let summaries) = list else { Issue.record("not a list"); return }
        #expect(summaries.map(\.sessionID.rawValue) == ["s1", "s2"])
        _ = await recorder.waitFor(Self.isDashboard)
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 3)
        await flush(bridge, recorder, marker: second)
        #expect(await recorder.hasBuffered(Self.isSessionList) == false)
        #expect(await recorder.hasBuffered(Self.isDashboard) == false)
        #expect(await host.connectedDeviceIDs() == ["iphone-slow"])

        await client.disconnect()
        await host.stop()
    }

    @Test func connectionPastTheBacklogLimitIsClosed() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            outboundBacklogLimit: 4096, outboundBacklogStallWindow: .milliseconds(300))
        let (client, server, _) = try await connect(host: host, deviceID: "iphone-stalled")
        #expect(await host.connectedDeviceIDs() == ["iphone-stalled"])

        // Still pinging (so the liveness watch is satisfied), but its queue is over the limit
        // and nothing of it is written.
        server.setBacklog(4097)
        await client.send(.ping)
        let gone = await poll { await host.connectedDeviceIDs().isEmpty ? [true] : [] }
        #expect(gone.first == true)
        #expect(server.isClosed)

        await client.disconnect()
        await host.stop()
    }

    // MARK: - The chat list under a bulk backlog (2026-10-22)

    // MARK: - The cutoff is a last resort (2026-10-22)

    // MARK: - Bulk streams pause above high water (2026-10-22)

}
