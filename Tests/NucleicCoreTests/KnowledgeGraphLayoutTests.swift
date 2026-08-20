import Foundation
import Testing

@testable import NucleicCore

/// The canvas layout. The property that matters most here is **determinism**: the viewer re-reads
/// the store every two seconds, so a layout that answered differently for the same graph would make
/// the picture jitter continuously even when nothing changed.
@Suite("KnowledgeGraphLayout — deterministic node placement")
struct KnowledgeGraphLayoutTests {
    private let stamp = Date(timeIntervalSince1970: 1_700_000_000)

    private func node(
        _ name: String, type: String = "component", observations: Int = 1, relations: Int = 0
    ) -> KnowledgeGraphSnapshot.Node {
        KnowledgeGraphSnapshot.Node(
            name: name, type: type, createdAt: stamp, updatedAt: stamp,
            observationCount: observations, anchorCount: 0, relationCount: relations)
    }

    private func edge(_ from: String, _ to: String, _ type: String = "relates_to")
        -> KnowledgeGraphSnapshot.Edge
    {
        KnowledgeGraphSnapshot.Edge(
            from: from, to: to, type: type, createdAt: stamp, createdBySession: nil)
    }

    /// A connected graph: a hub with four spokes, plus a detached pair and two isolated nodes.
    private func sample() -> KnowledgeGraphSnapshot {
        KnowledgeGraphSnapshot(
            nodes: [
                node("Hub", relations: 4),
                node("SpokeA", relations: 1), node("SpokeB", relations: 1),
                node("SpokeC", type: "decision", relations: 1),
                node("SpokeD", type: "decision", relations: 1),
                node("PairLeft", type: "convention", relations: 1),
                node("PairRight", type: "convention", relations: 1),
                node("Lonely", type: ""), node("AlsoLonely", type: "gotcha"),
            ],
            edges: [
                edge("Hub", "SpokeA"), edge("Hub", "SpokeB"),
                edge("Hub", "SpokeC"), edge("Hub", "SpokeD"),
                edge("PairLeft", "PairRight", "pairs_with"),
            ],
            totalEntities: 9, totalRelations: 5, totalObservations: 9)
    }

    /// Three unrelated groups plus two loose entities — the shape a real project's graph has, where
    /// the interesting question is whether the groups read as groups.
    private func clustered() -> KnowledgeGraphSnapshot {
        var nodes: [KnowledgeGraphSnapshot.Node] = []
        var edges: [KnowledgeGraphSnapshot.Edge] = []
        for group in ["alpha", "beta", "gamma"] {
            nodes.append(node("\(group)-hub", relations: 5))
            for i in 0..<5 {
                nodes.append(node("\(group)-\(i)", relations: i == 4 ? 2 : 1))
                edges.append(edge("\(group)-hub", "\(group)-\(i)"))
            }
            edges.append(edge("\(group)-4", "\(group)-0", "leans_on"))
        }
        nodes.append(node("Loose"))
        nodes.append(node("AlsoLoose"))
        return KnowledgeGraphSnapshot(
            nodes: nodes, edges: edges, totalEntities: nodes.count, totalRelations: edges.count,
            totalObservations: nodes.count)
    }

    /// The middle of a group and how far its outermost member sits from it — the disc the group
    /// occupies on the canvas.
    private func disc(
        _ prefix: String, in positions: [String: KnowledgeGraphPoint]
    ) -> (center: KnowledgeGraphPoint, radius: Double) {
        let members = positions.filter { $0.key.hasPrefix(prefix) }.map(\.value)
        #expect(members.count == 6)
        let center = KnowledgeGraphPoint(
            x: members.reduce(0) { $0 + $1.x } / Double(max(members.count, 1)),
            y: members.reduce(0) { $0 + $1.y } / Double(max(members.count, 1)))
        let radius = members.reduce(0.0) { max($0, Self.distance($1, center)) }
        return (center, radius)
    }

    static func distance(_ a: KnowledgeGraphPoint, _ b: KnowledgeGraphPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    /// The point of laying out per component: two groups that share no relation must occupy separate
    /// patches of canvas. Packed side by side they read as the distinct things they are; relaxed
    /// together around one center they interleave, and the picture says everything is related to
    /// everything.
    @Test func separateGroupsGetSeparatePatchesOfCanvas() {
        let positions = KnowledgeGraphLayout.positions(for: clustered())
        let discs = ["alpha", "beta", "gamma"].map { disc($0, in: positions) }
        for (i, one) in discs.enumerated() {
            for other in discs[(i + 1)...] {
                let gap = Self.distance(one.center, other.center) - one.radius - other.radius
                #expect(gap > 0, "two unrelated groups overlap on the canvas")
            }
        }
    }

    /// Each group is laid out at its own scale before being packed, so a group is tight compared to
    /// the space between groups however many of them there are.
    @Test func aGroupIsTighterThanTheGapToTheNextOne() {
        let positions = KnowledgeGraphLayout.positions(for: clustered())
        let discs = ["alpha", "beta", "gamma"].map { disc($0, in: positions) }
        for (i, one) in discs.enumerated() {
            for other in discs[(i + 1)...] {
                #expect(Self.distance(one.center, other.center) > max(one.radius, other.radius))
            }
        }
    }

    @Test func everyNodeGetsAPosition() {
        let positions = KnowledgeGraphLayout.positions(for: sample())
        #expect(positions.count == 9)
        for name in sample().nodes.map(\.name) {
            #expect(positions[name] != nil, "\(name) has no position")
        }
    }

    @Test func repeatedCallsProduceIdenticalPositions() {
        let snapshot = sample()
        let first = KnowledgeGraphLayout.positions(for: snapshot)
        for _ in 0..<4 {
            #expect(KnowledgeGraphLayout.positions(for: snapshot) == first)
        }
    }

    /// The snapshot's row order comes from SQLite; the layout must not.
    @Test func nodeOrderDoesNotChangeThePositions() {
        let snapshot = sample()
        let shuffled = KnowledgeGraphSnapshot(
            nodes: snapshot.nodes.reversed(), edges: snapshot.edges.reversed(),
            totalEntities: snapshot.totalEntities, totalRelations: snapshot.totalRelations,
            totalObservations: snapshot.totalObservations)
        #expect(KnowledgeGraphLayout.positions(for: shuffled)
            == KnowledgeGraphLayout.positions(for: snapshot))
    }

    @Test func everyPointStaysInsideTheUnitDisc() {
        for point in KnowledgeGraphLayout.positions(for: sample()).values {
            #expect(point.radius <= 1.0)
            #expect(point.x.isFinite && point.y.isFinite)
        }
    }

    @Test func distinctNodesGetDistinctPositions() {
        let positions = KnowledgeGraphLayout.positions(for: sample())
        for (name, point) in positions {
            for (other, otherPoint) in positions where other != name {
                let distance = ((point.x - otherPoint.x) * (point.x - otherPoint.x)
                    + (point.y - otherPoint.y) * (point.y - otherPoint.y)).squareRoot()
                #expect(distance > 0.01, "\(name) and \(other) landed on top of each other")
            }
        }
    }

    @Test func emptyGraphHasNoPositions() {
        #expect(KnowledgeGraphLayout.positions(for: KnowledgeGraphSnapshot()).isEmpty)
    }

    @Test func aSingleNodeSitsAtTheCenter() {
        let snapshot = KnowledgeGraphSnapshot(nodes: [node("Only")], totalEntities: 1)
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        #expect(positions == ["Only": KnowledgeGraphPoint(x: 0, y: 0)])
    }

    /// A young graph is mostly unconnected entities — the common case, and the one that would look
    /// worst if repulsion alone decided where they went.
    @Test func isolatedNodesRingTheCanvas() throws {
        let names = ["A", "B", "C", "D", "E", "F"]
        let snapshot = KnowledgeGraphSnapshot(
            nodes: names.map { node($0) }, totalEntities: names.count)
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        #expect(positions.count == names.count)
        // All at the same radius, none at the origin.
        let radii = try names.map { try #require(positions[$0]).radius }
        let first = try #require(radii.first)
        #expect(first > 0.1)
        for radius in radii {
            #expect(abs(radius - first) < 0.0001)
        }
    }

    /// A self-relation is the only edge a single entity can own; it must not be mistaken for a
    /// reason to run a two-body simulation with one body.
    @Test func aSelfRelationDoesNotBreakTheLayout() throws {
        let snapshot = KnowledgeGraphSnapshot(
            nodes: [node("Recursive", relations: 1)],
            edges: [edge("Recursive", "Recursive", "supersedes")],
            totalEntities: 1, totalRelations: 1)
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        let point = try #require(positions["Recursive"])
        #expect(point.radius.isFinite)
        #expect(point.radius < 0.0001)
    }

    /// The connected part of the graph gets the middle and the unconnected entities get the border,
    /// so a graph that is mostly loose facts still reads as "here is what's linked, here is what
    /// isn't" rather than as undifferentiated scatter.
    @Test func connectedNodesGetTheMiddleAndIsolatedNodesTheBorder() throws {
        let snapshot = sample()
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        let connected = Set(snapshot.edges.flatMap { [$0.from, $0.to] })
        for node in snapshot.nodes {
            let radius = try #require(positions[node.name]).radius
            if connected.contains(node.name) {
                #expect(radius <= 0.89, "\(node.name) escaped the simulated area")
            } else {
                #expect(radius > 0.89, "\(node.name) is unconnected but not on the ring")
            }
        }
    }
}
