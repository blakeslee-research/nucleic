import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing

/// The fold memo keeps every project's pool in sidebar order across folds: a re-folded host
/// rebuilds only the rows whose inputs changed, moves only those within their pools by binary
/// search with the exact comparator, keeps the merged row index by host, and hands back worker
/// templates whose key is unchanged. Every case folds one snapshot through the memo and through
/// the reference fold (`memo: nil` — every row built, every pool fully sorted, every table merged
/// afresh) and requires the two to agree; the counts come from the memo's test instrumentation.
///
/// The mesh is the owner-scale shape: 3,000 rows on three hosts over 40 projects, supervisors of
/// nine with Orchestra batches and sequences, repeated timestamps so the id tie-break is exercised.
@Suite("Nucleic projection fold ordering")
struct NucleicProjectionFoldOrderingTests {
    // MARK: - Complexity

    @Test("unchanged inputs construct, compare and reinsert nothing")
    func unchangedInputsDoNoWork() throws {
        var mesh = OrderingMesh.standard()
        let memo = NucleicProjectionFoldMemo()
        _ = mesh.fold(memo)

        // The same snapshot: every host is reused whole.
        memo.testInstrumentation = .init()
        let reused = mesh.fold(memo)
        #expect(try #require(memo.testInstrumentation) == .init())
        mesh.expectMatchesReference(reused)

        // Every host re-folds (its revision moved) but no row did: still nothing to rebuild or move.
        for index in mesh.hosts.indices { mesh.hosts[index].revision += 1 }
        memo.testInstrumentation = .init()
        let refolded = mesh.fold(memo)
        let counts = try #require(memo.testInstrumentation)
        #expect(counts.rowConstructions == 0)
        #expect(counts.orderComparisons == 0)
        #expect(counts.reinsertions == 0)
        #expect(counts.poolSorts == 0)
        #expect(counts.indexWrites == 0)
        #expect(counts.workerTemplateBuilds == 0)
        #expect(counts.workerTemplateReuses > 0)
        #expect(memo.statistics.hostFolds == 6)
        mesh.expectMatchesReference(refolded)
    }

    @Test("one changed timestamp rebuilds one row and binary-inserts it in at most 12 comparisons")
    func oneTimestampChange() throws {
        var mesh = OrderingMesh.standard()
        let memo = NucleicProjectionFoldMemo()
        _ = mesh.fold(memo)

        // Newest of all (to the top of its pool), then onto an existing timestamp (a tie the id
        // breaks), then back to none (`createdAt` decides).
        for value: TimeInterval? in [1_000_000, OrderingMesh.lastUserMessage(of: 7 * 3), nil] {
            mesh.update("h1-r500") { $0.lastUserMessageAt = value }
            memo.testInstrumentation = .init()
            let projection = mesh.fold(memo)
            let counts = try #require(memo.testInstrumentation)
            let pool = try #require(
                projection.projects.first { $0.sessionPool.contains { $0.id == mesh.key("h1-r500") } })
            #expect(counts.rowConstructions == 1)
            #expect(counts.reinsertions == 1)
            #expect(counts.poolSorts == 0)
            #expect(counts.orderComparisons <= OrderingMesh.binarySearchBound(pool.sessionPool.count))
            #expect(counts.orderComparisons <= 12)
            #expect(counts.indexWrites == 1)
            #expect(counts.workerTemplateBuilds == 0, "a supervisor's own row isn't in its tree")
            mesh.expectMatchesReference(projection)
        }
    }

    @Test("one pool of 3,000 rows still needs at most 12 comparisons")
    func singlePoolBound() throws {
        var mesh = OrderingMesh.standard(hosts: 1, rowsPerHost: 3_000, projectsPerHost: 1)
        let memo = NucleicProjectionFoldMemo()
        _ = mesh.fold(memo)
        for (row, value) in [("h0-r1234", 1_000_000.0), ("h0-r2", 3.5), ("h0-r2999", -1.0)] {
            mesh.update(row) { $0.lastUserMessageAt = value }
            memo.testInstrumentation = .init()
            let projection = mesh.fold(memo)
            let counts = try #require(memo.testInstrumentation)
            #expect(projection.projects.first?.sessionPool.count == 3_000)
            #expect(counts.reinsertions == 1)
            #expect(counts.orderComparisons <= 12)
            mesh.expectMatchesReference(projection, whole: false)
        }
    }

    // MARK: - Order equals the reference

    @Test("favorites, archiving, moves, resets, workers and ties all order as the reference does")
    func namedChangesMatchTheReference() throws {
        var mesh = OrderingMesh.standard()
        let memo = NucleicProjectionFoldMemo()
        _ = mesh.fold(memo)

        func step(
            _ name: String, reinsertions: Int? = nil,
            _ change: (inout OrderingMesh) -> Void
        ) throws {
            change(&mesh)
            memo.testInstrumentation = .init()
            let projection = mesh.fold(memo)
            let counts = try #require(memo.testInstrumentation)
            if let reinsertions {
                #expect(counts.reinsertions == reinsertions, "\(name)")
                #expect(counts.poolSorts == 0, "\(name)")
            }
            mesh.expectMatchesReference(projection, name, whole: false)
        }
        // The whole projection, open sessions included, once every change has landed.
        defer { mesh.expectMatchesReference(mesh.fold(memo), "after every named change") }

        try step("favorite on", reinsertions: 1) { $0.update("h0-r333") { $0.favorite = true } }
        try step("second favorite", reinsertions: 1) { $0.update("h0-r334") { $0.favorite = true } }
        try step("favorite off", reinsertions: 1) { $0.update("h0-r333") { $0.favorite = false } }
        // Archiving changes the main-session filter but not the sort key: replaced in place.
        try step("archive", reinsertions: 0) { $0.update("h2-r40") { $0.archived = true } }
        try step("unarchive", reinsertions: 0) { $0.update("h2-r40") { $0.archived = false } }
        try step("retitle", reinsertions: 0) { $0.update("h2-r41") { $0.title = "renamed" } }
        try step("project move", reinsertions: 1) {
            $0.update("h1-r77") { $0.project = "p20" }
        }
        try step("move into a new project", reinsertions: 1) {
            $0.update("h1-r78") { $0.project = "p-new" }
            $0.hosts[1].projects.append("p-new")
        }
        // h0-r1 and h0-r140 share project p0; r140's last message is at 1,200.
        try step("tie on timestamp", reinsertions: 1) {
            let other = $0.row("h0-r140")
            #expect(other.project == $0.row("h0-r1").project)
            $0.update("h0-r1") { $0.lastUserMessageAt = other.lastUserMessageAt }
        }
        try step("tie on creation") {
            let created = $0.row("h0-r21").createdAt
            $0.update("h0-r21") { $0.lastUserMessageAt = nil }
            $0.update("h0-r22") { $0.createdAt = created }
        }
        try step("worker spawned", reinsertions: 1) {
            let project = $0.row("h0-r100").project
            $0.append(
                OrderingMesh.Row(
                    id: "h0-spawned", project: project, title: "spawned",
                    status: .running, createdAt: 900_000, workerParent: "h0-r100",
                    workerRoot: "h0-r100",
                    batch: NucleicOrchestraBatchFacet(id: "batch-h0-r100", name: "Batch")),
                to: 0)
        }
        try step("worker finished", reinsertions: 0) {
            $0.update("h0-spawned") { $0.status = .finished }
        }
        try step("worker blocked") { $0.update("h0-r102") { $0.pendingApprovals = 1 } }
        try step("row removed") { $0.remove("h0-r555") }
        try step("host reset") { $0.reset(host: 2) }
        try step("host label") { $0.hosts[1].label = "Renamed Mac" }
        try step("local host") { $0.localHostID = "h1" }
        try step("host leaves") { $0.parked.append($0.hosts.remove(at: 1)) }
        try step("host returns") { $0.hosts.insert($0.parked.removeLast(), at: 1) }
        try step("host needs an update") { $0.hosts[0].ready = false }
        try step("host ready again") { $0.hosts[0].ready = true }
        try step("tallies appear") { $0.tallies = [:] }
        try step("one tally") {
            let key = $0.key("h0-r101")
            $0.tallies?[key] = 4_000
        }
    }

    @Test("randomized edits order and index exactly as the reference does")
    func randomizedEditsMatchTheReference() {
        // Each 3,000-row step folds the reference afresh (~0.5 s on a debug build), so the
        // owner-scale case takes fewer steps and the 360-row case carries the variety.
        for (seed, rows, steps) in [(UInt64(0x507), 1_000, 15), (0xC0FFEE, 120, 100)] {
            var random = OrderingRandom(seed: seed)
            var mesh = OrderingMesh.standard(rowsPerHost: rows)
            let memo = NucleicProjectionFoldMemo()
            for index in 0..<steps {
                if index > 0 { mesh.mutate(using: &random) }
                let projection = mesh.fold(memo)
                // Order, index, projects, hosts, trees and rollups every step; the whole
                // projection (open sessions each embed their project's pool) at checkpoints.
                let checkpoint = index % OrderingMesh.checkpointInterval == 0 || index == steps - 1
                if !mesh.expectMatchesReference(
                    projection, "seed \(seed) step \(index)", whole: checkpoint)
                {
                    return
                }
            }
            #expect(memo.statistics.hostReuses > 0)
        }
    }

    // MARK: - Worker-group retention

    @Test("worker-group arrays are the same storage until a key field changes")
    func workerGroupsAreRetained() throws {
        var mesh = OrderingMesh.standard()
        let memo = NucleicProjectionFoldMemo()
        let supervisor = mesh.key("h0-r100")
        var built: [NucleicProjectionSessionKey] = []
        func fold() -> NucleicProjection {
            let projection = mesh.fold(memo) { built.append($0) }
            mesh.expectMatchesReference(projection, whole: false)
            return projection
        }
        // The whole projection, open sessions included, once every change has landed.
        defer { mesh.expectMatchesReference(mesh.fold(memo), "after every change") }
        func tree(_ projection: NucleicProjection) throws -> NucleicWorkerTree {
            try #require(projection.workerTrees[supervisor])
        }

        var current = try tree(fold())
        #expect(current.groups.count == 3, "a batch, a sequence and a lone worker")

        // An unrelated row on the same host re-folds the host; the tree is handed back.
        func expectRetained(_ name: String, _ change: (inout OrderingMesh) -> Void) throws {
            change(&mesh)
            built = []
            let projection = fold()
            let next = try tree(projection)
            #expect(sameStorage(next.groups, current.groups), "\(name): groups rebuilt")
            #expect(sameStorage(next.workers, current.workers), "\(name): workers rebuilt")
            // Every row of the tree shares the anchor's arrays.
            let worker = try #require(projection.workerTrees[mesh.key("h0-r101")])
            #expect(sameStorage(worker.groups, next.groups), "\(name)")
            #expect(!built.contains(supervisor), "\(name)")
            current = next
        }
        func expectRebuilt(_ name: String, _ change: (inout OrderingMesh) -> Void) throws {
            change(&mesh)
            built = []
            let next = try tree(fold())
            #expect(!sameStorage(next.groups, current.groups), "\(name): groups kept")
            #expect(built.contains(supervisor), "\(name)")
            current = next
            // …and kept again once nothing in the key moves.
            try expectRetained("\(name), then an unrelated change") {
                $0.update("h0-r500") { $0.title += "!" }
            }
        }

        try expectRetained("unrelated title") { $0.update("h0-r500") { $0.title = "elsewhere" } }
        try expectRetained("supervisor's own row") { $0.update("h0-r100") { $0.title = "boss" } }
        try expectRetained("unrelated favorite") { $0.update("h0-r200") { $0.favorite = true } }

        try expectRebuilt("worker status") { $0.update("h0-r103") { $0.status = .finished } }
        try expectRebuilt("worker title") { $0.update("h0-r109") { $0.title = "solo, renamed" } }
        try expectRebuilt("dependency title (waitingOn)") {
            $0.update("h0-r106") { $0.title = "first step, renamed" }
        }
        try expectRebuilt("batch placement name") {
            $0.update("h0-r102") {
                $0.batch = NucleicOrchestraBatchFacet(id: "batch-h0-r100", name: "Renamed")
            }
        }
        try expectRebuilt("batch membership") {
            $0.update("h0-r105") {
                $0.batch = NucleicOrchestraBatchFacet(id: "batch-other", name: "Other")
            }
        }
        try expectRebuilt("sequence step") {
            $0.update("h0-r107") { $0.sequence = $0.sequence.map { s in
                NucleicOrchestraSequenceFacet(
                    id: s.id, name: s.name, step: 9, count: s.count,
                    dependsOnWorkerID: s.dependsOnWorkerID)
            } }
        }
        try expectRebuilt("worker creation order") {
            $0.update("h0-r104") { $0.createdAt = -50 }
        }
        try expectRebuilt("worker approval") { $0.update("h0-r101") { $0.pendingApprovals = 2 } }
        try expectRebuilt("worker spawned") {
            let project = $0.row("h0-r100").project
            $0.append(
                OrderingMesh.Row(
                    id: "h0-late", project: project, title: "late",
                    status: .running, createdAt: 800_000, workerParent: "h0-r100",
                    workerRoot: "h0-r100"),
                to: 0)
        }
        try expectRebuilt("worker removed") { $0.remove("h0-late") }
        try expectRebuilt("tallies appear") { $0.tallies = [:] }
        try expectRebuilt("one worker's tally") {
            let key = $0.key("h0-r101")
            $0.tallies?[key] = 1_200
        }
        try expectRebuilt("host label") { $0.hosts[0].label = "Studio" }
    }

    @Test("the construction observer fires only for templates actually built")
    func observerCountsBuiltTemplatesOnly() {
        var mesh = OrderingMesh.standard(rowsPerHost: 200)
        let memo = NucleicProjectionFoldMemo()
        var built: [NucleicProjectionSessionKey] = []
        _ = mesh.fold(memo) { built.append($0) }
        #expect(!built.isEmpty)

        built = []
        mesh.update("h1-r30") { $0.title = "anchor renamed" }
        _ = mesh.fold(memo) { built.append($0) }
        #expect(built.isEmpty)

        mesh.update("h1-r33") { $0.status = .error }
        _ = mesh.fold(memo) { built.append($0) }
        #expect(built == [mesh.key("h1-r30")])
    }
}

// MARK: - Helpers

private func sameStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
    guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
    return lhs.withUnsafeBufferPointer { left in
        rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
    }
}

private struct OrderingRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func int(_ upperBound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(max(upperBound, 1)))
    }

    mutating func chance(_ outOf: Int) -> Bool { int(outOf) == 0 }
}

/// A mutable mesh whose snapshot the fold can't tell from the store's. Unchanged rows and hosts
/// come back as the very same values (as the store hands them back), so the memo's equality checks
/// short-circuit the way they do in the app.
private struct OrderingMesh {
    struct Row: Equatable {
        var id: String
        var project: String
        var title: String
        var status: SessionStatus = .idle
        var createdAt: TimeInterval
        var lastUserMessageAt: TimeInterval?
        var favorite = false
        var archived = false
        var workerParent: String?
        var workerRoot: String?
        var batch: NucleicOrchestraBatchFacet?
        var sequence: NucleicOrchestraSequenceFacet?
        var pendingApprovals = 0
    }

    struct Host: Equatable {
        var id: String
        var label: String
        var ready = true
        var revision: UInt64 = 1
        var rows: [Row]
        var projects: [String]
    }

    var hosts: [Host]
    var parked: [Host] = []
    var localHostID = "h0"
    var tallies: [NucleicProjectionSessionKey: Int]?
    private var serial = 0
    private var summaryCache: [String: (row: Row, summary: SessionSummary)] = [:]
    private var hostCache: [String: (host: Host, projection: HydrangeaHostProjection)] = [:]

    /// A long run compares the whole projection on every this-many-th step (and its last); the
    /// steps between compare everything but the open sessions.
    static let checkpointInterval = 25

    static func lastUserMessage(of index: Int) -> TimeInterval? {
        index % 7 == 0 ? TimeInterval(index % 50) * 30 : nil
    }

    /// ⌈log₂(n + 1)⌉: the most comparisons a lower-bound search of `n` rows makes.
    static func binarySearchBound(_ count: Int) -> Int {
        var bound = 0
        while (1 << bound) < count + 1 { bound += 1 }
        return bound
    }

    /// `hosts` × `rowsPerHost` rows over 40 projects split across the hosts (by default). Every
    /// tenth row supervises the next nine: five in a batch, three in a sequence, one alone.
    /// Creation times repeat every 250 rows, one row in seven has a last user message (repeating
    /// every 50), one in eleven is a favorite and one in thirteen archived.
    static func standard(
        hosts hostCount: Int = 3, rowsPerHost: Int = 1_000, projectsPerHost: Int? = nil
    ) -> OrderingMesh {
        var hosts: [Host] = []
        var nextProject = 0
        for hostIndex in 0..<hostCount {
            let count = projectsPerHost ?? (40 / hostCount + (hostIndex < 40 % hostCount ? 1 : 0))
            let projects = (0..<count).map { "p\(nextProject + $0)" }
            nextProject += count
            let id = "h\(hostIndex)"
            let rows = (0..<rowsPerHost).map { index -> Row in
                let supervisor = index / 10 * 10
                let slot = index - supervisor
                var row = Row(
                    id: "\(id)-r\(index)",
                    project: projects[(index / 10) % projects.count],
                    title: "chat \(index)",
                    status: index % 4 == 0 ? .running : .idle,
                    createdAt: TimeInterval(index % 250) * 60,
                    lastUserMessageAt: lastUserMessage(of: index),
                    favorite: index % 11 == 0,
                    archived: index % 13 == 0)
                if slot > 0 {
                    row.workerParent = "\(id)-r\(supervisor)"
                    row.workerRoot = "\(id)-r\(supervisor)"
                    row.createdAt = TimeInterval(supervisor % 250) * 60 + TimeInterval(slot)
                }
                if (1...5).contains(slot) {
                    row.batch = NucleicOrchestraBatchFacet(
                        id: "batch-\(id)-r\(supervisor)", name: "Batch")
                } else if (6...8).contains(slot) {
                    row.sequence = NucleicOrchestraSequenceFacet(
                        id: "seq-\(id)-r\(supervisor)", name: "Sequence", step: slot - 6,
                        count: 3,
                        dependsOnWorkerID: slot > 6
                            ? SessionID(rawValue: "\(id)-r\(index - 1)") : nil)
                }
                return row
            }
            hosts.append(Host(id: id, label: "Mac \(id)", rows: rows, projects: projects))
        }
        return OrderingMesh(hosts: hosts)
    }

    init(hosts: [Host]) { self.hosts = hosts }

    func key(_ id: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(
            hostID: String(id[..<id.firstIndex(of: "-")!]), sessionID: SessionID(rawValue: id))
    }

    func row(_ id: String) -> Row {
        hosts.lazy.flatMap(\.rows).first { $0.id == id }!
    }

    /// Edit one row; its host's revision advances as the store's would.
    mutating func update(_ id: String, _ change: (inout Row) -> Void) {
        for hostIndex in hosts.indices {
            guard let rowIndex = hosts[hostIndex].rows.firstIndex(where: { $0.id == id }) else {
                continue
            }
            change(&hosts[hostIndex].rows[rowIndex])
            hosts[hostIndex].revision += 1
            return
        }
        Issue.record("no row \(id)")
    }

    mutating func append(_ row: Row, to hostIndex: Int) {
        hosts[hostIndex].rows.append(row)
        hosts[hostIndex].revision += 1
    }

    mutating func remove(_ id: String) {
        for hostIndex in hosts.indices where hosts[hostIndex].rows.contains(where: { $0.id == id }) {
            hosts[hostIndex].rows.removeAll { $0.id == id }
            hosts[hostIndex].revision += 1
        }
    }

    /// A forgotten host that reconnects: revision 1 again, about a tenth of its rows gone, new ones
    /// added, a few re-stamped.
    mutating func reset(host index: Int) {
        var host = hosts[index]
        host.revision = 1
        host.rows.removeAll { $0.id.hasSuffix("9") }
        for offset in 0..<40 {
            serial += 1
            host.rows.append(
                Row(
                    id: "\(host.id)-n\(serial)", project: host.projects[offset % host.projects.count],
                    title: "new \(serial)", createdAt: TimeInterval(offset * 37 % 250) * 60,
                    lastUserMessageAt: offset % 3 == 0 ? TimeInterval(offset) * 30 : nil))
        }
        for rowIndex in stride(from: 0, to: host.rows.count, by: 97) {
            host.rows[rowIndex].lastUserMessageAt = TimeInterval(rowIndex)
        }
        hosts[index] = host
    }

    mutating func mutate(using random: inout OrderingRandom) {
        let hostIndex = random.int(hosts.count)
        guard !hosts[hostIndex].rows.isEmpty else { return }
        let row = hosts[hostIndex].rows[random.int(hosts[hostIndex].rows.count)]
        let projects = hosts[hostIndex].projects
        switch random.int(16) {
        case 0: return  // A quiet publish.
        case 1: update(row.id) { $0.favorite.toggle() }
        case 2: update(row.id) { $0.archived.toggle() }
        case 3: update(row.id) { $0.project = projects[random.int(projects.count)] }
        case 4:
            // Onto another row's timestamp: a tie only the id breaks.
            let other = hosts[hostIndex].rows[random.int(hosts[hostIndex].rows.count)]
            update(row.id) { $0.lastUserMessageAt = other.lastUserMessageAt ?? other.createdAt }
        case 5: update(row.id) { $0.lastUserMessageAt = TimeInterval(random.int(20_000)) }
        case 6: update(row.id) { $0.lastUserMessageAt = nil }
        case 7: update(row.id) { $0.status = [.running, .finished, .error, .queued][random.int(4)] }
        case 8: update(row.id) { $0.pendingApprovals = random.int(3) }
        case 9: update(row.id) { $0.title = "retitled \(random.int(1_000))" }
        case 10:
            serial += 1
            let parent = row.workerParent ?? row.id
            append(
                Row(
                    id: "\(hosts[hostIndex].id)-w\(serial)", project: row.project,
                    title: "worker \(serial)", status: .running,
                    createdAt: TimeInterval(random.int(20_000)), workerParent: parent,
                    workerRoot: row.workerRoot ?? parent,
                    batch: random.chance(2)
                        ? NucleicOrchestraBatchFacet(id: "batch-\(parent)", name: "Batch") : nil),
                to: hostIndex)
        case 11: remove(row.id)
        case 12: reset(host: hostIndex)
        case 13: hosts[hostIndex].label = "Mac \(random.int(3))"; hosts[hostIndex].revision += 1
        case 14:
            if tallies == nil || random.chance(4) {
                tallies = tallies == nil ? [:] : nil
            } else {
                let rowKey = key(row.id)
                tallies?[rowKey] = random.int(5_000)
            }
        default:
            // Several rows on one host move at once.
            for _ in 0..<(2 + random.int(12)) {
                let target = hosts[hostIndex].rows[random.int(hosts[hostIndex].rows.count)]
                update(target.id) { $0.lastUserMessageAt = TimeInterval(random.int(20_000)) }
            }
        }
    }

    // MARK: Folding

    mutating func snapshot() -> HydrangeaProjectionSnapshot {
        ProjectionFixture.snapshot(hosts.map { projected($0) })
    }

    @discardableResult
    mutating func fold(
        _ memo: NucleicProjectionFoldMemo,
        observer: ((NucleicProjectionSessionKey) -> Void)? = nil
    ) -> NucleicProjection {
        NucleicProjectionFold.fold(
            rows: snapshot(), localHostID: localHostID, workerTokenTallies: tallies, memo: memo,
            workerTreeConstructionObserver: observer)
    }

    /// Everything the reference fold of the current snapshot produces — order, index, trees,
    /// rollups, approvals, open sessions — equals `projection`. `whole: false` skips the open
    /// sessions, each of which embeds its project's whole pool: comparing them all is quadratic in
    /// the pool, which only matters for the single 3,000-row pool.
    @discardableResult
    mutating func expectMatchesReference(
        _ projection: NucleicProjection, _ comment: String = "", whole: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> Bool {
        let reference = NucleicProjectionFold.fold(
            rows: snapshot(), localHostID: localHostID, workerTokenTallies: tallies)
        let pools = projection.projects.map { $0.sessionPool.map(\.id) }
        let referencePools = reference.projects.map { $0.sessionPool.map(\.id) }
        #expect(pools == referencePools, "\(comment): pool order", sourceLocation: sourceLocation)
        #expect(
            projection.sessionRowsByID == reference.sessionRowsByID, "\(comment): index",
            sourceLocation: sourceLocation)
        let equal = whole
            ? projection == reference
            : projection.projects == reference.projects && projection.hosts == reference.hosts
                && projection.workerTrees == reference.workerTrees
                && projection.supervisorRollups == reference.supervisorRollups
        #expect(equal, "\(comment)", sourceLocation: sourceLocation)
        return pools == referencePools && equal
            && projection.sessionRowsByID == reference.sessionRowsByID
    }

    private mutating func projected(_ host: Host) -> HydrangeaHostProjection {
        if let cached = hostCache[host.id], cached.host == host { return cached.projection }
        let sessions = host.rows.map { summary(for: $0) }
        let projection = ProjectionFixture.host(
            host.id, label: host.label, sessions: sessions,
            projects: host.projects.map { ProjectionFixture.project($0) },
            capabilities: ProjectionFixture.capabilities(host.ready), revision: host.revision)
        hostCache[host.id] = (host, projection)
        return projection
    }

    private mutating func summary(for row: Row) -> SessionSummary {
        if let cached = summaryCache[row.id], cached.row == row { return cached.summary }
        let summary = ProjectionFixture.session(
            row.id, project: row.project, title: row.title, status: row.status,
            createdAt: row.createdAt, lastUserMessageAt: row.lastUserMessageAt,
            favorite: row.favorite, archived: row.archived,
            pendingApprovals: row.pendingApprovals, workerParent: row.workerParent,
            workerRoot: row.workerRoot,
            facet: NucleicSessionFacet(
                orchestra: row.workerParent == nil,
                orchestraBatch: row.batch, orchestraSequence: row.sequence))
        summaryCache[row.id] = (row, summary)
        return summary
    }
}
