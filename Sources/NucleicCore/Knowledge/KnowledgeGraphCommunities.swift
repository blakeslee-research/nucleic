import Foundation

/// The graph's **communities** — the groups the viewer lays out, draws apart and captions.
///
/// `KnowledgeGraphLayout.clusterIDs` answers a coarser question: which nodes are reachable from
/// which. That is the right grouping for a young graph, where a project's knowledge is a scatter of
/// small islands — and it stops saying anything at all the moment those islands join up. Past a few
/// hundred entities a project's graph is *one* connected component, so grouping by component gives
/// one group, every cluster force in `KnowledgeGraphSimulation` has nothing to separate, and the
/// picture is a single undifferentiated ball. Which is exactly what the viewer looked like at 365
/// entities.
///
/// So the grouping is modularity instead: partition the graph so that far more relations fall
/// *inside* groups than a random graph with the same degrees would put there. That is the standard
/// answer to "what are the natural parts of this network", it needs no parameter chosen per project,
/// and on a knowledge graph it recovers what a reader would call topics — the entities that talk to
/// each other about one thing. Communities only ever *subdivide* a component: two entities with no
/// path between them are never grouped together, whatever the modularity says.
///
/// The method is Louvain — greedily move each node to the neighbouring community that most improves
/// modularity, collapse the result, repeat — which is near-linear in the relation count and settles
/// in two or three levels at this scale.
///
/// **Determinism is a requirement, not a nicety.** The viewer re-reads the store every two seconds
/// and re-runs this on what it finds; a partition that answered differently for the same graph would
/// reshuffle the picture continuously. Every choice here is therefore pinned: nodes are visited in
/// index order, ties between equally good communities go to the lowest index, parallel edges are
/// collapsed through a *sorted* list rather than a dictionary, and the passes are bounded by a fixed
/// count rather than by a convergence test — the same reason `KnowledgeGraphLayout.iterations` is a
/// fixed 220. Same graph in, identical ids out.
enum KnowledgeGraphCommunities {
    /// Components at or below this size are left whole. Splitting a nine-node component invents
    /// structure rather than revealing it: at that size the reader can see the shape directly, and
    /// the component boundary is already the honest grouping.
    static let subdivideAbove = 24

    /// Communities smaller than this are folded into the neighbour they share the most relations
    /// with. Modularity is happy to leave a two-node tassel hanging off a big group as a community
    /// of its own; the layout would then hand it a ball, a gap and a caption, which is a lot of
    /// picture for something that is really part of its neighbour.
    static let minimumSize = 4

    /// How many times the graph may be collapsed and re-optimized. Louvain converges in two or
    /// three levels at this scale; the cap is what makes the cost predictable.
    static let maxLevels = 8

    /// Local-moving passes per level. Same reasoning: bounded rather than run to convergence.
    static let maxPasses = 12

    /// Modularity resolution. 1 is the classical definition — no thumb on the scale toward bigger
    /// or smaller groups.
    static let resolution = 1.0

    /// A community id per node, in node order, contiguous from 0.
    ///
    /// Every community lies inside one connected component. Components at or below
    /// ``subdivideAbove`` come back as a single community each, so a young graph of small islands
    /// gets exactly the grouping `clusterIDs` gave it and nothing about it changes.
    static func partition(count: Int, springs: [(a: Int, b: Int)]) -> [Int] {
        guard count > 0 else { return [] }
        let components = KnowledgeGraphLayout.clusterIDs(count: count, springs: springs)
        let componentCount = (components.max() ?? -1) + 1
        var members = [[Int]](repeating: [], count: componentCount)
        for i in 0..<count { members[components[i]].append(i) }
        // Nothing big enough to subdivide: the components *are* the communities, and this costs one
        // pass over the nodes. The common case for a graph that has not grown up yet.
        guard members.contains(where: { $0.count > subdivideAbove }) else { return components }

        // Each node's place within its own component, so a component can be optimized as a graph in
        // its own right with indices 0..<size.
        var local = [Int](repeating: 0, count: count)
        for group in members {
            for (place, node) in group.enumerated() { local[node] = place }
        }
        var componentEdges = [[(a: Int, b: Int)]](repeating: [], count: componentCount)
        for (a, b) in springs {
            // Both ends share a component by construction — that is what the union-find established.
            componentEdges[components[a]].append((local[a], local[b]))
        }

        var labels = [Int](repeating: 0, count: count)
        var next = 0
        for (component, group) in members.enumerated() {
            let edges = componentEdges[component]
            let raw = group.count > subdivideAbove
                ? louvain(count: group.count, edges: edges)
                : [Int](repeating: 0, count: group.count)
            let ids = absorbingSmallCommunities(raw, edges: edges)
            let span = (ids.max() ?? -1) + 1
            for (place, node) in group.enumerated() { labels[node] = next + ids[place] }
            next += span
        }
        // Components are numbered in node order already, and so are the communities inside each, so
        // the labels are contiguous and in node order as they stand. Renumber anyway: it is one pass
        // and it makes the postcondition true by construction rather than by argument.
        return contiguous(labels).ids
    }

    // MARK: - Louvain

    /// One level of the collapsed graph: weighted, undirected, with a self-loop per node carrying
    /// the relations the level below folded inside it.
    private struct Level {
        var count: Int
        /// Neighbour lists. Each undirected edge appears at both ends; self-loops are not here.
        var neighbors: [[(node: Int, weight: Double)]]
        /// The loop at each node — twice the weight of the relations it absorbed, since an internal
        /// relation contributes to both of its ends.
        var selfLoops: [Double]
        /// Weight incident to each node, its self-loop included. The `k` of the modularity gain.
        var degrees: [Double]
        /// Twice the graph's total weight — the `2m` every gain is normalized by.
        var totalWeight: Double
    }

    /// Communities for one component, as a community id per local index.
    private static func louvain(count: Int, edges: [(a: Int, b: Int)]) -> [Int] {
        var graph = level(count: count, edges: edges)
        // Where each original node currently lives, rewritten as the graph is collapsed.
        var mapping = Array(0..<count)
        for _ in 0..<maxLevels {
            let (ids, communities) = contiguous(localMoving(graph))
            // Nothing merged: further levels would do the same, and collapsing would be a no-op.
            guard communities < graph.count else { break }
            mapping = mapping.map { ids[$0] }
            guard communities > 1 else { break }
            graph = aggregate(graph, community: ids, communityCount: communities)
        }
        return mapping
    }

    /// Builds a level from a plain edge list, collapsing parallel relations into weights.
    private static func level(count: Int, edges: [(a: Int, b: Int)]) -> Level {
        var neighbors = [[(node: Int, weight: Double)]](repeating: [], count: count)
        var selfLoops = [Double](repeating: 0, count: count)
        // Sorted and run-length collapsed rather than tallied in a dictionary: a dictionary's
        // iteration order is not the graph's, and the neighbour order decides the order the gains
        // are summed in.
        var pairs = edges.map { $0.a <= $0.b ? ($0.a, $0.b) : ($0.b, $0.a) }
        pairs.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        var start = 0
        while start < pairs.count {
            var end = start
            while end < pairs.count, pairs[end] == pairs[start] { end += 1 }
            let weight = Double(end - start)
            let (a, b) = pairs[start]
            if a == b {
                selfLoops[a] += 2 * weight
            } else {
                neighbors[a].append((b, weight))
                neighbors[b].append((a, weight))
            }
            start = end
        }
        var degrees = [Double](repeating: 0, count: count)
        for i in 0..<count {
            degrees[i] = selfLoops[i] + neighbors[i].reduce(0) { $0 + $1.weight }
        }
        return Level(
            count: count, neighbors: neighbors, selfLoops: selfLoops, degrees: degrees,
            totalWeight: degrees.reduce(0, +))
    }

    /// The greedy pass: repeatedly move each node to whichever neighbouring community gains the most
    /// modularity, until a pass moves nobody or the pass budget runs out.
    private static func localMoving(_ graph: Level) -> [Int] {
        var community = Array(0..<graph.count)
        guard graph.totalWeight > 0 else { return community }
        // Total degree per community — the `Σtot` of the gain, kept incrementally rather than
        // recomputed per candidate.
        var totals = graph.degrees
        let scale = resolution / graph.totalWeight
        var weightTo = [Double](repeating: 0, count: graph.count)
        var touched: [Int] = []
        touched.reserveCapacity(16)

        for _ in 0..<maxPasses {
            var moved = false
            for i in 0..<graph.count {
                let home = community[i]
                let degree = graph.degrees[i]
                // Take the node out of its community first, or its own degree shows up in the cost
                // of moving back into it.
                totals[home] -= degree

                for (neighbor, weight) in graph.neighbors[i] where neighbor != i {
                    let candidate = community[neighbor]
                    if weightTo[candidate] == 0 { touched.append(candidate) }
                    weightTo[candidate] += weight
                }
                // Staying put is always on the ballot, even with no relation left inside home.
                if weightTo[home] == 0 { touched.append(home) }

                var best = home
                var bestGain = weightTo[home] - totals[home] * degree * scale
                for candidate in touched where candidate != home {
                    let gain = weightTo[candidate] - totals[candidate] * degree * scale
                    // Strictly better, or as good and lower-numbered: a tie must not be broken by
                    // whichever neighbour the adjacency list happened to reach first.
                    if gain > bestGain + 1e-12 || (gain > bestGain - 1e-12 && candidate < best) {
                        best = candidate
                        bestGain = gain
                    }
                }

                for candidate in touched { weightTo[candidate] = 0 }
                touched.removeAll(keepingCapacity: true)
                totals[best] += degree
                if best != home {
                    community[i] = best
                    moved = true
                }
            }
            if !moved { break }
        }
        return community
    }

    /// Collapses each community into a single node, carrying its internal weight as a self-loop, so
    /// the next level optimizes over groups instead of nodes.
    private static func aggregate(_ graph: Level, community: [Int], communityCount: Int) -> Level {
        var selfLoops = [Double](repeating: 0, count: communityCount)
        var pairs: [(a: Int, b: Int, weight: Double)] = []
        for i in 0..<graph.count {
            selfLoops[community[i]] += graph.selfLoops[i]
            for (neighbor, weight) in graph.neighbors[i] {
                // Each undirected edge once.
                guard neighbor > i else { continue }
                let a = community[i], b = community[neighbor]
                if a == b {
                    selfLoops[a] += 2 * weight
                } else {
                    pairs.append((min(a, b), max(a, b), weight))
                }
            }
        }
        pairs.sort { $0.a == $1.a ? $0.b < $1.b : $0.a < $1.a }

        var neighbors = [[(node: Int, weight: Double)]](repeating: [], count: communityCount)
        var start = 0
        while start < pairs.count {
            var end = start
            var weight = 0.0
            while end < pairs.count, pairs[end].a == pairs[start].a, pairs[end].b == pairs[start].b {
                weight += pairs[end].weight
                end += 1
            }
            neighbors[pairs[start].a].append((pairs[start].b, weight))
            neighbors[pairs[start].b].append((pairs[start].a, weight))
            start = end
        }
        var degrees = [Double](repeating: 0, count: communityCount)
        for i in 0..<communityCount {
            degrees[i] = selfLoops[i] + neighbors[i].reduce(0) { $0 + $1.weight }
        }
        return Level(
            count: communityCount, neighbors: neighbors, selfLoops: selfLoops, degrees: degrees,
            totalWeight: degrees.reduce(0, +))
    }

    // MARK: - Tidying

    /// Folds every community below ``minimumSize`` into the one it shares the most relations with,
    /// smallest first. One fold per round, because absorbing a community changes what its neighbours
    /// weigh — and the round count is bounded by the community count, since every round removes one.
    private static func absorbingSmallCommunities(
        _ community: [Int], edges: [(a: Int, b: Int)]
    ) -> [Int] {
        var ids = contiguous(community).ids
        for _ in 0..<community.count {
            var sizes = [Int](repeating: 0, count: (ids.max() ?? -1) + 1)
            for id in ids { sizes[id] += 1 }
            guard sizes.count > 1 else { break }
            // Smallest first, ties to the lowest id.
            var target = -1
            for id in sizes.indices where sizes[id] < minimumSize {
                if target < 0 || sizes[id] < sizes[target] { target = id }
            }
            guard target >= 0 else { break }

            var weights = [Double](repeating: 0, count: sizes.count)
            for (a, b) in edges {
                let ca = ids[a], cb = ids[b]
                guard ca != cb else { continue }
                if ca == target { weights[cb] += 1 }
                if cb == target { weights[ca] += 1 }
            }
            var host = -1
            for id in weights.indices where id != target && weights[id] > 0 {
                if host < 0 || weights[id] > weights[host] { host = id }
            }
            // A community with no relation out of it is a component of its own, and this is called
            // per component — so this only happens when `target` is the whole component. Leave it.
            guard host >= 0 else { break }
            for i in ids.indices where ids[i] == target { ids[i] = host }
            ids = contiguous(ids).ids
        }
        return ids
    }

    /// Renumbers ids contiguously from 0 in index order, so the numbering depends on the graph and
    /// not on the order a pass happened to create groups in.
    private static func contiguous(_ ids: [Int]) -> (ids: [Int], count: Int) {
        var remap: [Int: Int] = [:]
        remap.reserveCapacity(ids.count)
        var result = [Int](repeating: 0, count: ids.count)
        var next = 0
        for (i, id) in ids.enumerated() {
            if let mapped = remap[id] {
                result[i] = mapped
            } else {
                remap[id] = next
                result[i] = next
                next += 1
            }
        }
        return (result, next)
    }
}
