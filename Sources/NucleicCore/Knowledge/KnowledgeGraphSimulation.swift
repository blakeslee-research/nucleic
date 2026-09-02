import Foundation

/// The knowledge graph canvas's **live** layout: nodes as discs of a real size that cannot be pushed
/// through one another, relations as springs with a rest length measured in those sizes, and a
/// cooling schedule that brings the whole thing to rest.
///
/// The picture is organized around **clusters** — the graph's connected components. Gravity acts on
/// a cluster's centroid rather than on each of its nodes, each cluster is held inside a disc of its
/// own, and those discs are kept off one another. So a connected group is placed as a whole and
/// keeps its own ground, instead of every node being drawn to one central pit where unrelated groups
/// interleave into a hairball. Entities nothing relates to belong to no cluster at all, and are kept
/// out of the space the clusters occupy.
///
/// **Every node has a radius, and no two may overlap.** That is the property that makes a large
/// graph readable, and it is a *constraint* rather than a force: overlaps are resolved by moving the
/// nodes apart directly, so nothing — not gravity, not a cluster pulling itself together, not the
/// reader dragging a node into a crowd — can trade separation away for a better balance elsewhere.
/// A soft repulsion cannot promise that, because it is always one strong enough opposing force away
/// from losing. See ``step(_:)``.
///
/// Sizes are what the rest of the tuning is derived from, because the canvas **fits whatever extent
/// it finds into the window**. That makes absolute distance meaningless — only the ratio of node
/// spacing to the graph's overall extent survives the fit — so the layout is built to spend the
/// frame evenly: nodes are separated in proportion to how big they are drawn, and a cluster is held
/// in a disc just large enough to hold its members at that separation, with no pull toward its middle
/// once they are inside it. A layout whose density peaks in the center wastes the frame twice over,
/// squeezing the middle into an unreadable knot while the rim sits empty.
///
/// `KnowledgeGraphLayout` next door answers "where does this graph go?" in one shot, deterministically,
/// and it stays the seed for this — a canvas that started from random noise and settled somewhere new
/// on every window open would be unreadable. What it cannot do is *respond*: dragging a node, adding
/// an entity, or pulling a cluster apart to read it are all questions about a graph that is still
/// moving. So this holds the same forces as an integrator that is stepped a frame at a time, keeps
/// whatever positions it already had across a poll, and settles to rest when nobody is touching it.
///
/// State is arrays indexed in parallel, not a dictionary of structs: `step` is O(N²) in the node
/// count and runs up to 60 times a second on the main actor, so the hot loop reads flat `Double`
/// storage and does no hashing.
public struct KnowledgeGraphSimulation: Sendable {
    /// The physical constants, in the layout's unit space (origin at center, drawable disc radius 1).
    ///
    /// Almost all of them are derived from ``nodeRadius`` rather than fixed, because the only thing
    /// that makes a graph readable is the *ratio* between how far apart nodes sit and how big they
    /// are drawn — a constant that suits nine nodes leaves five hundred in a hairball.
    public struct Tuning: Sendable {
        /// Radius of a typical node, in unit space. Shrinks with the node count so that a graph of
        /// any size settles at about the same overall extent, which is what keeps the *ratio* the
        /// canvas actually shows — node size against picture size — under this layout's control
        /// rather than at the mercy of how much the project has recorded.
        public var nodeRadius: Double
        /// Clear space between two touching nodes, as a multiple of their radii. Above 1, so a badge
        /// has room around it for its ring and for the arrowheads of its relations rather than
        /// merely failing to overlap its neighbor.
        public var separation: Double
        /// Long-range repulsion, as the acceleration two typical nodes exert on each other at
        /// ``contactDistance``. This is what pushes unrelated clusters apart and spreads a cluster's
        /// own members evenly through the disc it is held in; the short-range work of keeping two
        /// badges off each other is a constraint, not this.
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
        /// How firmly two connected groups are kept off each other, as acceleration per unit that
        /// their discs overlap. Gravity wants every group in the same place — the middle — and only
        /// this stops the unrelated ones settling on top of one another there. Applied to whole
        /// clusters, so groups slide past each other instead of interleaving their members.
        public var separationStiffness: Double
        /// How firmly a cluster is held inside its own disc. Applied **only outside** that disc: a
        /// node in the interior feels nothing pulling it to the middle, which is exactly what leaves
        /// the interior evenly spread instead of peaked. Read the radius from ``clusterRadius(size:)``.
        public var containment: Double
        /// How firmly a node with no relations is kept out of the space the clusters occupy. Also
        /// one-sided — it pushes outward and never inward — so loose entities settle into a band
        /// as thick as they need rather than being threaded onto one ring.
        public var shellStiffness: Double
        /// Velocity retained per second of simulated time — the inertia that makes a dragged
        /// cluster swing rather than snap.
        public var damping: Double
        /// Speed cap, in units per second. A pair that starts coincident would otherwise take one
        /// enormous step and fling itself off the canvas.
        public var speedLimit: Double

        /// Share of a cluster's disc covered by its nodes' ``separation``-discs. Just under the ~0.9
        /// of a perfect hexagonal packing: the gaps a reader needs to follow a relation from one
        /// node to the next are already in ``separation``, so leaving *more* slack here would only
        /// spread the cluster out — and since the view fits whatever extent it finds, a cluster
        /// spread out is a cluster drawn smaller, not one drawn with more room.
        static let fill = 0.78

        /// How much of an overlap is corrected per frame, as a share of the depth. Slightly over 1
        /// — over-relaxation, to push a jammed cluster apart in fewer frames. Safe here because the
        /// constraint is one-sided: separating a pair by a little more than they overlapped leaves
        /// them merely apart, with nothing pulling them back to bounce off, so overshooting costs a
        /// touch of extra room rather than a permanent shiver.
        static let collisionRelaxation = 1.4

        /// The closest two typical nodes are allowed to get, center to center.
        public var contactDistance: Double { 2 * separation * nodeRadius }

        /// The disc a component of `m` nodes needs: enough area to hold `m` nodes at ``separation``,
        /// which by construction is the extent the collision constraint would settle at anyway. The
        /// wall and the constraint therefore agree instead of fighting — a wall drawn tighter than
        /// its contents would be pushed through and buzz there forever.
        public func clusterRadius(size: Int) -> Double {
            separation * nodeRadius * (Double(max(size, 1)) / Self.fill).squareRoot()
        }

        /// Constants scaled for a graph of `nodeCount` nodes.
        public static func forNodeCount(_ nodeCount: Int) -> Tuning {
            let count = Double(max(nodeCount, 1))
            let separation = 1.25
            // Chosen to make `clusterRadius(size: nodeCount) == 1`: a graph that is one big
            // connected component settles at just about the unit disc the view is built around,
            // whatever its size, and a sparser one at less.
            let radius = Self.fill.squareRoot() / (separation * count.squareRoot())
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
                // the size of the disc the view is built around whatever the graph's size — and, in
                // a graph of many small components, holds them together against the separation that
                // keeps them off each other.
                gravity: wall / 3,
                // Firmer than gravity, so a group's own boundary decides its size and gravity only
                // decides where it sits.
                separationStiffness: wall,
                containment: wall,
                shellStiffness: wall,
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
    private var vxs: [Double] = []
    private var vys: [Double] = []
    /// Each node's radius in unit space. A node with a lot recorded about it is drawn bigger, so it
    /// claims more room; the canvas reads these back to size its badges, which is what makes "no two
    /// nodes overlap" a statement about the picture and not just about the physics.
    private var radii: [Double] = []
    /// Per-node repulsion weight: the node's area relative to a typical one, so a big node pushes as
    /// much harder as it is bigger.
    private var charges: [Double] = []
    /// Nodes the user has parked: physics reads them (their neighbors still respond) but never moves
    /// them. Index-based, remapped by `sync` when the node set changes.
    private var pinned: Set<Int> = []
    private var springs: [(a: Int, b: Int)] = []
    /// Which cluster each node belongs to — the connected components of the relation graph, which
    /// are what the layout keeps apart. Recomputed by `sync`, since one added or removed relation
    /// can merge two clusters or split one.
    private var clusters: [Int] = []
    /// Node count per cluster, indexed by cluster id.
    private var clusterSizes: [Int] = []
    /// `tuning.clusterRadius(size:)` per cluster, precomputed so the hot loop doesn't take a square
    /// root per node per frame.
    private var clusterRadii: [Double] = []
    /// The radius all the *clustered* nodes would need if they were one component — the ceiling on
    /// how far out the loose entities' shell may be pushed, so one node dragged to the edge cannot
    /// drag the whole ring with it.
    private var packedRadius: Double = 0
    private var tuning = Tuning.forNodeCount(0)
    /// The deepest overlap the last step found, in unit space. Keeps the layout stepping past the
    /// end of the cooling schedule until nothing is overlapping — see ``isSettled``.
    private var penetration: Double = 0

    /// Total kinetic energy of the last step. Not the settling test — that is `alpha` — but a
    /// useful read on how vigorously the layout is still moving.
    public private(set) var energy: Double = 0

    public init() {}

    public var isEmpty: Bool { names.isEmpty }

    /// True once the layout has stopped moving. The canvas stops stepping — and stops redrawing —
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

    /// Nodes the user parked, by name — the canvas marks them and offers to release them.
    public var pinnedNames: Set<String> {
        Set(pinned.compactMap { $0 < names.count ? names[$0] : nil })
    }

    public func position(of name: String) -> KnowledgeGraphPoint? {
        guard let i = index[name] else { return nil }
        return KnowledgeGraphPoint(x: xs[i], y: ys[i])
    }

    /// The room this node was given, in unit space — the radius no neighbor's own disc is allowed
    /// inside. The canvas draws badges no larger than this, so what the physics guarantees is what
    /// the reader sees.
    public func radius(of name: String) -> Double? {
        guard let i = index[name] else { return nil }
        return radii[i]
    }

    public func isPinned(_ name: String) -> Bool {
        guard let i = index[name] else { return false }
        return pinned.contains(i)
    }

    /// Every node's current place. For callers that want the whole map at once (drawing edges).
    public var positions: [String: KnowledgeGraphPoint] {
        var result: [String: KnowledgeGraphPoint] = [:]
        result.reserveCapacity(names.count)
        for (i, name) in names.enumerated() {
            result[name] = KnowledgeGraphPoint(x: xs[i], y: ys[i])
        }
        return result
    }

    // MARK: - Graph changes

    /// How much bigger than a typical node an entity with `observationCount` facts is drawn.
    ///
    /// Mirrors the square-root flattening the canvas's badge diameter uses — a 40-fact entity is
    /// bigger than a 4-fact one without being ten times the size — so the space a node claims tracks
    /// the space it occupies. Normalized to a mean of 1 by `sync`, which is what lets
    /// ``Tuning/clusterRadius(size:)`` predict a component's extent from its node count alone.
    private static func sizeScale(observationCount: Int) -> Double {
        1 + min(0.47, Double(observationCount).squareRoot() * 0.094)
    }

    /// Adopt a new snapshot, keeping as much of the current picture as still applies.
    ///
    /// Entities that survived the poll keep the exact positions and velocities they had — the whole
    /// point of a live layout is that a two-second refresh which changed one observation count does
    /// not rearrange the canvas. New entities start at `seed`, which callers pass in from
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
        var previous: [String: (x: Double, y: Double, vx: Double, vy: Double)] = [:]
        previous.reserveCapacity(previousNames.count)
        var previousRadii: [String: Double] = [:]
        previousRadii.reserveCapacity(previousNames.count)
        for (i, name) in previousNames.enumerated() {
            previous[name] = (xs[i], ys[i], vxs[i], vys[i])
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
        xs = []; ys = []; vxs = []; vys = []; radii = []; charges = []
        xs.reserveCapacity(names.count); ys.reserveCapacity(names.count)
        vxs.reserveCapacity(names.count); vys.reserveCapacity(names.count)
        radii.reserveCapacity(names.count); charges.reserveCapacity(names.count)
        tuning = Tuning.forNodeCount(names.count)

        // Sizes are normalized by their *quadratic* mean rather than their plain one: what has to
        // stay put as a project records more about some entities than others is the total area the
        // nodes claim, and area goes as the square of the radius. Without that, a graph whose
        // entities are all well documented would silently settle at a wider extent than a graph of
        // the same size whose entities are stubs.
        let scales = ordered.map { Self.sizeScale(observationCount: $0.observationCount) }
        let meanSquare = scales.reduce(0) { $0 + $1 * $1 } / Double(max(scales.count, 1))
        let normalize = meanSquare > 0 ? 1 / meanSquare.squareRoot() : 1

        for (i, node) in ordered.enumerated() {
            if let old = previous[node.name] {
                xs.append(old.x); ys.append(old.y)
                vxs.append(old.vx); vys.append(old.vy)
            } else {
                // No seed for this name (a caller that didn't supply one, or a node the snapshot
                // grew between the layout and here): put it on the rim at its own place in the
                // canonical order, which is deterministic and never coincident with a neighbor.
                let fallback = KnowledgeGraphPoint(
                    x: 0.9 * cos(2 * Double.pi * Double(i) / Double(max(ordered.count, 1))),
                    y: 0.9 * sin(2 * Double.pi * Double(i) / Double(max(ordered.count, 1))))
                let point = seed[node.name] ?? fallback
                xs.append(point.x); ys.append(point.y)
                vxs.append(0); vys.append(0)
            }
            let scale = scales[i] * normalize
            radii.append(tuning.nodeRadius * scale)
            charges.append(scale * scale)
        }
        pinned = Set(previousPinned.compactMap { index[$0] })

        // Shared with the one-shot layout, which sorts them: floating-point addition is not
        // associative, so a reordered edge list would otherwise nudge the result.
        springs = KnowledgeGraphLayout.springIndices(snapshot.edges, index: index)

        clusters = KnowledgeGraphLayout.clusterIDs(count: names.count, springs: springs)
        clusterSizes = [Int](repeating: 0, count: (clusters.max() ?? -1) + 1)
        for id in clusters { clusterSizes[id] += 1 }
        clusterRadii = clusterSizes.map { tuning.clusterRadius(size: $0) }
        packedRadius = tuning.clusterRadius(
            size: clusterSizes.filter { $0 > 1 }.reduce(0, +))

        // A poll can introduce an overlap without adding a node: an entity that grew an observation
        // is drawn bigger, and claims more room, than it did two seconds ago. Nothing is known about
        // that until a step has looked, so assume the worst — but only when a radius actually
        // changed, or an unchanged poll would unsettle a resting layout every two seconds.
        if names.indices.contains(where: { previousRadii[names[$0]] != radii[$0] }) {
            penetration = tuning.nodeRadius
        }

        // A poll that changed nothing structural must not restart the animation, or the canvas
        // would breathe every two seconds; only genuinely new nodes are worth re-settling for.
        if hasNewNodes || previousNames.count != names.count {
            reheat(to: previousNames.isEmpty ? 1 : Self.nudgeAlpha)
        }
    }

    /// Wake the simulation up. Anything that invalidates "this layout is at rest" — a drag, a new
    /// entity, the user asking for a fresh layout — has to call this, or the canvas will keep
    /// showing the settled picture and never step again.
    public mutating func reheat(to value: Double = 1) { alpha = max(alpha, min(1, value)) }

    // MARK: - Dragging

    /// Park a node at a point in unit space and hold it there. Its neighbors keep simulating, which
    /// is what makes dragging legible: pull one node out and its cluster follows it.
    public mutating func pin(_ name: String, at point: KnowledgeGraphPoint) {
        guard let i = index[name] else { return }
        xs[i] = point.x
        ys[i] = point.y
        vxs[i] = 0
        vys[i] = 0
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
    /// hatch for a canvas the user has dragged into a knot.
    public mutating func reset(to snapshot: KnowledgeGraphSnapshot, seed: [String: KnowledgeGraphPoint]) {
        names = []
        index = [:]
        xs = []; ys = []; vxs = []; vys = []; radii = []; charges = []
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
    /// node, by the reader dragging one node into another — and "these two badges do not overlap" is
    /// the one property of this picture that must not be negotiable. And a force stiff enough to be
    /// convincing is a force stiff enough to need a smaller time step than a 60 Hz canvas has,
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
        // Accumulated separation, applied once at the end of the step. Gathered here rather than in
        // a pass of its own because this loop has already paid for every pair's distance, which is
        // the whole cost of a collision test.
        var sx = [Double](repeating: 0, count: count)
        var sy = [Double](repeating: 0, count: count)
        /// The deepest single overlap each node is in. Its accumulated correction is clamped to
        /// this: a node wedged into a crowd is told to move by every one of its neighbors at once,
        /// and a node in a corner gets those pushes all from the same side, so obeying the sum
        /// would fling it out the far side and set it ringing. Clamping rather than averaging,
        /// because averaging also slows the ordinary case — where the pushes come from opposite
        /// sides and mostly cancel — to a crawl, and a jammed cluster resolves by passing the
        /// crowding outward from node to node.
        var deepestAt = [Double](repeating: 0, count: count)

        // Long-range repulsion: every pair, inverse-square in the separation, weighted by how much
        // room each end needs. Softened at short range so a coincident pair pushes apart hard but
        // finitely instead of dividing by ~zero.
        let softening = tuning.nodeRadius
        let repulsionScale = tuning.repulsion
        let relaxation = Tuning.collisionRelaxation
        for i in 0..<count {
            let xi = xs[i], yi = ys[i], qi = charges[i], ri = radii[i]
            let movableI = pinned.contains(i) ? 0.0 : 1.0
            for j in (i + 1)..<count {
                var vx = xi - xs[j]
                var vy = yi - ys[j]
                var distance = (vx * vx + vy * vy).squareRoot()
                if distance < softening {
                    if distance == 0 {
                        // No direction to separate along; take a fixed one from the pair's indices
                        // so two nodes stacked exactly never depend on anything but the graph.
                        let angle = 2 * Double.pi * Double(i &* 31 &+ j) / Double(count &* 32)
                        vx = cos(angle)
                        vy = sin(angle)
                        distance = 1
                    }
                    let scale = softening / distance
                    vx *= scale; vy *= scale
                    distance = softening
                }
                let ux = vx / distance, uy = vy / distance
                let force = repulsionScale * qi * charges[j] / (distance * distance)
                ax[i] += ux * force; ay[i] += uy * force
                ax[j] -= ux * force; ay[j] -= uy * force

                // The constraint: two discs, plus their clear space, may not interpenetrate. Shared
                // between the pair in proportion to which of them is free to move, so a node pushed
                // against one the reader is holding gets out of the way by itself instead of shoving
                // a pinned node that will not budge.
                let contact = (ri + radii[j]) * tuning.separation
                guard distance < contact else { continue }
                let movable = movableI + (pinned.contains(j) ? 0.0 : 1.0)
                // Two nodes the reader has parked on top of each other is their business, and not
                // something to keep stepping over: only an overlap something can be done about
                // counts against having settled.
                guard movable > 0 else { continue }
                let depth = contact - distance
                deepest = max(deepest, depth)
                let correction = depth * relaxation / movable
                sx[i] += ux * correction * movableI
                sy[i] += uy * correction * movableI
                deepestAt[i] = max(deepestAt[i], depth * movableI)
                if !pinned.contains(j) {
                    sx[j] -= ux * correction
                    sy[j] -= uy * correction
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
            let distance = (vx * vx + vy * vy).squareRoot()
            guard distance > 1e-9 else { continue }
            let rest = (radii[a] + radii[b]) * tuning.separation
            let force = tuning.stiffness * (distance - rest)
            let ux = vx / distance, uy = vy / distance
            ax[a] += ux * force; ay[a] += uy * force
            ax[b] -= ux * force; ay[b] -= uy * force
        }

        // Where each cluster currently is. Gravity is applied to these rather than to the nodes
        // themselves, which is what makes a connected group a *thing* the layout positions: pulling
        // every node toward the origin instead would smear each cluster along its own radius and
        // pile the clusters into one another at the middle.
        //
        // Averaged over the members the physics still owns, skipping any the reader has parked. A
        // node held at the edge of the canvas would otherwise drag its whole group's centroid out
        // there with it, and gravity would answer by hauling every one of its neighbors back to the
        // middle — against the very springs that ought to be bringing them along behind it.
        let clusterCount = clusterSizes.count
        var clusterX = [Double](repeating: 0, count: clusterCount)
        var clusterY = [Double](repeating: 0, count: clusterCount)
        var clusterFree = [Int](repeating: 0, count: clusterCount)
        for i in 0..<count where !pinned.contains(i) {
            clusterX[clusters[i]] += xs[i]
            clusterY[clusters[i]] += ys[i]
            clusterFree[clusters[i]] += 1
        }
        for c in 0..<clusterCount {
            // Every member parked: there is nothing left to position, so leave the centroid where
            // the group is rather than at the origin, which would have the walls act on a point the
            // group is nowhere near.
            guard clusterFree[c] > 0 else { continue }
            clusterX[c] /= Double(clusterFree[c])
            clusterY[c] /= Double(clusterFree[c])
        }
        for i in 0..<count where clusterFree[clusters[i]] == 0 {
            clusterX[clusters[i]] = xs[i]
            clusterY[clusters[i]] = ys[i]
        }

        // Groups keep off each other. Gravity pulls every centroid to the same origin, and the
        // containment wall lets a group spread through a disc rather than knotting at its middle —
        // so without this the discs would simply overlap, and two components with nothing to do with
        // each other would settle interleaved. Between *centroids*, not between nodes: a group is
        // pushed aside whole, which is what keeps it readable as one group.
        var pushX = [Double](repeating: 0, count: clusterCount)
        var pushY = [Double](repeating: 0, count: clusterCount)
        if clusterCount > 1 {
            for a in 0..<clusterCount where clusterSizes[a] > 1 {
                for b in (a + 1)..<clusterCount where clusterSizes[b] > 1 {
                    let dx = clusterX[a] - clusterX[b], dy = clusterY[a] - clusterY[b]
                    let gap = clusterRadii[a] + clusterRadii[b] + tuning.contactDistance
                    let distance = (dx * dx + dy * dy).squareRoot()
                    guard distance < gap else { continue }
                    // Two centroids exactly on top of each other have no direction to part along;
                    // take a fixed one from their place in the canonical cluster order.
                    var ux = cos(Double(a + b)), uy = sin(Double(a + b))
                    if distance > 1e-9 { ux = dx / distance; uy = dy / distance }
                    let push = tuning.separationStiffness * (gap - distance)
                    pushX[a] += ux * push; pushY[a] += uy * push
                    pushX[b] -= ux * push; pushY[b] -= uy * push
                }
            }
        }

        // How far the connected part of the graph reaches, so the unrelated entities can be kept
        // clear of it. Capped by the extent those same nodes would occupy if they were packed
        // together, so one node dragged to the edge doesn't drag the whole shell out with it.
        var clusterExtent = 0.0
        for i in 0..<count where clusterSizes[clusters[i]] > 1 {
            clusterExtent = max(clusterExtent, (xs[i] * xs[i] + ys[i] * ys[i]).squareRoot() + radii[i])
        }
        // Zero when nothing is connected to anything: the shell is defined as "clear of the space
        // the groups occupy", and a graph with no groups has no such space — a lone entity belongs
        // in the middle of the frame, not pushed off it by a wall around nothing.
        let shellRadius =
            clusterExtent > 0 ? min(clusterExtent, 1.5 * packedRadius) + tuning.contactDistance : 0

        for i in 0..<count {
            let cluster = clusters[i]
            // Gravity on the cluster as a whole: every node of it feels the same pull, so the
            // cluster translates toward the origin without being squashed against it. A loose
            // entity is its own cluster, so this is simply a pull toward the middle for it —
            // which, with the shell below pushing the other way, is what gathers the loose
            // entities into a band hugging the clusters instead of a halo around the canvas.
            ax[i] -= clusterX[cluster] * tuning.gravity - pushX[cluster]
            ay[i] -= clusterY[cluster] * tuning.gravity - pushY[cluster]

            if clusterSizes[cluster] > 1 {
                // Containment: nothing at all while a node is inside its cluster's disc, and a
                // spring back once it leaves. A cluster is therefore *bounded* without being
                // *compressed* — its members spread evenly through it under repulsion alone. The
                // pull toward the centroid this replaced was what made a large component peak in
                // the middle, which at the canvas's fit-to-frame zoom is the difference between a
                // legible group and an ink blot.
                let dx = xs[i] - clusterX[cluster], dy = ys[i] - clusterY[cluster]
                let distance = (dx * dx + dy * dy).squareRoot()
                let bound = clusterRadii[cluster]
                guard distance > bound, distance > 1e-9 else { continue }
                let pull = tuning.containment * (distance - bound)
                ax[i] -= dx / distance * pull
                ay[i] -= dy / distance * pull
            } else {
                // A node nothing relates to is a cluster of one, and a cluster of one has no shape
                // to hold: keep it outside the space the clusters occupy, where it cannot drift
                // through the middle of a group it has nothing to do with. One-sided, so the loose
                // entities stack into a band as deep as they need rather than being threaded onto a
                // single ring whose radius would grow with their number and squeeze everything else.
                let radius = (xs[i] * xs[i] + ys[i] * ys[i]).squareRoot()
                guard radius < shellRadius else { continue }
                var dirX = 1.0, dirY = 0.0
                if radius > 1e-9 {
                    dirX = xs[i] / radius
                    dirY = ys[i] / radius
                } else {
                    // Sitting exactly on the origin there is no outward direction; take a fixed one
                    // from the node's place in the canonical order.
                    let angle = 2 * Double.pi * Double(i) / Double(count)
                    dirX = cos(angle)
                    dirY = sin(angle)
                }
                let push = tuning.shellStiffness * (shellRadius - radius)
                ax[i] += dirX * push
                ay[i] += dirY * push
            }
        }

        // Cool first, so a step always advances the schedule even if the graph is at equilibrium.
        alpha = max(0, alpha * exp(-Self.alphaDecayPerSecond * dt))

        // Exponential drag, evaluated for this step's length so the settle rate doesn't depend on
        // the frame rate: a 30 Hz canvas and a 120 Hz one come to rest at the same moment.
        let retained = pow(tuning.damping, dt)
        var kinetic = 0.0
        for i in 0..<count where !pinned.contains(i) {
            var vx = (vxs[i] + ax[i] * alpha * dt) * retained
            var vy = (vys[i] + ay[i] * alpha * dt) * retained
            let speed = (vx * vx + vy * vy).squareRoot()
            if speed > tuning.speedLimit {
                let scale = tuning.speedLimit / speed
                vx *= scale; vy *= scale
            }
            vxs[i] = vx; vys[i] = vy
            // The separation is *not* scaled by alpha: the forces are a proposal that cools, and
            // this is a constraint that does not. An overlap left standing because the layout had
            // nearly finished settling is exactly the overlap a reader is left looking at.
            var share = 1.0
            let proposed = (sx[i] * sx[i] + sy[i] * sy[i]).squareRoot()
            if proposed > deepestAt[i] { share = deepestAt[i] / proposed }
            xs[i] += vx * dt + sx[i] * share
            ys[i] += vy * dt + sy[i] * share
            kinetic += vx * vx + vy * vy
        }
        for i in pinned { vxs[i] = 0; vys[i] = 0 }
        energy = kinetic
        penetration = deepest
    }
}
