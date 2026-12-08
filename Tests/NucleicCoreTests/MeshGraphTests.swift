import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import NucleicCore

/// The Hydrangea Mesh Viewer's topology model: which hosts are nodes, which stale identities are
/// folded away, which links exist (our dials, inbound connections, and the peer-to-peer links our
/// peers report), and where the ring layout puts them.
@Suite("Mesh graph")
struct MeshGraphTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func presence(
        _ name: String, kind: PeerKind = .mac, active: Int = 0, max: Int? = nil,
        accepts: Bool = true, projects: Int = 0, updatedAt: Date? = nil
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: kind, canRunAgents: true, acceptsMeshDispatch: accepts,
            activeSessionCount: active, maxConcurrent: max, backends: [],
            projects: (0..<projects).map {
                ProjectDescriptor(
                    projectID: ProjectID(rawValue: "p\($0)"), name: "P\($0)",
                    rootCommitSHA: nil, normalizedRemote: nil, defaultBranch: "main")
            },
            updatedAt: updatedAt ?? t0)
    }

    private func peer(
        _ deviceID: String, label: String, kind: PeerKind = .mac, connected: Bool = true,
        transport: SyncTransportHint? = .lan, remotePeers: [PeerSummary] = [],
        canReceiveSessionTransfer: Bool = false, lastError: String? = nil
    ) -> MeshGraphPeer {
        MeshGraphPeer(
            deviceID: deviceID, label: label, kind: kind, connected: connected,
            transport: connected ? transport : nil, remotePeers: remotePeers,
            canReceiveSessionTransfer: canReceiveSessionTransfer, lastError: lastError)
    }

    private func device(
        _ deviceID: String, label: String, kind: PeerKind = .iphone, lastSeenAt: Date? = nil
    ) -> MeshGraphDevice {
        MeshGraphDevice(
            deviceID: deviceID, label: label, kind: kind, lastSeenAt: lastSeenAt)
    }

    /// The label chain a store applies: peer label, then presence name, then the id prefix.
    private func hostLabel(
        peers: [MeshGraphPeer] = [], presence: [String: RunnerPresence] = [:]
    ) -> (String) -> String {
        { id in
            if let peer = peers.first(where: { $0.deviceID == id }), !peer.label.isEmpty {
                return peer.label
            }
            if let name = presence[id]?.hostName, !name.isEmpty { return name }
            return String(id.prefix(8))
        }
    }

    // MARK: Nodes

    @Test func foldsEveryHostSourceIntoNodes() {
        let peers = [
            peer("peer-mac", label: "Studio", transport: .relay),
            peer("peer-off", label: "Laptop", connected: false, lastError: "no route"),
        ]
        let presence = [
            "peer-mac": presence("Studio", active: 2, max: 4),
            "card-only": presence("Runner", kind: .cloud),
        ]
        let graph = MeshGraph.build(
            selfID: "self-id", selfName: "This Mac", peers: peers, presenceByHost: presence,
            devices: [device("phone-1", label: "iPhone")], inbound: ["phone-1"],
            hostLabel: hostLabel(peers: peers, presence: presence))

        #expect(graph.nodes.map(\.id) == ["self-id", "peer-mac", "peer-off", "card-only", "phone-1"])

        let this = graph.node("self-id")!
        #expect(this.isSelf)
        #expect(this.online)
        #expect(this.label == "This Mac")

        // A dialed peer with a card carries both halves: its transport and its dispatch posture.
        let studio = graph.node("peer-mac")!
        #expect(studio.online)
        #expect(studio.transport == .relay)
        #expect(studio.hasPresenceCard)
        #expect(studio.acceptsMeshDispatch)
        #expect(studio.loadRatio == 0.5)
        #expect(studio.activeSessionCount == 2)

        // A peer we can't reach stays a node — with the dial error that explains why.
        let laptop = graph.node("peer-off")!
        #expect(!laptop.online)
        #expect(laptop.transport == nil)
        #expect(laptop.lastError == "no route")
        #expect(!laptop.hasPresenceCard)

        // A host known only by its mirrored card, and a phone known only by its pin + live
        // inbound connection — the two sources a peer list alone would miss.
        #expect(graph.node("card-only")?.kind == .cloud)
        let phone = graph.node("phone-1")!
        #expect(phone.kind == .iphone)
        #expect(phone.online)
        #expect(phone.inbound)
        #expect(phone.label == "iPhone")
    }

    // MARK: Edges

    // MARK: Layout

    // MARK: Layout — nothing is drawn through a host

    private func radius(_ p: MeshGraphPoint) -> Double {
        (p.x * p.x + p.y * p.y).squareRoot()
    }

    private func distance(_ a: MeshGraphPoint, _ b: MeshGraphPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
}
