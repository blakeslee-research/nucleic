import Foundation
import Testing

@testable import NucleicCore

/// The seed layout. The property that matters most here is **determinism**: the viewer re-reads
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

    /// One connected component with three dense topics in it, joined end to end by a single relation
    /// each — the shape a *mature* project's graph has, and the one that used to defeat the layout
    /// entirely. Each topic is a clique so it is unambiguously a community; the component is over
    /// `subdivideAbove` so the community pass actually runs.
    private func giantComponent() -> KnowledgeGraphSnapshot {
        var nodes: [KnowledgeGraphSnapshot.Node] = []
        var edges: [KnowledgeGraphSnapshot.Edge] = []
        let topics = ["alpha", "beta", "gamma"]
        for (t, group) in topics.enumerated() {
            for i in 0..<12 {
                nodes.append(node("\(group)-\(i)", relations: 11))
                for j in 0..<i { edges.append(edge("\(group)-\(j)", "\(group)-\(i)")) }
            }
            if t + 1 < topics.count { edges.append(edge("\(group)-0", "\(topics[t + 1])-0", "leans_on")) }
        }
        return KnowledgeGraphSnapshot(
            nodes: nodes, edges: edges, totalEntities: nodes.count, totalRelations: edges.count,
            totalObservations: nodes.count)
    }

    /// The failure the whole community pass exists to fix. Clustering by connected component gives
    /// *one* cluster for a graph like this, so per-cluster relaxation, centroid gravity, the
    /// containing balls and the packer all have nothing to separate, and the picture is a single
    /// featureless sphere of several hundred nodes.
    @Test func aSingleComponentStillBreaksIntoClusters() {
        let snapshot = giantComponent()
        let index = Dictionary(
            uniqueKeysWithValues: snapshot.nodes.enumerated().map { ($1.name, $0) })
        let springs = KnowledgeGraphLayout.springIndices(snapshot.edges, index: index)
        #expect(KnowledgeGraphLayout.clusterIDs(count: snapshot.nodes.count, springs: springs).max()
            == 0, "the fixture is not one component, so it is not testing the case that broke")
        let assignment = KnowledgeGraphLayout.clusterAssignment(
            count: snapshot.nodes.count, springs: springs)
        #expect(assignment.sizes.count == 3)
        #expect(assignment.sizes == [12, 12, 12])
    }

    /// And the separation reaches the picture, not just the ids: the three topics occupy balls that
    /// do not overlap, exactly as three unrelated components would.
    @Test func theTopicsOfOneComponentGetSeparateRegions() {
        let positions = KnowledgeGraphLayout.positions(for: giantComponent())
        let balls = ["alpha", "beta", "gamma"].map { Self.ball($0, in: positions, expecting: 12) }
        for (i, one) in balls.enumerated() {
            for other in balls[(i + 1)...] {
                let gap = one.center.distance(to: other.center) - one.radius - other.radius
                #expect(gap > 0, "two topics of one component overlap in the picture")
            }
        }
    }

    /// The middle of a group and how far its outermost member sits from it — the ball the group
    /// occupies in the picture.
    static func ball(
        _ prefix: String, in positions: [String: KnowledgeGraphPoint], expecting count: Int = 6
    ) -> (center: KnowledgeGraphPoint, radius: Double) {
        ball(in: positions, expecting: count) { $0.hasPrefix(prefix) }
    }

    static func ball(
        in positions: [String: KnowledgeGraphPoint], expecting count: Int,
        where belongs: (String) -> Bool
    ) -> (center: KnowledgeGraphPoint, radius: Double) {
        let members = positions.filter { belongs($0.key) }.map(\.value)
        #expect(members.count == count)
        let divisor = Double(max(members.count, 1))
        let center = KnowledgeGraphPoint(
            x: members.reduce(0) { $0 + $1.x } / divisor,
            y: members.reduce(0) { $0 + $1.y } / divisor,
            z: members.reduce(0) { $0 + $1.z } / divisor)
        let radius = members.reduce(0.0) { max($0, $1.distance(to: center)) }
        return (center, radius)
    }

    /// The point of laying out per component: two groups that share no relation must occupy separate
    /// regions of the volume. Packed side by side they read as the distinct things they are; relaxed
    /// together around one center they interleave, and the picture says everything is related to
    /// everything.
    @Test func separateGroupsGetSeparateRegions() {
        let positions = KnowledgeGraphLayout.positions(for: clustered())
        let balls = ["alpha", "beta", "gamma"].map { Self.ball($0, in: positions) }
        for (i, one) in balls.enumerated() {
            for other in balls[(i + 1)...] {
                let gap = one.center.distance(to: other.center) - one.radius - other.radius
                #expect(gap > 0, "two unrelated groups overlap in the picture")
            }
        }
    }

    /// Each group is laid out at its own scale before being packed, so a group is tight compared to
    /// the space between groups however many of them there are.
    @Test func aGroupIsTighterThanTheGapToTheNextOne() {
        let positions = KnowledgeGraphLayout.positions(for: clustered())
        let balls = ["alpha", "beta", "gamma"].map { Self.ball($0, in: positions) }
        for (i, one) in balls.enumerated() {
            for other in balls[(i + 1)...] {
                #expect(one.center.distance(to: other.center) > max(one.radius, other.radius))
            }
        }
    }

    /// A relaxed group uses all three axes: a cluster that came out flat would be a plane layout
    /// wearing a camera, with all of a plane's crowding once it is turned edge-on.
    @Test func aGroupIsLaidOutInDepthNotOnAPlane() {
        let positions = KnowledgeGraphLayout.positions(for: clustered())
        let members = positions.filter { $0.key.hasPrefix("alpha") }.map(\.value)
        let center = Self.ball("alpha", in: positions).center
        for axis in 0..<3 {
            let spread = members.reduce(0.0) {
                let d = axis == 0 ? $1.x - center.x : axis == 1 ? $1.y - center.y : $1.z - center.z
                return max($0, abs(d))
            }
            #expect(spread > 0.01, "the group is flat along axis \(axis)")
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

    @Test func everyPointStaysInsideTheUnitBall() {
        for point in KnowledgeGraphLayout.positions(for: sample()).values {
            #expect(point.radius <= 1.0)
            #expect(point.x.isFinite && point.y.isFinite && point.z.isFinite)
        }
    }

    @Test func distinctNodesGetDistinctPositions() {
        let positions = KnowledgeGraphLayout.positions(for: sample())
        for (name, point) in positions {
            for (other, otherPoint) in positions where other != name {
                #expect(
                    point.distance(to: otherPoint) > 0.01,
                    "\(name) and \(other) landed on top of each other")
            }
        }
    }

    @Test func emptyGraphHasNoPositions() {
        #expect(KnowledgeGraphLayout.positions(for: KnowledgeGraphSnapshot()).isEmpty)
    }

    @Test func aSingleNodeSitsAtTheCenter() {
        let snapshot = KnowledgeGraphSnapshot(nodes: [node("Only")], totalEntities: 1)
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        #expect(positions == ["Only": KnowledgeGraphPoint(x: 0, y: 0, z: 0)])
    }

    /// A young graph is mostly unconnected entities — the common case, and the one that would look
    /// worst if repulsion alone decided where they went. They form one evenly filled cloud: distinct
    /// places, spread through a volume rather than pinned to a shell, and centered when they are the
    /// whole picture.
    @Test func isolatedNodesGatherIntoOneCloud() throws {
        let names = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
        let snapshot = KnowledgeGraphSnapshot(
            nodes: names.map { node($0) }, totalEntities: names.count)
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        #expect(positions.count == names.count)
        let points = try names.map { try #require(positions[$0]) }
        for (i, point) in points.enumerated() {
            for other in points[(i + 1)...] {
                #expect(point.distance(to: other) > 0.05, "two loose entities coincide")
            }
        }
        let centroid = KnowledgeGraphPoint(
            x: points.reduce(0) { $0 + $1.x } / Double(points.count),
            y: points.reduce(0) { $0 + $1.y } / Double(points.count),
            z: points.reduce(0) { $0 + $1.z } / Double(points.count))
        #expect(centroid.radius < 0.3, "the cloud is not centered when it is the whole graph")
        // Filled, not hollow: the cloud has members well inside its outer radius.
        let radii = points.map { $0.distance(to: centroid) }
        let outer = try #require(radii.max())
        #expect(try #require(radii.min()) < outer * 0.6, "the loose entities sit on a shell")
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

    /// The connected part of the graph is the structure; the unconnected entities are packed beside
    /// it as a cloud of their own, clear of every group — so a graph that is mostly loose facts still
    /// reads as "here is what's linked, here is what isn't" rather than as undifferentiated scatter,
    /// and from no angle does a loose one sit inside a group it has nothing to do with.
    @Test func theLooseCloudSitsBesideTheConnectedGroups() throws {
        let snapshot = sample()
        let positions = KnowledgeGraphLayout.positions(for: snapshot)
        let hub = Self.ball(in: positions, expecting: 5) { $0 == "Hub" || $0.hasPrefix("Spoke") }
        let pair = Self.ball("Pair", in: positions, expecting: 2)
        let loose = Self.ball(in: positions, expecting: 2) { $0.hasSuffix("Lonely") }
        for name in ["Lonely", "AlsoLonely"] {
            let point = try #require(positions[name])
            #expect(point.distance(to: hub.center) > hub.radius, "\(name) landed inside the hub group")
            #expect(point.distance(to: pair.center) > pair.radius, "\(name) landed inside the pair")
        }
        // And the cloud is a region of its own, not scattered through the structure.
        #expect(loose.center.distance(to: hub.center) > hub.radius + loose.radius)
        #expect(loose.center.distance(to: pair.center) > pair.radius + loose.radius)
    }
}
