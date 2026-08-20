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
}
