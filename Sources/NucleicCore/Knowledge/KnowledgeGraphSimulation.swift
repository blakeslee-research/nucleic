import Foundation

/// The knowledge graph viewer's **live** layout: nodes as spheres of a real size that cannot be
/// pushed through one another, relations as springs with a rest length measured in those sizes, and
/// a cooling schedule that brings the whole thing to rest.
///
/// It works in three dimensions. A few hundred entities with a few hundred relations between them
/// do not fit on a plane at any density a reader can follow: however carefully a flat layout spends
/// its area, the room for keeping nodes apart grows only as the square of the picture's size, and a
/// project's graph outgrows it. A volume grows as the cube — and, just as important, a reader can
/// *turn* it, so what is in front of what changes with the angle instead of being fixed by whichever
/// node happened to draw last. The renderer's job is to make that turning cheap; this layout's job is
/// to give it something worth turning.
///
/// The picture is organized around **clusters** — the graph's communities, which
/// `KnowledgeGraphCommunities` subdivides out of its connected components. Gravity acts on a
/// cluster's centroid rather than on each of its nodes, each cluster is held inside a ball of its
/// own, and those balls are kept off one another. So a related group is placed as a whole and
/// keeps its own ground, instead of every node being drawn to one central pit where unrelated groups
/// interleave into a hairball. Entities nothing relates to are gathered into one **loose cloud** and
/// positioned the same way — a ball of their own, kept off the connected groups — rather than being
/// parked on a shell around everything, which in a volume would cage the structure from every angle.
///
/// **Every node has a radius, and no two may overlap.** That is the property that makes a large
/// graph readable, and it is a *constraint* rather than a force: overlaps are resolved by moving the
/// nodes apart directly, so nothing — not gravity, not a cluster pulling itself together, not the
/// reader dragging a node into a crowd — can trade separation away for a better balance elsewhere.
/// A soft repulsion cannot promise that, because it is always one strong enough opposing force away
/// from losing. See ``step(_:)``.
///
/// Sizes are what the rest of the tuning is derived from, because the view **fits whatever extent
/// it finds into the frame**. That makes absolute distance meaningless — only the ratio of node
/// spacing to the graph's overall extent survives the fit — so the layout is built to spend the
/// volume evenly: nodes are separated in proportion to how big they are drawn, and a cluster is held
/// in a ball just large enough to hold its members at that separation, with no pull toward its middle
/// once they are inside it. A layout whose density peaks in the center wastes the frame twice over,
/// squeezing the middle into an unreadable knot while the rim sits empty.
///
/// `KnowledgeGraphLayout` next door answers "where does this graph go?" in one shot, deterministically,
/// and it stays the seed for this — a picture that started from random noise and settled somewhere
/// new on every window open would be unreadable. What it cannot do is *respond*: dragging a node,
/// adding an entity, or pulling a cluster apart to read it are all questions about a graph that is
/// still moving. So this holds the same forces as an integrator that is stepped a frame at a time,
/// keeps whatever positions it already had across a poll, and settles to rest when nobody is touching
/// it.
///
/// State is arrays indexed in parallel, not a dictionary of structs: `step` is O(N²) in the node
/// count and runs up to 60 times a second on the main actor, so the hot loop reads flat `Double`
/// storage and does no hashing.
public struct KnowledgeGraphSimulation: Sendable {
    /// The physical constants, in the layout's unit space (origin at center, drawable ball radius 1).
    ///
    /// Almost all of them are derived from ``nodeRadius`` rather than fixed, because the only thing
    /// that makes a graph readable is the *ratio* between how far apart nodes sit and how big they
    /// are drawn — a constant that suits nine nodes leaves five hundred in a hairball.
    public struct Tuning: Sendable {
        /// Radius of a typical node, in unit space. Shrinks with the node count so that a graph of
        /// any size settles at about the same overall extent, which is what keeps the *ratio* the
        /// view actually shows — node size against picture size — under this layout's control
        /// rather than at the mercy of how much the project has recorded.
        public var nodeRadius: Double
        /// Clear space between two touching nodes, as a multiple of their radii. Above 1, so a node
        /// has room around it for its highlight ring and for the arrowheads of its relations rather
        /// than merely failing to overlap its neighbor.
        public var separation: Double
        /// Long-range repulsion, as the acceleration two typical nodes exert on each other at
        /// ``contactDistance``. This is what pushes unrelated clusters apart and spreads a cluster's
        /// own members evenly through the ball it is held in; the short-range work of keeping two
        /// nodes off each other is a constraint, not this.
        public var repulsion: Double
        /// Spring stiffness — acceleration per unit of stretch beyond a relation's rest length.
        /// Scaled as `1/contactDistance` so a spring stretched by one rest length always pulls about
        /// as hard as repulsion pushes at that distance, whatever the graph's size. A fixed number
        /// would make relations nearly weightless in a big graph, where every length is small.
        public var stiffness: Double
        /// Pull toward the origin, applied to a **cluster's centroid** rather than to each of its
        /// nodes — the difference between "everything gravitates to the middle" and "each connected
        /// group is positioned as a whole". Repulsion alone has no upper bound on how far a sparse
        /// graph can spread, so this is what packs the clusters against each other; it scales with
        /// the node count because the outward push a rim node feels is the sum over every other node.
        public var gravity: Double
        /// How firmly two groups are kept off each other, as acceleration per unit that their balls
        /// overlap. Gravity wants every group in the same place — the middle — and only this stops
        /// the unrelated ones settling on top of one another there. Applied to whole clusters, so
        /// groups slide past each other instead of interleaving their members.
        public var separationStiffness: Double
        /// How firmly a cluster is held inside its own ball. Applied **only outside** that ball: a
        /// node in the interior feels nothing pulling it to the middle, which is exactly what leaves
        /// the interior evenly spread instead of peaked. Read the radius from ``clusterRadius(size:)``.
        public var containment: Double
        /// Velocity retained per second of simulated time — the inertia that makes a dragged
        /// cluster swing rather than snap.
        public var damping: Double
        /// Speed cap, in units per second. A pair that starts coincident would otherwise take one
        /// enormous step and fling itself off the picture.
        public var speedLimit: Double

        /// Share of a cluster's ball filled by its nodes' ``separation``-spheres. Under the ~0.64 of
        /// a random close packing of equal spheres: the gaps a reader needs to follow a relation
        /// from one node to the next are already in ``separation``, so leaving *more* slack here
        /// would only spread the cluster out — and since the view fits whatever extent it finds, a
        /// cluster spread out is a cluster drawn smaller, not one drawn with more room.
        static let fill = 0.55

        /// How much of an overlap is corrected per frame, as a share of the depth. Slightly over 1
        /// — over-relaxation, to push a jammed cluster apart in fewer frames. Safe here because the
        /// constraint is one-sided: separating a pair by a little more than they overlapped leaves
        /// them merely apart, with nothing pulling them back to bounce off, so overshooting costs a
        /// touch of extra room rather than a permanent shiver.
        static let collisionRelaxation = 1.4

        /// The closest two typical nodes are allowed to get, center to center.
        public var contactDistance: Double { 2 * separation * nodeRadius }

        /// The ball a component of `m` nodes needs: enough volume to hold `m` nodes at
        /// ``separation``, which by construction is the extent the collision constraint would settle
        /// at anyway. The wall and the constraint therefore agree instead of fighting — a wall drawn
        /// tighter than its contents would be pushed through and buzz there forever.
        public func clusterRadius(size: Int) -> Double {
            separation * nodeRadius * cbrt(Double(max(size, 1)) / Self.fill)
        }

        /// Constants scaled for a graph of `nodeCount` nodes.
        public static func forNodeCount(_ nodeCount: Int) -> Tuning {
            let count = Double(max(nodeCount, 1))
            let separation = 1.25
            // Chosen to make `clusterRadius(size: nodeCount) == 1`: a graph that is one big
            // connected component settles at just about the unit ball the view is built around,
            // whatever its size, and a sparser one at less.
            let radius = cbrt(Self.fill) / (separation * cbrt(count))
            let contact = 2 * separation * radius
            let repulsion = 2.6 * contact * contact
            // What it takes to hold a wall against every other node pushing outward at once: the
            // summed repulsion a rim node feels grows with the count, so the walls must too.
            let wall = 5.7 * repulsion * count
            return Tuning(
                nodeRadius: radius,
                separation: separation,
                repulsion: repulsion,
                stiffness: 3.2 / contact,
                // Balances the summed repulsion at roughly unit radius, so the picture stays about
                // the size of the ball the view is built around whatever the graph's size — and, in
                // a graph of many small components, holds them together against the separation that
                // keeps them off each other.
                gravity: wall / 3,
                // Firmer than gravity, so a group's own boundary decides its size and gravity only
                // decides where it sits.
                separationStiffness: wall,
                containment: wall,
                damping: 0.015,
                speedLimit: 4)
        }
    }

    /// Cooling, borrowed from d3-force: every force is scaled by `alpha`, which decays toward zero,
    /// so the layout is *guaranteed* to come to rest instead of relying on damping to eventually win
    /// against a frustrated graph that would otherwise shiver forever. Scaling all the forces
    /// together slows the approach without moving the equilibrium the layout is approaching.
    ///
    /// Rate is per second rather than per tick so the settle takes the same wall-clock time on a
    /// 60 Hz display and a 120 Hz one.
    private static let alphaMin = 0.002
    private static let alphaDecayPerSecond = 1.15
    /// What a drag or a graph change reheats to. A full reset starts from 1; a nudge starts lower,
    /// so releasing a node re-settles its neighborhood without re-flinging the whole graph.
    public static let nudgeAlpha = 0.4

    private var alpha: Double = 1

    private var names: [String] = []
    private var index: [String: Int] = [:]
    private var xs: [Double] = []
    private var ys: [Double] = []
    private var zs: [Double] = []
    private var vxs: [Double] = []
    private var vys: [Double] = []
    private var vzs: [Double] = []
    /// Each node's radius in unit space. A node with a lot recorded about it is drawn bigger, so it
    /// claims more room; the renderer reads these back to size its spheres, which is what makes "no
    /// two nodes overlap" a statement about the picture and not just about the physics.
    private var radii: [Double] = []
    /// Per-node repulsion weight: the node's volume relative to a typical one, so a big node pushes
    /// as much harder as it is bigger.
    private var charges: [Double] = []
    /// Nodes the user has parked: physics reads them (their neighbors still respond) but never moves
    /// them. Index-based, remapped by `sync` when the node set changes.
    private var pinned: Set<Int> = []
    private var springs: [(a: Int, b: Int)] = []
    /// Which cluster each node belongs to — the connected components of the relation graph, with
    /// every loose entity sharing the cloud cluster. Recomputed by `sync`, since one added or
    /// removed relation can merge two clusters or split one.
    private var clusters: [Int] = []
    /// Node count per cluster, indexed by cluster id.
    private var clusterSizes: [Int] = []
    /// `tuning.clusterRadius(size:)` per cluster, precomputed so the hot loop doesn't take a cube
    /// root per node per frame.
    private var clusterRadii: [Double] = []
    /// The cluster the loose entities share, when there are any. Always the last id.
    private var cloudCluster: Int?
    private var tuning = Tuning.forNodeCount(0)
    /// The deepest overlap the last step found, in unit space. Keeps the layout stepping past the
    /// end of the cooling schedule until nothing is overlapping — see ``isSettled``.
    private var penetration: Double = 0

    /// Total kinetic energy of the last step. Not the settling test — that is `alpha` — but a
    /// useful read on how vigorously the layout is still moving.
    public private(set) var energy: Double = 0

    public init() {}

    public var isEmpty: Bool { names.isEmpty }

    /// True once the layout has stopped moving. The view stops stepping — and stops redrawing —
    /// while this holds, which is why an idle viewer costs nothing.
    ///
    /// Cooling alone is not enough to call it finished: the forces fade out on a schedule, but each
    /// frame only corrects part of an overlap, so stopping the moment `alpha` bottomed out would
    /// freeze whatever interpenetration happened to be left — and leave the reader looking at
    /// exactly the overlap this layout exists to prevent. The extra frames are cheap, since with the
    /// forces cooled to nothing they resolve geometrically and stop within a few of them.
    public var isSettled: Bool {
        names.count < 2 || (alpha <= Self.alphaMin && penetration <= tuning.nodeRadius * 0.02)
    }

    public var nodeCount: Int { names.count }

    /// Nodes the user parked, by name — the view marks them and offers to release them.
    public var pinnedNames: Set<String> {
        Set(pinned.compactMap { $0 < names.count ? names[$0] : nil })
    }

    public func position(of name: String) -> KnowledgeGraphPoint? {
        guard let i = index[name] else { return nil }
        return KnowledgeGraphPoint(x: xs[i], y: ys[i], z: zs[i])
    }

    /// The room this node was given, in unit space — the radius no neighbor's own sphere is allowed
    /// inside. The renderer draws spheres no larger than this, so what the physics guarantees is
    /// what the reader sees.
    public func radius(of name: String) -> Double? {
        guard let i = index[name] else { return nil }
        return radii[i]
    }

    public func isPinned(_ name: String) -> Bool {
        guard let i = index[name] else { return false }
        return pinned.contains(i)
    }

    /// Which group this node was laid out in — a community, or the loose cloud, which is always the
    /// last id. The viewer reads it to caption the groups: a picture of separated lobes is only
    /// readable if the reader can be told what each lobe is.
    public func cluster(of name: String) -> Int? {
        guard let i = index[name], i < clusters.count else { return nil }
        return clusters[i]
    }

    /// How many groups the nodes fall into, the loose cloud included.
    public var clusterCount: Int { clusterSizes.count }

    /// True for the loose cloud — the entities nothing relates to, which share the last cluster.
    /// It is a bag rather than a group, so it gets no caption.
    public func isCloud(_ cluster: Int) -> Bool { cluster == cloudCluster }

    /// The radius of a typical node at this graph's size — what ``radius(of:)`` is a multiple of.
    /// A renderer that caps how big a node may be drawn keeps the *ratio* between nodes by
    /// scaling its cap with `radius(of:) / typicalNodeRadius`.
    public var typicalNodeRadius: Double { tuning.nodeRadius }

    /// Every node's current place. For callers that want the whole map at once (drawing edges).
    public var positions: [String: KnowledgeGraphPoint] {
        var result: [String: KnowledgeGraphPoint] = [:]
        result.reserveCapacity(names.count)
        for (i, name) in names.enumerated() {
            result[name] = KnowledgeGraphPoint(x: xs[i], y: ys[i], z: zs[i])
        }
        return result
    }

    /// The nodes in their canonical order, with positions and radii, for a renderer that wants to
    /// walk them without building a dictionary sixty times a second.
    public func forEachNode(_ body: (_ name: String, _ position: KnowledgeGraphPoint, _ radius: Double) -> Void) {
        for i in names.indices {
            body(names[i], KnowledgeGraphPoint(x: xs[i], y: ys[i], z: zs[i]), radii[i])
        }
    }

    // MARK: - Graph changes

    /// How much bigger than a typical node an entity is drawn.
    ///
    /// **Degree first, then how much is recorded.** A hub is what a reader navigates a relation
    /// graph by — the entity everything points at is the landmark, and the same rank order already
    /// decides which nodes keep their captions (see `KnowledgeGraphLabels`). Drawing hubs bigger is
    /// what lets a dense picture be read at a glance: the shape of the graph is legible from the
    /// sizes alone, before a single name is resolved. Observation count still counts, at about half
    /// the weight, so a well-documented leaf is not invisible next to a bare connector.
    ///
    /// Both terms are square-root flattened — a 40-relation hub is bigger than a 4-relation one
    /// without being ten times the size — and the sum is capped, or one outlier would claim a
    /// quarter of the picture. Normalized to a mean of 1 by `sync`, which is what lets
    /// ``Tuning/clusterRadius(size:)`` predict a cluster's extent from its node count alone.
    private static func sizeScale(observationCount: Int, relationCount: Int) -> Double {
        1 + min(
            0.62,
            Double(relationCount).squareRoot() * 0.13
                + Double(observationCount).squareRoot() * 0.055)
    }

    /// Adopt a new snapshot, keeping as much of the current picture as still applies.
    ///
    /// Entities that survived the poll keep the exact positions and velocities they had — the whole
    /// point of a live layout is that a two-second refresh which changed one observation count does
    /// not rearrange the picture. New entities start at `seed`, which callers pass in from
    /// `KnowledgeGraphLayout.positions(for:)`: an entity an agent just wrote appears where the
    /// one-shot layout would have put it and then eases into the live picture rather than flying in
    /// from the origin.
    ///
    /// The seed is a parameter rather than something this computes because that layout is
    /// O(iterations · N²) — the viewer already runs it off the main actor, and stepping the physics
    /// must stay cheap enough to do sixty times a second on it.
    public mutating func sync(
        with snapshot: KnowledgeGraphSnapshot, seed: [String: KnowledgeGraphPoint] = [:]
    ) {
        let previousNames = names
        let previousPinned = Set(pinned.compactMap { $0 < previousNames.count ? previousNames[$0] : nil })
        var previous: [String: (x: Double, y: Double, z: Double, vx: Double, vy: Double, vz: Double)] = [:]
        previous.reserveCapacity(previousNames.count)
        var previousRadii: [String: Double] = [:]
        previousRadii.reserveCapacity(previousNames.count)
        for (i, name) in previousNames.enumerated() {
            previous[name] = (xs[i], ys[i], zs[i], vxs[i], vys[i], vzs[i])
            previousRadii[name] = radii[i]
        }

        // Sorted by the same rule the one-shot layout seeds with, so the array order — and therefore
        // the order forces are summed in — depends on the graph alone and not on the store's rows.
        let ordered = snapshot.nodes.sorted { lhs, rhs in
            if lhs.type != rhs.type {
                if lhs.type.isEmpty { return false }
                if rhs.type.isEmpty { return true }
                return lhs.type < rhs.type
            }
            return lhs.name < rhs.name
        }

        let hasNewNodes = ordered.contains { previous[$0.name] == nil }
        names = ordered.map(\.name)
        index = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        xs = []; ys = []; zs = []; vxs = []; vys = []; vzs = []; radii = []; charges = []
        xs.reserveCapacity(names.count); ys.reserveCapacity(names.count); zs.reserveCapacity(names.count)
        vxs.reserveCapacity(names.count); vys.reserveCapacity(names.count); vzs.reserveCapacity(names.count)
        radii.reserveCapacity(names.count); charges.reserveCapacity(names.count)
        tuning = Tuning.forNodeCount(names.count)

        // Sizes are normalized by their *cubic* mean rather than their plain one: what has to stay
        // put as a project records more about some entities than others is the total volume the
        // nodes claim, and volume goes as the cube of the radius. Without that, a graph whose
        // entities are all well documented would silently settle at a wider extent than a graph of
        // the same size whose entities are stubs.
        let scales = ordered.map {
            Self.sizeScale(observationCount: $0.observationCount, relationCount: $0.relationCount)
        }
        let meanCube = scales.reduce(0) { $0 + $1 * $1 * $1 } / Double(max(scales.count, 1))
        let normalize = meanCube > 0 ? 1 / cbrt(meanCube) : 1

        for (i, node) in ordered.enumerated() {
            if let old = previous[node.name] {
                xs.append(old.x); ys.append(old.y); zs.append(old.z)
                vxs.append(old.vx); vys.append(old.vy); vzs.append(old.vz)
            } else {
                // No seed for this name (a caller that didn't supply one, or a node the snapshot
                // grew between the layout and here): put it on the rim at its own place in the
                // canonical order, which is deterministic and never coincident with a neighbor.
                let direction = KnowledgeGraphGeometry.sphereDirection(index: i, count: ordered.count)
                let fallback = KnowledgeGraphPoint(
                    x: 0.9 * direction.x, y: 0.9 * direction.y, z: 0.9 * direction.z)
                let point = seed[node.name] ?? fallback
                xs.append(point.x); ys.append(point.y); zs.append(point.z)
                vxs.append(0); vys.append(0); vzs.append(0)
            }
            let scale = scales[i] * normalize
            radii.append(tuning.nodeRadius * scale)
            charges.append(scale * scale * scale)
        }
        pinned = Set(previousPinned.compactMap { index[$0] })

        // Shared with the one-shot layout, which sorts them: floating-point addition is not
        // associative, so a reordered edge list would otherwise nudge the result.
        springs = KnowledgeGraphLayout.springIndices(snapshot.edges, index: index)

        let assignment = KnowledgeGraphLayout.clusterAssignment(count: names.count, springs: springs)
        clusters = assignment.ids
        clusterSizes = assignment.sizes
        clusterRadii = clusterSizes.map { tuning.clusterRadius(size: $0) }
        // Loose entities share the last cluster, and only exist when something has no relation at
        // all — the one group the viewer must not caption, since it is a remainder and not a topic.
        var related = [Bool](repeating: false, count: names.count)
        for (a, b) in springs {
            related[a] = true
            related[b] = true
        }
        cloudCluster = related.contains(false) ? clusterSizes.count - 1 : nil

        // A poll can introduce an overlap without adding a node: an entity that grew an observation
        // is drawn bigger, and claims more room, than it did two seconds ago. Nothing is known about
        // that until a step has looked, so assume the worst — but only when a radius actually
        // changed, or an unchanged poll would unsettle a resting layout every two seconds.
        if names.indices.contains(where: { previousRadii[names[$0]] != radii[$0] }) {
            penetration = tuning.nodeRadius
        }

        // A poll that changed nothing structural must not restart the animation, or the picture
        // would breathe every two seconds; only genuinely new nodes are worth re-settling for.
        if hasNewNodes || previousNames.count != names.count {
            reheat(to: previousNames.isEmpty ? 1 : Self.nudgeAlpha)
        }
    }

    /// Wake the simulation up. Anything that invalidates "this layout is at rest" — a drag, a new
    /// entity, the user asking for a fresh layout — has to call this, or the view will keep showing
    /// the settled picture and never step again.
    public mutating func reheat(to value: Double = 1) { alpha = max(alpha, min(1, value)) }

    // MARK: - Dragging

    /// Park a node at a point in unit space and hold it there. Its neighbors keep simulating, which
    /// is what makes dragging legible: pull one node out and its cluster follows it.
    public mutating func pin(_ name: String, at point: KnowledgeGraphPoint) {
        guard let i = index[name] else { return }
        xs[i] = point.x
        ys[i] = point.y
        zs[i] = point.z
        vxs[i] = 0
        vys[i] = 0
        vzs[i] = 0
        pinned.insert(i)
        reheat(to: Self.nudgeAlpha)
    }

    /// Hand a node back to the physics.
    public mutating func unpin(_ name: String) {
        guard let i = index[name] else { return }
        pinned.remove(i)
        reheat(to: Self.nudgeAlpha)
    }

    public mutating func unpinAll() {
        guard !pinned.isEmpty else { return }
        pinned.removeAll()
        reheat(to: Self.nudgeAlpha)
    }

    /// Throw the live positions away and start again from the deterministic layout — the escape
    /// hatch for a picture the user has dragged into a knot.
    public mutating func reset(to snapshot: KnowledgeGraphSnapshot, seed: [String: KnowledgeGraphPoint]) {
        names = []
        index = [:]
        xs = []; ys = []; zs = []; vxs = []; vys = []; vzs = []; radii = []; charges = []
        clusters = []; clusterSizes = []; clusterRadii = []
        pinned = []
        sync(with: snapshot, seed: seed)
        alpha = 1
    }

    // MARK: - Integration

    /// Advance the layout by `deltaTime` seconds.
    ///
    /// Semi-implicit Euler with a clamped step: the caller's frame time is whatever the run loop
    /// handed it, and a stalled frame that arrives as a 0.5-second `deltaTime` would integrate one
    /// enormous jump and detonate the layout. Capping it makes a hitch look like a slightly slow
    /// settle instead.
    ///
    /// Overlaps are settled *after* the integration, as a position correction rather than another
    /// force. Two reasons. A force can be outbalanced — by gravity, by a cluster closing around a
    /// node, by the reader dragging one node into another — and "these two nodes do not overlap" is
    /// the one property of this picture that must not be negotiable. And a force stiff enough to be
    /// convincing is a force stiff enough to need a smaller time step than a 60 Hz view has,
    /// whereas moving two nodes apart is exact, cannot inject energy, and cannot explode.
    public mutating func step(_ deltaTime: Double) {
        // Deliberately not `isSettled`: that also reports true for a graph too small to have a
        // second node, and a lone entity still has to be drawn from wherever it was seeded to the
        // middle of the frame. It settles on the next frame regardless.
        guard alpha > Self.alphaMin || penetration > tuning.nodeRadius * 0.02, !names.isEmpty else {
            energy = 0
            return
        }
        let dt = min(max(deltaTime, 1.0 / 240), 1.0 / 30)
        let count = names.count
        var deepest = 0.0

        var ax = [Double](repeating: 0, count: count)
        var ay = [Double](repeating: 0, count: count)
        var az = [Double](repeating: 0, count: count)
        // Accumulated separation, applied once at the end of the step. Gathered here rather than in
        // a pass of its own because this loop has already paid for every pair's distance, which is
        // the whole cost of a collision test.
        var sx = [Double](repeating: 0, count: count)
        var sy = [Double](repeating: 0, count: count)
        var sz = [Double](repeating: 0, count: count)
        /// The deepest single overlap each node is in. Its accumulated correction is clamped to
        /// this: a node wedged into a crowd is told to move by every one of its neighbors at once,
        /// and a node in a corner gets those pushes all from the same side, so obeying the sum
        /// would fling it out the far side and set it ringing. Clamping rather than averaging,
        /// because averaging also slows the ordinary case — where the pushes come from opposite
        /// sides and mostly cancel — to a crawl, and a jammed cluster resolves by passing the
        /// crowding outward from node to node.
        var deepestAt = [Double](repeating: 0, count: count)
        // 1 for a node the physics owns, 0 for a parked one; read in the pair loop, so a flat
        // array rather than a set lookup per pair.
        var movable = [Double](repeating: 1, count: count)
        for i in pinned where i < count { movable[i] = 0 }

        // Long-range repulsion: every pair, inverse-square in the separation, weighted by how much
        // room each end needs. Softened at short range so a coincident pair pushes apart hard but
        // finitely instead of dividing by ~zero.
        let softening = tuning.nodeRadius
        let repulsionScale = tuning.repulsion
        let relaxation = Tuning.collisionRelaxation
        for i in 0..<count {
            let xi = xs[i], yi = ys[i], zi = zs[i], qi = charges[i], ri = radii[i]
            let movableI = movable[i]
            for j in (i + 1)..<count {
                var vx = xi - xs[j]
                var vy = yi - ys[j]
                var vz = zi - zs[j]
                var distance = (vx * vx + vy * vy + vz * vz).squareRoot()
                if distance < softening {
                    if distance == 0 {
                        // No direction to separate along; take a fixed one from the pair's indices
                        // so two nodes stacked exactly never depend on anything but the graph.
                        let direction = KnowledgeGraphGeometry.direction(seed: i &* 31 &+ j)
                        vx = direction.x
                        vy = direction.y
                        vz = direction.z
                        distance = 1
                    }
                    let scale = softening / distance
                    vx *= scale; vy *= scale; vz *= scale
                    distance = softening
                }
                let ux = vx / distance, uy = vy / distance, uz = vz / distance
                let force = repulsionScale * qi * charges[j] / (distance * distance)
                ax[i] += ux * force; ay[i] += uy * force; az[i] += uz * force
                ax[j] -= ux * force; ay[j] -= uy * force; az[j] -= uz * force

                // The constraint: two spheres, plus their clear space, may not interpenetrate.
                // Shared between the pair in proportion to which of them is free to move, so a node
                // pushed against one the reader is holding gets out of the way by itself instead of
                // shoving a pinned node that will not budge.
                let contact = (ri + radii[j]) * tuning.separation
                guard distance < contact else { continue }
                let movableJ = movable[j]
                let free = movableI + movableJ
                // Two nodes the reader has parked on top of each other is their business, and not
                // something to keep stepping over: only an overlap something can be done about
                // counts against having settled.
                guard free > 0 else { continue }
                let depth = contact - distance
                deepest = max(deepest, depth)
                let correction = depth * relaxation / free
                sx[i] += ux * correction * movableI
                sy[i] += uy * correction * movableI
                sz[i] += uz * correction * movableI
                deepestAt[i] = max(deepestAt[i], depth * movableI)
                if movableJ > 0 {
                    sx[j] -= ux * correction
                    sy[j] -= uy * correction
                    sz[j] -= uz * correction
                    deepestAt[j] = max(deepestAt[j], depth)
                }
            }
        }

        // Springs. A rest length rather than plain attraction: an edge that is *too short* pushes
        // its ends apart, which is what stops a dense cluster from collapsing into one blob and
        // keeps the arrowheads between two related nodes visible. The rest length is the two ends'
        // own contact distance, so a relation between big nodes rests further apart than one between
        // small ones and no spring is ever asked to pull its ends inside each other — which is what
        // a single rest length shared by the whole graph did, and it is most of why a well connected
        // graph used to settle into a knot.
        for (a, b) in springs {
            let vx = xs[b] - xs[a]
            let vy = ys[b] - ys[a]
            let vz = zs[b] - zs[a]
            let distance = (vx * vx + vy * vy + vz * vz).squareRoot()
            guard distance > 1e-9 else { continue }
            let rest = (radii[a] + radii[b]) * tuning.separation
            let force = tuning.stiffness * (distance - rest)
            let ux = vx / distance, uy = vy / distance, uz = vz / distance
            ax[a] += ux * force; ay[a] += uy * force; az[a] += uz * force
            ax[b] -= ux * force; ay[b] -= uy * force; az[b] -= uz * force
        }

        // Where each cluster currently is. Gravity is applied to these rather than to the nodes
        // themselves, which is what makes a connected group a *thing* the layout positions: pulling
        // every node toward the origin instead would smear each cluster along its own radius and
        // pile the clusters into one another at the middle.
        //
        // Averaged over the members the physics still owns, skipping any the reader has parked. A
        // node held at the edge of the picture would otherwise drag its whole group's centroid out
        // there with it, and gravity would answer by hauling every one of its neighbors back to the
        // middle — against the very springs that ought to be bringing them along behind it.
        let clusterCount = clusterSizes.count
        var clusterX = [Double](repeating: 0, count: clusterCount)
        var clusterY = [Double](repeating: 0, count: clusterCount)
        var clusterZ = [Double](repeating: 0, count: clusterCount)
        var clusterFree = [Int](repeating: 0, count: clusterCount)
        for i in 0..<count where movable[i] > 0 {
            clusterX[clusters[i]] += xs[i]
            clusterY[clusters[i]] += ys[i]
            clusterZ[clusters[i]] += zs[i]
            clusterFree[clusters[i]] += 1
        }
        for c in 0..<clusterCount {
            // Every member parked: there is nothing left to position, so leave the centroid where
            // the group is rather than at the origin, which would have the walls act on a point the
            // group is nowhere near.
            guard clusterFree[c] > 0 else { continue }
            clusterX[c] /= Double(clusterFree[c])
            clusterY[c] /= Double(clusterFree[c])
            clusterZ[c] /= Double(clusterFree[c])
        }
        for i in 0..<count where clusterFree[clusters[i]] == 0 {
            clusterX[clusters[i]] = xs[i]
            clusterY[clusters[i]] = ys[i]
            clusterZ[clusters[i]] = zs[i]
        }

        // Groups keep off each other. Gravity pulls every centroid to the same origin, and the
        // containment wall lets a group spread through a ball rather than knotting at its middle —
        // so without this the balls would simply overlap, and two components with nothing to do with
        // each other would settle interleaved. Between *centroids*, not between nodes: a group is
        // pushed aside whole, which is what keeps it readable as one group. The loose cloud takes
        // part like any other group, which is what keeps it beside the structure rather than in it.
        var pushX = [Double](repeating: 0, count: clusterCount)
        var pushY = [Double](repeating: 0, count: clusterCount)
        var pushZ = [Double](repeating: 0, count: clusterCount)
        if clusterCount > 1 {
            for a in 0..<clusterCount {
                for b in (a + 1)..<clusterCount {
                    let dx = clusterX[a] - clusterX[b]
                    let dy = clusterY[a] - clusterY[b]
                    let dz = clusterZ[a] - clusterZ[b]
                    let gap = clusterRadii[a] + clusterRadii[b] + tuning.contactDistance
                    let distance = (dx * dx + dy * dy + dz * dz).squareRoot()
                    guard distance < gap else { continue }
                    // Two centroids exactly on top of each other have no direction to part along;
                    // take a fixed one from their place in the canonical cluster order.
                    var ux = 0.0, uy = 0.0, uz = 0.0
                    if distance > 1e-9 {
                        ux = dx / distance; uy = dy / distance; uz = dz / distance
                    } else {
                        let direction = KnowledgeGraphGeometry.direction(seed: a &* 31 &+ b)
                        ux = direction.x; uy = direction.y; uz = direction.z
                    }
                    let push = tuning.separationStiffness * (gap - distance)
                    pushX[a] += ux * push; pushY[a] += uy * push; pushZ[a] += uz * push
                    pushX[b] -= ux * push; pushY[b] -= uy * push; pushZ[b] -= uz * push
                }
            }
        }

        for i in 0..<count {
            let cluster = clusters[i]
            // Gravity on the cluster as a whole: every node of it feels the same pull, so the
            // cluster translates toward the origin without being squashed against it.
            ax[i] -= clusterX[cluster] * tuning.gravity - pushX[cluster]
            ay[i] -= clusterY[cluster] * tuning.gravity - pushY[cluster]
            az[i] -= clusterZ[cluster] * tuning.gravity - pushZ[cluster]

            // Containment: nothing at all while a node is inside its cluster's ball, and a spring
            // back once it leaves. A cluster is therefore *bounded* without being *compressed* —
            // its members spread evenly through it under repulsion alone. The pull toward the
            // centroid this replaced was what made a large component peak in the middle, which at
            // the view's fit-to-frame zoom is the difference between a legible group and an ink
            // blot.
            let dx = xs[i] - clusterX[cluster]
            let dy = ys[i] - clusterY[cluster]
            let dz = zs[i] - clusterZ[cluster]
            let distance = (dx * dx + dy * dy + dz * dz).squareRoot()
            let bound = clusterRadii[cluster]
            guard distance > bound, distance > 1e-9 else { continue }
            let pull = tuning.containment * (distance - bound)
            ax[i] -= dx / distance * pull
            ay[i] -= dy / distance * pull
            az[i] -= dz / distance * pull
        }

        // Cool first, so a step always advances the schedule even if the graph is at equilibrium.
        alpha = max(0, alpha * exp(-Self.alphaDecayPerSecond * dt))

        // Exponential drag, evaluated for this step's length so the settle rate doesn't depend on
        // the frame rate: a 30 Hz view and a 120 Hz one come to rest at the same moment.
        let retained = pow(tuning.damping, dt)
        var kinetic = 0.0
        for i in 0..<count where movable[i] > 0 {
            var vx = (vxs[i] + ax[i] * alpha * dt) * retained
            var vy = (vys[i] + ay[i] * alpha * dt) * retained
            var vz = (vzs[i] + az[i] * alpha * dt) * retained
            let speed = (vx * vx + vy * vy + vz * vz).squareRoot()
            if speed > tuning.speedLimit {
                let scale = tuning.speedLimit / speed
                vx *= scale; vy *= scale; vz *= scale
            }
            vxs[i] = vx; vys[i] = vy; vzs[i] = vz
            // The separation is *not* scaled by alpha: the forces are a proposal that cools, and
            // this is a constraint that does not. An overlap left standing because the layout had
            // nearly finished settling is exactly the overlap a reader is left looking at.
            var share = 1.0
            let proposed = (sx[i] * sx[i] + sy[i] * sy[i] + sz[i] * sz[i]).squareRoot()
            if proposed > deepestAt[i] { share = deepestAt[i] / proposed }
            xs[i] += vx * dt + sx[i] * share
            ys[i] += vy * dt + sy[i] * share
            zs[i] += vz * dt + sz[i] * share
            kinetic += vx * vx + vy * vy + vz * vz
        }
        for i in pinned where i < count { vxs[i] = 0; vys[i] = 0; vzs[i] = 0 }
        energy = kinetic
        penetration = deepest
    }
}
