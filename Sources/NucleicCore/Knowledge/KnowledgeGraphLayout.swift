import Foundation

/// A node's place on the canvas, in the same unit space `MeshGraphPoint` uses: origin at the
/// center, the drawable disc bounded by radius 1. The view maps that to pixels, so the layout
/// itself never learns a window size.
public struct KnowledgeGraphPoint: Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public var radius: Double { (x * x + y * y).squareRoot() }
}

/// Where the knowledge graph's nodes go.
///
/// `MeshGraph.layout()` next door places rings around *this Mac* — it encodes a topology the
/// knowledge graph doesn't have, where there is no center and connectivity is arbitrary. So this
/// is a small force-directed layout instead: seed nodes on a circle grouped by type, then relax
/// with node-node repulsion and edge springs.
///
/// It relaxes **one connected component at a time** and then packs the results, rather than
/// relaxing the whole graph as a single blob. Two groups that share no relation have nothing to say
/// to each other, and letting them find their place in the same force field only interleaves them
/// around a common center; laying each out on its own and then giving it a disc of its own is what
/// makes discrete clusters read as discrete. `KnowledgeGraphSimulation` keeps them apart from there.
///
/// Everything about it is deterministic — **no RNG, no clock, no dictionary iteration order**.
/// That is not tidiness, it is the feature: the viewer re-reads the store every two seconds, and a
/// layout that answered differently each time would make the canvas twitch on every poll even when
/// nothing changed. Same snapshot in, byte-identical positions out; the canvas only moves when the
/// graph does. It is also what makes the layout testable without a window.
///
/// Cost is O(iterations · N²). At the snapshot's 500-entity cap that is ~30M distance evaluations,
/// which is a fraction of a second but well past what belongs on the main actor — callers compute
/// it off the main thread and hand the result back (see `KnowledgeGraphViewerView`).
public enum KnowledgeGraphLayout {
    /// Relaxation passes. Enough for a few hundred nodes to untangle, few enough to stay cheap;
    /// fixed rather than convergence-tested so the result cannot depend on floating-point luck.
    static let iterations = 220
    /// How hard every node pushes every other apart.
    static let repulsion = 0.028
    /// How hard a relation pulls its two ends together.
    static let attraction = 0.020
    /// Per-pass damping — the step scale falls linearly to zero, which is what settles the layout
    /// instead of letting it oscillate forever.
    static let initialStep = 0.09
    /// Below this the repulsion term is clamped, so two nodes that land on top of each other push
    /// apart hard but finitely rather than dividing by ~zero and flying off.
    static let minimumSeparation = 0.04
    /// Clear space left between two packed clusters, measured in the units a cluster is scaled into
    /// — one unit is one typical relation. Wide enough that the gap between clusters is plainly
    /// bigger than the gaps inside them, which is the whole point of separating them.
    static let clusterGap = 1.2

    /// Positions keyed by entity name, for every node in `snapshot`.
    ///
    /// Degree-0 entities — the ones nothing relates to, which is most of a young graph — are laid
    /// out separately on an outer ring rather than thrown into the simulation, where having no
    /// springs would let repulsion alone fling them to the rim in whatever order the pass happened
    /// to reach them. Connected clusters get the middle, isolated entities a tidy border.
    public static func positions(for snapshot: KnowledgeGraphSnapshot) -> [String: KnowledgeGraphPoint] {
        let (clusters, isolated) = components(of: snapshot)
        var positions = packed(clusters, edges: snapshot.edges)
        // With nothing connected the whole graph is the ring, so let it use the full disc.
        let ringRadius = clusters.isEmpty ? 0.74 : 0.98
        place(isolated, radius: ringRadius, into: &positions)
        return positions
    }

    // MARK: - Clusters

    /// The graph's connected components: those with more than one node, largest first, and the
    /// degree-0 remainder separately. A self-relation is not connectivity — it leaves its entity
    /// isolated, which is what it is.
    private static func components(of snapshot: KnowledgeGraphSnapshot) -> (
        clusters: [[KnowledgeGraphSnapshot.Node]], isolated: [KnowledgeGraphSnapshot.Node]
    ) {
        let ordered = seedOrder(snapshot.nodes)
        guard !ordered.isEmpty else { return ([], []) }
        let index = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.name, $0) })
        let ids = clusterIDs(
            count: ordered.count, springs: springIndices(snapshot.edges, index: index))

        var groups = [[KnowledgeGraphSnapshot.Node]](
            repeating: [], count: (ids.max() ?? -1) + 1)
        for (i, node) in ordered.enumerated() { groups[ids[i]].append(node) }
        // Largest first, so the packer puts the graph's main structure in the middle. Ties broken by
        // name, because "whichever the union-find rooted first" is not something the picture should
        // be able to depend on.
        let clusters = groups.filter { $0.count > 1 }.sorted { lhs, rhs in
            lhs.count == rhs.count ? lhs[0].name < rhs[0].name : lhs.count > rhs.count
        }
        return (clusters, groups.filter { $0.count == 1 }.map { $0[0] })
    }

    /// Edges as index pairs, self-relations dropped: a spring from a node to itself is a no-op that
    /// would only add noise.
    ///
    /// Sorted, because floating-point addition is not associative: the same springs summed in a
    /// different order give answers that differ in the last bits, and the store's row order is not
    /// something this layout should be able to see. Sorting makes "same graph in, identical
    /// positions out" true of the edge list too, not just the node list.
    static func springIndices(
        _ edges: [KnowledgeGraphSnapshot.Edge], index: [String: Int]
    ) -> [(a: Int, b: Int)] {
        edges.compactMap { edge -> (a: Int, b: Int)? in
            guard let a = index[edge.from], let b = index[edge.to], a != b else { return nil }
            return (a, b)
        }.sorted { $0.a == $1.a ? $0.b < $1.b : $0.a < $1.a }
    }

    /// Connected components over `springs`, as a cluster id per node. Shared with
    /// `KnowledgeGraphSimulation`, which needs the same grouping every frame.
    ///
    /// Ids are handed out in node order rather than in whatever order the union-find happens to root
    /// things, so the numbering — and therefore the order per-cluster sums are accumulated in —
    /// depends on the graph alone.
    static func clusterIDs(count: Int, springs: [(a: Int, b: Int)]) -> [Int] {
        var parent = Array(0..<count)
        func find(_ start: Int) -> Int {
            var root = start
            while parent[root] != root { root = parent[root] }
            var walk = start
            while parent[walk] != root {
                let next = parent[walk]
                parent[walk] = root
                walk = next
            }
            return root
        }
        for (a, b) in springs {
            let rootA = find(a), rootB = find(b)
            if rootA != rootB { parent[max(rootA, rootB)] = min(rootA, rootB) }
        }
        var idForRoot = [Int](repeating: -1, count: count)
        var ids = [Int](repeating: 0, count: count)
        var next = 0
        for i in 0..<count {
            let root = find(i)
            if idForRoot[root] < 0 {
                idForRoot[root] = next
                next += 1
            }
            ids[i] = idForRoot[root]
        }
        return ids
    }

    // MARK: - Simulation

    /// One cluster, relaxed on its own and scaled so that a typical relation inside it is one unit
    /// long — the common measure that lets clusters of different sizes be packed together without
    /// one of them ending up drawn at a different density from the rest.
    private struct Cluster {
        var names: [String]
        var xs: [Double]
        var ys: [Double]
        /// Distance from the cluster's own center to its outermost node, plus room for that node.
        var radius: Double
        /// Where the packer put the cluster's center.
        var x = 0.0
        var y = 0.0
    }

    /// Relaxes each cluster on its own, packs them so none overlaps, and scales the result into the
    /// disc.
    private static func packed(
        _ clusters: [[KnowledgeGraphSnapshot.Node]], edges: [KnowledgeGraphSnapshot.Edge]
    ) -> [String: KnowledgeGraphPoint] {
        guard !clusters.isEmpty else { return [:] }

        // Node → (cluster, place within it), so the edge list is bucketed in one pass instead of
        // being scanned once per cluster.
        var location: [String: (cluster: Int, local: Int)] = [:]
        location.reserveCapacity(clusters.reduce(0) { $0 + $1.count })
        for (c, cluster) in clusters.enumerated() {
            for (i, node) in cluster.enumerated() { location[node.name] = (c, i) }
        }
        var springs = [[(a: Int, b: Int)]](repeating: [], count: clusters.count)
        for edge in edges {
            guard let from = location[edge.from], let to = location[edge.to],
                from.cluster == to.cluster, from.local != to.local
            else { continue }
            springs[from.cluster].append((from.local, to.local))
        }
        for c in springs.indices {
            springs[c].sort { $0.a == $1.a ? $0.b < $1.b : $0.a < $1.a }
        }

        var laid = clusters.indices.map {
            relaxed(names: clusters[$0].map(\.name), springs: springs[$0])
        }
        // The largest keeps the middle; the rest take the first free spot around it.
        for i in laid.indices where i > 0 {
            let spot = freeSpot(radius: laid[i].radius, among: laid[0..<i])
            laid[i].x = spot.x
            laid[i].y = spot.y
        }

        var order: [String] = []
        var xs: [Double] = []
        var ys: [Double] = []
        for cluster in laid {
            for (i, name) in cluster.names.enumerated() {
                order.append(name)
                xs.append(cluster.xs[i] + cluster.x)
                ys.append(cluster.ys[i] + cluster.y)
            }
        }
        return normalized(order: order, xs: xs, ys: ys)
    }

    /// Seeds one cluster's nodes on a circle and runs the fixed relaxation schedule, then centers it
    /// and scales it to unit spacing.
    private static func relaxed(names: [String], springs: [(a: Int, b: Int)]) -> Cluster {
        var xs = [Double](repeating: 0, count: names.count)
        var ys = [Double](repeating: 0, count: names.count)
        for i in names.indices {
            // Seed on a circle in type-grouped order, so same-typed entities start as neighbors
            // and the relaxation tends to keep them clustered — the picture reads by type without
            // the layout ever having to force it.
            let angle = 2 * Double.pi * Double(i) / Double(names.count) - .pi / 2
            xs[i] = 0.62 * cos(angle)
            ys[i] = 0.62 * sin(angle)
        }

        var dx = [Double](repeating: 0, count: names.count)
        var dy = [Double](repeating: 0, count: names.count)
        for pass in 0..<iterations {
            for i in dx.indices { dx[i] = 0; dy[i] = 0 }

            // Repulsion: every pair, inverse-square, computed once and applied to both ends.
            for i in 0..<names.count {
                for j in (i + 1)..<names.count {
                    var vx = xs[i] - xs[j]
                    var vy = ys[i] - ys[j]
                    var distance = (vx * vx + vy * vy).squareRoot()
                    if distance < minimumSeparation {
                        // Coincident nodes have no direction to separate along; give them a fixed
                        // one derived from their order so the result stays reproducible.
                        if distance == 0 {
                            let angle = 2 * Double.pi * Double(i * 31 + j) / Double(names.count * 32)
                            vx = cos(angle)
                            vy = sin(angle)
                        }
                        distance = minimumSeparation
                    }
                    let force = repulsion / (distance * distance)
                    let ux = vx / distance, uy = vy / distance
                    dx[i] += ux * force; dy[i] += uy * force
                    dx[j] -= ux * force; dy[j] -= uy * force
                }
            }

            // Springs: linear in distance, so a long edge pulls harder than a short one.
            for (a, b) in springs {
                let vx = xs[b] - xs[a]
                let vy = ys[b] - ys[a]
                let distance = (vx * vx + vy * vy).squareRoot()
                guard distance > 0 else { continue }
                let force = attraction * distance
                let ux = vx / distance, uy = vy / distance
                dx[a] += ux * force; dy[a] += uy * force
                dx[b] -= ux * force; dy[b] -= uy * force
            }

            // Weak pull toward the cluster's own middle: repulsion alone would let a sparse cluster
            // drift outward forever, and its extent has to stay finite for the packer to use it.
            for i in 0..<names.count {
                dx[i] -= xs[i] * 0.02
                dy[i] -= ys[i] * 0.02
            }

            let step = initialStep * (1 - Double(pass) / Double(iterations))
            for i in 0..<names.count {
                xs[i] += dx[i] * step
                ys[i] += dy[i] * step
            }
        }

        // Center on the centroid and rescale so the mean relation is one unit long. Scaling by the
        // *relations* rather than by the cluster's extent is what keeps node spacing comparable
        // across clusters: a five-node chain and a five-node star have very different extents but
        // the same idea of how far apart two related entities sit.
        let count = Double(names.count)
        let cx = xs.reduce(0, +) / count
        let cy = ys.reduce(0, +) / count
        var total = 0.0
        for (a, b) in springs {
            let vx = xs[b] - xs[a], vy = ys[b] - ys[a]
            total += (vx * vx + vy * vy).squareRoot()
        }
        var extent = 0.0
        for i in names.indices {
            let vx = xs[i] - cx, vy = ys[i] - cy
            extent = max(extent, (vx * vx + vy * vy).squareRoot())
        }
        // A cluster with no usable springs (only duplicates of a self-relation) or one that
        // collapsed onto a point: fall back to its extent, then to no scaling at all.
        var scale = 1.0
        if !springs.isEmpty, total > 0 {
            scale = Double(springs.count) / total
        } else if extent > 0 {
            scale = 1 / extent
        }
        for i in names.indices {
            xs[i] = (xs[i] - cx) * scale
            ys[i] = (ys[i] - cy) * scale
        }
        // Half a unit of margin: the outermost node needs room for its own badge, and the packer
        // only knows about cluster discs.
        return Cluster(names: names, xs: xs, ys: ys, radius: extent * scale + 0.5)
    }

    /// The first spot a cluster of `radius` fits without touching any already placed, searched
    /// outward from the middle in rings so the packing stays compact.
    private static func freeSpot(
        radius: Double, among placed: ArraySlice<Cluster>
    ) -> (x: Double, y: Double) {
        let step = max(0.5, radius * 0.6)
        var budget = 4000
        var ring = 1
        while budget > 0 {
            let distance = Double(ring) * step
            let slots = min(64, max(8, Int((2 * Double.pi * distance / step).rounded(.up))))
            for slot in 0..<slots {
                budget -= 1
                // Offset per ring so successive rings don't line their slots up into spokes of
                // wasted space.
                let angle = 2 * Double.pi * Double(slot) / Double(slots) + Double(ring) * 0.4
                let x = distance * cos(angle), y = distance * sin(angle)
                let fits = placed.allSatisfy {
                    let vx = x - $0.x, vy = y - $0.y
                    return (vx * vx + vy * vy).squareRoot() >= $0.radius + radius + clusterGap
                }
                if fits { return (x, y) }
            }
            ring += 1
        }
        // Out of budget — a pathological graph of hundreds of clusters. Park it outside everything
        // placed so far, which cannot overlap, and let the live simulation tidy up.
        let outer = placed.reduce(0.0) {
            max($0, ($1.x * $1.x + $1.y * $1.y).squareRoot() + $1.radius)
        }
        let distance = outer + radius + clusterGap
        let angle = 2.39996 * Double(placed.count)
        return (distance * cos(angle), distance * sin(angle))
    }

    /// Nodes in the order they are seeded around the circle: grouped by type (types sorted, the
    /// untyped bucket last), names sorted within a type. A stable order from the data alone, so
    /// two snapshots holding the same entities seed identically no matter what order the store
    /// returned them in.
    private static func seedOrder(_ nodes: [KnowledgeGraphSnapshot.Node])
        -> [KnowledgeGraphSnapshot.Node]
    {
        nodes.sorted { lhs, rhs in
            if lhs.type != rhs.type {
                if lhs.type.isEmpty { return false }
                if rhs.type.isEmpty { return true }
                return lhs.type < rhs.type
            }
            return lhs.name < rhs.name
        }
    }

    /// Recenters on the middle of the packed picture and scales the widest extent to fill the disc,
    /// so a graph of two nodes and a graph of two hundred both use the whole canvas.
    private static func normalized(
        order: [String], xs: [Double], ys: [Double]
    ) -> [String: KnowledgeGraphPoint] {
        guard !order.isEmpty else { return [:] }
        // The bounding box's middle rather than the centroid: with clusters packed around each
        // other, the centroid follows wherever the nodes are densest, which would push the picture
        // off to one side of the canvas.
        let cx = ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2
        let cy = ((ys.min() ?? 0) + (ys.max() ?? 0)) / 2
        var extent = 0.0
        for i in order.indices {
            let vx = xs[i] - cx, vy = ys[i] - cy
            extent = max(extent, (vx * vx + vy * vy).squareRoot())
        }
        // Everything collapsed onto one point (a lone cluster of one, or a fully degenerate input):
        // leave it centered rather than dividing by zero.
        guard extent > 0 else {
            return Dictionary(
                uniqueKeysWithValues: order.map { ($0, KnowledgeGraphPoint(x: 0, y: 0)) })
        }
        // 0.85 rather than 1: the outermost node keeps room for its badge and label inside the
        // view's own margins, and the isolated ring sits outside this.
        let scale = 0.85 / extent
        var positions: [String: KnowledgeGraphPoint] = [:]
        positions.reserveCapacity(order.count)
        for (i, name) in order.enumerated() {
            positions[name] = KnowledgeGraphPoint(x: (xs[i] - cx) * scale, y: (ys[i] - cy) * scale)
        }
        return positions
    }

    /// Isolated nodes, evenly spaced on a ring, in the same type-grouped order the simulation seeds
    /// with — so the border reads as grouped too.
    private static func place(
        _ nodes: [KnowledgeGraphSnapshot.Node], radius: Double,
        into positions: inout [String: KnowledgeGraphPoint]
    ) {
        let order = seedOrder(nodes).map(\.name)
        guard !order.isEmpty else { return }
        if order.count == 1, positions.isEmpty {
            positions[order[0]] = KnowledgeGraphPoint(x: 0, y: 0)
            return
        }
        for (i, name) in order.enumerated() {
            let angle = 2 * Double.pi * Double(i) / Double(order.count) - .pi / 2
            positions[name] = KnowledgeGraphPoint(x: radius * cos(angle), y: radius * sin(angle))
        }
    }
}
