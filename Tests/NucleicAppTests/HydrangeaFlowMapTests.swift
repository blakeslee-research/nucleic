import Foundation
import SwiftUI
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import NucleicApp
@testable import NucleicCore

/// The Hydrangea flow map's rules, without a window: which links count as active, where their
/// segments run, where a packet is at a given moment, and where the chevrons and labels sit.
/// The drawing is a thin shell over these; if they're right the map is.
@Suite("Hydrangea flow map")
struct HydrangeaFlowMapTests {
    // MARK: Fixtures

    private let selfID = "self"
    private let canvas = CGSize(width: 480, height: 360)

    private func node(
        _ id: String, isSelf: Bool = false, online: Bool = true, kind: PeerKind = .mac
    ) -> MeshGraph.Node {
        MeshGraph.Node(
            id: id, label: id, kind: kind, isSelf: isSelf, online: online, inbound: false)
    }

    private func edge(
        _ to: String, from: String = "self", kind: MeshGraph.Edge.Kind = .dialed,
        online: Bool = true, transport: SyncTransportHint? = .lan
    ) -> MeshGraph.Edge {
        MeshGraph.Edge(
            from: from, to: to, kind: kind, online: online,
            transport: online ? transport : nil)
    }

    /// This Mac, a LAN dial (`lan`), a relay dial (`relay`), a phone that dialed in (`phone`), an
    /// unreachable dial (`down`), and a link `lan` merely reports to a host we've never met.
    private func mesh() -> MeshGraph {
        MeshGraph(
            nodes: [
                node("self", isSelf: true), node("lan"), node("relay"),
                node("phone", kind: .iphone), node("down", online: false), node("far"),
            ],
            edges: [
                edge("lan", transport: .lan),
                edge("relay", transport: .relay),
                edge("phone", kind: .inbound, transport: nil),
                edge("down", online: false),
                edge("far", from: "lan", kind: .reported, transport: nil),
            ])
    }

    private func activity(
        _ peerID: String, _ direction: HydrangeaNetworkFlowDirection = .outbound,
        intensity: Double = 0.8, kind: HydrangeaNetworkFlowKind = .cast
    ) -> HydrangeaNetworkEdgeActivity {
        HydrangeaNetworkEdgeActivity(
            peerID: peerID, direction: direction, intensity: intensity, dominantKind: kind,
            eventCount: 1, lastAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func points(_ graph: MeshGraph) -> [String: CGPoint] {
        MeshGraphGeometry.screenPoints(graph.layout(), in: canvas)
    }

    private func close(_ a: CGPoint, _ b: CGPoint, within tolerance: CGFloat = 0.001) -> Bool {
        abs(a.x - b.x) < tolerance && abs(a.y - b.y) < tolerance
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    // MARK: Easing and phase

    @Test func smoothstepEasesAndClamps() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.smoothstep(0) == 0)
        #expect(Math.smoothstep(1) == 1)
        #expect(Math.smoothstep(0.5) == 0.5)
        #expect(Math.smoothstep(-3) == 0)
        #expect(Math.smoothstep(7) == 1)
        // Zero slope at the ends: a packet leaves and lands gently, so an early step is smaller
        // than a linear one and a late step is larger.
        #expect(Math.smoothstep(0.1) < 0.1)
        #expect(Math.smoothstep(0.9) > 0.9)
        var last = 0.0
        for step in 0...100 {
            let value = Math.smoothstep(Double(step) / 100)
            #expect(value >= last)
            last = value
        }
    }

    @Test func wrapStaysInTheHalfOpenUnitInterval() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.wrap(0.25) == 0.25)
        #expect(abs(Math.wrap(1.25) - 0.25) < 1e-12)
        #expect(abs(Math.wrap(-0.25) - 0.75) < 1e-12)
        #expect(Math.wrap(3) == 0)
        // A tiny negative input rounds to exactly 1.0 in floating point; it must come back as 0.
        for value in [-1e-17, -1e-300, 1 - 1e-17, .nan, .infinity] {
            let wrapped = Math.wrap(value)
            #expect(wrapped >= 0 && wrapped < 1)
        }
    }

    @Test func packetCountGrowsWithIntensityWithinOneToThree() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.packetCount(forIntensity: 0) == 1)
        #expect(Math.packetCount(forIntensity: 0.2) == 1)
        #expect(Math.packetCount(forIntensity: 0.5) == 2)
        #expect(Math.packetCount(forIntensity: 0.9) == 3)
        #expect(Math.packetCount(forIntensity: 1) == 3)
        // Garbage in, a valid count out.
        #expect(Math.packetCount(forIntensity: -5) == 1)
        #expect(Math.packetCount(forIntensity: 40) == 3)
        #expect(Math.packetCount(forIntensity: .nan) == 1)
        var last = 0
        for step in 0...100 {
            let count = Math.packetCount(forIntensity: Double(step) / 100)
            #expect((1...3).contains(count))
            #expect(count >= last)
            last = count
        }
    }

    @Test func relayIsSlowerThanLANAndDirectAndUnknownIsInBetween() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.period(for: .lan) == Math.period(for: .direct))
        #expect(Math.period(for: .relay) > Math.period(for: .tailnet))
        #expect(Math.period(for: .tailnet) > Math.period(for: .lan))
        #expect(Math.period(for: nil) == Math.period(for: .tailnet))
        for transport in SyncTransportHint.allCases {
            #expect(Math.period(for: transport) > 0)
        }
    }

    @Test func packetsAreSpacedEvenlyAroundTheCycleAndAdvanceTogether() {
        typealias Math = HydrangeaFlowMapMath
        let start = Math.packetPhases(elapsed: 0, count: 3, period: 2)
        #expect(start.count == 3)
        #expect(zip(start, [0, 1.0 / 3, 2.0 / 3]).allSatisfy { abs($0 - $1) < 1e-12 })

        // Half a period on, every packet has moved half a cycle, wrapping past 1.
        let half = Math.packetPhases(elapsed: 1, count: 3, period: 2)
        for (before, after) in zip(start, half) {
            #expect(abs(Math.wrap(before + 0.5) - after) < 1e-12)
        }
        // A whole period on, nothing has changed.
        let full = Math.packetPhases(elapsed: 2, count: 3, period: 2)
        #expect(zip(start, full).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(half.allSatisfy { $0 >= 0 && $0 < 1 })
    }

    @Test func aPhaseOffsetShiftsEveryPacketAndDegenerateInputsAreSafe() {
        typealias Math = HydrangeaFlowMapMath
        let shifted = Math.packetPhases(elapsed: 0, count: 2, period: 1, offset: 0.25)
        #expect(zip(shifted, [0.25, 0.75]).allSatisfy { abs($0 - $1) < 1e-12 })
        #expect(Math.packetPhases(elapsed: 5, count: 0, period: 1).isEmpty)
        // A zero period or a non-finite clock holds still rather than dividing by zero.
        #expect(Math.packetPhases(elapsed: 5, count: 1, period: 0) == [0])
        #expect(Math.packetPhases(elapsed: .nan, count: 1, period: 1) == [0])
    }

    @Test func aCycleIsATripThenARipple() {
        typealias Math = HydrangeaFlowMapMath
        let travel = Math.travelFraction
        #expect(Math.travelProgress(cycle: 0) == 0)
        #expect(abs(Math.travelProgress(cycle: travel / 2) - 0.5) < 1e-12)
        #expect(Math.travelProgress(cycle: travel) == 1)
        #expect(Math.travelProgress(cycle: 0.999) == 1)

        #expect(Math.pulseProgress(cycle: 0) == nil)
        #expect(Math.pulseProgress(cycle: travel - 0.001) == nil)
        #expect(Math.pulseProgress(cycle: travel) == 0)
        let mid = Math.pulseProgress(cycle: (travel + 1) / 2)
        #expect(abs((mid ?? -1) - 0.5) < 1e-12)
        #expect((Math.pulseProgress(cycle: 0.9999) ?? 2) < 1)
    }

    @Test func packetsFadeInAndOutAtTheRimsAndRipplesFadeAway() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.packetOpacity(travel: 0) == 0)
        #expect(Math.packetOpacity(travel: 1) == 0)
        #expect(Math.packetOpacity(travel: 0.5) == 1)
        #expect(Math.packetOpacity(travel: 0.06) < 1)
        #expect(Math.packetOpacity(travel: 0.94) < 1)
        #expect(Math.packetOpacity(travel: -1) == 0)

        #expect(Math.pulseOpacity(progress: 0) > Math.pulseOpacity(progress: 0.5))
        #expect(Math.pulseOpacity(progress: 1) == 0)
        #expect(Math.pulseRadius(progress: 0, nodeRadius: 20) == 23)
        #expect(Math.pulseRadius(progress: 1, nodeRadius: 20) == 33)
        #expect(
            Math.pulseRadius(progress: 0.5, nodeRadius: 20)
                > Math.pulseRadius(progress: 0.25, nodeRadius: 20))
    }

    @Test func phaseOffsetsAreStableAndSpreadLinksOut() {
        typealias Math = HydrangeaFlowMapMath
        let ids = (0..<24).map { "peer-\($0)|outbound" }
        let offsets = ids.map(Math.phaseOffset)
        #expect(offsets == ids.map(Math.phaseOffset))
        #expect(offsets.allSatisfy { $0 >= 0 && $0 < 1 })
        // Not every link leaves in lockstep.
        #expect(Set(offsets).count > 12)
    }

    // MARK: Segments

    @Test func aSegmentEasesBetweenItsEndsAndNeverOvershoots() {
        let segment = HydrangeaFlowSegment(
            start: CGPoint(x: 10, y: 20), end: CGPoint(x: 110, y: 70), period: 1,
            packetCount: 1, kind: .cast)
        #expect(segment.point(at: 0) == segment.start)
        #expect(segment.point(at: 1) == segment.end)
        #expect(segment.point(at: -4) == segment.start)
        #expect(segment.point(at: 9) == segment.end)
        #expect(close(segment.point(at: 0.5), CGPoint(x: 60, y: 45)))
        // Eased: a quarter of the way in time is less than a quarter of the way in space.
        #expect(segment.point(at: 0.25).x < 10 + 100 * 0.25)
        var lastX = segment.start.x
        for step in 0...50 {
            let x = segment.point(at: Double(step) / 50).x
            #expect(x >= lastX)
            lastX = x
        }
    }

    // MARK: Active flows

    @Test func onlyLiveLinksOfThisMacCarryFlows() {
        let graph = mesh()
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: graph,
            activity: [
                activity("lan"), activity("phone", .inbound),
                // Down link, a peer the graph has never heard of, a host whose only link is
                // hearsay between two other hosts, and self: none of these can carry a packet.
                activity("down"), activity("stranger"), activity("far"), activity("self"),
            ])
        #expect(flows.map(\.peerID) == ["lan", "phone"])
    }

    @Test func aFlowKnowsWhereItStartsAndWhereItLands() {
        let graph = mesh()
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: graph,
            activity: [
                activity("lan", .outbound, kind: .transfer),
                activity("relay", .inbound, kind: .presence),
            ])
        let outbound = flows.first { $0.peerID == "lan" }
        let inbound = flows.first { $0.peerID == "relay" }
        #expect(outbound?.sourceID == "self" && outbound?.destinationID == "lan")
        #expect(outbound?.kind == .transfer)
        #expect(inbound?.sourceID == "relay" && inbound?.destinationID == "self")
        #expect(inbound?.kind == .presence)
        #expect(outbound?.edge.id == "dialed|self|lan")
    }

    @Test func aBothWaysEntrySplitsIntoOutboundThenInbound() {
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(), activity: [activity("lan", .both)])
        #expect(flows.map(\.direction) == [.outbound, .inbound])
        #expect(Set(flows.map(\.id)).count == 2)
        #expect(!flows.contains { $0.direction == .both })
    }

    @Test func duplicatesCollapseToTheStrongestAndIntensityIsClamped() {
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(),
            activity: [
                activity("lan", .outbound, intensity: 0.3, kind: .cast),
                activity("lan", .outbound, intensity: 0.9, kind: .transfer),
                activity("lan", .outbound, intensity: 0.5, kind: .presence),
                activity("relay", .outbound, intensity: 7),
            ])
        #expect(flows.count == 2)
        let lan = flows.first { $0.peerID == "lan" }
        #expect(lan?.intensity == 0.9)
        #expect(lan?.kind == .transfer)
        #expect(flows.first { $0.peerID == "relay" }?.intensity == 1)
    }

    @Test func idleAndGarbageIntensitiesCarryNothing() {
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(),
            activity: [
                activity("lan", intensity: 0), activity("relay", intensity: -0.4),
                activity("phone", .inbound, intensity: .nan),
                activity("phone", .outbound, intensity: .infinity),
            ])
        #expect(flows.isEmpty)
    }

    @Test func noSelfNodeOrNoActivityMeansNoFlows() {
        let orphan = MeshGraph(nodes: [node("a"), node("b")], edges: [edge("b", from: "a")])
        #expect(HydrangeaFlowMapMath.activeFlows(graph: orphan, activity: [activity("b")]).isEmpty)
        #expect(HydrangeaFlowMapMath.activeFlows(graph: mesh(), activity: []).isEmpty)
        #expect(HydrangeaFlowMapMath.activeFlows(graph: MeshGraph(), activity: [activity("a")]).isEmpty)
    }

    /// The order follows the graph's edges, not the order the activity model happened to hand
    /// them over, so the map doesn't shuffle between refreshes.
    @Test func flowOrderIsStableWhateverOrderTheActivityArrivesIn() {
        let entries = [
            activity("phone", .inbound), activity("relay", .inbound),
            activity("lan", .inbound), activity("lan", .outbound),
        ]
        let forward = HydrangeaFlowMapMath.activeFlows(graph: mesh(), activity: entries)
        let backward = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(), activity: entries.reversed())
        #expect(forward.map(\.id) == backward.map(\.id))
        #expect(
            forward.map(\.id)
                == ["lan|outbound", "lan|inbound", "relay|inbound", "phone|inbound"])
    }

    @Test func aLinkThickensToItsStrongestDirection() {
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(),
            activity: [activity("lan", .outbound, intensity: 0.4), activity("lan", .inbound, intensity: 0.9)])
        let intensities = HydrangeaFlowMapMath.edgeIntensities(flows)
        #expect(intensities == ["dialed|self|lan": 0.9])
    }

    // MARK: Placement

    @Test func segmentsRunBetweenTheSameRimPointsTheLinkIsDrawnBetween() throws {
        let graph = mesh()
        let placed = points(graph)
        let segments = HydrangeaFlowMapMath.segments(
            graph: graph, activity: [activity("lan", .both)], points: placed)
        let (start, end) = try #require(MeshGraphGeometry.trim(placed["self"]!, placed["lan"]!))

        let outbound = try #require(segments.first { $0.direction == .outbound })
        let inbound = try #require(segments.first { $0.direction == .inbound })
        #expect(close(outbound.start, start) && close(outbound.end, end))
        // The other direction runs the same road the other way.
        #expect(close(inbound.start, end) && close(inbound.end, start))
        // Packets land on the destination glyph's center for the ripple.
        #expect(close(outbound.destination, placed["lan"]!))
        #expect(close(inbound.destination, placed["self"]!))
        // And they leave from the rim, not from under the glyph.
        let rim = MeshGraphGeometry.nodeDiameter / 2 + MeshGraphGeometry.edgeGap
        #expect(abs(distance(outbound.start, placed["self"]!) - rim) < 0.001)
        #expect(abs(distance(outbound.end, placed["lan"]!) - rim) < 0.001)
    }

    @Test func segmentsCarryTheirLinksTransportSpeedAndTheFlowsLoad() throws {
        let graph = mesh()
        let segments = HydrangeaFlowMapMath.segments(
            graph: graph,
            activity: [
                activity("lan", intensity: 1, kind: .transfer),
                activity("relay", intensity: 0.1, kind: .presence),
                activity("phone", .inbound, intensity: 0.5, kind: .dispatch),
            ],
            points: points(graph))
        let lan = try #require(segments.first { $0.peerID == "lan" })
        let relay = try #require(segments.first { $0.peerID == "relay" })
        let phone = try #require(segments.first { $0.peerID == "phone" })
        #expect(lan.period == HydrangeaFlowMapMath.period(for: .lan))
        #expect(relay.period == HydrangeaFlowMapMath.period(for: .relay))
        // An inbound connection has no first-hand transport; it moves at the default pace.
        #expect(phone.period == HydrangeaFlowMapMath.period(for: nil))
        #expect(relay.period > lan.period)
        #expect(lan.packetCount == 3 && relay.packetCount == 1 && phone.packetCount == 2)
        #expect(lan.kind == .transfer && relay.kind == .presence && phone.kind == .dispatch)
        #expect(Set(segments.map(\.id)).count == segments.count)
    }

    @Test func aFlowWithNoDrawableLinkGetsNoSegment() {
        let graph = mesh()
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: graph, activity: [activity("lan"), activity("relay")])
        #expect(flows.count == 2)
        // "lan" is 30pt away (glyph rims overlap, the link isn't drawn); "relay" has no position.
        let placed = ["self": CGPoint(x: 100, y: 100), "lan": CGPoint(x: 130, y: 100)]
        #expect(HydrangeaFlowMapMath.segments(flows: flows, points: placed).isEmpty)
    }

    // MARK: Chevrons and labels

    @Test func aChevronSitsSixtyPercentAlongTheDirectionOfTravel() {
        typealias Math = HydrangeaFlowMapMath
        let outbound = HydrangeaFlowSegment(
            start: CGPoint(x: 0, y: 0), end: CGPoint(x: 100, y: 0), period: 1, packetCount: 1,
            kind: .cast, id: "p|outbound", direction: .outbound)
        let inbound = HydrangeaFlowSegment(
            start: CGPoint(x: 100, y: 0), end: CGPoint(x: 0, y: 0), period: 1, packetCount: 1,
            kind: .cast, id: "p|inbound", direction: .inbound)
        #expect(close(Math.chevronCenter(of: outbound), CGPoint(x: 60, y: 0)))
        // Both directions on one link get chevrons 20% of the link apart, not on top of each other.
        #expect(close(Math.chevronCenter(of: inbound), CGPoint(x: 40, y: 0)))
    }

    @Test func aChevronPointsAlongTravelAndIsSymmetricAboutTheLine() throws {
        typealias Math = HydrangeaFlowMapMath
        let segment = HydrangeaFlowSegment(
            start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: -80), period: 1, packetCount: 1,
            kind: .cast)
        let direction = try #require(Math.unitDirection(of: segment))
        #expect(direction.dx == 0 && direction.dy == -1)

        let center = CGPoint(x: 50, y: 50)
        let corners = Math.chevronPoints(center: center, direction: direction, size: 6)
        // The tip is ahead of the wings, on the line; the wings mirror each other across it.
        #expect(close(corners.tip, CGPoint(x: 50, y: 47)))
        #expect(corners.left.y == corners.right.y && corners.left.y > corners.tip.y)
        #expect(abs((corners.left.x + corners.right.x) / 2 - 50) < 1e-9)
        #expect(abs(corners.left.x - corners.right.x) > 1)
    }

    @Test func unitDirectionNormalizesAndRejectsAZeroLengthRun() throws {
        typealias Math = HydrangeaFlowMapMath
        let diagonal = HydrangeaFlowSegment(
            start: .zero, end: CGPoint(x: 3, y: 4), period: 1, packetCount: 1, kind: .cast)
        let unit = try #require(Math.unitDirection(of: diagonal))
        #expect(abs(unit.dx - 0.6) < 1e-12 && abs(unit.dy - 0.8) < 1e-12)
        let point = HydrangeaFlowSegment(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 5, y: 5), period: 1, packetCount: 1,
            kind: .cast)
        #expect(Math.unitDirection(of: point) == nil)
    }

    @Test func chevronOpacityTracksIntensityButNeverVanishes() {
        typealias Math = HydrangeaFlowMapMath
        #expect(abs(Math.chevronOpacity(intensity: 0) - 0.2) < 1e-12)
        #expect(Math.chevronOpacity(intensity: 1) == 1)
        #expect(Math.chevronOpacity(intensity: 0.5) > Math.chevronOpacity(intensity: 0.25))
        #expect(Math.chevronOpacity(intensity: 9) == 1)
        #expect(abs(Math.chevronOpacity(intensity: -9) - 0.2) < 1e-12)
        #expect(abs(Math.chevronOpacity(intensity: .nan) - 0.2) < 1e-12)
    }

    @Test func theTransportPillSitsBesideTheLineNotOnIt() {
        typealias Math = HydrangeaFlowMapMath
        let (a, b) = (CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0))
        // Above a horizontal line (smaller y), and the same place whichever way it is walked.
        #expect(close(Math.labelCenter(start: a, end: b, offset: 10), CGPoint(x: 50, y: -10)))
        #expect(close(Math.labelCenter(start: b, end: a, offset: 10), CGPoint(x: 50, y: -10)))
        // To the right of a vertical one.
        let vertical = Math.labelCenter(
            start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 100), offset: 10)
        #expect(close(vertical, CGPoint(x: 10, y: 50)))
        #expect(close(
            Math.labelCenter(start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 0), offset: 10),
            CGPoint(x: 10, y: 50)))
        // A degenerate link falls back to its midpoint.
        #expect(close(
            Math.labelCenter(start: a, end: a, offset: 10), a))
        // A diagonal's pill is exactly `offset` off the midpoint, perpendicular to it.
        let diagonal = Math.labelCenter(start: a, end: CGPoint(x: 60, y: 80), offset: 12)
        #expect(abs(distance(diagonal, CGPoint(x: 30, y: 40)) - 12) < 1e-9)
        let dot = (diagonal.x - 30) * 60 + (diagonal.y - 40) * 80
        #expect(abs(dot) < 1e-9)
    }

    // MARK: Copy, style, memo

    @Test func theAccessibilitySummaryPluralizesBothCounts() {
        typealias Math = HydrangeaFlowMapMath
        #expect(Math.summary(peerCount: 0, flowCount: 0) == "0 peers, 0 active flows")
        #expect(Math.summary(peerCount: 1, flowCount: 1) == "1 peer, 1 active flow")
        #expect(Math.summary(peerCount: 3, flowCount: 2) == "3 peers, 2 active flows")
    }

    @Test func theSummaryNamesEachFlowByDirectionPeerAndKind() throws {
        typealias Math = HydrangeaFlowMapMath
        let flows = HydrangeaFlowMapMath.activeFlows(
            graph: mesh(),
            activity: [
                activity("lan", .outbound, kind: .transfer),
                activity("relay", .inbound, kind: .presence),
            ])
        let text = Math.summary(
            peerCount: 2, flowCount: flows.count, flows: flows,
            peerLabel: { $0 == "lan" ? "Studio" : "Air" })
        #expect(text == "2 peers, 2 active flows: outbound to Studio (Transfer), inbound from Air (Presence)")
        // No flows given: just the counts, as before.
        #expect(Math.summary(peerCount: 2, flowCount: 0, flows: []) == "2 peers, 0 active flows")
    }

    @Test func theSummaryCapsNamedFlowsAtSixAndCountsTheRest() {
        typealias Math = HydrangeaFlowMapMath
        let peers = (0..<9).map { "p\($0)" }
        let graph = MeshGraph(
            nodes: [node("self", isSelf: true)] + peers.map { node($0) },
            edges: peers.map { edge($0) })
        let flows = Math.activeFlows(graph: graph, activity: peers.map { activity($0) })
        #expect(flows.count == 9)
        let text = Math.summary(peerCount: 9, flowCount: 9, flows: flows, peerLabel: { $0 })
        #expect(text.hasSuffix(", and 3 more"))
        #expect(text.components(separatedBy: "outbound to").count - 1 == Math.summaryFlowLimit)
        // Exactly at the cap there is no "more".
        let six = Math.summary(peerCount: 6, flowCount: 6, flows: Array(flows.prefix(6)), peerLabel: { $0 })
        #expect(!six.contains("more"))
    }

    @Test func everyKindHasAColorAndTheHeadlineKindsAreDistinct() {
        for kind in HydrangeaNetworkFlowKind.allCases {
            _ = HydrangeaFlowStyle.color(for: kind)
        }
        let headline: [HydrangeaNetworkFlowKind] = [
            .cast, .presence, .transfer, .dispatch, .replication, .projectKey, .link,
        ]
        #expect(Set(headline.map(HydrangeaFlowStyle.color(for:))).count == headline.count)
        // None of them is a color the links wear, so a packet never disappears into its own road.
        let linkColors: Set<Color> = [
            MeshGraphStyle.transportColor(.lan), MeshGraphStyle.transportColor(.direct),
            MeshGraphStyle.transportColor(.tailnet), MeshGraphStyle.transportColor(.relay),
            MeshGraphStyle.inbound,
        ]
        for kind in headline where kind != .link {
            #expect(!linkColors.contains(HydrangeaFlowStyle.color(for: kind)))
        }
        // Related traffic shares a color so the map reads by family, not by 15 hues.
        #expect(
            HydrangeaFlowStyle.color(for: .replication) == HydrangeaFlowStyle.color(for: .rebuild))
        #expect(
            HydrangeaFlowStyle.color(for: .replication)
                == HydrangeaFlowStyle.color(for: .transcriptMirror))
    }

    /// Presence cards refresh constantly; none of what they carry moves a host, so none of it may
    /// re-run the relaxation. A link coming or going does.
    @Test func theLayoutIgnoresPresenceMetadataButNotTopology() {
        let memo = HydrangeaFlowLayoutMemo()
        let graph = mesh()
        let first = memo.layout(for: graph)
        #expect(memo.computations == 1)

        let refreshed = MeshGraph(
            nodes: graph.nodes.map { node in
                MeshGraph.Node(
                    id: node.id, label: node.label, kind: node.kind, isSelf: node.isSelf,
                    online: node.online, inbound: node.inbound, isIndirect: node.isIndirect,
                    transport: node.transport, hasPresenceCard: true, acceptsMeshDispatch: true,
                    activeSessionCount: 3, maxConcurrent: 4, loadRatio: 0.75, projectCount: 9,
                    presenceUpdatedAt: Date(timeIntervalSince1970: 1_700_000_500),
                    lastError: "boom")
            },
            edges: graph.edges)
        #expect(refreshed != graph)
        #expect(memo.layout(for: refreshed) == first)
        #expect(memo.computations == 1)

        // Listing the same topology in another order is still the same topology.
        let shuffled = MeshGraph(nodes: graph.nodes.reversed(), edges: graph.edges.reversed())
        #expect(memo.layout(for: shuffled) == first)
        #expect(memo.computations == 1)

        // A link going down is a different topology.
        var edges = graph.edges
        edges[0] = edge("lan", online: false)
        _ = memo.layout(for: MeshGraph(nodes: graph.nodes, edges: edges))
        #expect(memo.computations == 2)
    }

    @Test func theLayoutRunsOncePerDistinctGraph() {
        let memo = HydrangeaFlowLayoutMemo()
        let graph = mesh()
        let first = memo.layout(for: graph)
        #expect(first == graph.layout())
        #expect(memo.computations == 1)

        // Every body evaluation asks again — for the same graph, and for an equal copy of it.
        for _ in 0..<50 { _ = memo.layout(for: graph) }
        #expect(memo.layout(for: mesh()) == first)
        #expect(memo.computations == 1)

        // A genuinely different mesh is laid out again, once.
        let bigger = MeshGraph(
            nodes: graph.nodes + [node("extra")], edges: graph.edges + [edge("extra")])
        #expect(memo.layout(for: bigger) == bigger.layout())
        _ = memo.layout(for: bigger)
        #expect(memo.computations == 2)
    }

    @MainActor
    @Test func theViewDefaultsToTheSettingsFormHeight() {
        let view = HydrangeaFlowMapView(graph: mesh(), activity: [], animating: true)
        #expect(view.height == 280)
        #expect(view.animating)
        #expect(HydrangeaFlowMapView(graph: MeshGraph(), activity: [], animating: false, height: 320).height == 320)
    }

    // MARK: Shared geometry (lifted from MeshGraphView)

    @Test func trimPullsBothEndsBackToTheGlyphRims() throws {
        let (start, end) = try #require(
            MeshGraphGeometry.trim(CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)))
        #expect(close(start, CGPoint(x: 23, y: 0)) && close(end, CGPoint(x: 77, y: 0)))
        // Close enough that no line would be left: nothing to draw.
        #expect(MeshGraphGeometry.trim(CGPoint(x: 0, y: 0), CGPoint(x: 48, y: 0)) == nil)
        #expect(MeshGraphGeometry.trim(CGPoint(x: 0, y: 0), CGPoint(x: 48.5, y: 0)) != nil)
        #expect(MeshGraphGeometry.trim(CGPoint(x: 9, y: 9), CGPoint(x: 9, y: 9)) == nil)
    }

    @Test func screenPointsCenterThisMacAndKeepTheRingsCircular() {
        let placed = MeshGraphGeometry.screenPoints(
            ["self": MeshGraphPoint(x: 0, y: 0), "east": MeshGraphPoint(x: 1, y: 0),
             "south": MeshGraphPoint(x: 0, y: 1)],
            in: canvas)
        #expect(close(placed["self"]!, CGPoint(x: 240, y: 180)))
        // 480×360: the tighter axis (180 − 38) sets the one radius for both.
        let radius = min(480 / 2 - MeshGraphGeometry.horizontalInset, 360 / 2 - MeshGraphGeometry.verticalInset)
        #expect(radius == 142)
        #expect(close(placed["east"]!, CGPoint(x: 240 + radius, y: 180)))
        #expect(close(placed["south"]!, CGPoint(x: 240, y: 180 + radius)))
        #expect(MeshGraphGeometry.radius(in: canvas) == radius)
        // A tiny canvas still separates the hosts.
        #expect(MeshGraphGeometry.radius(in: CGSize(width: 40, height: 40)) == MeshGraphGeometry.minimumRadius)
    }
}
