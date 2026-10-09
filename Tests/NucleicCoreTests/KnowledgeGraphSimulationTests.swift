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

    private func ball(
        _ prefix: String, in positions: [String: KnowledgeGraphPoint]
    ) -> (center: KnowledgeGraphPoint, radius: Double) {
        KnowledgeGraphLayoutTests.ball(prefix, in: positions)
    }

    // MARK: - Clusters

    /// Gravity pulls each *group's* middle toward the center, not each node — so groups that share
    /// no relation drift apart instead of being stacked into one pit where they interleave. This is
    /// the property that makes a hundred-entity graph legible at all.
    @Test func unrelatedGroupsSettleIntoSeparateRegions() {
        let positions = settled(clustered()).positions
        let balls = ["alpha", "beta", "gamma"].map { ball($0, in: positions) }
        for (i, one) in balls.enumerated() {
            for other in balls[(i + 1)...] {
                let gap = one.center.distance(to: other.center) - one.radius - other.radius
                #expect(gap > 0, "two unrelated groups settled on top of each other")
            }
        }
    }

    /// A group holds together: every member is nearer its own group's middle than any other's, so
    /// no node ends up filed under the wrong cluster.
    @Test func everyNodeStaysWithItsOwnGroup() {
        let positions = settled(clustered()).positions
        let groups = ["alpha", "beta", "gamma"]
        let balls = groups.map { ball($0, in: positions) }
        for (name, point) in positions {
            guard let own = groups.firstIndex(where: { name.hasPrefix($0) }) else { continue }
            for (index, other) in balls.enumerated() where index != own {
                #expect(
                    point.distance(to: balls[own].center) < point.distance(to: other.center),
                    "\(name) settled closer to \(groups[index]) than to its own group")
            }
        }
    }

    /// Entities nothing relates to belong to no group, so they gather in a cloud of their own that
    /// is kept off every group — never shoved into the middle of one, and never wrapped around the
    /// picture as a shell the reader has to look through.
    @Test func looseEntitiesStayClearOfTheGroups() throws {
        let positions = settled(clustered()).positions
        let balls = ["alpha", "beta", "gamma"].map { ball($0, in: positions) }
        for name in ["Loose", "AlsoLoose"] {
            let point = try #require(positions[name])
            for (group, region) in zip(["alpha", "beta", "gamma"], balls) {
                #expect(
                    point.distance(to: region.center) > region.radius,
                    "\(name) was pulled in among \(group)")
            }
        }
    }

    /// The loose cloud is a group like the others: pulled toward the middle so it stays part of the
    /// picture, but not so far that it lands inside the structure.
    @Test func theLooseCloudStaysWithThePicture() throws {
        let sim = settled(clustered())
        let positions = sim.positions
        let extent = positions.values.map(\.radius).max() ?? 0
        for name in ["Loose", "AlsoLoose"] {
            let point = try #require(positions[name])
            #expect(point.radius <= extent * 1.001)
            #expect(point.radius < 2.5, "\(name) drifted away from the picture")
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

    /// Stepping a settled layout must be a no-op, not a slow drift — the view calls `step` again
    /// the moment anything else reheats it.
    @Test func aSettledLayoutDoesNotMove() throws {
        var sim = settled(sample())
        let before = sim.positions
        for _ in 0..<600 { sim.step(1.0 / 60) }
        #expect(sim.positions == before)
    }

    @Test func everythingStaysNearTheUnitBall() throws {
        for point in settled(sample()).positions.values {
            #expect(point.x.isFinite && point.y.isFinite && point.z.isFinite)
            // The view frames whatever extent it finds, so this is a sanity bound on the physics
            // balancing rather than a hard clip: gravity must beat the summed repulsion.
            #expect(point.radius < 2)
        }
    }

    @Test func nodesDoNotPileUp() throws {
        let positions = settled(sample()).positions
        for (name, point) in positions {
            for (other, otherPoint) in positions where other != name {
                #expect(
                    point.distance(to: otherPoint) > 0.05,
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

    /// An observation added to an existing entity resizes its node but must not move the graph.
    ///
    /// A bigger node can be touching a neighbor it used to clear, so the layout is allowed to go
    /// looking — settling for the size the entity has *now* is the whole point of sizing the
    /// physics from the observation count. What it may not do is take the chance to relayout: the
    /// poll comes round every two seconds, and a picture that rearranged itself each time an
    /// observation landed would be unreadable to anyone actually recording something.
    @Test func aCountChangeDoesNotRelayout() throws {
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
        #expect(sim.positions == before, "the poll itself moved something")
        for _ in 0..<600 { sim.step(1.0 / 60) }
        #expect(sim.isSettled, "the layout never came back to rest after a count changed")
        for (name, point) in sim.positions {
            let was = try #require(before[name])
            #expect(
                point.distance(to: was) < 0.05,
                "\(name) travelled because an unrelated entity grew an observation")
        }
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
                #expect(point.distance(to: otherPoint) > 0.01)
            }
        }
    }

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

    /// Settling is not allowed to freeze an overlap in place. The forces cool on a schedule and each
    /// frame only resolves part of an overlap, so a layout that called itself finished the moment
    /// its forces faded would leave whatever interpenetration happened to be left at that instant —
    /// which is exactly the overlap a reader would be looking at.
    @Test func nothingOverlapsOnceItCallsItselfSettled() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = large(80)
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        var frames = 0
        while !sim.isSettled && frames < 3600 {
            sim.step(1.0 / 60)
            frames += 1
        }
        #expect(sim.isSettled, "the layout never came to rest")
        let positions = sim.positions
        for (name, point) in positions {
            let radius = try #require(sim.radius(of: name))
            for (other, otherPoint) in positions where other < name {
                let otherRadius = try #require(sim.radius(of: other))
                #expect(point.distance(to: otherPoint) > radius + otherRadius)
            }
        }
    }

    /// A relation must not pull its ends into each other. The rest length is measured in the two
    /// nodes' own sizes, so the better connected a graph is the *more* room it takes — where a
    /// single rest length shared by the whole graph meant every one of a project's relations was
    /// actively pulling a pair of nodes into overlap.
    @Test func aRelationRestsFurtherApartThanItsEndsAreWide() throws {
        let snapshot = large()
        let sim = settled(snapshot, seconds: 20)
        for edge in snapshot.edges {
            let from = try #require(sim.position(of: edge.from))
            let to = try #require(sim.position(of: edge.to))
            let room = try #require(sim.radius(of: edge.from))
                + #require(sim.radius(of: edge.to))
            #expect(from.distance(to: to) > room, "\(edge.from) → \(edge.to) rests inside its own ends")
        }
    }

    /// Density has to be roughly even across the picture, because the view *fits* whatever extent it
    /// finds into the frame: a layout that peaks in the middle spends the frame twice over, crushing
    /// the middle into a knot while the rim sits empty. Uniform density in a ball would put about a
    /// twenty-seventh of the nodes inside the inner third of the radius; the knot this replaced put
    /// three quarters there.
    @Test func theGraphSpreadsThroughTheFrameInsteadOfKnotting() {
        let positions = settled(large(), seconds: 20).positions
        let radii = positions.values.map(\.radius)
        let extent = radii.max() ?? 1
        let inner = radii.filter { $0 < extent / 3 }.count
        #expect(
            Double(inner) / Double(radii.count) < 0.3,
            "\(inner) of \(radii.count) nodes are packed into the inner third of the picture")
    }

    /// The live layout has to keep using the depth the seed gave it: a graph whose physics let it
    /// collapse onto a plane would lose exactly the room the third axis was added for.
    @Test func theLayoutStaysThreeDimensional() {
        let positions = settled(large(), seconds: 20).positions.values
        let spread = { (axis: (KnowledgeGraphPoint) -> Double) -> Double in
            let values = positions.map(axis)
            return (values.max() ?? 0) - (values.min() ?? 0)
        }
        let x = spread(\.x), y = spread(\.y), z = spread(\.z)
        let widest = max(x, y, z)
        #expect(min(x, y, z) > widest * 0.45, "the layout flattened to \(x) × \(y) × \(z)")
    }

    /// An entity with more recorded about it is drawn bigger, so it has to be *given* more room —
    /// otherwise the renderer draws a sphere over a neighbor the layout thought it had cleared.
    @Test func aWellDocumentedEntityClaimsMoreRoom() throws {
        var sim = KnowledgeGraphSimulation()
        sim.sync(with: snapshot([node("Small", observations: 1), node("Big", observations: 40)]))
        #expect(try #require(sim.radius(of: "Big")) > #require(sim.radius(of: "Small")))
    }

    /// And **degree** counts for more than volume of text. On a relation graph the thing everything
    /// points at is the landmark a reader navigates by, so a hub has to be the bigger sphere even
    /// when a quieter entity has more written about it — that is what lets the shape of a dense
    /// picture be read before a single name is resolved.
    @Test func aHubIsDrawnLargerThanAWellDocumentedLeaf() throws {
        var sim = KnowledgeGraphSimulation()
        sim.sync(with: snapshot(
            [node("Leaf", observations: 12), node("Hub", observations: 1, relations: 12)]))
        #expect(try #require(sim.radius(of: "Hub")) > #require(sim.radius(of: "Leaf")))
    }

    /// Sizes are normalized by their *cubic* mean, so however the sizing rule spreads them the nodes
    /// claim the same total room. That invariant is what lets `Tuning.clusterRadius(size:)` predict a
    /// cluster's extent from its node count alone — change the weighting and the tuning stays valid.
    @Test func theMeanVolumeIsTheSameHoweverSizesAreSpread() {
        let names = (0..<24).map { "n\($0)" }
        let meanCube = { (sim: KnowledgeGraphSimulation) -> Double in
            let radii = names.map { sim.radius(of: $0) ?? 0 }
            return radii.reduce(0) { $0 + $1 * $1 * $1 } / Double(radii.count)
        }
        var flat = KnowledgeGraphSimulation()
        flat.sync(with: snapshot(names.map { node($0) }))
        var spread = KnowledgeGraphSimulation()
        spread.sync(with: snapshot(names.enumerated().map {
            node($1, observations: $0 * 3 + 1, relations: $0)
        }))
        let one = meanCube(flat), other = meanCube(spread)
        #expect(one > 0)
        #expect(abs(one - other) < 0.02 * max(one, other), "\(one) vs \(other)")
    }

    /// A graph of one shape and size settles at about the same extent as any other, so the ratio the
    /// reader actually sees — node size against picture size — is this layout's to set rather than a
    /// side effect of how much the project happens to have recorded.
    @Test func theExtentDoesNotDependOnHowMuchIsRecorded() {
        let spare = large()
        let verbose = snapshot(
            spare.nodes.map {
                node($0.name, type: $0.type, observations: 40, relations: $0.relationCount)
            }, spare.edges)
        let extent = { (s: KnowledgeGraphSimulation) in s.positions.values.map(\.radius).max() ?? 0 }
        let one = extent(settled(spare, seconds: 20)), other = extent(settled(verbose, seconds: 20))
        #expect(abs(one - other) < 0.35 * max(one, other), "\(one) vs \(other)")
    }

    // MARK: - Dragging

    /// Dropping a node into a crowd has to push the crowd aside. Separation is a constraint rather
    /// than a force precisely so that nothing — including the reader — can trade it away.
    @Test func aNodeDroppedIntoACrowdPushesItAside() throws {
        var sim = settled(large(60), seconds: 20)
        let crowd = try #require(sim.position(of: "n20"))
        sim.pin("n59", at: crowd)
        for _ in 0..<(20 * 60) { sim.step(1.0 / 60) }
        let dropped = try #require(sim.position(of: "n59"))
        let radius = try #require(sim.radius(of: "n59"))
        for (name, point) in sim.positions where name != "n59" {
            #expect(
                try dropped.distance(to: point) > radius + #require(sim.radius(of: name)),
                "\(name) was left underneath the node dropped on it")
        }
    }

    @Test func aPinnedNodeStaysWhereItWasPut() throws {
        var sim = settled(sample())
        let target = KnowledgeGraphPoint(x: 0.71, y: -0.33, z: 0.2)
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
        sim.pin("Hub", at: KnowledgeGraphPoint(x: 1.6, y: 1.6, z: -1.2))
        for _ in 0..<180 { sim.step(1.0 / 60) }
        let spokeAfter = try #require(sim.position(of: "SpokeB"))
        #expect(spokeAfter.distance(to: spokeBefore) > 0.1, "the spoke ignored its hub moving")
    }

    /// A pin survives the poll that lands mid-drag — it is tracked by name, not by array index.
    @Test func pinsSurviveAGraphChange() throws {
        var sim = settled(sample())
        let target = KnowledgeGraphPoint(x: -0.4, y: 0.5, z: 0.1)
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
        sim.pin("SpokeC", at: KnowledgeGraphPoint(x: 1.5, y: 0, z: 0))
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
        sim.pin("Hub", at: KnowledgeGraphPoint(x: 1.9, y: 1.9, z: 0))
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
        #expect(sim.position(of: "Only") == KnowledgeGraphPoint(x: 0, y: 0, z: 0))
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
        #expect(point.x.isFinite && point.y.isFinite && point.z.isFinite)
    }

    /// Two entities seeded at exactly the same spot have no direction to separate along; the
    /// softened repulsion has to give them one instead of dividing by zero.
    @Test func coincidentNodesPushApartFinitely() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = KnowledgeGraphSnapshot(
            nodes: [node("A"), node("B")], totalEntities: 2)
        sim.sync(with: snapshot, seed: [
            "A": KnowledgeGraphPoint(x: 0, y: 0, z: 0), "B": KnowledgeGraphPoint(x: 0, y: 0, z: 0),
        ])
        for _ in 0..<600 { sim.step(1.0 / 60) }
        let a = try #require(sim.position(of: "A")), b = try #require(sim.position(of: "B"))
        #expect(a.radius.isFinite && b.radius.isFinite)
        #expect(a.distance(to: b) > 0.05)
    }

    /// A frame that arrives late — a stalled run loop, a window that was just unhidden — must not
    /// integrate one enormous jump and detonate the layout.
    @Test func aHugeFrameTimeIsClamped() throws {
        var sim = KnowledgeGraphSimulation()
        let snapshot = sample()
        sim.sync(with: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        for _ in 0..<20 { sim.step(5) }
        for point in sim.positions.values {
            #expect(point.x.isFinite && point.y.isFinite && point.z.isFinite)
            #expect(point.radius < 4)
        }
    }
}
