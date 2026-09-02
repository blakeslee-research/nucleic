import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

@Suite("Portable mesh graph build")
struct MeshGraphBuildTests {
    private let tick = Date(timeIntervalSince1970: 1_704_067_200)

    @Test func protocolOnlyInputsPopulateEveryTopologySource() throws {
        let peer = MeshGraphPeer(
            deviceID: "studio",
            label: "Studio",
            connected: true,
            transport: .tailnet,
            remotePeers: [PeerSummary(
                deviceID: "far",
                label: "Far Mac",
                kind: .mac,
                online: true)],
            canReceiveSessionTransfer: true)
        let presence = RunnerPresence(
            hostName: "Studio",
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 2,
            maxConcurrent: 4,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: tick)
        let graph = MeshGraph.build(
            selfID: "self",
            selfName: "This Mac",
            peers: [peer],
            presenceByHost: ["studio": presence],
            devices: [MeshGraphDevice(
                deviceID: "phone",
                label: "iPhone",
                kind: .iphone,
                lastSeenAt: tick)],
            inbound: ["phone"],
            hostLabel: { id in
                if id == "studio" { return "Studio" }
                return String(id.prefix(8))
            })

        #expect(graph.nodes.map(\.id) == ["self", "studio", "phone", "far"])
        let studio = try #require(graph.node("studio"))
        #expect(studio.online)
        #expect(studio.transport == .tailnet)
        #expect(studio.loadRatio == 0.5)
        #expect(studio.canReceiveSessionTransfer)
        #expect(graph.node("phone")?.inbound == true)
        #expect(graph.node("far")?.isIndirect == true)
        #expect(graph.edges.map(\.kind) == [.dialed, .inbound, .reported])
    }

    @Test func layoutIsDeterministicAndSeparatesOfflineHosts() throws {
        let graph = MeshGraph.build(
            selfID: "self",
            selfName: "Mac",
            peers: [
                MeshGraphPeer(deviceID: "online", label: "A", connected: true),
                MeshGraphPeer(deviceID: "offline", label: "B", connected: false),
            ],
            presenceByHost: [:],
            devices: [],
            inbound: [],
            hostLabel: { $0 })
        let layout = graph.layout()

        #expect(layout == graph.layout())
        #expect(layout["self"] == MeshGraphPoint(x: 0, y: 0))
        let online = try #require(layout["online"])
        let offline = try #require(layout["offline"])
        let onlineRadius = (online.x * online.x + online.y * online.y).squareRoot()
        let offlineRadius = (offline.x * offline.x + offline.y * offline.y).squareRoot()
        #expect(offlineRadius > onlineRadius)
    }

    /// Three hosts that all reach each other must be drawn as a triangle. Ringing two peers
    /// around this Mac puts them opposite each other, so the peer-to-peer link would run straight
    /// through the middle glyph — the layout has to open that line up.
    @Test func mutuallyConnectedHostsFormATriangleRatherThanALine() throws {
        let graph = MeshGraph.build(
            selfID: "self",
            selfName: "Mac",
            peers: [
                MeshGraphPeer(
                    deviceID: "atlas",
                    label: "atlas",
                    connected: true,
                    transport: .lan,
                    remotePeers: [PeerSummary(
                        deviceID: "phone", label: "water animal", kind: .iphone, online: true)]),
                MeshGraphPeer(deviceID: "phone", label: "water animal", kind: .iphone,
                              connected: true, transport: .relay),
            ],
            presenceByHost: [:],
            devices: [],
            inbound: [],
            hostLabel: { $0 })
        let layout = graph.layout()

        // All three pairs linked, so any host sitting on another pair's line is a host the
        // viewer would draw a line straight through.
        #expect(graph.edges.count == 3)
        #expect(minimumClearance(graph, layout) >= MeshGraph.nodeClearance - 0.001)

        // A line has zero area; a triangle does not.
        let s = try #require(layout["self"])
        let a = try #require(layout["atlas"])
        let p = try #require(layout["phone"])
        let area = abs((a.x - s.x) * (p.y - s.y) - (p.x - s.x) * (a.y - s.y)) / 2
        #expect(area > 0.1)

        #expect(layout == graph.layout())
    }

    /// How close the drawn canvas comes to putting a link through a host it isn't attached to.
    private func minimumClearance(
        _ graph: MeshGraph, _ layout: [String: MeshGraphPoint]
    ) -> Double {
        var worst = Double.infinity
        for edge in graph.edges {
            guard let a = layout[edge.from], let b = layout[edge.to] else { continue }
            for node in graph.nodes where node.id != edge.from && node.id != edge.to {
                guard let p = layout[node.id] else { continue }
                worst = min(worst, distance(p, toSegment: a, b))
            }
        }
        return worst
    }

    private func distance(
        _ p: MeshGraphPoint, toSegment a: MeshGraphPoint, _ b: MeshGraphPoint
    ) -> Double {
        let (dx, dy) = (b.x - a.x, b.y - a.y)
        let lengthSquared = dx * dx + dy * dy
        var t = 0.0
        if lengthSquared > 0 {
            t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        }
        let (nx, ny) = (a.x + dx * t - p.x, a.y + dy * t - p.y)
        return (nx * nx + ny * ny).squareRoot()
    }
}
