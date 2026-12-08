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

    // MARK: Easing and phase

    // MARK: Segments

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

    // MARK: Placement

    // MARK: Chevrons and labels

    // MARK: Copy, style, memo

    // MARK: Shared geometry (lifted from MeshGraphView)

}
