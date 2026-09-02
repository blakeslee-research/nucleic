import Foundation
import HydrangeaProtocol

/// The topology fields MeshGraph needs from one dialed peer. The app maps its live
/// `PeerClient.PeerPresence` into this protocol-only value at the AppStore boundary.
public struct MeshGraphPeer: Codable, Sendable, Equatable {
    public let deviceID: String
    public let label: String
    public let kind: PeerKind
    public let connected: Bool
    public let transport: SyncTransportHint?
    public let remotePeers: [PeerSummary]
    public let canReceiveSessionTransfer: Bool
    public let lastError: String?

    public init(
        deviceID: String,
        label: String,
        kind: PeerKind = .mac,
        connected: Bool = false,
        transport: SyncTransportHint? = nil,
        remotePeers: [PeerSummary] = [],
        canReceiveSessionTransfer: Bool = false,
        lastError: String? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.transport = transport
        self.remotePeers = remotePeers
        self.canReceiveSessionTransfer = canReceiveSessionTransfer
        self.lastError = lastError
    }
}

/// The topology fields MeshGraph needs from one paired-device pin. Static keys, scopes and relay
/// credentials deliberately stop at the app adapter and never enter a viewer DTO.
public struct MeshGraphDevice: Codable, Sendable, Equatable {
    public let deviceID: String
    public let label: String
    public let kind: PeerKind
    public let lastSeenAt: Date?

    public init(
        deviceID: String,
        label: String,
        kind: PeerKind,
        lastSeenAt: Date? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.lastSeenAt = lastSeenAt
    }
}

/// The mesh's **topology**, derived once from the same four sources the Hydrangea Mesh Viewer's
/// host list reads (dialed peers, mirrored presence cards, paired devices, live inbound
/// connections) plus a fifth the list can't use: each connected peer's *own* peer list
/// (`PeerPresence.remotePeers`), which is the only way this Mac learns about links it isn't an
/// endpoint of — and about hosts it has never been paired with.
///
/// Pure value type, built by a pure function, so the graph view renders a snapshot and the
/// topology rules (who is a node, who is collapsed away, which links exist) are unit-testable
/// without a window. Structural metadata only — host names, kinds, counts, transports — never
/// prompt or draft content (OBSERVABILITY §A.1).
public struct MeshGraph: Codable, Sendable, Equatable {
    /// One host in the mesh: this Mac, a peer Mac, a cloud runner, or a paired phone/iPad.
    public struct Node: Identifiable, Codable, Sendable, Equatable {
        public let id: String
        /// Display name, already resolved through the peer label / presence card / id-prefix
        /// fallback chain. The "(this Mac)" suffix is the view's business, not the model's.
        public let label: String
        public let kind: PeerKind
        public let isSelf: Bool
        /// Reachable right now: this Mac, a live outbound dial, or a live inbound connection.
        public let online: Bool
        /// Online only through a connection the *peer* opened to us (how phones always connect).
        public let inbound: Bool
        /// Only ever seen in another host's peer list — this Mac has no pin and no card for it.
        /// Present in the graph (it's a real mesh member) but not in the viewer's host list.
        public let isIndirect: Bool
        /// Which path the live outbound dial went over; nil when disconnected or inbound-only.
        public let transport: SyncTransportHint?
        /// Whether a `runner.presence` card was folded for this host — without one it can't be a
        /// Hydrangea dispatch candidate at all, whatever else it advertises.
        public let hasPresenceCard: Bool
        public let acceptsMeshDispatch: Bool
        public let canCreateProjects: Bool
        public let canReceiveSessionTransfer: Bool
        public let activeSessionCount: Int
        public let maxConcurrent: Int?
        /// Running/capacity as the dispatch scorer ranks it; nil without a presence card.
        public let loadRatio: Double?
        public let projectCount: Int
        public let presenceUpdatedAt: Date?
        public let lastError: String?

        public init(
            id: String, label: String, kind: PeerKind, isSelf: Bool, online: Bool,
            inbound: Bool, isIndirect: Bool = false, transport: SyncTransportHint? = nil,
            hasPresenceCard: Bool = false, acceptsMeshDispatch: Bool = false,
            canCreateProjects: Bool = false, canReceiveSessionTransfer: Bool = false,
            activeSessionCount: Int = 0, maxConcurrent: Int? = nil, loadRatio: Double? = nil,
            projectCount: Int = 0, presenceUpdatedAt: Date? = nil, lastError: String? = nil
        ) {
            self.id = id
            self.label = label
            self.kind = kind
            self.isSelf = isSelf
            self.online = online
            self.inbound = inbound
            self.isIndirect = isIndirect
            self.transport = transport
            self.hasPresenceCard = hasPresenceCard
            self.acceptsMeshDispatch = acceptsMeshDispatch
            self.canCreateProjects = canCreateProjects
            self.canReceiveSessionTransfer = canReceiveSessionTransfer
            self.activeSessionCount = activeSessionCount
            self.maxConcurrent = maxConcurrent
            self.loadRatio = loadRatio
            self.projectCount = projectCount
            self.presenceUpdatedAt = presenceUpdatedAt
            self.lastError = lastError
        }
    }

    /// One link between two hosts. Undirected for display purposes — `from` is simply the end
    /// that knows about the link (this Mac for a dial, the reporting peer for a hearsay link).
    public struct Edge: Identifiable, Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            /// An outbound dial this Mac owns — the only edges whose transport we know first-hand.
            case dialed
            /// A connection the other end opened into this Mac (every phone, and a peer Mac that
            /// dialed us before we dialed it).
            case inbound
            /// Hearsay: a link between two *other* hosts, learned from a connected peer's roster.
            case reported
        }

        public let from: String
        public let to: String
        public let kind: Kind
        /// Whether the link is up right now. A down `dialed` edge is a peer we know how to reach
        /// but currently can't — worth drawing, faintly, because that's the common failure.
        public let online: Bool
        public let transport: SyncTransportHint?
        /// Who told us about a `.reported` edge, or the dial error on a down `.dialed` one.
        public let detail: String?

        public var id: String { "\(kind.rawValue)|\(from)|\(to)" }

        public init(
            from: String, to: String, kind: Kind, online: Bool,
            transport: SyncTransportHint? = nil, detail: String? = nil
        ) {
            self.from = from
            self.to = to
            self.kind = kind
            self.online = online
            self.transport = transport
            self.detail = detail
        }

        /// Endpoint pair without direction, for de-duplicating a link both ends report.
        var unorderedKey: String { from < to ? "\(from)|\(to)" : "\(to)|\(from)" }
    }

    public var nodes: [Node]
    public var edges: [Edge]

    public init(nodes: [Node] = [], edges: [Edge] = []) {
        self.nodes = nodes
        self.edges = edges
    }

    public func node(_ id: String) -> Node? { nodes.first { $0.id == id } }

    /// Every link the given host is an endpoint of.
    public func edges(touching id: String) -> [Edge] {
        edges.filter { $0.from == id || $0.to == id }
    }

    // MARK: - Building

    /// Fold the four local sources (plus peer hearsay) into nodes and links.
    ///
    /// `hostLabel` is the store's `meshHostLabel` — the peer-label → presence-name → id-prefix
    /// chain — passed in so this stays a pure function.
    public static func build(
        selfID: String?,
        selfName: String,
        peers: [MeshGraphPeer],
        presenceByHost: [String: RunnerPresence],
        devices: [MeshGraphDevice],
        inbound: Set<String>,
        hostLabel: (String) -> String
    ) -> MeshGraph {
        let peerByID = Dictionary(peers.map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })
        let deviceByID = Dictionary(
            devices.map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })

        // Node order mirrors the host list: self, dialed peers, presence-only hosts, remaining
        // paired devices (iPhones/iPads have no peer entry and cast no card — this is the only
        // way they appear), then hosts only a peer knows about.
        var ids: [String] = []
        var seen: Set<String> = []
        if let selfID, seen.insert(selfID).inserted { ids.append(selfID) }
        for peer in peers where seen.insert(peer.deviceID).inserted { ids.append(peer.deviceID) }
        for hostID in presenceByHost.keys.sorted() where seen.insert(hostID).inserted {
            ids.append(hostID)
        }
        for device in devices where seen.insert(device.deviceID).inserted {
            ids.append(device.deviceID)
        }
        let directIDs = seen
        // Hearsay hosts, in a stable order (peer order, then the peer's own roster order).
        var summaryByID: [String: PeerSummary] = [:]
        for peer in peers where peer.connected {
            for summary in peer.remotePeers {
                summaryByID[summary.deviceID] = summaryByID[summary.deviceID] ?? summary
                if seen.insert(summary.deviceID).inserted { ids.append(summary.deviceID) }
            }
        }

        var drafts: [Draft] = ids.map { id in
            let peer = peerByID[id]
            let presence = presenceByHost[id]
            let device = deviceByID[id]
            let summary = summaryByID[id]
            let isSelf = id == selfID
            let isIndirect = !directIDs.contains(id)
            let isInbound = inbound.contains(id)
            let online = isSelf || peer?.connected == true || isInbound
                || (isIndirect && summary?.online == true)
            let label: String = {
                if isSelf { return selfName }
                let resolved = hostLabel(id)
                // A phone has no peer label and casts no card, so `meshHostLabel` bottoms out at
                // the id prefix — its paired-device (or roster) record is the only name we have.
                guard resolved == String(id.prefix(8)) else { return resolved }
                if let label = device?.label, !label.isEmpty { return label }
                if let label = summary?.label, !label.isEmpty { return label }
                return resolved
            }()
            let node = Node(
                id: id,
                label: label,
                kind: presence?.kind ?? peer?.kind ?? device?.kind ?? summary?.kind ?? .mac,
                isSelf: isSelf,
                online: online,
                inbound: isInbound,
                isIndirect: isIndirect,
                transport: peer?.connected == true ? peer?.transport : nil,
                hasPresenceCard: presence != nil,
                acceptsMeshDispatch: presence?.acceptsMeshDispatch ?? false,
                canCreateProjects: presence?.canCreateProjects ?? false,
                canReceiveSessionTransfer: peer?.canReceiveSessionTransfer ?? false,
                activeSessionCount: presence?.activeSessionCount ?? 0,
                maxConcurrent: presence?.maxConcurrent,
                loadRatio: presence.map(MeshDispatchScorer.loadRatio),
                projectCount: presence?.projects.count ?? 0,
                presenceUpdatedAt: presence.map(\.updatedAt),
                lastError: peer?.lastError)
            let freshness = presence?.updatedAt ?? device?.lastSeenAt ?? summary?.lastSeenAt
            return Draft(node: node, freshness: freshness ?? .distantPast)
        }
        drafts = collapseSupersededMacs(drafts)
        let nodes = drafts.map(\.node)
        let present = Set(nodes.map(\.id))

        var edges: [Edge] = []
        var placed: Set<String> = []
        func add(_ edge: Edge) {
            guard present.contains(edge.from), present.contains(edge.to),
                  edge.from != edge.to, placed.insert(edge.unorderedKey).inserted
            else { return }
            edges.append(edge)
        }
        if let selfID, present.contains(selfID) {
            // Our own dials first: they're the only links whose transport we know first-hand,
            // and claiming the endpoint pair here stops a peer's hearsay from overwriting one.
            for peer in peers {
                add(Edge(
                    from: selfID, to: peer.deviceID, kind: .dialed,
                    online: peer.connected, transport: peer.connected ? peer.transport : nil,
                    detail: peer.connected ? nil : peer.lastError))
            }
            for id in inbound.sorted() {
                add(Edge(from: selfID, to: id, kind: .inbound, online: true))
            }
        }
        for peer in peers where peer.connected {
            for summary in peer.remotePeers where summary.online {
                add(Edge(
                    from: peer.deviceID, to: summary.deviceID, kind: .reported,
                    online: true, detail: "reported by \(hostLabel(peer.deviceID))"))
            }
        }
        return MeshGraph(nodes: nodes, edges: edges)
    }

    private struct Draft {
        var node: Node
        var freshness: Date
    }

    /// Fold a Mac's superseded identities into one node — the same display-side safety net over
    /// `reconcileSupersededMacIdentities` the host list applies: an offline session-owning host
    /// whose name matches an *online* one is that same Mac's stale key (hidden); two offline
    /// same-named Macs collapse to the one with the fresher card. Phones and distinct online Macs
    /// are untouched, so two genuinely different Macs sharing a name (both online) stay separate.
    private static func collapseSupersededMacs(_ drafts: [Draft]) -> [Draft] {
        func name(_ d: Draft) -> String {
            d.node.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let liveMacNames = Set(drafts
            .filter { $0.node.kind.canOwnSessions && $0.node.online }
            .map(name))

        var result: [Draft] = []
        var offlineIndexByName: [String: Int] = [:]
        for d in drafts {
            guard d.node.kind.canOwnSessions, !d.node.online, !d.node.isSelf else {
                result.append(d)
                continue
            }
            let n = name(d)
            guard !n.isEmpty else { result.append(d); continue }
            if liveMacNames.contains(n) { continue }  // superseded by a live identity — hide it
            if let idx = offlineIndexByName[n] {
                if d.freshness > result[idx].freshness { result[idx] = d }  // keep the fresher card
                continue
            }
            offlineIndexByName[n] = result.count
            result.append(d)
        }
        return result
    }
}

// MARK: - Layout

/// A point in the graph's unit space: the origin is the mesh's center (this Mac) and the radius
/// of the outermost ring is 1, so a view maps it onto whatever rect it has.
public struct MeshGraphPoint: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public extension MeshGraph {
    /// How much room a host takes on the canvas — its glyph ring plus a little air — as a
    /// fraction of the canvas radius. No link may come closer than this to a host it doesn't
    /// terminate at, which is what stops the viewer drawing a line straight through a glyph.
    static var nodeClearance: Double { 0.26 }

    /// Place the nodes: this Mac at the center, everything it can reach right now on an inner
    /// ring, and everything known-but-unreachable on an outer one — so "who is actually in the
    /// mesh" reads as distance from the middle. Deterministic (a stable sort, fixed angles, a
    /// relaxation fed in canonical order), so the layout doesn't shuffle between refreshes.
    ///
    /// The rings alone place hosts by *reachability only*, which says nothing about where the
    /// links run: an evenly spaced ring puts nodes `i` and `i + n/2` exactly opposite each other,
    /// so a link between them passes straight through the center — the two-peer mesh, where the
    /// three hosts collapse onto one vertical line instead of reading as a triangle, is that bug
    /// at its worst. So the rings are a *seed*, and `spreadOffEdges` then slides hosts around
    /// their own ring until no link crosses a host it isn't attached to.
    func layout() -> [String: MeshGraphPoint] {
        var center: Node?
        var inner: [Node] = []
        var outer: [Node] = []
        for node in nodes {
            if node.isSelf { center = node } else if node.online { inner.append(node) }
            else { outer.append(node) }
        }
        inner.sort(by: Self.stableOrder)
        outer.sort(by: Self.stableOrder)

        // A mesh with no self node (Hydrangea off before an identity exists) still draws: the
        // reachable hosts take the inner ring and the center simply stays empty.
        var seeds: [Seed] = center.map { [Seed(id: $0.id, radius: 0, angle: 0)] } ?? []
        // One lonely ring reads better pulled inward — a single peer shouldn't sit at the rim.
        let innerRadius = outer.isEmpty ? 0.72 : 0.6
        seeds += Self.ring(inner, radius: innerRadius, startAngle: -.pi / 2)
        // Half-step offset so an outer node never hides directly behind an inner spoke.
        let step = outer.isEmpty ? 0 : (2 * Double.pi) / Double(outer.count)
        seeds += Self.ring(
            outer, radius: inner.isEmpty ? 0.72 : 1, startAngle: -.pi / 2 + step / 2)

        return Self.positions(spreadOffEdges(seeds))
    }

    private static func ring(_ nodes: [Node], radius: Double, startAngle: Double) -> [Seed] {
        guard !nodes.isEmpty else { return [] }
        let step = (2 * Double.pi) / Double(nodes.count)
        return nodes.enumerated().map { index, node in
            Seed(id: node.id, radius: radius, angle: startAngle + step * Double(index))
        }
    }

    /// Ring order: session-owning hosts first (the dispatch candidates), then phones, then any
    /// future kind — alphabetically inside each group, with the id as the final tiebreak.
    private static func stableOrder(_ a: Node, _ b: Node) -> Bool {
        func rank(_ kind: PeerKind) -> Int {
            switch kind {
            case .mac: 0
            case .cloud: 1
            case .iphone: 2
            default: 3
            }
        }
        if rank(a.kind) != rank(b.kind) { return rank(a.kind) < rank(b.kind) }
        let (la, lb) = (a.label.lowercased(), b.label.lowercased())
        if la != lb { return la < lb }
        return a.id < b.id
    }
}

// MARK: - Spreading hosts off the links

/// One seeded host: which ring it belongs to (`radius`, never changed — distance from the middle
/// is how the viewer says "reachable" and must survive the relaxation) and where it currently
/// sits on that ring (`angle`, the one free variable). The center host has radius 0 and so has
/// no angle to move along: it is pinned, and everything else moves around it.
private struct Seed {
    let id: String
    let radius: Double
    var angle: Double

    var point: MeshGraphPoint {
        MeshGraphPoint(x: radius * cos(angle), y: radius * sin(angle))
    }
    var isPinned: Bool { radius <= 0 }
}

/// One link, by the seed indices of its two ends, smaller first — the endpoint order a link is
/// drawn in doesn't change where it runs, and canonicalizing it keeps the relaxation's arithmetic
/// in one fixed order.
private struct Link: Hashable {
    let a: Int
    let b: Int
}

private extension MeshGraph {
    /// Iterations are cheap (a mesh is a handful of hosts) and the loop exits as soon as nothing
    /// is crowded, so this is a ceiling for pathological topologies rather than a fixed cost.
    static var spreadPasses: Int { 240 }

    static func positions(_ seeds: [Seed]) -> [String: MeshGraphPoint] {
        Dictionary(seeds.map { ($0.id, $0.point) }, uniquingKeysWith: { a, _ in a })
    }

    /// Slide hosts around their rings until no link passes within `nodeClearance` of a host it
    /// isn't an endpoint of, and no two hosts sit on top of each other.
    ///
    /// Each pass is one step of ordinary penalty relaxation: measure how far into a host a link
    /// reaches, push the host off the link and the link's two ends off the host, then keep only
    /// the part of that push that runs *along* the ring. Discarding the radial part is what lets
    /// this fix the picture without touching the reachability reading — a host can only orbit.
    ///
    /// The center is the one host a link can reach with nothing to push back, because it cannot
    /// orbit anything; its share of the push is dropped and only the reaction on the link's two
    /// ends survives. That reaction is precisely what opens a straight line into a triangle.
    ///
    /// Best-effort, and one shape is genuinely out of reach: five or more hosts that *all* link to
    /// each other are a local minimum — sliding any one of them relieves one chord by exactly as
    /// much as it crowds another, so there is nowhere downhill to go. The only arrangement that
    /// clears the center for such a mesh packs every host into a 138° fan on one side, which reads
    /// far worse than the ring it replaces, so the ring is kept and its longest chords settle for
    /// less than the full clearance (0.22 of the radius at five hosts, 0.12 at eight).
    func spreadOffEdges(_ seeds: [Seed]) -> [Seed] {
        var seeds = seeds
        guard seeds.contains(where: { !$0.isPinned }) else { return seeds }
        let index = Dictionary(
            seeds.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        // Canonical link order, and each link's ends canonically ordered: floating-point addition
        // is not associative, so two MeshGraph values with the same content but a different edge
        // order would otherwise settle a hair apart and make the canvas twitch on every refresh.
        var seenLinks: Set<Link> = []
        var links: [Link] = []
        for edge in edges {
            guard let from = index[edge.from], let to = index[edge.to], from != to else { continue }
            let link = Link(a: min(from, to), b: max(from, to))
            if seenLinks.insert(link).inserted { links.append(link) }
        }
        links.sort { $0.a != $1.a ? $0.a < $1.a : $0.b < $1.b }
        let clearance = Self.nodeClearance

        for _ in 0..<Self.spreadPasses {
            var push = [MeshGraphPoint](
                repeating: MeshGraphPoint(x: 0, y: 0), count: seeds.count)
            var crowded = false
            let points = seeds.map(\.point)

            // A link reaching into a host that isn't one of its ends.
            for link in links {
                let (a, b) = (points[link.a], points[link.b])
                for (n, p) in points.enumerated() where n != link.a && n != link.b {
                    let (near, along) = Self.nearestPointOnSegment(p, a, b)
                    let gap = Self.distance(p, near)
                    guard gap < clearance else { continue }
                    crowded = true
                    // Straight through the host: no "away" direction to read off the gap, so use
                    // the link's own normal, with the sign fixed by the ends' order so the same
                    // topology always opens the same way.
                    let away = gap > 1e-9
                        ? MeshGraphPoint(x: (p.x - near.x) / gap, y: (p.y - near.y) / gap)
                        : Self.normal(from: a, to: b)
                    let force = clearance - gap
                    push[n].x += away.x * force
                    push[n].y += away.y * force
                    // Reaction, split between the ends by where along the link it landed.
                    for (end, share) in [(link.a, 1 - along), (link.b, along)] {
                        push[end].x -= away.x * force * share
                        push[end].y -= away.y * force * share
                    }
                }
            }
            // …and hosts crowding each other, so nothing above can shove two glyphs together.
            for i in 0..<points.count {
                for j in (i + 1)..<points.count {
                    let gap = Self.distance(points[i], points[j])
                    guard gap < clearance else { continue }
                    crowded = true
                    let away = gap > 1e-9
                        ? MeshGraphPoint(
                            x: (points[i].x - points[j].x) / gap,
                            y: (points[i].y - points[j].y) / gap)
                        : MeshGraphPoint(x: 1, y: 0)
                    let force = (clearance - gap) / 2
                    push[i].x += away.x * force
                    push[i].y += away.y * force
                    push[j].x -= away.x * force
                    push[j].y -= away.y * force
                }
            }
            guard crowded else { break }

            for (i, seed) in seeds.enumerated() where !seed.isPinned {
                // Keep only the component along the ring — the radial one would move the host
                // between reachability tiers, which is the one thing the layout must not do.
                let tangent = MeshGraphPoint(x: -sin(seed.angle), y: cos(seed.angle))
                let along = push[i].x * tangent.x + push[i].y * tangent.y
                seeds[i].angle += (along / seed.radius) * 0.5
            }
        }
        return seeds
    }

    static func distance(_ a: MeshGraphPoint, _ b: MeshGraphPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    /// The point on segment `a`→`b` closest to `p`, and how far along the segment it fell (0 at
    /// `a`, 1 at `b`) so a reaction can be split between the two ends by proximity.
    static func nearestPointOnSegment(
        _ p: MeshGraphPoint, _ a: MeshGraphPoint, _ b: MeshGraphPoint
    ) -> (point: MeshGraphPoint, along: Double) {
        let (dx, dy) = (b.x - a.x, b.y - a.y)
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 1e-12 else { return (a, 0) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return (MeshGraphPoint(x: a.x + dx * t, y: a.y + dy * t), t)
    }

    /// Unit normal of `a`→`b`. Only used for the degenerate "the host is exactly on the link"
    /// case, where the direction is a free choice that must still be the same one every refresh.
    static func normal(from a: MeshGraphPoint, to b: MeshGraphPoint) -> MeshGraphPoint {
        let (dx, dy) = (b.x - a.x, b.y - a.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1e-9 else { return MeshGraphPoint(x: 1, y: 0) }
        return MeshGraphPoint(x: -dy / length, y: dx / length)
    }
}
