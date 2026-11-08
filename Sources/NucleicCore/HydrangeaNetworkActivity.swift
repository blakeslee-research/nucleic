import Foundation
import Observation
import HydrangeaProtocol
import HydrangeaContinuity

public enum HydrangeaNetworkFlowKind: String, Codable, Sendable, CaseIterable, Comparable {
    case link, cast, presence, transfer, dispatch, projectKey, replication, rebuild
    case transcriptMirror, relayRoom, pairing, transportHealth, durability, garbageCollection, appMessage
    /// B9: session worktree mirrors (lane traffic of the `.mirror` role) between this Mac and
    /// the Mac whose live worktree it keeps, or the Mac keeping this one's.
    case worktreeMirror

    public var label: String {
        switch self {
        case .link: "Link"
        case .cast: "Cast"
        case .presence: "Presence"
        case .transfer: "Transfer"
        case .dispatch: "Dispatch"
        case .projectKey: "Project key"
        case .replication: "Replication"
        case .rebuild: "Rebuild"
        case .transcriptMirror: "Transcript mirror"
        case .relayRoom: "Relay room"
        case .pairing: "Pairing"
        case .transportHealth: "Transport"
        case .durability: "Durability"
        case .garbageCollection: "Garbage collection"
        case .appMessage: "App message"
        case .worktreeMirror: "Worktree mirror"
        }
    }

    public var systemImage: String {
        switch self {
        case .link: "link"
        case .cast: "dot.radiowaves.left.and.right"
        case .presence: "person.wave.2"
        case .transfer: "arrow.left.arrow.right"
        case .dispatch: "paperplane"
        case .projectKey: "key"
        case .replication: "arrow.triangle.2.circlepath"
        case .rebuild: "arrow.clockwise"
        case .transcriptMirror: "text.bubble"
        case .relayRoom: "antenna.radiowaves.left.and.right"
        case .pairing: "link.badge.plus"
        case .transportHealth: "network"
        case .durability: "shield.checkered"
        case .garbageCollection: "trash"
        case .appMessage: "envelope"
        case .worktreeMirror: "square.on.square"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public enum HydrangeaNetworkFlowDirection: String, Codable, Sendable, CaseIterable {
    case outbound, inbound, both
}

public enum HydrangeaNetworkFlowState: String, Codable, Sendable {
    case active, idle, failed
}

public struct HydrangeaNetworkFlowKey: Hashable, Codable, Sendable {
    public let peerID: String?
    public let transport: SyncTransportHint?
    public let kind: HydrangeaNetworkFlowKind
    public let direction: HydrangeaNetworkFlowDirection

    public init(peerID: String?, transport: SyncTransportHint?, kind: HydrangeaNetworkFlowKind,
                direction: HydrangeaNetworkFlowDirection) {
        self.peerID = peerID
        self.transport = transport
        self.kind = kind
        self.direction = direction
    }
}

public struct HydrangeaNetworkFlow: Identifiable, Sendable, Equatable {
    public var id: HydrangeaNetworkFlowKey { key }
    public let key: HydrangeaNetworkFlowKey
    public var peerLabel: String?
    public var firstAt: Date
    public var lastAt: Date
    public var eventCount: Int
    public var itemCount: Int
    public var bytes: Int64?
    public var state: HydrangeaNetworkFlowState
    public var lastDetail: String?
}

public struct HydrangeaNetworkActivityEvent: Identifiable, Sendable, Equatable {
    public var id: UInt64 { seq }
    public let seq: UInt64
    public let at: Date
    public let key: HydrangeaNetworkFlowKey
    public let peerLabel: String?
    public let summary: String
    public let level: MeshDiagnosticsEvent.Level
    public let items: Int
    public let bytes: Int64?
    /// Idle and failed events stay in the timeline but never animate an edge.
    public let state: HydrangeaNetworkFlowState
    /// Sanitized longer form of `summary`, when the source had one.
    public let detail: String?

    // Explicit so `state`/`detail` can default: callers built before they existed still compile.
    public init(seq: UInt64, at: Date, key: HydrangeaNetworkFlowKey, peerLabel: String?,
                summary: String, level: MeshDiagnosticsEvent.Level, items: Int, bytes: Int64?,
                state: HydrangeaNetworkFlowState = .active, detail: String? = nil) {
        self.seq = seq
        self.at = at
        self.key = key
        self.peerLabel = peerLabel
        self.summary = summary
        self.level = level
        self.items = items
        self.bytes = bytes
        self.state = state
        self.detail = detail
    }
}

public struct HydrangeaNetworkPeerLink: Identifiable, Sendable, Equatable {
    public var id: String { peerID }
    public let peerID: String
    public var label: String?
    public var transport: SyncTransportHint?
    public var inbound: Bool
    public var online: Bool
    public var since: Date
    public var lastSeen: Date
}

public struct HydrangeaNetworkEdgeActivity: Identifiable, Sendable, Equatable {
    public var id: String { "\(peerID)|\(direction.rawValue)" }
    public let peerID: String
    public let direction: HydrangeaNetworkFlowDirection
    public let intensity: Double
    public let dominantKind: HydrangeaNetworkFlowKind
    public let eventCount: Int
    public let lastAt: Date
}

public struct HydrangeaNetworkPeerObservation: Sendable, Equatable {
    public let deviceID: String
    public let label: String?
    public let connected: Bool
    public let transport: SyncTransportHint?

    public init(deviceID: String, label: String?, connected: Bool, transport: SyncTransportHint?) {
        self.deviceID = deviceID
        self.label = label
        self.connected = connected
        self.transport = transport
    }
}

/// App-owned, in-memory diagnostics. Callers supply events and may prune; no timers or durable
/// payloads belong here, and `note` self-bounds so an unpruned instance cannot grow without
/// limit. Summaries must contain structural metadata only.
@MainActor
@Observable
public final class HydrangeaNetworkActivity {
    public private(set) var flows: [HydrangeaNetworkFlowKey: HydrangeaNetworkFlow] = [:]
    public private(set) var timeline: [HydrangeaNetworkActivityEvent] = []
    public private(set) var peerLinks: [String: HydrangeaNetworkPeerLink] = [:]
    public private(set) var totalsByKind: [HydrangeaNetworkFlowKind: Int] = [:]
    public private(set) var totalBytesByKind: [HydrangeaNetworkFlowKind: Int64] = [:]
    public private(set) var lastEventAt: Date?
    public let liveWindow: TimeInterval

    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let retention: TimeInterval
    @ObservationIgnored private let timelineCapacity: Int
    @ObservationIgnored private var nextSeq: UInt64 = 1
    @ObservationIgnored private var notesSincePrune = 0
    // Same bounded events as the timeline, indexed by timestamp for live-window lookup.
    // Explicit timestamps may arrive out of order; the public timeline stays in seq order.
    @ObservationIgnored private var eventsByTime: [HydrangeaNetworkActivityEvent] = []

    public init(now: @escaping @Sendable () -> Date = { Date() }, liveWindow: TimeInterval = 30,
                retention: TimeInterval = 600, timelineCapacity: Int = 1000) {
        self.now = now
        self.liveWindow = max(0, liveWindow)
        self.retention = max(0, retention)
        self.timelineCapacity = max(0, timelineCapacity)
    }

    public func note(kind: HydrangeaNetworkFlowKind, peerID: String? = nil, peerLabel: String? = nil,
                     direction: HydrangeaNetworkFlowDirection, transport: SyncTransportHint? = nil,
                     items: Int = 1, bytes: Int64? = nil, summary: String,
                     level: MeshDiagnosticsEvent.Level = .info,
                     state: HydrangeaNetworkFlowState = .active, at: Date? = nil,
                     detail: String? = nil) {
        let at = at ?? now()
        let key = HydrangeaNetworkFlowKey(
            peerID: peerID, transport: transport ?? peerID.flatMap { peerLinks[$0]?.transport },
            kind: kind, direction: direction)
        var flow = flows[key] ?? HydrangeaNetworkFlow(
            key: key, peerLabel: peerLabel, firstAt: at, lastAt: at, eventCount: 0,
            itemCount: 0, bytes: nil, state: state, lastDetail: nil)
        flow.eventCount += 1
        flow.itemCount += items
        if let bytes { flow.bytes = (flow.bytes ?? 0) + bytes }
        flow.firstAt = min(flow.firstAt, at)
        // A late-arriving older event still counts, but must not regress what the flow shows now.
        if at >= flow.lastAt {
            flow.lastAt = at
            if let peerLabel { flow.peerLabel = peerLabel }
            flow.state = state
            flow.lastDetail = detail ?? summary
        }
        flows[key] = flow

        let event = HydrangeaNetworkActivityEvent(
            seq: nextSeq, at: at, key: key, peerLabel: peerLabel, summary: summary,
            level: level, items: items, bytes: bytes, state: state, detail: detail)
        nextSeq += 1
        timeline.append(event)
        let insertion = firstEvent(after: at)
        eventsByTime.insert(event, at: insertion)
        if timeline.count > timelineCapacity {
            timeline.removeFirst(timeline.count - timelineCapacity)
            let oldestSeq = timeline.first?.seq ?? nextSeq
            eventsByTime.removeAll { $0.seq < oldestSeq }
        }
        totalsByKind[kind, default: 0] += 1
        if let bytes { totalBytesByKind[kind, default: 0] += bytes }
        lastEventAt = max(lastEventAt ?? at, at)
        if let peerID, let seen = peerLinks[peerID]?.lastSeen { peerLinks[peerID]?.lastSeen = max(seen, at) }
        notesSincePrune += 1
        bound()
    }

    public func observePeers(old: [HydrangeaNetworkPeerObservation],
                             new: [HydrangeaNetworkPeerObservation], at: Date? = nil) {
        let at = at ?? now()
        let previous = Dictionary(old.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, rhs in rhs })
        let current = Dictionary(new.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, rhs in rhs })
        for id in Set(previous.keys).union(current.keys).sorted() {
            let before = previous[id]
            let after = current[id]
            let wasConnected = before?.connected == true
            let connected = after?.connected == true
            if connected, let after {
                // The peer already reached us inbound: the same link continues, now dialed.
                let upgrading = peerLinks[id].map { $0.inbound && $0.online } == true
                var link = peerLinks[id] ?? HydrangeaNetworkPeerLink(
                    peerID: id, label: after.label, transport: after.transport,
                    inbound: false, online: true, since: at, lastSeen: at)
                if !wasConnected && !upgrading { link.since = at }
                link.label = after.label
                link.transport = after.transport
                link.inbound = false
                link.online = true
                link.lastSeen = at
                peerLinks[id] = link
                if upgrading || !wasConnected || before?.transport != after.transport {
                    let transportLabel = after.transport?.label ?? "Unknown"
                    let summary = upgrading ? "Connected via \(transportLabel) (was inbound-only)"
                        : !wasConnected ? "Connected via \(transportLabel)" : "Switched to \(transportLabel)"
                    note(kind: .link, peerID: id, peerLabel: after.label, direction: .both,
                         transport: after.transport, summary: summary, at: at)
                }
            } else if wasConnected {
                var link = peerLinks[id] ?? HydrangeaNetworkPeerLink(
                    peerID: id, label: before?.label, transport: before?.transport,
                    inbound: false, online: false, since: at, lastSeen: at)
                if let after { link.label = after.label }
                link.online = false
                link.lastSeen = at
                peerLinks[id] = link
                note(kind: .link, peerID: id, peerLabel: link.label, direction: .both,
                     summary: "Disconnected", state: .idle, at: at)
            } else if let after, peerLinks[id] != nil {
                peerLinks[id]?.label = after.label
            }
        }
        bound()
    }

    public func observeInbound(deviceIDs: Set<String>, labels: [String: String], at: Date? = nil) {
        let at = at ?? now()
        let previous = Set(peerLinks.values.filter { $0.inbound && $0.online }.map(\.peerID))
        for id in deviceIDs.sorted() {
            // An online link (dialed or inbound) already accounts for this peer. An offline
            // dialed link is replaced: the peer is reachable again, inbound only.
            if var link = peerLinks[id], link.online {
                link.lastSeen = at
                if let label = labels[id] { link.label = label }
                peerLinks[id] = link
                continue
            }
            peerLinks[id] = HydrangeaNetworkPeerLink(
                peerID: id, label: labels[id], transport: nil, inbound: true,
                online: true, since: at, lastSeen: at)
            note(kind: .link, peerID: id, peerLabel: labels[id], direction: .inbound,
                 summary: "Inbound connection", at: at)
        }
        for id in previous.subtracting(deviceIDs).sorted() {
            peerLinks[id]?.online = false
            note(kind: .link, peerID: id, peerLabel: peerLinks[id]?.label, direction: .inbound,
                 summary: "Inbound connection closed", state: .idle, at: at)
        }
        bound()
    }

    public func liveFlows(at: Date? = nil) -> [HydrangeaNetworkFlow] {
        let at = at ?? now()
        return flows.values.filter { at.timeIntervalSince($0.lastAt) < liveWindow }.sorted(by: Self.flowOrder)
    }

    public func recentFlows(at: Date? = nil) -> [HydrangeaNetworkFlow] {
        prune(at: at)
        return flows.values.sorted(by: Self.flowOrder)
    }

    public func flows(forPeer peerID: String) -> [HydrangeaNetworkFlow] {
        flows.values.filter { $0.key.peerID == peerID }.sorted(by: Self.flowOrder)
    }

    public func edgeActivity(at: Date? = nil) -> [HydrangeaNetworkEdgeActivity] {
        // Read the observable timeline as well as its private index so callers tracking
        // this projection are invalidated when events arrive, expire, or are cleared.
        guard liveWindow > 0, !timeline.isEmpty else { return [] }
        let at = at ?? now()
        struct Edge: Hashable {
            let peerID: String
            let direction: HydrangeaNetworkFlowDirection
        }
        struct Count {
            var total = 0
            var kinds: [HydrangeaNetworkFlowKind: Int] = [:]
            var newest: [HydrangeaNetworkFlowKind: HydrangeaNetworkActivityEvent] = [:]
            var lastAt = Date.distantPast
        }
        var counts: [Edge: Count] = [:]
        let start = firstEvent(after: at.addingTimeInterval(-liveWindow))
        // Only active events move: idle/failed ones stay listed but carry no traffic.
        for event in eventsByTime[start...] where event.state == .active {
            guard let peerID = event.key.peerID else { continue }
            let directions: [HydrangeaNetworkFlowDirection] = event.key.direction == .both
                ? [.outbound, .inbound] : [event.key.direction]
            for direction in directions {
                let edge = Edge(peerID: peerID, direction: direction)
                counts[edge, default: Count()].total += 1
                counts[edge, default: Count()].kinds[event.key.kind, default: 0] += 1
                counts[edge, default: Count()].newest[event.key.kind] = event
                counts[edge, default: Count()].lastAt = event.at
            }
        }
        return counts.map { edge, count in
            let dominant = count.kinds.keys.max { lhs, rhs in
                if count.kinds[lhs] != count.kinds[rhs] { return count.kinds[lhs]! < count.kinds[rhs]! }
                let left = count.newest[lhs]!
                let right = count.newest[rhs]!
                return left.at != right.at ? left.at < right.at : left.seq < right.seq
            }!
            return HydrangeaNetworkEdgeActivity(
                peerID: edge.peerID, direction: edge.direction,
                intensity: min(1, max(0, 1 - at.timeIntervalSince(count.lastAt) / liveWindow)),
                dominantKind: dominant, eventCount: count.total, lastAt: count.lastAt)
        }.sorted {
            $0.peerID != $1.peerID ? $0.peerID < $1.peerID : $0.direction.rawValue < $1.direction.rawValue
        }
    }

    public func prune(at: Date? = nil) {
        let cutoff = (at ?? now()).addingTimeInterval(-retention)
        // Only write what actually expires, so a no-op prune doesn't invalidate observers.
        if flows.values.contains(where: { $0.lastAt < cutoff }) {
            flows = flows.filter { $0.value.lastAt >= cutoff }
        }
        if timeline.contains(where: { $0.at < cutoff }) { timeline.removeAll { $0.at < cutoff } }
        eventsByTime.removeAll { $0.at < cutoff }
        if peerLinks.values.contains(where: { !$0.online && $0.lastSeen < cutoff }) {
            peerLinks = peerLinks.filter { $0.value.online || $0.value.lastSeen >= cutoff }
        }
    }

    public func clear() {
        flows.removeAll()
        timeline.removeAll()
        eventsByTime.removeAll()
        peerLinks = peerLinks.filter { $0.value.online }
    }

    /// Plain-text rows for the detailed diagnostics export: the newest `limit` timeline events,
    /// then the live peer links. Structural metadata only, like everything stored here.
    func reportLines(limit: Int = 200) -> [String] {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        func peer(_ id: String?, _ label: String?) -> String {
            guard let id else { return "—" }
            return label.map { "\($0) [\(id.prefix(12))]" } ?? String(id.prefix(12))
        }
        var out: [String] = []
        let rows = timeline.suffix(max(0, limit))
        out.append("Timeline (newest \(rows.count) of \(timeline.count), oldest first):")
        if rows.isEmpty { out.append("(no events recorded)") }
        for event in rows {
            let volume = event.bytes.map { "[\(event.items)/\($0) B]" } ?? "[\(event.items)]"
            out.append("\(clock.string(from: event.at)) \(event.key.kind.rawValue) "
                + "\(event.key.direction.rawValue) \(peer(event.key.peerID, event.peerLabel)) "
                + "\(event.summary) \(volume)")
        }
        let live = peerLinks.values.filter(\.online).sorted { $0.peerID < $1.peerID }
        out.append("Live peer links:")
        if live.isEmpty { out.append("(none)") }
        for link in live {
            out.append("\(peer(link.peerID, link.label)) \(link.inbound ? "inbound" : "dialed") "
                + "via \(link.transport?.label ?? "unknown") since \(clock.string(from: link.since))")
        }
        return out
    }

    static let pruneInterval = 64
    static let flowCapacity = 512
    static let offlineLinkCapacity = 256

    /// Keeps the structure bounded even when no caller ever prunes: a periodic retention pass,
    /// then hard caps that evict the stalest flows and offline links.
    private func bound() {
        guard notesSincePrune >= Self.pruneInterval || flows.count > Self.flowCapacity
            || peerLinks.count > Self.offlineLinkCapacity else { return }
        notesSincePrune = 0
        prune(at: now())
        // Steady state overflows by one, so evict by linear minimum rather than sorting.
        while flows.count > Self.flowCapacity,
              let oldest = flows.values.min(by: { $0.lastAt < $1.lastAt }) {
            flows.removeValue(forKey: oldest.key)
        }
        var offline = peerLinks.values.filter { !$0.online }
        while offline.count > Self.offlineLinkCapacity,
              let index = offline.indices.min(by: { offline[$0].lastSeen < offline[$1].lastSeen }) {
            peerLinks.removeValue(forKey: offline.remove(at: index).peerID)
        }
    }

    private func firstEvent(after date: Date) -> Int {
        var low = 0
        var high = eventsByTime.count
        while low < high {
            let mid = low + (high - low) / 2
            if eventsByTime[mid].at <= date { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func flowOrder(_ lhs: HydrangeaNetworkFlow, _ rhs: HydrangeaNetworkFlow) -> Bool {
        if lhs.lastAt != rhs.lastAt { return lhs.lastAt > rhs.lastAt }
        if lhs.key.kind != rhs.key.kind { return lhs.key.kind < rhs.key.kind }
        if lhs.key.peerID != rhs.key.peerID { return (lhs.key.peerID ?? "") < (rhs.key.peerID ?? "") }
        if lhs.key.direction != rhs.key.direction { return lhs.key.direction.rawValue < rhs.key.direction.rawValue }
        return (lhs.key.transport?.rawValue ?? "") < (rhs.key.transport?.rawValue ?? "")
    }
}
