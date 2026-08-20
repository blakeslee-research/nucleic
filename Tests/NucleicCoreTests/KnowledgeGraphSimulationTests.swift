import Foundation
import Testing

@testable import NucleicCore

/// The live canvas layout. Three properties carry the whole feature: it **settles** (a graph view
/// that never stops moving is unusable), it **survives a poll** (the viewer re-reads the store every
/// two seconds, and the picture must not jump when nothing structural changed), and it stays
/// **deterministic** for the same reason `KnowledgeGraphLayout` does.
@Suite("KnowledgeGraphSimulation — magnetic layout")
struct KnowledgeGraphSimulationTests {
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

    /// A hub with four spokes, a detached pair, and two isolated nodes — the same shape the one-shot
    /// layout's tests use.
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

    /// A snapshot from parts, with the totals filled in to match.
    private func snapshot(
        _ nodes: [KnowledgeGraphSnapshot.Node], _ edges: [KnowledgeGraphSnapshot.Edge] = []
    ) -> KnowledgeGraphSnapshot {
        KnowledgeGraphSnapshot(
            nodes: nodes, edges: edges, totalEntities: nodes.count, totalRelations: edges.count,
            totalObservations: nodes.reduce(0) { $0 + $1.observationCount })
    }

    /// A simulation seeded from the deterministic layout, stepped for `seconds` of frames.
    private func settled(
        _ snapshot: KnowledgeGraphSnapshot, seconds: Double = 12
    ) -> KnowledgeGraphSimulation {
        var sim = KnowledgeGraphSimulation()
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        for _ in 0..<Int(seconds * 60) { sim.step(1.0 / 60) }
        return sim
    }

    /// Three unrelated groups plus two loose entities, the shape a real project's graph has.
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
        return snapshot(nodes, edges)
    }

    private func disc(
        _ prefix: String, in positions: [String: KnowledgeGraphPoint]
    ) -> (center: KnowledgeGraphPoint, radius: Double) {
        let members = positions.filter { $0.key.hasPrefix(prefix) }.map(\.value)
        #expect(members.count == 6)
        let center = KnowledgeGraphPoint(
            x: members.reduce(0) { $0 + $1.x } / Double(max(members.count, 1)),
            y: members.reduce(0) { $0 + $1.y } / Double(max(members.count, 1)))
        return (center, members.reduce(0.0) { max($0, distance($1, center)) })
    }

    private func distance(_ a: KnowledgeGraphPoint, _ b: KnowledgeGraphPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    // MARK: - Clusters

    /// Gravity pulls each *group's* middle toward the center, not each node — so groups that share
    /// no relation drift apart instead of being stacked into one pit where they interleave. This is
    /// the property that makes a hundred-entity graph legible at all.
    @Test func unrelatedGroupsSettleIntoSeparatePatches() {
        let positions = settled(clustered()).positions
        let discs = ["alpha", "beta", "gamma"].map { disc($0, in: positions) }
        for (i, one) in discs.enumerated() {
            for other in discs[(i + 1)...] {
                let gap = distance(one.center, other.center) - one.radius - other.radius
                #expect(gap > 0, "two unrelated groups settled on top of each other")
            }
        }
    }

    /// A group holds together: every member is nearer its own group's middle than any other's, so
    /// no node ends up filed under the wrong cluster.
    @Test func everyNodeStaysWithItsOwnGroup() {
        let positions = settled(clustered()).positions
        let groups = ["alpha", "beta", "gamma"]
        let discs = groups.map { disc($0, in: positions) }
        for (name, point) in positions {
            guard let own = groups.firstIndex(where: { name.hasPrefix($0) }) else { continue }
            for (index, other) in discs.enumerated() where index != own {
                #expect(
                    distance(point, discs[own].center) < distance(point, other.center),
                    "\(name) settled closer to \(groups[index]) than to its own group")
            }
        }
    }

    /// Entities nothing relates to belong to no group, so they are parked outside whatever the
    /// groups occupy rather than shoved into the middle of one.
    @Test func looseEntitiesSitOutsideTheGroups() throws {
        let positions = settled(clustered()).positions
        let clustersExtent = positions
            .filter { !$0.key.hasPrefix("Loose") && !$0.key.hasPrefix("AlsoLoose") }
            .reduce(0.0) { max($0, $1.value.radius) }
        for name in ["Loose", "AlsoLoose"] {
            let point = try #require(positions[name])
            #expect(point.radius > clustersExtent, "\(name) was pulled in among the groups")
        }
    }

    @Test func everyNodeGetsAPosition() {
        let sim = settled(sample(), seconds: 1)
        #expect(sim.nodeCount == 9)
        for name in sample().nodes.map(\.name) {
            #expect(sim.position(of: name) != nil, "\(name) has no position")
        }
    }

    /// The whole reason for the cooling schedule: damping alone lets a frustrated graph shiver
    /// forever, and a canvas that never stops redrawing is both unreadable and a battery leak.
    @Test func theLayoutComesToRest() {
        var sim = KnowledgeGraphSimulation()
        let snapshot = sample()
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        #expect(!sim.isSettled)
        for _ in 0..<(12 * 60) { sim.step(1.0 / 60) }
        #expect(sim.isSettled)
        #expect(sim.energy < 0.01)
    }

    /// Stepping a settled layout must be a no-op, not a slow drift — the canvas calls `step` again
    /// the moment anything else reheats it.
    @Test func aSettledLayoutDoesNotMove() throws {
        var sim = settled(sample())
        let before = sim.positions
        for _ in 0..<600 { sim.step(1.0 / 60) }
        #expect(sim.positions == before)
    }

    @Test func everythingStaysNearTheUnitDisc() throws {
        for point in settled(sample()).positions.values {
            #expect(point.x.isFinite && point.y.isFinite)
            // The view frames whatever extent it finds, so this is a sanity bound on the physics
            // balancing rather than a hard clip: gravity must beat the summed repulsion.
            #expect(point.radius < 2)
        }
    }

    @Test func nodesDoNotPileUp() throws {
        let positions = settled(sample()).positions
        for (name, point) in positions {
            for (other, otherPoint) in positions where other != name {
                let dx = point.x - otherPoint.x, dy = point.y - otherPoint.y
                #expect(
                    (dx * dx + dy * dy).squareRoot() > 0.05,
                    "\(name) and \(other) landed on top of each other")
            }
        }
    }

    /// Same graph in, same picture out — the store's row order must not be visible in the result,
    /// or two windows on one project would disagree.
    @Test func rowOrderDoesNotChangeTheResult() {
        let snapshot = sample()
        let shuffled = KnowledgeGraphSnapshot(
            nodes: snapshot.nodes.reversed(), edges: snapshot.edges.reversed(),
            totalEntities: snapshot.totalEntities, totalRelations: snapshot.totalRelations,
            totalObservations: snapshot.totalObservations)
        #expect(settled(shuffled).positions == settled(snapshot).positions)
    }

    @Test func repeatedRunsAgree() {
        let snapshot = sample()
        let first = settled(snapshot).positions
        for _ in 0..<3 { #expect(settled(snapshot).positions == first) }
    }

    // MARK: - Polling

    /// The two-second poll's core requirement: a refresh that changed nothing must leave both the
    /// picture and the cooling schedule exactly where they were.
    @Test func anIdenticalSnapshotChangesNothing() {
        let snapshot = sample()
        var sim = settled(snapshot)
        let before = sim.positions
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        #expect(sim.positions == before)
        #expect(sim.isSettled, "an unchanged poll must not restart the animation")
    }

    /// An observation added to an existing entity resizes its badge but must not move the graph.
    @Test func aCountChangeDoesNotRelayout() {
        var sim = settled(sample())
        let before = sim.positions
        let grown = snapshot(
            sample().nodes.map { existing in
                existing.name == "Hub"
                    ? node("Hub", observations: existing.observationCount + 3, relations: 4)
                    : existing
            },
            sample().edges)
        sim.sync(with: grown, seed: KnowledgeGraphLayout.positions(for: grown))
        #expect(sim.positions == before)
        #expect(sim.isSettled)
    }

    /// A new entity keeps everyone else where they were and reheats so the neighborhood makes room.
    @Test func aNewEntityJoinsWithoutMovingTheRest() throws {
        var sim = settled(sample())
        let before = sim.positions
        let grown = snapshot(
            sample().nodes + [node("Newcomer", type: "reference", relations: 1)],
            sample().edges + [edge("Hub", "Newcomer", "documents")])
        sim.sync(with: grown, seed: KnowledgeGraphLayout.positions(for: grown))

        #expect(sim.nodeCount == 10)
        #expect(!sim.isSettled, "a new entity has to be settled in")
        for (name, point) in before {
            #expect(sim.position(of: name) == point, "\(name) moved on the poll that added a node")
        }
        let newcomer = try #require(sim.position(of: "Newcomer"))
        #expect(newcomer.radius.isFinite)
    }

    /// A deleted entity takes its springs with it and leaves the survivors alone.
    @Test func aRemovedEntityLeavesTheRestInPlace() {
        var sim = settled(sample())
        let before = sim.positions
        let shrunk = snapshot(sample().nodes.filter { $0.name != "Lonely" }, sample().edges)
        sim.sync(with: shrunk, seed: KnowledgeGraphLayout.positions(for: shrunk))
        #expect(sim.nodeCount == 8)
        #expect(sim.position(of: "Lonely") == nil)
        for (name, point) in before where name != "Lonely" {
            #expect(sim.position(of: name) == point)
        }
    }

    /// Positions arrive one `await` after the snapshot, so a sync with no seed at all has to place
    /// its nodes somewhere sane rather than stacking them on the origin.
    @Test func syncingWithoutASeedStillSeparatesEverything() {
        var sim = KnowledgeGraphSimulation()
        sim.sync(with: sample())
        let positions = sim.positions
        #expect(positions.count == 9)
        for (name, point) in positions {
            #expect(point.radius > 0.1, "\(name) started at the origin")
            for (other, otherPoint) in positions where other != name {
                let dx = point.x - otherPoint.x, dy = point.y - otherPoint.y
                #expect((dx * dx + dy * dy).squareRoot() > 0.01)
            }
        }
    }

    // MARK: - Dragging

    @Test func aPinnedNodeStaysWhereItWasPut() throws {
        var sim = settled(sample())
        let target = KnowledgeGraphPoint(x: 0.71, y: -0.33)
        sim.pin("SpokeA", at: target)
        #expect(sim.isPinned("SpokeA"))
        #expect(sim.pinnedNames == ["SpokeA"])
        for _ in 0..<600 { sim.step(1.0 / 60) }
        #expect(try #require(sim.position(of: "SpokeA")) == target)
    }

    /// Dragging one node has to disturb its neighbors, or the drag says nothing about the graph.
    @Test func draggingAHubPullsItsNeighborhood() throws {
        var sim = settled(sample())
        let spokeBefore = try #require(sim.position(of: "SpokeB"))
        sim.pin("Hub", at: KnowledgeGraphPoint(x: 1.6, y: 1.6))
        for _ in 0..<180 { sim.step(1.0 / 60) }
        let spokeAfter = try #require(sim.position(of: "SpokeB"))
        let dx = spokeAfter.x - spokeBefore.x, dy = spokeAfter.y - spokeBefore.y
        #expect((dx * dx + dy * dy).squareRoot() > 0.1, "the spoke ignored its hub moving")
    }

    /// A pin survives the poll that lands mid-drag — it is tracked by name, not by array index.
    @Test func pinsSurviveAGraphChange() throws {
        var sim = settled(sample())
        let target = KnowledgeGraphPoint(x: -0.4, y: 0.5)
        sim.pin("PairLeft", at: target)
        // An entity sorting *before* the pinned one, so a naive index-based pin would slip.
        let grown = snapshot(
            sample().nodes + [node("Aardvark", type: "component")], sample().edges)
        sim.sync(with: grown, seed: KnowledgeGraphLayout.positions(for: grown))
        #expect(sim.isPinned("PairLeft"))
        for _ in 0..<300 { sim.step(1.0 / 60) }
        #expect(try #require(sim.position(of: "PairLeft")) == target)
    }

    @Test func releasingHandsANodeBackToThePhysics() throws {
        var sim = settled(sample())
        sim.pin("SpokeC", at: KnowledgeGraphPoint(x: 1.5, y: 0))
        for _ in 0..<120 { sim.step(1.0 / 60) }
        let held = try #require(sim.position(of: "SpokeC"))
        sim.unpinAll()
        #expect(sim.pinnedNames.isEmpty)
        for _ in 0..<600 { sim.step(1.0 / 60) }
        let released = try #require(sim.position(of: "SpokeC"))
        #expect(released != held, "a released node should be pulled back toward its hub")
        #expect(released.radius < held.radius)
    }

    @Test func resetReturnsToTheDeterministicLayout() {
        let snapshot = sample()
        var sim = settled(snapshot)
        sim.pin("Hub", at: KnowledgeGraphPoint(x: 1.9, y: 1.9))
        for _ in 0..<120 { sim.step(1.0 / 60) }
        sim.reset(to: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        #expect(sim.pinnedNames.isEmpty)
        #expect(!sim.isSettled)
        #expect(sim.positions == KnowledgeGraphLayout.positions(for: snapshot))
    }

    // MARK: - Degenerate graphs

    @Test func anEmptyGraphIsSettledAndSteppable() {
        var sim = KnowledgeGraphSimulation()
        sim.sync(with: KnowledgeGraphSnapshot())
        #expect(sim.isEmpty)
        #expect(sim.isSettled)
        sim.step(1.0 / 60)
        #expect(sim.positions.isEmpty)
    }

    @Test func aSingleNodeIsSettled() {
        var sim = KnowledgeGraphSimulation()
        let snapshot = KnowledgeGraphSnapshot(nodes: [node("Only")], totalEntities: 1)
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        #expect(sim.isSettled)
        sim.step(1.0 / 60)
        #expect(sim.position(of: "Only") == KnowledgeGraphPoint(x: 0, y: 0))
    }

    /// A self-relation is the only edge one entity can own; it must not become a zero-length spring
    /// that divides by its own length.
    @Test func aSelfRelationIsIgnored() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = KnowledgeGraphSnapshot(
            nodes: [node("Recursive", relations: 1), node("Other")],
            edges: [edge("Recursive", "Recursive", "supersedes")],
            totalEntities: 2, totalRelations: 1)
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        for _ in 0..<600 { sim.step(1.0 / 60) }
        let point = try #require(sim.position(of: "Recursive"))
        #expect(point.x.isFinite && point.y.isFinite)
    }

    /// Two entities seeded at exactly the same spot have no direction to separate along; the
    /// softened repulsion has to give them one instead of dividing by zero.
    @Test func coincidentNodesPushApartFinitely() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = KnowledgeGraphSnapshot(
            nodes: [node("A"), node("B")], totalEntities: 2)
        sim.sync(with: snapshot, seed: [
            "A": KnowledgeGraphPoint(x: 0, y: 0), "B": KnowledgeGraphPoint(x: 0, y: 0),
        ])
        for _ in 0..<600 { sim.step(1.0 / 60) }
        let a = try #require(sim.position(of: "A")), b = try #require(sim.position(of: "B"))
        #expect(a.x.isFinite && a.y.isFinite && b.x.isFinite && b.y.isFinite)
        let dx = a.x - b.x, dy = a.y - b.y
        #expect((dx * dx + dy * dy).squareRoot() > 0.05)
    }

    /// A frame that arrives late — a stalled run loop, a window that was just unhidden — must not
    /// integrate one enormous jump and detonate the layout.
    @Test func aHugeFrameTimeIsClamped() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = sample()
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        for _ in 0..<20 { sim.step(5) }
        for point in sim.positions.values {
            #expect(point.x.isFinite && point.y.isFinite)
            #expect(point.radius < 4)
        }
    }
}
