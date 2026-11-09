import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// The always-on queue totals behind the process footprint line (WS7 of
/// docs/INCIDENT_2026-10-23_CANARY_JETSAM.md): read-only counters over the lane outboxes, the
/// connections' write backlogs and the transports' buffers, rolled into one snapshot.
@Suite struct HydrangeaNodeQueueDiagnosticsTests {
    private func outbox(
        _ lane: String, _ peer: String, frames: Int, bytes: Int, peak: Int? = nil
    ) -> HydrangeaLaneOutboxSnapshot {
        HydrangeaLaneOutboxSnapshot(
            lane: lane, peer: peer, pendingFrames: frames, pendingBytes: bytes,
            peakPendingFrames: frames, peakPendingBytes: peak ?? bytes)
    }

    @Test func theSnapshotSumsOutboxesAndBacklogsAndNamesTheLargest() {
        let outboxes = [
            outbox("session:AAAAAAAA", "follower-1", frames: 4, bytes: 4_000),
            outbox("session:BBBBBBBB", "follower-1", frames: 2, bytes: 9_000, peak: 20_000),
            outbox("root:CCCCCCCC", "follower-2", frames: 1, bytes: 500),
            outbox("lease:DDDDDDDD", "follower-3", frames: 0, bytes: 0, peak: 100),
        ]
        let connections = [
            ConnectionBacklogSnapshot(
                peer: "aa11 (lan)", backlogBytes: 3_000,
                bytesByKind: ["laneFrame": 2_500, "events": 500], transport: .lan),
            ConnectionBacklogSnapshot(
                peer: "bb22 (tailnet)", backlogBytes: 1_000, bytesByKind: ["laneFrame": 900],
                bulkPaused: true, transport: .tailnet),
            ConnectionBacklogSnapshot(peer: "cc33 (dial)", backlogBytes: nil),
            ConnectionBacklogSnapshot(peer: "dd44 (lan)", backlogBytes: 0, shed: true, transport: .lan),
        ]

        let snapshot = HydrangeaQueueDiagnostics.make(outboxes: outboxes, connections: connections)

        #expect(snapshot.laneOutboxCount == 4)
        #expect(snapshot.laneOutboxPendingFrames == 7)
        #expect(snapshot.laneOutboxPendingBytes == 13_500)
        #expect(snapshot.laneOutboxPeakBytes == 20_000)
        #expect(snapshot.connectionCount == 4)
        #expect(snapshot.connectionsReportingBacklog == 3)
        #expect(snapshot.connectionBacklogBytes == 4_000)
        #expect(snapshot.shedConnections == 1)
        #expect(snapshot.pausedConnections == 1)
        #expect(snapshot.totalQueuedBytes == 17_500)
        // Largest first; an empty outbox is not an entry.
        #expect(snapshot.topLanes.map(\.lane) == ["session:BBBBBBBB", "session:AAAAAAAA", "root:CCCCCCCC"])
        #expect(snapshot.topPeers.map(\.peer) == ["aa11 (lan)", "bb22 (tailnet)"])
        #expect(snapshot.topPeers.map(\.bytes) == [3_000, 1_000])
        #expect(snapshot.topPeers.map(\.transport) == ["lan", "tailnet"])
        #expect(snapshot.laneOutboxReservedBytes == 0)
        #expect(snapshot.laneOutboxesParked == 0)
        #expect(snapshot.bytesByKind == [
            .init(kind: "laneFrame", bytes: 3_400), .init(kind: "events", bytes: 500),
        ])
    }

    @Test func theTopListsKeepFiveEntries() {
        let outboxes = (1...9).map { outbox("session:\($0)", "peer", frames: 1, bytes: $0 * 100) }
        let connections = (1...9).map {
            ConnectionBacklogSnapshot(peer: "p\($0)", backlogBytes: $0 * 10)
        }
        let snapshot = HydrangeaQueueDiagnostics.make(outboxes: outboxes, connections: connections)
        #expect(snapshot.topLanes.map(\.pendingBytes) == [900, 800, 700, 600, 500])
        #expect(snapshot.topPeers.map(\.bytes) == [90, 80, 70, 60, 50])
        #expect(snapshot.laneOutboxCount == 9)
        #expect(snapshot.connectionBacklogBytes == 450)
    }

    @Test func relayChannelsShareOneRoomSocketBufferThatIsCountedOnce() {
        // Three relayed devices report the same room socket's 6,000 bytes; a client-leg relay
        // channel and a plain channel report their own.
        let connections = [
            ConnectionBacklogSnapshot(peer: "r1", diagnosticBufferedBytes: 6_000, transport: .relay),
            ConnectionBacklogSnapshot(peer: "r2", diagnosticBufferedBytes: 6_000, transport: .relay),
            ConnectionBacklogSnapshot(peer: "r3", diagnosticBufferedBytes: 6_000, transport: .relay),
            ConnectionBacklogSnapshot(peer: "own", diagnosticBufferedBytes: 250, transport: nil),
            ConnectionBacklogSnapshot(peer: "lan", backlogBytes: 40, transport: .lan),
        ]
        let snapshot = HydrangeaQueueDiagnostics.make(outboxes: [], connections: connections)
        #expect(snapshot.transportBufferedBytes == 6_250)
        #expect(snapshot.connectionBacklogBytes == 40)
        #expect(snapshot.totalQueuedBytes == 6_290)
        #expect(snapshot.connectionsReportingBacklog == 1)
        // A channel that reports only the diagnostic figure is charged it per peer.
        #expect(snapshot.topPeers.first(where: { $0.peer == "r1" })?.bytes == 6_000)
        #expect(snapshot.topPeers.first(where: { $0.peer == "own" })?.bytes == 250)
    }

    @Test func aRelayChannelThatReportsBothFiguresIsChargedItsOwnShareOnly() {
        // Relay-room channels report their own share as the backlog and the shared room
        // socket's total as the diagnostic figure; the peer is charged the share, and the
        // shared total still lands in the transport total once.
        let connections = [
            ConnectionBacklogSnapshot(
                peer: "r1", backlogBytes: 1_000, diagnosticBufferedBytes: 6_000, transport: .relay),
            ConnectionBacklogSnapshot(
                peer: "r2", backlogBytes: 2_000, diagnosticBufferedBytes: 6_000, transport: .relay),
        ]
        let snapshot = HydrangeaQueueDiagnostics.make(outboxes: [], connections: connections)
        #expect(snapshot.topPeers.first(where: { $0.peer == "r1" })?.bytes == 1_000)
        #expect(snapshot.topPeers.first(where: { $0.peer == "r2" })?.bytes == 2_000)
        #expect(snapshot.connectionBacklogBytes == 3_000)
        #expect(snapshot.transportBufferedBytes == 6_000)
        #expect(snapshot.totalQueuedBytes == 9_000)
    }

    @Test func theSummaryLineNamesTheTotalsAndTheTopEntries() {
        let snapshot = HydrangeaQueueDiagnostics.make(
            outboxes: [outbox("session:AAAAAAAA", "follower-1-device", frames: 4, bytes: 4_000)],
            connections: [
                ConnectionBacklogSnapshot(
                    peer: "aa11 (lan)", backlogBytes: 3_000, bytesByKind: ["laneFrame": 3_000],
                    transport: .lan)
            ])
        #expect(
            snapshot.summary
                == "outboxes=1 outboxFrames=4 outboxBytes=4000 outboxPeakBytes=4000 conns=1 "
                + "connBacklogBytes=3000 transportBufferedBytes=0 shed=0 paused=0 queuedBytes=7000 "
                + "topLanes=[session:AAAAAAAA>follower:4000B/4f] topPeers=[aa11 (lan):3000B] "
                + "kinds=[laneFrame=3000] outboxReservedBytes=0 outboxesParked=0")
    }

    @Test func anIdleNodeReportsEmptyTotals() async {
        let node = NodeTestRuntime().makeNode(enabled: [])
        var snapshot = await node.queueDiagnostics()
        // The closure-memo and strict-heads-memo stats are process-wide (the node always supplies
        // them), so they are non-nil here whatever ran earlier in this process.
        snapshot.closureMemo = nil
        snapshot.strictHeadsMemo = nil
        #expect(snapshot == HydrangeaQueueDiagnostics())
        #expect(snapshot.totalQueuedBytes == 0)
    }

    /// A sink that holds every frame while closed, like `ConnectionHandler`'s while its backlog
    /// is above high water.
    private actor GatedSink {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var passed = 0

        func pass(_ frame: LaneFrame) async -> Bool {
            if !open { await withCheckedContinuation { waiters.append($0) } }
            passed += 1
            return true
        }

        func setOpen() {
            open = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    @Test func aParkedFollowersOutboxCountsItsFramesAndBytesUntilTheSinkTakesThem() async throws {
        let mesh = try await LaneTestMesh.make()
        defer { mesh.cleanup() }
        let nativeURL = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        try Data(repeating: 9, count: 3_000).write(to: nativeURL)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: nativeURL, backendSessionID: "native-q", relativePath: "native-q.jsonl"),
            for: LaneTestMesh.session)

        let sink = GatedSink()
        await mesh.owner.serve(
            LaneFollowRequest(subject: LaneTestMesh.subject, role: .standby, ownerGeneration: 1),
            from: SyncLanePeer(deviceID: LaneTestMesh.standbyID, grantedScope: .control),
            sink: { frame in await sink.pass(frame) })

        let parked = await mesh.owner.outboxDiagnostics()
        let held = try #require(parked.first)
        #expect(parked.count == 1)
        #expect(held.pendingFrames > 0)
        #expect(held.pendingBytes > 0)
        #expect(held.sentBytes == 0)
        #expect(held.queuedBytes == held.pendingBytes)
        #expect(held.peakPendingBytes >= held.pendingBytes)
        #expect(held.peakPendingFrames >= held.pendingFrames)
        #expect(held.lane.hasPrefix("session:"))
        #expect(held.peer == String(LaneTestMesh.standbyID.prefix(16)))
        // Every admitted frame holds its bytes on the follower's budget until the sink takes it.
        #expect(held.reservedBytes > 0)

        await sink.setOpen()
        var drained = held
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(10))
            drained = try #require(await mesh.owner.outboxDiagnostics().first)
            if drained.pendingFrames == 0 { break }
        }
        #expect(drained.pendingFrames == 0)
        #expect(drained.pendingBytes == 0)
        #expect(drained.sentBytes == drained.queuedBytes)
        #expect(drained.reservedBytes == 0)
        #expect(drained.queuedBytes >= held.queuedBytes)
        // The high-water mark outlives the drain.
        #expect(drained.peakPendingBytes >= held.pendingBytes)
    }

    @Test func listenerFieldsAppearInTheSummaryOnlyWhenNonZero() {
        var snapshot = HydrangeaQueueDiagnostics()
        let healthy = snapshot.summary
        #expect(!healthy.contains("listener"))

        snapshot.listenerRestarts = 2
        #expect(snapshot.summary == healthy + " listenerRestarts=2 listenerDown=0")

        snapshot.listenerRestarts = 0
        snapshot.listenerDown = 1
        #expect(snapshot.summary == healthy + " listenerRestarts=0 listenerDown=1")

        // After a stalled-peer tail, never before it.
        snapshot.peerQueueAges = [
            .init(
                peer: "peer-a", oldestQueuedAgeMs: HydrangeaQueueDiagnostics.stalledAfterMs + 1,
                stalled: true)
        ]
        snapshot.stalledPeers = 1
        #expect(snapshot.summary.hasSuffix("] listenerRestarts=0 listenerDown=1"))
    }

    @Test func theSummaryNamesTheLanesThatKeepResettingOrReattachingAndOnlyThem() {
        let healthy = HydrangeaQueueDiagnostics.make(outboxes: [], connections: [])
        #expect(!healthy.summary.contains("laneResets"))

        let snapshot = HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [],
            laneResets: [
                HydrangeaLaneResetSnapshot(
                    lane: "session:CAAF084B", peer: "291d146de2c6b424", serving: true,
                    resetsSent: 41),
                HydrangeaLaneResetSnapshot(
                    lane: "root:39E59D6F", peer: "aabbccdd11223344", serving: false,
                    resetsRejected: 2, reattaches: 3, lastReattachReason: "stall"),
                HydrangeaLaneResetSnapshot(
                    lane: "session:0DF65D06", peer: "291d146de2c6b424", serving: false,
                    reattaches: 1, lastReattachReason: nil),
            ])
        // Most first; `>` serves a follower, `<` follows an owner.
        #expect(
            snapshot.summary.hasSuffix(
                " laneResets=[session:CAAF084B>291d146d sent=41,"
                    + "root:39E59D6F<aabbccdd rejected=2 reattach=3 last=stall,"
                    + "session:0DF65D06<291d146d rejected=0 reattach=1 last=none]"))
        // The suffix never moves the fields before it: it is the healthy line plus the tail.
        #expect(snapshot.summary.hasPrefix(healthy.summary + " laneResets=["))

        // Bounded like the other top lists.
        let many = (0..<15).map {
            HydrangeaLaneResetSnapshot(
                lane: "session:0000000\($0)", peer: "peer", serving: true, resetsSent: 2 + $0)
        }
        let capped = HydrangeaQueueDiagnostics.make(outboxes: [], connections: [], laneResets: many)
        #expect(capped.laneResets.count == HydrangeaQueueDiagnostics.laneResetsKept)
        #expect(capped.laneResets.first?.resetsSent == 16)

        // Launch-time refusals (nothing but `refused`) sort behind every lane that did something,
        // however much they weigh, so the cap never keeps them over a live lane (1037 K).
        let stale = (0..<12).map {
            HydrangeaLaneResetSnapshot(
                lane: "session:1111111\($0 % 10)", peer: "peer\($0)", serving: true, refused: 50,
                lastEnd: "refused:notDesignated:standby")
        }
        let live = HydrangeaLaneResetSnapshot(
            lane: "session:CAAF084B", peer: "peer", serving: true, resetsSent: 1)
        let ranked = HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [], laneResets: stale + [live])
        #expect(ranked.laneResets.count == HydrangeaQueueDiagnostics.laneResetsKept)
        #expect(ranked.laneResets.first?.lane == "session:CAAF084B")
    }

    /// The 1035 soak's CAAF084B lane lived two minutes and was gone, so no follower record was
    /// left to read: the counters of how it ended, was refused and attached outlive it, and a lane
    /// that only ends still ranks among the few the line keeps.
    @Test func theSummaryNamesHowALaneEndedWasRefusedAndLastAttached() {
        let snapshot = HydrangeaQueueDiagnostics.make(
            outboxes: [], connections: [],
            laneResets: [
                HydrangeaLaneResetSnapshot(
                    lane: "session:CAAF084B", peer: "291d146de2c6b424", serving: true,
                    resetsSent: 2, ended: 3, refused: 1, lastEnd: "sink-closed",
                    lastAttach: "reset:first-attach"),
                HydrangeaLaneResetSnapshot(
                    lane: "session:20BA640D", peer: "d16b532cbe988d32", serving: false,
                    ended: 4, lastEnd: "stop-sent:unwanted"),
            ])
        #expect(
            snapshot.summary.hasSuffix(
                " laneResets=[session:CAAF084B>291d146d sent=2 ended=3 refused=1 end=sink-closed "
                    + "attach=reset:first-attach,"
                    + "session:20BA640D<d16b532c rejected=0 reattach=0 last=none ended=4 refused=0 "
                    + "end=stop-sent:unwanted]"))
        // A lane that only ends ranks by what it cost, so five reset loops do not push it out.
        let ending = (0..<9).map {
            HydrangeaLaneResetSnapshot(
                lane: "root:0000000\($0)", peer: "peer", serving: false, reattaches: 2)
        } + [
            HydrangeaLaneResetSnapshot(
                lane: "session:CAAF084B", peer: "peer", serving: true, ended: 5, refused: 1)
        ]
        let capped = HydrangeaQueueDiagnostics.make(outboxes: [], connections: [], laneResets: ending)
        #expect(capped.laneResets.first?.lane == "session:CAAF084B")
        // Without ends or refusals the line is what it was.
        #expect(
            HydrangeaLaneResetSnapshot(lane: "session:A", peer: "peer", serving: true, resetsSent: 3)
                .summary == "session:A>peer sent=3")
    }
}
