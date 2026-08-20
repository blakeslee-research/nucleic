import Foundation

/// The knowledge graph canvas's **live** layout: nodes as like-poled magnets that shove each other
/// apart, relations as springs with a rest length that pulls them back to a readable distance.
///
/// The picture is organized around **clusters** — the graph's connected components. Gravity acts on
/// a cluster's centroid rather than on each of its nodes, and each node is held near the middle of
/// its own cluster; between clusters there is nothing but repulsion. So a connected group is placed
/// as a whole and drifts away from the others, instead of every node being drawn to one central pit
/// where unrelated groups interleave into a hairball. Entities nothing relates to belong to no
/// cluster at all, and are parked on a shell outside whatever the clusters occupy.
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
    /// Most of them are derived from `restLength` rather than fixed, because the only thing that
    /// makes a graph readable is the *ratio* between how far apart nodes sit and how big their badges
    /// are — a constant that suits nine nodes leaves five hundred in a hairball.
    public struct Tuning: Sendable {
        /// Where a related pair wants to sit. Shrinks with the node count so a big graph still fits
        /// the disc, and deliberately *short* compared to that disc: a cluster only reads as one
        /// thing if a relation is small next to the whole picture, which is what leaves room between
        /// clusters for the eye to separate them.
        public var restLength: Double
        /// Magnetic repulsion, as the acceleration two nodes exert on each other at `restLength`.
        public var repulsion: Double
        /// Spring stiffness — acceleration per unit of stretch beyond `restLength`. Scaled as
        /// `1/restLength` so a spring stretched by one rest length always pulls about as hard as
        /// repulsion pushes at that distance, whatever the graph's size. A fixed number would make
        /// relations nearly weightless in a big graph, where every length is small.
        public var stiffness: Double
        /// Pull toward the origin, applied to a **cluster's centroid** rather than to each of its
        /// nodes — the difference between "everything gravitates to the middle" and "each connected
        /// group is positioned as a whole". Repulsion alone has no upper bound on how far a sparse
        /// graph can spread, so this is what decides the layout's overall size; it scales with the
        /// node count because the outward push a rim node feels is the sum over every other node.
        public var gravity: Double
        /// Pull toward the middle of a node's own cluster — what holds a connected group together
        /// against the repulsion of every other node in the graph, now that gravity no longer does.
        /// Read it through ``clusterCohesion(size:)``, which scales it to the cluster.
        public var cohesion: Double
        /// How firmly a node with no relations is held on the shell outside the clusters.
        public var shellStiffness: Double
        /// Velocity retained per second of simulated time — the inertia that makes a dragged
        /// cluster swing rather than snap.
        public var damping: Double
        /// Speed cap, in units per second. A pair that starts coincident would otherwise take one
        /// enormous step and fling itself off the canvas.
        public var speedLimit: Double

        /// How tightly a cluster packs: a component of `m` nodes settles into a disc of radius
        /// `clusterPacking * restLength * sqrt(m)`, which holds the area per node constant however
        /// big the component is.
        static let clusterPacking = 0.8

        /// Cohesion for one cluster. Weaker for a bigger one: `m` nodes contain `m` times the
        /// repulsion of a single node, so a constant pull would crush a large cluster into a dot and
        /// let a small one drift apart.
        public func clusterCohesion(size: Int) -> Double {
            cohesion / Double(max(size, 1)).squareRoot()
        }

        /// Constants scaled for a graph of `nodeCount` nodes.
        public static func forNodeCount(_ nodeCount: Int) -> Tuning {
            let count = Double(max(nodeCount, 1))
            // No floor: legibility comes from zooming, and a rest length large enough to read at
            // full extent is large enough to smear every cluster across the whole disc.
            let rest = min(0.5, 0.62 / count.squareRoot())
            let repulsion = 2.6 * rest * rest
            let gravity = 1.9 * repulsion * count
            return Tuning(
                restLength: rest,
                repulsion: repulsion,
                stiffness: 3.2 / rest,
                // Balances the summed repulsion at roughly unit radius, so the picture stays about
                // the size of the disc the view is built around whatever the graph's size.
                gravity: gravity,
                // Balances a cluster's own repulsion at `clusterPacking * rest * sqrt(size)` once
                // divided by that square root — see `clusterCohesion(size:)`.
                cohesion: repulsion / pow(clusterPacking * rest, 3),
                shellStiffness: 3 * gravity,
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
    /// Per-node repulsion weight. A node with a lot recorded about it is drawn bigger, so it needs
    /// more room around it than a one-fact stub.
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
    /// `tuning.clusterCohesion(size:)` per cluster, precomputed so the hot loop doesn't take a
    /// square root per node per frame.
    private var clusterCohesion: [Double] = []
    private var tuning = Tuning.forNodeCount(0)

    /// Total kinetic energy of the last step. Not the settling test — that is `alpha` — but a
    /// useful read on how vigorously the layout is still moving.
    public private(set) var energy: Double = 0

    public init() {}

    public var isEmpty: Bool { names.isEmpty }

    /// True once the layout has stopped moving. The canvas stops stepping — and stops redrawing —
    /// while this holds, which is why an idle viewer costs nothing.
    public var isSettled: Bool { alpha <= Self.alphaMin || names.count < 2 }

    public var nodeCount: Int { names.count }

    /// Nodes the user parked, by name — the canvas marks them and offers to release them.
    public var pinnedNames: Set<String> {
        Set(pinned.compactMap { $0 < names.count ? names[$0] : nil })
    }

    public func position(of name: String) -> KnowledgeGraphPoint? {
        guard let i = index[name] else { return nil }
        return KnowledgeGraphPoint(x: xs[i], y: ys[i])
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
        for (i, name) in previousNames.enumerated() {
            previous[name] = (xs[i], ys[i], vxs[i], vys[i])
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
        xs = []; ys = []; vxs = []; vys = []; charges = []
        xs.reserveCapacity(names.count); ys.reserveCapacity(names.count)
        vxs.reserveCapacity(names.count); vys.reserveCapacity(names.count)
        charges.reserveCapacity(names.count)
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
            // Same square-root flattening the badge's diameter uses, so the space a node claims
            // tracks the space it occupies.
            charges.append(1 + min(1.4, Double(node.observationCount).squareRoot() * 0.28))
        }
        pinned = Set(previousPinned.compactMap { index[$0] })

        // Shared with the one-shot layout, which sorts them: floating-point addition is not
        // associative, so a reordered edge list would otherwise nudge the result.
        springs = KnowledgeGraphLayout.springIndices(snapshot.edges, index: index)

        tuning = Tuning.forNodeCount(names.count)
        clusters = KnowledgeGraphLayout.clusterIDs(count: names.count, springs: springs)
        clusterSizes = [Int](repeating: 0, count: (clusters.max() ?? -1) + 1)
        for id in clusters { clusterSizes[id] += 1 }
        clusterCohesion = clusterSizes.map { tuning.clusterCohesion(size: $0) }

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
        xs = []; ys = []; vxs = []; vys = []; charges = []
        clusters = []; clusterSizes = []; clusterCohesion = []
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
    public mutating func step(_ deltaTime: Double) {
        guard names.count > 1, alpha > Self.alphaMin else {
            energy = 0
            return
        }
        let dt = min(max(deltaTime, 1.0 / 240), 1.0 / 30)
        let count = names.count

        var ax = [Double](repeating: 0, count: count)
        var ay = [Double](repeating: 0, count: count)

        // Magnetic repulsion: every pair, inverse-square in the separation, weighted by how much
        // room each end needs. Softened at short range so a coincident pair pushes apart hard but
        // finitely instead of dividing by ~zero.
        let softening = tuning.restLength * 0.25
        let repulsionScale = tuning.repulsion
        for i in 0..<count {
            let xi = xs[i], yi = ys[i], qi = charges[i]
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
                let force = repulsionScale * qi * charges[j] / (distance * distance)
                let ux = vx / distance, uy = vy / distance
                ax[i] += ux * force; ay[i] += uy * force
                ax[j] -= ux * force; ay[j] -= uy * force
            }
        }

        // Springs. A rest length rather than plain attraction: an edge that is *too short* pushes
        // its ends apart, which is what stops a dense cluster from collapsing into one blob and
        // keeps the arrowheads between two related nodes visible.
        for (a, b) in springs {
            let vx = xs[b] - xs[a]
            let vy = ys[b] - ys[a]
            let distance = (vx * vx + vy * vy).squareRoot()
            guard distance > 1e-9 else { continue }
            let force = tuning.stiffness * (distance - tuning.restLength)
            let ux = vx / distance, uy = vy / distance
            ax[a] += ux * force; ay[a] += uy * force
            ax[b] -= ux * force; ay[b] -= uy * force
        }

        // Where each cluster currently is. Gravity is applied to these rather than to the nodes
        // themselves, which is what makes a connected group a *thing* the layout positions: pulling
        // every node toward the origin instead would smear each cluster along its own radius and
        // pile the clusters into one another at the middle.
        let clusterCount = clusterSizes.count
        var clusterX = [Double](repeating: 0, count: clusterCount)
        var clusterY = [Double](repeating: 0, count: clusterCount)
        for i in 0..<count {
            clusterX[clusters[i]] += xs[i]
            clusterY[clusters[i]] += ys[i]
        }
        for c in 0..<clusterCount {
            let size = Double(clusterSizes[c])
            clusterX[c] /= size
            clusterY[c] /= size
        }

        // How far the connected part of the graph reaches, so the unrelated entities can be parked
        // clear of it. Capped, so dragging one node to the edge doesn't drag the whole ring with it.
        var clusterExtent = 0.0
        for i in 0..<count where clusterSizes[clusters[i]] > 1 {
            clusterExtent = max(clusterExtent, (xs[i] * xs[i] + ys[i] * ys[i]).squareRoot())
        }
        let shellRadius = max(0.72, min(1.35, clusterExtent + 2.5 * tuning.restLength))

        for i in 0..<count {
            let cluster = clusters[i]
            guard clusterSizes[cluster] > 1 else {
                // A node nothing relates to is a cluster of one, and a cluster of one has no shape
                // to hold: park it on a shell outside the clusters, where repulsion spreads the
                // loose entities along the border instead of letting them drift through the middle
                // of groups they have nothing to do with. The same reading the one-shot layout's
                // outer ring gives a young graph.
                let radius = (xs[i] * xs[i] + ys[i] * ys[i]).squareRoot()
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
                let pull = tuning.shellStiffness * (radius - shellRadius)
                ax[i] -= dirX * pull
                ay[i] -= dirY * pull
                continue
            }
            // Cohesion: toward the middle of this node's own cluster. This is what balances the
            // repulsion of the rest of the graph, and it is *local* — a distant cluster growing
            // does not tighten this one.
            let strength = clusterCohesion[cluster]
            ax[i] -= (xs[i] - clusterX[cluster]) * strength
            ay[i] -= (ys[i] - clusterY[cluster]) * strength
            // Gravity on the cluster as a whole: every node of it feels the same pull, so the
            // cluster translates toward the origin without being squashed against it.
            ax[i] -= clusterX[cluster] * tuning.gravity
            ay[i] -= clusterY[cluster] * tuning.gravity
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
            xs[i] += vx * dt
            ys[i] += vy * dt
            kinetic += vx * vx + vy * vy
        }
        for i in pinned { vxs[i] = 0; vys[i] = 0 }
        energy = kinetic
    }
}
