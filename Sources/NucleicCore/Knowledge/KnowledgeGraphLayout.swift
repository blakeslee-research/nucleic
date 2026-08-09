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

    /// Positions keyed by entity name, for every node in `snapshot`.
    ///
    /// Degree-0 entities — the ones nothing relates to, which is most of a young graph — are laid
    /// out separately on an outer ring rather than thrown into the simulation, where having no
    /// springs would let repulsion alone fling them to the rim in whatever order the pass happened
    /// to reach them. Connected nodes get the middle, isolated ones a tidy border.
    public static func positions(for snapshot: KnowledgeGraphSnapshot) -> [String: KnowledgeGraphPoint] {
        let connected = Set(snapshot.edges.flatMap { [$0.from, $0.to] })
        let simulated = snapshot.nodes.filter { connected.contains($0.name) }
        let isolated = snapshot.nodes.filter { !connected.contains($0.name) }

        var positions = relax(nodes: simulated, edges: snapshot.edges)
        // With nothing connected the whole graph is the ring, so let it use the full disc.
        let ringRadius = simulated.isEmpty ? 0.74 : 0.98
        place(isolated, radius: ringRadius, into: &positions)
        return positions
    }

    // MARK: - Simulation

    /// Seeds the connected nodes and runs the fixed relaxation schedule.
    private static func relax(
        nodes: [KnowledgeGraphSnapshot.Node], edges: [KnowledgeGraphSnapshot.Edge]
    ) -> [String: KnowledgeGraphPoint] {
        guard !nodes.isEmpty else { return [:] }
        // A single connected node cannot have a neighbor to be pushed away from — a self-relation
        // is the only edge it can own — so it belongs in the middle rather than in the simulation.
        if nodes.count == 1 { return [nodes[0].name: KnowledgeGraphPoint(x: 0, y: 0)] }

        let order = seedOrder(nodes)
        let index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        var xs = [Double](repeating: 0, count: order.count)
        var ys = [Double](repeating: 0, count: order.count)
        for (i, _) in order.enumerated() {
            // Seed on a circle in type-grouped order, so same-typed entities start as neighbors
            // and the relaxation tends to keep them clustered — the picture reads by type without
            // the layout ever having to force it.
            let angle = 2 * Double.pi * Double(i) / Double(order.count) - .pi / 2
            xs[i] = 0.62 * cos(angle)
            ys[i] = 0.62 * sin(angle)
        }

        // Edges as index pairs, once, rather than a name lookup inside the hot loop. Self-relations
        // are dropped: a spring from a node to itself is a no-op that would only add noise.
        //
        // Sorted, because floating-point addition is not associative: the same springs summed in a
        // different order give answers that differ in the last bits, and the store's row order is
        // not something this layout should be able to see. Sorting makes "same graph in, identical
        // positions out" true of the edge list too, not just the node list.
        let springs: [(Int, Int)] = edges.compactMap { edge -> (Int, Int)? in
            guard let a = index[edge.from], let b = index[edge.to], a != b else { return nil }
            return (a, b)
        }.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }

        var dx = [Double](repeating: 0, count: order.count)
        var dy = [Double](repeating: 0, count: order.count)
        for pass in 0..<iterations {
            for i in dx.indices { dx[i] = 0; dy[i] = 0 }

            // Repulsion: every pair, inverse-square, computed once and applied to both ends.
            for i in 0..<order.count {
                for j in (i + 1)..<order.count {
                    var vx = xs[i] - xs[j]
                    var vy = ys[i] - ys[j]
                    var distance = (vx * vx + vy * vy).squareRoot()
                    if distance < minimumSeparation {
                        // Coincident nodes have no direction to separate along; give them a fixed
                        // one derived from their order so the result stays reproducible.
                        if distance == 0 {
                            let angle = 2 * Double.pi * Double(i * 31 + j) / Double(order.count * 32)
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

            // Weak pull toward the origin: repulsion alone would let a sparse graph drift outward
            // forever, and every node must end up inside the unit disc.
            for i in 0..<order.count {
                dx[i] -= xs[i] * 0.02
                dy[i] -= ys[i] * 0.02
            }

            let step = initialStep * (1 - Double(pass) / Double(iterations))
            for i in 0..<order.count {
                xs[i] += dx[i] * step
                ys[i] += dy[i] * step
            }
        }

        return normalized(order: order, xs: xs, ys: ys)
    }

    /// Nodes in the order they are seeded around the circle: grouped by type (types sorted, the
    /// untyped bucket last), names sorted within a type. A stable order from the data alone, so
    /// two snapshots holding the same entities seed identically no matter what order the store
    /// returned them in.
    private static func seedOrder(_ nodes: [KnowledgeGraphSnapshot.Node]) -> [String] {
        nodes.sorted { lhs, rhs in
            if lhs.type != rhs.type {
                if lhs.type.isEmpty { return false }
                if rhs.type.isEmpty { return true }
                return lhs.type < rhs.type
            }
            return lhs.name < rhs.name
        }.map(\.name)
    }

    /// Recenters on the centroid and scales the widest extent to fill the disc, so a graph of two
    /// nodes and a graph of two hundred both use the whole canvas.
    private static func normalized(
        order: [String], xs: [Double], ys: [Double]
    ) -> [String: KnowledgeGraphPoint] {
        let count = Double(order.count)
        let cx = xs.reduce(0, +) / count
        let cy = ys.reduce(0, +) / count
        var extent = 0.0
        for i in order.indices {
            let vx = xs[i] - cx, vy = ys[i] - cy
            extent = max(extent, (vx * vx + vy * vy).squareRoot())
        }
        // Everything collapsed onto one point (possible only for a fully degenerate input): leave
        // it centered rather than dividing by zero.
        guard extent > 0 else {
            return Dictionary(
                uniqueKeysWithValues: order.map { ($0, KnowledgeGraphPoint(x: 0, y: 0)) })
        }
        // 0.88 rather than 1: the outermost node keeps room for its badge and label inside the
        // view's own margins.
        let scale = 0.88 / extent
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
        let order = seedOrder(nodes)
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
