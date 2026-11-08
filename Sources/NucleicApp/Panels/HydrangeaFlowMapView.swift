import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaContinuity

/// The Hydrangea network-activity viewer's **flow map**: the same topology `MeshGraphView` draws
/// (this Mac in the middle, peers on rings, one line per link — same layout, same insets, same
/// rim trim), plus what is moving over it right now.
///
/// Two layers, deliberately unequal in cost:
///
/// - The **static layer** is always drawn and carries the whole meaning. A link with live traffic
///   is thicker, and wears a small chevron per direction (outbound points at the peer, inbound
///   at this Mac) whose opacity is the traffic's intensity — so the map still reads with the
///   animation off and under Reduce Motion.
/// - The **packet overlay** is garnish: soft dots travelling along the active links in the right
///   direction, with a ripple where they land. It is mounted only while `animating`, Reduce
///   Motion is off, and there is something to animate; otherwise no `TimelineView` exists and
///   nothing ticks.
///
/// The map never lays the mesh out per frame: `graph.layout()` runs at most once per distinct
/// topology (see `HydrangeaFlowLayoutMemo`), segments are rebuilt only when the graph, the size or
/// the activity changes, and the timeline's per-frame work is arithmetic over those segments.
///
/// The map is a fixed-height block meant for a Settings `Form` section: no scroll view of its
/// own, and it fills exactly `height`. `height` should leave room for the rings — the drawn
/// links are `radius × ring − 46pt` long, so at the 280pt default an inner-ring link is only
/// ~15–30pt (see `MeshGraphGeometry`); 320pt or more gives the packets some road.
struct HydrangeaFlowMapView: View {
    let graph: MeshGraph
    let activity: [HydrangeaNetworkEdgeActivity]
    let animating: Bool
    let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layoutMemo = HydrangeaFlowLayoutMemo()

    init(
        graph: MeshGraph,
        activity: [HydrangeaNetworkEdgeActivity],
        animating: Bool,
        height: CGFloat = 280
    ) {
        self.graph = graph
        self.activity = activity
        self.animating = animating
        self.height = height
    }

    var body: some View {
        let flows = HydrangeaFlowMapMath.activeFlows(graph: graph, activity: activity)
        let edgeIntensity = HydrangeaFlowMapMath.edgeIntensities(flows)
        let positions = layoutMemo.layout(for: graph)
        GeometryReader { geo in
            let points = MeshGraphGeometry.screenPoints(positions, in: geo.size)
            let segments = HydrangeaFlowMapMath.segments(flows: flows, points: points)
            ZStack {
                Canvas { context, _ in
                    for edge in graph.edges {
                        drawEdge(
                            edge, intensity: edgeIntensity[edge.id], in: context, points: points)
                    }
                    for segment in segments {
                        drawChevron(segment, in: context)
                    }
                }
                if animating && !reduceMotion && !segments.isEmpty {
                    HydrangeaFlowPacketOverlay(
                        segments: segments, nodeRadius: MeshGraphGeometry.nodeDiameter / 2)
                }
                ForEach(graph.nodes) { node in
                    if let point = points[node.id] {
                        MeshGraphNodeBadge(
                            node: node, diameter: MeshGraphGeometry.nodeDiameter, selected: false)
                            .position(point)
                    }
                }
            }
        }
        .frame(height: height)
        .overlay(alignment: .bottom) {
            if graph.edges.isEmpty {
                Text("No peers connected")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
        }
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            HydrangeaFlowMapMath.summary(
                peerCount: graph.nodes.filter { !$0.isSelf }.count, flowCount: flows.count,
                flows: flows,
                peerLabel: { id in graph.node(id)?.label ?? String(id.prefix(8)) }))
    }

    /// One link, drawn the way `MeshGraphView` draws it — solid and transport-tinted when live,
    /// dashed and neutral for hearsay, faint when down — except that a link carrying traffic is a
    /// little thicker and brighter. The transport pill floats beside the line rather than on it,
    /// because the line is where the packets and the chevrons travel.
    private func drawEdge(
        _ edge: MeshGraph.Edge, intensity: Double?, in context: GraphicsContext,
        points: [String: CGPoint]
    ) {
        guard let from = points[edge.from], let to = points[edge.to],
              let (start, end) = MeshGraphGeometry.trim(from, to) else { return }
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        let color = MeshGraphStyle.color(for: edge)
        let base: CGFloat = edge.online ? (edge.kind == .reported ? 1 : 1.8) : 1
        let style = StrokeStyle(
            lineWidth: base + (intensity == nil ? 0 : HydrangeaFlowMapMath.activeStrokeBoost),
            lineCap: .round,
            dash: edge.online && edge.kind != .reported ? [] : [3, 4])
        let opacity = edge.online ? 0.85 + 0.15 * (intensity ?? 0) : 0.35
        context.stroke(path, with: .color(color.opacity(opacity)), style: style)
        guard edge.kind == .dialed, edge.online, let transport = edge.transport else { return }
        let text = context.resolve(
            Text(transport.label).font(.system(size: 9, weight: .medium)).foregroundStyle(color))
        let size = text.measure(in: CGSize(width: 200, height: 40))
        let center = HydrangeaFlowMapMath.labelCenter(
            start: start, end: end, offset: size.height / 2 + 7)
        let box = CGRect(
            x: center.x - size.width / 2 - 4, y: center.y - size.height / 2 - 2,
            width: size.width + 8, height: size.height + 4)
        context.fill(
            Path(roundedRect: box, cornerRadius: 4),
            with: .color(MeshGraphStyle.labelBackground))
        context.draw(text, at: center, anchor: .center)
    }

    private func drawChevron(_ segment: HydrangeaFlowSegment, in context: GraphicsContext) {
        guard let direction = HydrangeaFlowMapMath.unitDirection(of: segment) else { return }
        let corners = HydrangeaFlowMapMath.chevronPoints(
            center: HydrangeaFlowMapMath.chevronCenter(of: segment), direction: direction,
            size: HydrangeaFlowMapMath.chevronSize)
        var path = Path()
        path.move(to: corners.left)
        path.addLine(to: corners.tip)
        path.addLine(to: corners.right)
        context.stroke(
            path,
            with: .color(
                HydrangeaFlowStyle.color(for: segment.kind)
                    .opacity(HydrangeaFlowMapMath.chevronOpacity(intensity: segment.intensity))),
            style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
    }
}

// MARK: - Packet overlay

/// The animated layer. Its `TimelineView` only exists while this view does, and the parent
/// mounts it only when there is something to animate, so an idle map costs nothing per frame.
private struct HydrangeaFlowPacketOverlay: View {
    let segments: [HydrangeaFlowSegment]
    let nodeRadius: CGFloat

    /// When the overlay mounted, so every packet starts its first trip at the source rather than
    /// wherever the wall clock happens to put it.
    @State private var armed = Date()

    /// A dot's background-colored rim, so a packet stays legible when it crosses a line of nearly
    /// its own color (a blue presence packet on a blue inbound link). Fills only — no blur, no
    /// shadow — because this runs 30 times a second.
    private static let halo = Color(nsColor: .windowBackgroundColor)

    var body: some View {
        // 30fps reads as continuous for slow ambient motion, at half the timeline wakeups of 60.
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let elapsed = timeline.date.timeIntervalSince(armed)
            Canvas { context, _ in
                Self.drawPackets(segments, elapsed: elapsed, nodeRadius: nodeRadius, in: context)
            }
        }
        // Nothing here animates implicitly: refuse a transaction inherited from an ancestor too.
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { armed = Date() }
    }

    private static func drawPackets(
        _ segments: [HydrangeaFlowSegment], elapsed: TimeInterval, nodeRadius: CGFloat,
        in context: GraphicsContext
    ) {
        typealias Math = HydrangeaFlowMapMath
        for segment in segments {
            let color = HydrangeaFlowStyle.color(for: segment.kind)
            let headRadius = 2.4 + 0.5 * CGFloat(segment.intensity)
            let cycles = Math.packetPhases(
                elapsed: elapsed, count: segment.packetCount, period: segment.period,
                offset: segment.phaseOffset)
            for cycle in cycles {
                if let pulse = Math.pulseProgress(cycle: cycle) {
                    // Landed: a soft ring ripples outward from the destination glyph.
                    let radius = Math.pulseRadius(progress: pulse, nodeRadius: nodeRadius)
                    let ring = CGRect(
                        x: segment.destination.x - radius, y: segment.destination.y - radius,
                        width: radius * 2, height: radius * 2)
                    context.stroke(
                        Path(ellipseIn: ring),
                        with: .color(
                            color.opacity(Math.pulseOpacity(progress: pulse) * segment.intensity)),
                        lineWidth: 1.5)
                    continue
                }
                let travel = Math.travelProgress(cycle: cycle)
                // Tail first, farthest to nearest, so the head is painted last and on top.
                for step in stride(from: Math.trailCount, through: 1, by: -1) {
                    let trailTravel = travel - Double(step) * Math.trailSpacing
                    guard trailTravel > 0 else { continue }
                    let opacity = Math.packetOpacity(travel: trailTravel)
                        * Math.trailOpacityScale[step - 1]
                    guard opacity > 0.01 else { continue }
                    let radius = headRadius * Math.trailRadiusScale[step - 1]
                    fillDot(
                        at: segment.point(at: trailTravel), radius: radius,
                        color: color.opacity(opacity), in: context)
                }
                let opacity = Math.packetOpacity(travel: travel)
                guard opacity > 0.01 else { continue }
                let head = segment.point(at: travel)
                fillDot(
                    at: head, radius: headRadius + 1, color: halo.opacity(0.7 * opacity),
                    in: context)
                fillDot(at: head, radius: headRadius, color: color.opacity(opacity), in: context)
            }
        }
    }

    private static func fillDot(
        at point: CGPoint, radius: CGFloat, color: Color, in context: GraphicsContext
    ) {
        let rect = CGRect(
            x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect), with: .color(color))
    }
}

// MARK: - Layout memo

/// What `MeshGraph.layout()` reads, and nothing else: which hosts exist (id, kind and label — the
/// ring order — and whether each is this Mac or reachable, which picks its ring) and which links
/// join them (the relaxation reads only the endpoints; kind and up/down are kept too, so a link
/// coming or going is a new topology). Presence timestamps, load, project counts and dial errors
/// change constantly and never move a host, so they are deliberately absent.
struct HydrangeaFlowTopology: Hashable {
    struct Host: Hashable, Comparable {
        let id: String
        let label: String
        let kind: PeerKind
        let isSelf: Bool
        let online: Bool

        static func < (lhs: Host, rhs: Host) -> Bool { lhs.id < rhs.id }
    }

    struct Link: Hashable, Comparable {
        let from: String
        let to: String
        let kind: MeshGraph.Edge.Kind
        let online: Bool

        static func < (lhs: Link, rhs: Link) -> Bool {
            (lhs.from, lhs.to, lhs.kind.rawValue, lhs.online ? 1 : 0)
                < (rhs.from, rhs.to, rhs.kind.rawValue, rhs.online ? 1 : 0)
        }
    }

    let hosts: [Host]
    let links: [Link]

    /// Sorted, so the same topology fingerprints equally whatever order the graph lists it in.
    init(_ graph: MeshGraph) {
        hosts = graph.nodes.map {
            Host(id: $0.id, label: $0.label, kind: $0.kind, isSelf: $0.isSelf, online: $0.online)
        }.sorted()
        links = graph.edges.map {
            Link(from: $0.from, to: $0.to, kind: $0.kind, online: $0.online)
        }.sorted()
    }
}

/// Remembers the last `graph.layout()`. The layout is a relaxation of up to 240 passes, so it must
/// not run on every body evaluation — which for this view means every activity refresh, and the
/// mesh graph itself changes whenever a presence card does. It is deterministic in the topology
/// alone (`HydrangeaFlowTopology`), so a graph with the same topology as the last one always has
/// the same answer, however its timestamps and load gauges have moved.
///
/// A class held in `@State` rather than `@State` value storage: filling the cache during `body`
/// must not itself invalidate the view.
final class HydrangeaFlowLayoutMemo {
    private var topology: HydrangeaFlowTopology?
    private var cached: [String: MeshGraphPoint] = [:]
    /// How many times the layout actually ran, so a test can pin "once per distinct topology".
    private(set) var computations = 0

    func layout(for graph: MeshGraph) -> [String: MeshGraphPoint] {
        let fingerprint = HydrangeaFlowTopology(graph)
        if let last = topology, last == fingerprint { return cached }
        let fresh = graph.layout()
        topology = fingerprint
        cached = fresh
        computations += 1
        return fresh
    }
}

// MARK: - Style

/// What color each kind of traffic is. Everything the viewer draws for a kind — packets,
/// chevrons, and any legend chip a caller adds — reads it from here so they cannot drift.
///
/// The headline kinds avoid the colors the links themselves wear (`MeshGraphStyle`: green, teal
/// and orange for transports, blue for an inbound link), so a packet never camouflages against
/// the line it rides, and each is a mid-tone that reads on both a light and a dark window.
enum HydrangeaFlowStyle {
    static func color(for kind: HydrangeaNetworkFlowKind) -> Color {
        switch kind {
        case .cast: .accentColor
        case .presence: .indigo
        case .transfer: .pink
        case .dispatch: .purple
        case .replication, .rebuild, .transcriptMirror, .worktreeMirror: .mint
        case .projectKey: Color(red: 0.80, green: 0.60, blue: 0.10)
        case .link, .relayRoom, .pairing, .transportHealth, .durability, .garbageCollection,
             .appMessage:
            .secondary
        }
    }
}

// MARK: - Model

/// One direction of live traffic on one of this Mac's links, before it has a place on screen.
///
/// Only links this Mac is an endpoint of can carry activity — the activity model attributes
/// traffic to a peer, and a peer is by definition someone this Mac talks to. `direction` is
/// never `.both`: the model's both-ways events arrive as an outbound and an inbound entry, and
/// `HydrangeaFlowMapMath.activeFlows` splits any that slip through.
struct HydrangeaActiveFlow: Identifiable, Equatable {
    let peerID: String
    let edge: MeshGraph.Edge
    let direction: HydrangeaNetworkFlowDirection
    let intensity: Double
    let kind: HydrangeaNetworkFlowKind
    /// The host the packets leave and the host they arrive at, by node id.
    let sourceID: String
    let destinationID: String

    var id: String { "\(peerID)|\(direction.rawValue)" }
}

/// One direction of one link, placed on screen: the run a packet travels, in travel order.
///
/// `start` and `end` are the trimmed rim points (the same ones the link's line is drawn between),
/// already swapped for an inbound flow, so nothing downstream needs to know which way is which —
/// packets go `start → end`, and the chevron points along it.
struct HydrangeaFlowSegment: Identifiable, Equatable {
    let id: String
    let peerID: String
    /// `.outbound` (this Mac → peer) or `.inbound` (peer → this Mac); never `.both`.
    let direction: HydrangeaNetworkFlowDirection
    let start: CGPoint
    let end: CGPoint
    /// The destination glyph's center, where the arrival ripple is centered.
    let destination: CGPoint
    /// Seconds for one full cycle: the trip and the ripple that follows it.
    let period: Double
    let packetCount: Int
    let kind: HydrangeaNetworkFlowKind
    let intensity: Double
    /// Fixed per segment so that packets on different links don't all leave in lockstep.
    let phaseOffset: Double

    init(
        start: CGPoint, end: CGPoint, period: Double, packetCount: Int,
        kind: HydrangeaNetworkFlowKind, id: String = "", peerID: String = "",
        direction: HydrangeaNetworkFlowDirection = .outbound, destination: CGPoint? = nil,
        intensity: Double = 1
    ) {
        self.id = id
        self.peerID = peerID
        self.direction = direction
        self.start = start
        self.end = end
        self.destination = destination ?? end
        self.period = period
        self.packetCount = packetCount
        self.kind = kind
        self.intensity = intensity
        self.phaseOffset = HydrangeaFlowMapMath.phaseOffset(for: id)
    }

    /// Where a packet is once it has covered `phase` (0…1) of the trip. Eased, so packets leave
    /// and land gently; clamped, so a caller can't overshoot; exact at both ends.
    func point(at phase: Double) -> CGPoint {
        let t = HydrangeaFlowMapMath.smoothstep(phase)
        if t <= 0 { return start }
        if t >= 1 { return end }
        return CGPoint(
            x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
    }
}

// MARK: - Math

/// Everything the flow map computes that isn't drawing: which links are active, where their
/// segments run, and where a packet is at a given moment. Pure functions over values, so the
/// animation's timing and the map's rules are unit-testable without a window.
enum HydrangeaFlowMapMath {
    /// A cycle is a trip followed by a ripple: the packet takes the first `travelFraction` of the
    /// period, and the rest is the ring expanding at the destination.
    static let travelFraction = 0.8
    /// How far behind the head (in trip progress) each trailing dot sits, and how many there are.
    static let trailSpacing = 0.06
    static let trailCount = 3
    static let trailRadiusScale: [CGFloat] = [0.8, 0.62, 0.45]
    static let trailOpacityScale: [Double] = [0.5, 0.3, 0.15]
    /// How far along a link (in travel direction) its chevron sits.
    static let chevronFraction: CGFloat = 0.6
    static let chevronSize: CGFloat = 4.5
    /// How much thicker a link with live traffic is drawn.
    static let activeStrokeBoost: CGFloat = 0.8

    // MARK: Which links are active

    /// The live flows on this Mac's own links: one per (peer, direction) with recent traffic.
    ///
    /// The self node is the one whose `MeshGraph.Node.isSelf` is set. A flow needs a *live* link
    /// to that peer (a down link carries nothing, whatever an old event says), a positive
    /// intensity, and a peer that's actually in the graph. Duplicates for the same (peer,
    /// direction) collapse to the strongest. Output is in the graph's edge order, outbound before
    /// inbound, so it is stable from refresh to refresh.
    static func activeFlows(
        graph: MeshGraph, activity: [HydrangeaNetworkEdgeActivity]
    ) -> [HydrangeaActiveFlow] {
        guard !activity.isEmpty, let selfID = graph.nodes.first(where: \.isSelf)?.id else {
            return []
        }
        var edgeByPeer: [String: MeshGraph.Edge] = [:]
        var order: [String: Int] = [:]
        for (index, edge) in graph.edges.enumerated() where edge.online {
            let peerID: String
            if edge.from == selfID { peerID = edge.to }
            else if edge.to == selfID { peerID = edge.from }
            else { continue }
            guard edgeByPeer[peerID] == nil else { continue }
            edgeByPeer[peerID] = edge
            order[peerID] = index
        }
        var strongest: [String: HydrangeaActiveFlow] = [:]
        for item in activity {
            guard item.intensity.isFinite, item.intensity > 0,
                  let edge = edgeByPeer[item.peerID] else { continue }
            let directions: [HydrangeaNetworkFlowDirection] =
                item.direction == .both ? [.outbound, .inbound] : [item.direction]
            for direction in directions {
                let outbound = direction == .outbound
                let flow = HydrangeaActiveFlow(
                    peerID: item.peerID, edge: edge, direction: direction,
                    intensity: min(1, item.intensity), kind: item.dominantKind,
                    sourceID: outbound ? selfID : item.peerID,
                    destinationID: outbound ? item.peerID : selfID)
                if let existing = strongest[flow.id], existing.intensity >= flow.intensity {
                    continue
                }
                strongest[flow.id] = flow
            }
        }
        return strongest.values.sorted { lhs, rhs in
            let (left, right) = (order[lhs.peerID] ?? 0, order[rhs.peerID] ?? 0)
            if left != right { return left < right }
            return lhs.direction == .outbound && rhs.direction != .outbound
        }
    }

    /// The strongest traffic on each active link, by edge id — what thickens the line.
    static func edgeIntensities(_ flows: [HydrangeaActiveFlow]) -> [String: Double] {
        var result: [String: Double] = [:]
        for flow in flows { result[flow.edge.id] = max(result[flow.edge.id] ?? 0, flow.intensity) }
        return result
    }

    /// Place each flow on screen. A flow whose two hosts are too close for the link to be drawn
    /// (or whose host isn't placed) gets no segment: there is no line for a packet to follow.
    static func segments(
        flows: [HydrangeaActiveFlow], points: [String: CGPoint]
    ) -> [HydrangeaFlowSegment] {
        flows.compactMap { flow in
            guard let from = points[flow.sourceID], let to = points[flow.destinationID],
                  let (start, end) = MeshGraphGeometry.trim(from, to) else { return nil }
            return HydrangeaFlowSegment(
                start: start, end: end, period: period(for: flow.edge.transport),
                packetCount: packetCount(forIntensity: flow.intensity), kind: flow.kind,
                id: flow.id, peerID: flow.peerID, direction: flow.direction, destination: to,
                intensity: flow.intensity)
        }
    }

    static func segments(
        graph: MeshGraph, activity: [HydrangeaNetworkEdgeActivity], points: [String: CGPoint]
    ) -> [HydrangeaFlowSegment] {
        segments(flows: activeFlows(graph: graph, activity: activity), points: points)
    }

    /// How many flows the spoken summary names before "and k more".
    static let summaryFlowLimit = 6

    /// "3 peers, 2 active flows: outbound to Studio (Cast), inbound from Air (Presence)" — every
    /// host but this Mac, every (link, direction) moving, and then which. At most
    /// `summaryFlowLimit` are named, the rest as "and k more". With no `flows` it is just the
    /// counts.
    static func summary(
        peerCount: Int, flowCount: Int, flows: [HydrangeaActiveFlow] = [],
        peerLabel: (String) -> String = { String($0.prefix(8)) }
    ) -> String {
        let counts = "\(peerCount) \(peerCount == 1 ? "peer" : "peers"), "
            + "\(flowCount) active \(flowCount == 1 ? "flow" : "flows")"
        guard !flows.isEmpty else { return counts }
        var entries = flows.prefix(summaryFlowLimit).map { flow in
            let phrase = flow.direction == .inbound ? "inbound from" : "outbound to"
            return "\(phrase) \(peerLabel(flow.peerID)) (\(flow.kind.label))"
        }
        if flows.count > summaryFlowLimit {
            entries.append("and \(flows.count - summaryFlowLimit) more")
        }
        return counts + ": " + entries.joined(separator: ", ")
    }

    // MARK: Timing

    /// Seconds per cycle by transport: a same-network or hole-punched path is quick, the tailnet
    /// middling, the relay slow — packets move the way the link feels. An unknown transport (an
    /// inbound connection) gets the middle speed.
    static func period(for transport: SyncTransportHint?) -> Double {
        switch transport {
        case .lan?, .direct?: 1.2
        case .tailnet?, nil: 1.6
        case .relay?: 2.4
        }
    }

    /// One packet for a trickle, two for steady traffic, three for a busy link.
    static func packetCount(forIntensity intensity: Double) -> Int {
        let clamped = intensity.isFinite ? min(1, max(0, intensity)) : 0
        return 1 + min(2, Int(clamped * 3))
    }

    /// Where each of `count` packets is in its cycle (`0 ..< 1`) after `elapsed` seconds. They are
    /// spaced evenly around the cycle, all advance at one rate, and wrap.
    static func packetPhases(
        elapsed: Double, count: Int, period: Double, offset: Double = 0
    ) -> [Double] {
        guard count > 0 else { return [] }
        let cycles = period > 0 && elapsed.isFinite ? elapsed / period : 0
        return (0..<count).map { wrap(cycles + offset + Double($0) / Double(count)) }
    }

    /// The fractional part of `value`, always in `0 ..< 1` (floating-point rounding can hand back
    /// exactly 1 for a tiny negative input).
    static func wrap(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let fraction = value - value.rounded(.down)
        return fraction >= 1 ? 0 : fraction
    }

    /// Trip progress (0…1) for a cycle phase; holds at 1 while the ripple plays.
    static func travelProgress(cycle: Double) -> Double {
        min(1, max(0, cycle / travelFraction))
    }

    /// Ripple progress (0…1) for a cycle phase, nil while the packet is still travelling.
    static func pulseProgress(cycle: Double) -> Double? {
        guard cycle >= travelFraction else { return nil }
        return min(1, (cycle - travelFraction) / (1 - travelFraction))
    }

    /// Smoothstep: zero slope at both ends, so packets ease out of one glyph and into the next.
    static func smoothstep(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    /// A packet fades in as it leaves the source rim and out as it reaches the destination's,
    /// rather than popping.
    static func packetOpacity(travel: Double) -> Double {
        let edge = 0.12
        return max(0, min(1, travel / edge, (1 - travel) / edge))
    }

    /// The ripple grows from just outside the glyph's rim and slows as it goes.
    static func pulseRadius(progress: Double, nodeRadius: CGFloat) -> CGFloat {
        let eased = 1 - (1 - progress) * (1 - progress)
        return nodeRadius + 3 + 10 * CGFloat(eased)
    }

    static func pulseOpacity(progress: Double) -> Double {
        0.55 * (1 - min(1, max(0, progress)))
    }

    /// Phase offset in `0 ..< 1` from a segment's id — a stable hash (not `hashValue`, which is
    /// seeded per launch) so the same link always desynchronizes the same way.
    static func phaseOffset(for id: String) -> Double {
        var hash: UInt64 = 5381
        for byte in id.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
        return Double(hash % 1000) / 1000
    }

    // MARK: Chevrons and labels

    /// The chevron's center: `chevronFraction` of the way along the link in the direction of
    /// travel. For an outbound flow that is 60% of the way to the peer; for an inbound one, 60% of
    /// the way to this Mac — so a link carrying both ways gets two chevrons, apart.
    static func chevronCenter(of segment: HydrangeaFlowSegment) -> CGPoint {
        CGPoint(
            x: segment.start.x + (segment.end.x - segment.start.x) * chevronFraction,
            y: segment.start.y + (segment.end.y - segment.start.y) * chevronFraction)
    }

    /// Unit vector of travel, nil for a zero-length segment.
    static func unitDirection(of segment: HydrangeaFlowSegment) -> CGVector? {
        let (dx, dy) = (segment.end.x - segment.start.x, segment.end.y - segment.start.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1e-9 else { return nil }
        return CGVector(dx: dx / length, dy: dy / length)
    }

    /// The three corners of a `>` centered on `center` and pointing along `direction`: the tip
    /// half a `size` ahead, the wings half a `size` behind and spread either side of the line.
    static func chevronPoints(
        center: CGPoint, direction: CGVector, size: CGFloat
    ) -> (tip: CGPoint, left: CGPoint, right: CGPoint) {
        let normal = CGVector(dx: -direction.dy, dy: direction.dx)
        let tip = CGPoint(
            x: center.x + direction.dx * size / 2, y: center.y + direction.dy * size / 2)
        let back = CGPoint(
            x: center.x - direction.dx * size / 2, y: center.y - direction.dy * size / 2)
        let spread = size * 0.9
        return (
            tip,
            CGPoint(x: back.x + normal.dx * spread, y: back.y + normal.dy * spread),
            CGPoint(x: back.x - normal.dx * spread, y: back.y - normal.dy * spread))
    }

    /// Chevron opacity from intensity, mapped onto 0.2…1 so traffic that is nearly out of the
    /// live window is still visible until it leaves it.
    static func chevronOpacity(intensity: Double) -> Double {
        0.2 + 0.8 * (intensity.isFinite ? min(1, max(0, intensity)) : 0)
    }

    /// Where a link's transport pill sits: the midpoint pushed `offset` sideways, to the upper
    /// side of the line (on a vertical line, the right), so it clears the line's traffic.
    static func labelCenter(start: CGPoint, end: CGPoint, offset: CGFloat) -> CGPoint {
        let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let (dx, dy) = (end.x - start.x, end.y - start.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1e-9 else { return mid }
        var normal = CGVector(dx: -dy / length, dy: dx / length)
        if normal.dy > 1e-9 || (abs(normal.dy) <= 1e-9 && normal.dx < 0) {
            normal = CGVector(dx: -normal.dx, dy: -normal.dy)
        }
        return CGPoint(x: mid.x + normal.dx * offset, y: mid.y + normal.dy * offset)
    }
}
