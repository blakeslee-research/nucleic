import Foundation
import Testing
import HydrangeaTestSupport

@testable import NucleicCore

/// The live layout. Three properties carry the whole feature: it **settles** (a graph view that
/// never stops moving is unusable), it **survives a poll** (the viewer re-reads the store every two
/// seconds, and the picture must not jump when nothing structural changed), and it stays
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

    // MARK: - Clusters

    /// The whole reason for the cooling schedule: damping alone lets a frustrated graph shiver
    /// forever, and a view that never stops redrawing is both unreadable and a battery leak.
    @Test func theLayoutComesToRest() {
        var sim = KnowledgeGraphSimulation()
        let snapshot = sample()
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        #expect(!sim.isSettled)
        for _ in 0..<(12 * 60) { sim.step(1.0 / 60) }
        #expect(sim.isSettled)
        #expect(sim.energy < 0.01)
    }

    // MARK: - Polling

    // MARK: - Room

    /// A graph the size a real project reaches: one big well-connected component, a few small ones,
    /// and a loose remainder. Built by index rather than at random, so it is the same graph on every
    /// run and a failure here can be reproduced.
    private func large(_ count: Int = 120) -> KnowledgeGraphSnapshot {
        var nodes: [KnowledgeGraphSnapshot.Node] = []
        var edges: [KnowledgeGraphSnapshot.Edge] = []
        let connected = count * 3 / 4
        for i in 0..<count {
            nodes.append(node("n\(i)", type: i % 2 == 0 ? "component" : "gotcha", observations: 1 + i % 17))
        }
        for i in 1..<connected {
            // A tree, plus a chord every few nodes: a graph with cycles, which is what makes a
            // component hard to lay out rather than merely large.
            edges.append(edge("n\(i / 3)", "n\(i)"))
            if i % 7 == 0 { edges.append(edge("n\(i)", "n\(i / 11)", "leans_on")) }
        }
        return snapshot(nodes, edges)
    }

    /// The property the whole layout exists for: two nodes never cover each other, whatever the
    /// graph. Checked on a graph big enough that the picture is fitted to the frame at a scale where
    /// spacing has to be *earned* — the failure this replaced put three quarters of the nodes into a
    /// central knot where thousands of pairs overlapped.
    @Test func noTwoNodesOverlap() throws {
        let sim = settled(large(), seconds: 20)
        let positions = sim.positions
        for (name, point) in positions {
            let radius = try #require(sim.radius(of: name))
            for (other, otherPoint) in positions where other < name {
                let otherRadius = try #require(sim.radius(of: other))
                #expect(
                    point.distance(to: otherPoint) > radius + otherRadius,
                    "\(name) and \(other) overlap")
            }
        }
    }

    // MARK: - Dragging

    // MARK: - Degenerate graphs

}
