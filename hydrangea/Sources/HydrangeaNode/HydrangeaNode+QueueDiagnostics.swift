import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

// Always-on, read-only totals of everything this node queues for a peer, for the process
// footprint line (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, WS7). Nothing here paces, gates or
// sheds: it only reads counters the lanes, the connections and the relay socket keep.

/// One lane outbox (one follower of one lane): what waits for its sink, and its high-water marks.
public struct HydrangeaLaneOutboxSnapshot: Sendable, Equatable {
    /// `session:<8 hex>`, `root:<8 hex>` or `lease:<8 hex>`.
    public var lane: String
    /// The follower's device ID, shortened to 16 characters.
    public var peer: String
    public var pendingFrames: Int
    /// Sealed payload bytes (`sealedOps` + `traceTail`) queued and not yet handed to the sink.
    /// A frame of transcript events counts as a frame but adds no bytes.
    public var pendingBytes: Int
    public var queuedBytes: Int
    public var sentBytes: Int
    public var peakPendingFrames: Int
    public var peakPendingBytes: Int
    /// Bytes reserved on the follower's outbound budget for this outbox's frames (memory brief
    /// F): the frames waiting, the one in the sink, and an unspent budget grant.
    public var reservedBytes: Int
    /// The follower has frames left to produce that admission refused: its window was full or
    /// its budget spent. It is caught up once either frees.
    public var parked: Bool
    /// Productions for this follower that admission refused, since the outbox opened.
    public var admissionsRefused: Int
    /// How long the frame in the sink has been there: the oldest this outbox holds, since the
    /// rest queued behind it. Nil while the sink holds nothing.
    public var oldestQueuedAgeMs: Int?

    public init(
        lane: String, peer: String, pendingFrames: Int, pendingBytes: Int, queuedBytes: Int = 0,
        sentBytes: Int = 0, peakPendingFrames: Int = 0, peakPendingBytes: Int = 0,
        reservedBytes: Int = 0, parked: Bool = false, admissionsRefused: Int = 0,
        oldestQueuedAgeMs: Int? = nil
    ) {
        self.lane = lane
        self.peer = peer
        self.pendingFrames = pendingFrames
        self.pendingBytes = pendingBytes
        self.queuedBytes = queuedBytes
        self.sentBytes = sentBytes
        self.peakPendingFrames = peakPendingFrames
        self.peakPendingBytes = peakPendingBytes
        self.reservedBytes = reservedBytes
        self.parked = parked
        self.admissionsRefused = admissionsRefused
        self.oldestQueuedAgeMs = oldestQueuedAgeMs
    }
}

/// One lane's reset and re-attach counters, serving side (`serving`: resets begun for one
/// follower, `>`) or following side (re-attaches of a lane this host follows from `peer`, the
/// resets its replica rejected, the last re-attach reason, `<`). A number that climbs between
/// footprint lines on an idle host is a reset loop.
public struct HydrangeaLaneResetSnapshot: Sendable, Equatable {
    public var lane: String
    public var peer: String
    public var serving: Bool
    public var resetsSent: Int
    public var resetsRejected: Int
    public var reattaches: Int
    public var lastReattachReason: String?
    /// Times the stream ended for this follower (serving: the owner ended it, the follower
    /// stopped, its sink closed; following: the owner ended it or this host stopped following) and
    /// times it was refused at the start, with the last cause and (serving) the last attach's
    /// outcome (`resume`, `reset:<reason>`). Kept past the lane's teardown.
    public var ended: Int
    public var refused: Int
    public var lastEnd: String?
    public var lastAttach: String?

    public init(
        lane: String, peer: String, serving: Bool, resetsSent: Int = 0, resetsRejected: Int = 0,
        reattaches: Int = 0, lastReattachReason: String? = nil, ended: Int = 0, refused: Int = 0,
        lastEnd: String? = nil, lastAttach: String? = nil
    ) {
        self.lane = lane
        self.peer = peer
        self.serving = serving
        self.resetsSent = resetsSent
        self.resetsRejected = resetsRejected
        self.reattaches = reattaches
        self.lastReattachReason = lastReattachReason
        self.ended = ended
        self.refused = refused
        self.lastEnd = lastEnd
        self.lastAttach = lastAttach
    }

    /// How much this lane has cost, for ranking the lines (the most first).
    var weight: Int { resetsSent + reattaches + resetsRejected + ended + refused }

    /// Nothing was sent, rejected, re-attached or ended: the lane only ever refused (a launch-time
    /// `end=refused:notDesignated:standby`, say).
    var refusalOnly: Bool {
        refused > 0 && resetsSent == 0 && resetsRejected == 0 && reattaches == 0 && ended == 0
    }

    /// `session:CAAF084B>291d146d sent=N` (serving) or
    /// `session:CAAF084B<291d146d rejected=N reattach=N last=stall` (following), then, once the
    /// stream ended or was refused, ` ended=N refused=N end=<cause> attach=<outcome>`.
    var summary: String {
        var line = serving
            ? "\(lane)>\(peer.prefix(8)) sent=\(resetsSent)"
            : "\(lane)<\(peer.prefix(8)) rejected=\(resetsRejected) reattach=\(reattaches) "
                + "last=\(lastReattachReason ?? "none")"
        if ended + refused > 0 {
            line += " ended=\(ended) refused=\(refused) end=\(lastEnd ?? "none")"
            if let lastAttach { line += " attach=\(lastAttach)" }
        }
        return line
    }
}

/// One snapshot of the node's outbound queues. Build it with ``HydrangeaNode/queueDiagnostics()``,
/// or with ``make(outboxes:connections:topCount:)`` from fakes.
public struct HydrangeaQueueDiagnostics: Sendable, Equatable {
    /// How many entries the `top…` lists keep.
    public static let defaultTopCount = 5
    /// How many `laneResets` entries ``make(outboxes:connections:topCount:listener:closureMemo:strictHeadsMemo:laneResets:)``
    /// keeps; the footprint line shows fewer, picked by recency (1037 K).
    public static let laneResetsKept = 12

    public var laneOutboxCount = 0
    public var laneOutboxPendingFrames = 0
    public var laneOutboxPendingBytes = 0
    /// The largest `peakPendingBytes` any open outbox has reached (not a sum).
    public var laneOutboxPeakBytes = 0
    public var connectionCount = 0
    /// Connections whose channel reports a write backlog (the others have no back-pressure).
    public var connectionsReportingBacklog = 0
    /// Σ transport-reported unwritten bytes across connections.
    public var connectionBacklogBytes = 0
    /// Relay-room channels all report the one shared room socket's buffer, so this is the largest
    /// such figure rather than a sum; channels with their own socket add to it.
    public var transportBufferedBytes = 0
    public var shedConnections = 0
    public var pausedConnections = 0
    /// Bytes sent per message kind, summed across the connections' tallies, largest first.
    public var bytesByKind: [KindBytes] = []
    public var topLanes: [HydrangeaLaneOutboxSnapshot] = []
    public var topPeers: [PeerBytes] = []
    /// Σ bytes the lane outboxes hold reserved on the outbound budget, and the outboxes whose
    /// follower is parked on a refused admission (memory brief F).
    public var laneOutboxReservedBytes = 0
    public var laneOutboxesParked = 0
    /// Per peer device (its 16-character ID), the age of the oldest frame queued for it across
    /// its connections' backlogs and its lane outboxes' sinks, oldest first; only peers with
    /// something queued. `stalled` once that age passes `stalledAfterMs`.
    public var peerQueueAges: [PeerQueueAge] = []
    public var stalledPeers = 0
    /// Successful listener rebinds since the host was created, and the listeners down right now
    /// (supervised ones waiting out a backoff, plus a dead accept stream). Both are `0` on a
    /// healthy node, and the summary leaves them out then.
    public var listenerRestarts = 0
    public var listenerDown = 0
    /// The validated-closure memo's counters (`HydrangeaValidatedClosureMemo.processStats`), when
    /// the caller supplied them. Only the node does; the line leaves them out otherwise.
    public var closureMemo: HydrangeaValidatedClosureMemo.Stats?
    /// The strict-heads memo's miss reasons (`HydrangeaStrictHeadsMemoStats.processStats`), when the
    /// caller supplied them; the summary adds `strictHeadsMemoMissBy=[…]` only once one is non-zero.
    public var strictHeadsMemo: HydrangeaStrictHeadsMemoStats?
    /// The lanes whose resets or re-attaches repeat, most first (`HydrangeaLaneResetSnapshot`):
    /// at most `laneResetsKept`. Empty on a healthy node, and the summary leaves it out then.
    public var laneResets: [HydrangeaLaneResetSnapshot] = []

    /// The no-progress deadline (`SyncHost.defaultBulkNoProgressDeadline`, 120 s): a queue that old
    /// has stopped moving, and a stuck connection is closed about then.
    public static let stalledAfterMs =
        Int(SyncHost.defaultBulkNoProgressDeadline.components.seconds) * 1000

    public struct PeerQueueAge: Sendable, Equatable {
        public var peer: String
        public var oldestQueuedAgeMs: Int
        public var stalled: Bool
        public init(peer: String, oldestQueuedAgeMs: Int, stalled: Bool) {
            self.peer = peer
            self.oldestQueuedAgeMs = oldestQueuedAgeMs
            self.stalled = stalled
        }
    }

    public struct KindBytes: Sendable, Equatable {
        public var kind: String
        public var bytes: Int
        public init(kind: String, bytes: Int) {
            self.kind = kind
            self.bytes = bytes
        }
    }

    public struct PeerBytes: Sendable, Equatable {
        public var peer: String
        public var bytes: Int
        public var transport: String?
        public init(peer: String, bytes: Int, transport: String? = nil) {
            self.peer = peer
            self.bytes = bytes
            self.transport = transport
        }
    }

    public init() {}

    /// Every queued byte the node accounts for: lane outboxes, connection backlogs and the
    /// transports' own buffers.
    public var totalQueuedBytes: Int {
        laneOutboxPendingBytes + connectionBacklogBytes + transportBufferedBytes
    }

    public static func make(
        outboxes: [HydrangeaLaneOutboxSnapshot], connections: [ConnectionBacklogSnapshot],
        topCount: Int = defaultTopCount, listener: SyncListenerSupervisionSnapshot? = nil,
        closureMemo: HydrangeaValidatedClosureMemo.Stats? = nil,
        strictHeadsMemo: HydrangeaStrictHeadsMemoStats? = nil,
        laneResets: [HydrangeaLaneResetSnapshot] = []
    ) -> HydrangeaQueueDiagnostics {
        var result = HydrangeaQueueDiagnostics()
        result.closureMemo = closureMemo
        result.strictHeadsMemo = strictHeadsMemo
        // Ties break by name so the line is stable between samples. A lane with anything but
        // refusals comes before one that only ever refused: those stick from launch with the
        // largest cumulative weight and used to push the live lane out of the cap (1037 K). A
        // snapshot has no timestamps, so this stays a cost ranking; the footprint reporter
        // re-ranks what it gets here by when each entry last changed. The cap is wider than the
        // other lists so the live lane is among the entries it sees.
        result.laneResets = Array(
            laneResets.sorted {
                ($0.refusalOnly ? 0 : 1, $0.weight, $1.lane, $1.peer)
                    > ($1.refusalOnly ? 0 : 1, $1.weight, $0.lane, $0.peer)
            }.prefix(laneResetsKept))
        if let listener {
            result.listenerRestarts = listener.restarts
            result.listenerDown = listener.recovering + (listener.acceptStreamDead ? 1 : 0)
        }
        result.laneOutboxCount = outboxes.count
        for outbox in outboxes {
            result.laneOutboxPendingFrames += outbox.pendingFrames
            result.laneOutboxPendingBytes += outbox.pendingBytes
            result.laneOutboxPeakBytes = max(result.laneOutboxPeakBytes, outbox.peakPendingBytes)
            result.laneOutboxReservedBytes += outbox.reservedBytes
            if outbox.parked { result.laneOutboxesParked += 1 }
        }
        // Ties break by name so the line is stable between samples.
        result.topLanes = Array(
            outboxes.filter { $0.pendingBytes > 0 || $0.pendingFrames > 0 }
                .sorted { ($0.pendingBytes, $0.pendingFrames, $1.lane, $1.peer)
                    > ($1.pendingBytes, $1.pendingFrames, $0.lane, $0.peer) }
                .prefix(topCount))

        result.connectionCount = connections.count
        var kinds: [String: Int] = [:]
        var peers: [PeerBytes] = []
        var sharedRelayBuffered = 0
        for connection in connections {
            var own = 0
            if let backlog = connection.backlogBytes {
                result.connectionsReportingBacklog += 1
                result.connectionBacklogBytes += backlog
                own += backlog
            }
            if let buffered = connection.diagnosticBufferedBytes {
                if connection.transport == .relay {
                    sharedRelayBuffered = max(sharedRelayBuffered, buffered)
                } else {
                    result.transportBufferedBytes += buffered
                }
                // A channel that reports its own backlog (a relay room's per-peer share) is
                // charged that; the diagnostic figure is the shared socket total, which only
                // stands in for it when the channel cannot tell.
                if connection.backlogBytes == nil { own += buffered }
            }
            if connection.shed { result.shedConnections += 1 }
            if connection.bulkPaused { result.pausedConnections += 1 }
            for (kind, bytes) in connection.bytesByKind { kinds[kind, default: 0] += bytes }
            if own > 0 {
                peers.append(PeerBytes(
                    peer: connection.peer, bytes: own, transport: connection.transport?.rawValue))
            }
        }
        result.transportBufferedBytes += sharedRelayBuffered
        result.bytesByKind = kinds.map { KindBytes(kind: $0.key, bytes: $0.value) }
            .sorted { ($0.bytes, $1.kind) > ($1.bytes, $0.kind) }
        result.topPeers = Array(
            peers.sorted { ($0.bytes, $1.peer) > ($1.bytes, $0.peer) }.prefix(topCount))

        var ages: [String: Int] = [:]
        for outbox in outboxes {
            guard let age = outbox.oldestQueuedAgeMs else { continue }
            ages[outbox.peer] = max(ages[outbox.peer] ?? 0, age)
        }
        for connection in connections {
            guard let age = connection.oldestQueuedAgeMs else { continue }
            let peer = connection.device.isEmpty ? connection.peer : connection.device
            ages[peer] = max(ages[peer] ?? 0, age)
        }
        result.peerQueueAges = ages.map {
            PeerQueueAge(peer: $0.key, oldestQueuedAgeMs: $0.value, stalled: $0.value > stalledAfterMs)
        }.sorted { ($0.oldestQueuedAgeMs, $1.peer) > ($1.oldestQueuedAgeMs, $0.peer) }
        result.stalledPeers = result.peerQueueAges.filter(\.stalled).count
        return result
    }

    /// `key=value` fields for the footprint line, all counts in bytes or items. The top lists
    /// follow as `topLanes=[…]`, `topPeers=[…]` and `kinds=[…]`, each `none` when empty. With a
    /// stalled peer, `stalledPeers=N stalled=[peer:AGEms,…]` closes the line; a healthy line
    /// leaves both out. ` listenerRestarts=N listenerDown=M` follows only once either is non-zero.
    public var summary: String {
        var line = baseSummary
        let stalled = peerQueueAges.filter(\.stalled)
        if !stalled.isEmpty {
            let list = stalled.prefix(HydrangeaQueueDiagnostics.defaultTopCount)
                .map { "\($0.peer):\($0.oldestQueuedAgeMs)ms" }.joined(separator: ",")
            line += " stalledPeers=\(stalledPeers) stalled=[\(list)]"
        }
        if listenerRestarts != 0 || listenerDown != 0 {
            line += " listenerRestarts=\(listenerRestarts) listenerDown=\(listenerDown)"
        }
        // Like the stalled peers, only when there is something to read: an idle lane that keeps
        // resetting or re-attaching (`laneResets=[session:CAAF084B>291d146d sent=40,...]`).
        if !laneResets.isEmpty {
            line += " laneResets=[\(laneResets.map(\.summary).joined(separator: ","))]"
        }
        if let closureMemo { line += " \(closureMemo.summary)" }
        if let missBy = strictHeadsMemo?.summary { line += " \(missBy)" }
        return line
    }

    private var baseSummary: String {
        let lanes = topLanes.isEmpty ? "none" : topLanes.map {
            "\($0.lane)>\($0.peer.prefix(8)):\($0.pendingBytes)B/\($0.pendingFrames)f"
        }.joined(separator: ",")
        let peers = topPeers.isEmpty ? "none" : topPeers.map {
            "\($0.peer):\($0.bytes)B"
        }.joined(separator: ",")
        let kinds = bytesByKind.isEmpty ? "none" : bytesByKind.prefix(HydrangeaQueueDiagnostics.defaultTopCount)
            .map { "\($0.kind)=\($0.bytes)" }.joined(separator: ",")
        return "outboxes=\(laneOutboxCount) outboxFrames=\(laneOutboxPendingFrames) "
            + "outboxBytes=\(laneOutboxPendingBytes) outboxPeakBytes=\(laneOutboxPeakBytes) "
            + "conns=\(connectionCount) connBacklogBytes=\(connectionBacklogBytes) "
            + "transportBufferedBytes=\(transportBufferedBytes) shed=\(shedConnections) "
            + "paused=\(pausedConnections) queuedBytes=\(totalQueuedBytes) "
            + "topLanes=[\(lanes)] topPeers=[\(peers)] kinds=[\(kinds)] "
            + "outboxReservedBytes=\(laneOutboxReservedBytes) outboxesParked=\(laneOutboxesParked)"
    }
}

extension HydrangeaNode {
    /// The node's outbound queues right now: lane outboxes, connection backlogs and the
    /// transports' buffers. Empty before the lanes and the server have started.
    public func queueDiagnostics() async -> HydrangeaQueueDiagnostics {
        let outboxes = await laneService?.outboxDiagnostics() ?? []
        let laneResets = await laneService?.laneResetDiagnostics() ?? []
        let connections = await committedServer?.host.connectionBacklogDiagnostics() ?? []
        let listener = await committedServer?.host.listenerSupervisionDiagnostics()
        return HydrangeaQueueDiagnostics.make(
            outboxes: outboxes, connections: connections, listener: listener,
            closureMemo: HydrangeaValidatedClosureMemo.processStats,
            strictHeadsMemo: HydrangeaStrictHeadsMemoStats.processStats, laneResets: laneResets)
    }
}
