import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

/// `NucleicProjectionFoldMemo` is pure memoization: the memoized fold must equal the reference fold
/// (`memo: nil`) for every input, while folding only the hosts whose inputs changed.
@Suite("Nucleic projection fold memo")
struct NucleicProjectionFoldMemoTests {
    // MARK: - Equality against the reference fold

    @Test("randomized multi-host sequences fold identically with and without the memo")
    func randomizedEquality() {
        for seed: UInt64 in [0x6D_65_6D_6F, 0x1021, 0xF01D_F01D, 7] {
            var random = MemoRandom(seed: seed)
            var mesh = MeshModel.random(using: &random)
            let memo = NucleicProjectionFoldMemo()

            for step in 0..<120 {
                if step > 0 { mesh.mutate(using: &random) }
                let snapshot = mesh.snapshot()
                let memoized = NucleicProjectionFold.fold(
                    rows: snapshot, localHostID: mesh.localHostID, overlays: mesh.overlays,
                    workerTokenTallies: mesh.tallies, memo: memo)
                let reference = NucleicProjectionFold.fold(
                    rows: snapshot, localHostID: mesh.localHostID, overlays: mesh.overlays,
                    workerTokenTallies: mesh.tallies)
                #expect(memoized == reference, "seed \(seed) step \(step) diverged")
                #expect(memoized.sessionRowsByID == reference.sessionRowsByID)
                if memoized != reference { return }

                let ready = snapshot.hosts.filter { $0.nucleicReadiness == .ready }
                #expect(memo.hostEntryCount == Set(ready.map(\.id)).count)
            }
            let stats = memo.statistics
            #expect(stats.hostReuses > 0, "seed \(seed) never reused a host")
            #expect(stats.facetHits > 0, "seed \(seed) never reused a facet")
        }
    }

    @Test("a reconnected host at the same revision with different rows is re-folded")
    func revisionIsNotIdentity() {
        let memo = NucleicProjectionFoldMemo()
        let first = ProjectionFixture.snapshot([
            ProjectionFixture.host("peer", sessions: [ProjectionFixture.session("a")], revision: 1)
        ])
        // A forgotten host that reconnects restarts its revision: same id, same revision, new rows.
        let second = ProjectionFixture.snapshot([
            ProjectionFixture.host("peer", sessions: [ProjectionFixture.session("b")], revision: 1)
        ])
        _ = NucleicProjectionFold.fold(rows: first, localHostID: "me", memo: memo)
        let memoized = NucleicProjectionFold.fold(rows: second, localHostID: "me", memo: memo)

        #expect(memoized == NucleicProjectionFold.fold(rows: second, localHostID: "me"))
        #expect(memoized.sessionRows.map(\.sessionID.rawValue) == ["b"])
        #expect(memo.statistics.hostFolds == 2)
        #expect(memo.statistics.hostReuses == 0)
    }

    // MARK: - Which hosts fold

    @Test("only the host that changed is folded; the rest are reused")
    func unchangedHostsAreReused() {
        let memo = NucleicProjectionFoldMemo()
        var hosts = ["a", "b", "c"].map { Self.host($0, sessions: 6, revision: 1) }
        var constructions: [String] = []
        let observer: (NucleicProjectionSessionKey) -> Void = { constructions.append($0.hostID) }

        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot(hosts), localHostID: "a", memo: memo,
            workerTreeConstructionObserver: observer)
        #expect(memo.statistics.hostFolds == 3)
        #expect(Set(constructions) == ["a", "b", "c"])

        // Unchanged inputs: every host reused, no worker tree built.
        constructions = []
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot(hosts), localHostID: "a", memo: memo,
            workerTreeConstructionObserver: observer)
        #expect(memo.statistics.hostFolds == 3)
        #expect(memo.statistics.hostReuses == 3)
        #expect(constructions.isEmpty)

        // One host changes: exactly that host folds.
        hosts[1] = Self.host("b", sessions: 6, revision: 2, retitle: 3)
        constructions = []
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot(hosts), localHostID: "a", memo: memo,
            workerTreeConstructionObserver: observer)
        #expect(memo.statistics.hostFolds == 4)
        #expect(memo.statistics.hostReuses == 5)
        #expect(!constructions.isEmpty && Set(constructions) == ["b"])
        #expect(
            projection.sessionRow(.init(hostID: "b", sessionID: SessionID(rawValue: "b-3")))?
                .title == "renamed")
    }

    @Test("an overlay, tally or local-host change re-folds exactly the hosts it touches")
    func sliceChangesAreScopedToTheirHost() {
        let memo = NucleicProjectionFoldMemo()
        let snapshot = ProjectionFixture.snapshot(
            ["a", "b", "c"].map { Self.host($0, sessions: 4, revision: 1) })
        func fold(
            local: String = "a",
            overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
            tallies: [NucleicProjectionSessionKey: Int]? = nil
        ) -> NucleicProjection {
            let memoized = NucleicProjectionFold.fold(
                rows: snapshot, localHostID: local, overlays: overlays,
                workerTokenTallies: tallies, memo: memo)
            #expect(
                memoized == NucleicProjectionFold.fold(
                    rows: snapshot, localHostID: local, overlays: overlays,
                    workerTokenTallies: tallies))
            return memoized
        }

        _ = fold()
        #expect(memo.statistics.hostFolds == 3)

        let bKey = NucleicProjectionSessionKey(hostID: "b", sessionID: SessionID(rawValue: "b-1"))
        _ = fold(overlays: NucleicViewerOverlays(sessions: [
            bKey: NucleicViewerSessionOverlay(unseenCompletion: true, keywords: ["k"])
        ]))
        #expect(memo.statistics.hostFolds == 4, "the overlay touched only host b")

        // nil → empty tallies differ (token rollups appear), so every host folds once…
        _ = fold(tallies: [:])
        #expect(memo.statistics.hostFolds == 7)
        // …and a tally for one host re-folds only that host.
        let cKey = NucleicProjectionSessionKey(hostID: "c", sessionID: SessionID(rawValue: "c-1"))
        _ = fold(tallies: [cKey: 1_200])
        #expect(memo.statistics.hostFolds == 8, "the tally touched only host c")

        // The local host decides `isRemote` on every host.
        _ = fold(local: "b", tallies: [cKey: 1_200])
        #expect(memo.statistics.hostFolds == 11)
    }

    // MARK: - Decoded-facet cache

    @Test("a re-folded host decodes only the facets whose stored value changed")
    func facetCacheHitsAndMisses() {
        let memo = NucleicProjectionFoldMemo()
        let sessions = 10
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([Self.host("a", sessions: sessions, revision: 1)]),
            localHostID: "a", memo: memo)
        // Ten session facets plus one project facet, all decoded the first time.
        #expect(memo.statistics.facetMisses == sessions + 1)
        #expect(memo.statistics.facetHits == 0)
        #expect(memo.facetEntryCount == sessions + 1)

        // A title change re-folds the host, but no facet changed.
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                Self.host("a", sessions: sessions, revision: 2, retitle: 4)
            ]),
            localHostID: "a", memo: memo)
        #expect(memo.statistics.facetMisses == sessions + 1)
        #expect(memo.statistics.facetHits == sessions + 1)

        // One session's facet changes: one miss, everything else hits.
        let changed = Self.host("a", sessions: sessions, revision: 3, orchestraAt: 6)
        let memoized = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([changed]), localHostID: "a", memo: memo)
        #expect(memo.statistics.facetMisses == sessions + 2)
        #expect(memo.statistics.facetHits == 2 * (sessions + 1) - 1)
        #expect(
            memoized == NucleicProjectionFold.fold(
                rows: ProjectionFixture.snapshot([changed]), localHostID: "a"))
        #expect(
            memoized.sessionRow(.init(hostID: "a", sessionID: SessionID(rawValue: "a-6")))?
                .isOrchestra == true)
    }

    @Test("a malformed facet's diagnostic is replayed from the cache")
    func facetDiagnosticsAreCached() {
        let memo = NucleicProjectionFoldMemo()
        func host(_ revision: UInt64, title: String) -> HydrangeaHostProjection {
            ProjectionFixture.host(
                "a",
                sessions: [
                    ProjectionFixture.session(
                        "bad", title: title,
                        rawFacets: [NucleicFacetNamespace.session: .string("garbage")]),
                    ProjectionFixture.session("legacy", facet: nil),
                ],
                revision: revision)
        }
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([host(1, title: "one")]), localHostID: "a", memo: memo)
        let snapshot = ProjectionFixture.snapshot([host(2, title: "two")])
        let memoized = NucleicProjectionFold.fold(rows: snapshot, localHostID: "a", memo: memo)
        let reference = NucleicProjectionFold.fold(rows: snapshot, localHostID: "a")

        #expect(memoized == reference)
        #expect(memoized.diagnostics.count == 1)
        // The malformed session facet and the project facet hit; the legacy row has none to cache.
        #expect(memo.statistics.facetHits == 2)
        #expect(memo.statistics.facetMisses == 2)
    }

    // MARK: - Bounds

    @Test("the memo holds one entry per ready host and only the facets those hosts carry")
    func memoIsBounded() {
        let memo = NucleicProjectionFoldMemo()
        for round in 0..<40 {
            // Session ids drift every round, so an unbounded facet table would grow without limit.
            let hosts = (0..<3).map { index in
                ProjectionFixture.host(
                    "h\(index)",
                    sessions: (0..<5).map {
                        ProjectionFixture.session("r\(round)-\(index)-\($0)")
                    },
                    revision: UInt64(round + 1))
            }
            _ = NucleicProjectionFold.fold(
                rows: ProjectionFixture.snapshot(hosts), localHostID: "h0", memo: memo)
            #expect(memo.hostEntryCount == 3)
            #expect(memo.facetEntryCount == 3 * (5 + 1))
        }

        // A host that leaves the snapshot, or stops being ready, leaves the memo.
        let remaining = ProjectionFixture.host(
            "h0", sessions: [ProjectionFixture.session("x")], revision: 99)
        let blocked = ProjectionFixture.host(
            "h1", sessions: [], capabilities: ProjectionFixture.capabilities(false), revision: 99)
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([remaining, blocked]), localHostID: "h0", memo: memo)
        #expect(memo.hostEntryCount == 1)
        #expect(memo.facetEntryCount == 2)

        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([]), localHostID: "h0", memo: memo)
        #expect(memo.hostEntryCount == 0)
        #expect(memo.facetEntryCount == 0)
    }

    @Test("the engine carries its memo across folds")
    func engineOwnsTheMemo() {
        let engine = NucleicProjectionEngine()
        let hosts = ["a", "b"].map { Self.host($0, sessions: 3, revision: 1) }
        _ = engine.fold(store: ProjectionFixture.snapshot(hosts), localHostID: "a")
        _ = engine.fold(store: ProjectionFixture.snapshot(hosts), localHostID: "a")
        #expect(engine.foldMemo.statistics.hostFolds == 2)
        #expect(engine.foldMemo.statistics.hostReuses == 2)
    }

    // MARK: - Measurement

    /// The 1021 shape: a six-host mesh of 2,500 sessions (supervisors of eight) where one
    /// streaming session bumps one host. Unmemoized, every publish re-folds all six; memoized, one.
    @Test("one changed host in a 2,500-session mesh folds far faster through the memo")
    func oneChangedHostTiming() {
        let perHost = 2_500 / 6
        let base = (0..<6).map {
            Self.host("host-\($0)", sessions: perHost, revision: 1, treeSize: 8)
        }
        var bumped = base
        var revision: UInt64 = 1
        let memo = NucleicProjectionFoldMemo()
        _ = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot(base), localHostID: "host-0", memo: memo)

        func nextSnapshot() -> HydrangeaProjectionSnapshot {
            revision += 1
            bumped[2] = Self.host(
                "host-2", sessions: perHost, revision: revision,
                retitle: Int(revision) % perHost, treeSize: 8)
            return ProjectionFixture.snapshot(bumped, revision: revision)
        }

        var bestReference: Duration?
        var bestMemoized: Duration?
        for iteration in 0..<5 {
            let snapshot = nextSnapshot()
            let r0 = ContinuousClock.now
            let plain = NucleicProjectionFold.fold(rows: snapshot, localHostID: "host-0")
            let reference = ContinuousClock.now - r0
            let m0 = ContinuousClock.now
            let fast = NucleicProjectionFold.fold(
                rows: snapshot, localHostID: "host-0", memo: memo)
            let memoized = ContinuousClock.now - m0
            // Once is enough here; `randomizedEquality` is the equality test.
            if iteration == 0 { #expect(plain == fast) }
            if bestReference == nil || reference < bestReference! { bestReference = reference }
            if bestMemoized == nil || memoized < bestMemoized! { bestMemoized = memoized }
        }
        let plainBest = bestReference ?? .zero
        let memoBest = bestMemoized ?? .zero
        print("fold-memo timing: 6 hosts, \(perHost * 6) sessions, one host changed — "
            + "reference \(plainBest), memoized \(memoBest)")
        #expect(memoBest * 2 < plainBest, "memoized \(memoBest) vs reference \(plainBest)")
    }

    // MARK: - Fixtures

    /// A host of `sessions` rows: a supervisor `<id>-0` with the rest as its workers, an approval on
    /// worker 1, and `retitle`/`orchestraAt` naming one row to vary.
    static func host(
        _ id: String,
        sessions count: Int,
        revision: UInt64,
        retitle: Int? = nil,
        orchestraAt: Int? = nil,
        treeSize: Int? = nil
    ) -> HydrangeaHostProjection {
        let sessions = (0..<count).map { (index: Int) -> SessionSummary in
            // One supervisor over every row, or a supervisor every `treeSize` rows.
            let rootIndex = treeSize.map { index / $0 * $0 } ?? 0
            let title: String = index == retitle ? "renamed" : "chat \(index)"
            let status: SessionStatus = index == 1 ? .awaitingApproval : .running
            let parent: String? = index == rootIndex ? nil : "\(id)-\(rootIndex)"
            let orchestra = index == rootIndex || index == orchestraAt
            return ProjectionFixture.session(
                "\(id)-\(index)",
                project: "p\(index % 4)",
                title: title,
                status: status,
                createdAt: TimeInterval(index),
                pendingApprovals: index == 1 ? 1 : 0,
                workerParent: parent,
                workerRoot: parent,
                facet: NucleicSessionFacet(orchestra: orchestra))
        }
        var approvals: [SessionID: [ApprovalRequest]] = [:]
        if count > 1 {
            let request = ProjectionFixture.approval("\(id)-approval", session: "\(id)-1")
            approvals[SessionID(rawValue: "\(id)-1")] = [request]
        }
        return ProjectionFixture.host(
            id, label: "Mac \(id)", sessions: sessions, approvals: approvals, revision: revision)
    }
}

// MARK: - Randomized mesh

private struct MemoRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func int(_ upperBound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(max(upperBound, 1)))
    }

    mutating func chance(_ outOf: Int) -> Bool { int(outOf) == 0 }
}

/// A mutable model of a mesh the fold can't tell from the store's: hosts carry revisions that
/// advance on every content change, and a forgotten host comes back at revision 1.
private struct MeshModel {
    struct Session {
        var id: String
        var project: String
        var title: String
        var status: SessionStatus
        var archived: Bool
        var pendingApprovals: Int
        var pendingQuestions: Int?
        var workerParent: String?
        var workerRoot: String?
        /// 0 legacy (no facet), 1 plain, 2 orchestra, 3 malformed, 4 autoship failed.
        var facetKind: Int
        var createdAt: TimeInterval
    }

    struct Host {
        var id: String
        var ready: Bool
        var revision: UInt64
        var sessions: [Session]
        var projectFacetKind: [String: Int]
        var approvals: [String: [String]]
    }

    var hosts: [Host]
    var localHostID: String
    var overlays: NucleicViewerOverlays
    var tallies: [NucleicProjectionSessionKey: Int]?
    var serial = 0
    var globalRevision: UInt64 = 1

    static let statuses: [SessionStatus] = [
        .idle, .running, .awaitingApproval, .awaitingInput, .finished, .error,
    ]

    static func random(using random: inout MemoRandom) -> MeshModel {
        var model = MeshModel(
            hosts: [], localHostID: "h0", overlays: NucleicViewerOverlays(), tallies: nil)
        for index in 0..<(3 + random.int(4)) {
            let host = model.makeHost("h\(index)", using: &random)
            model.hosts.append(host)
        }
        return model
    }

    mutating func makeHost(_ id: String, using random: inout MemoRandom) -> Host {
        var host = Host(
            id: id, ready: !random.chance(6), revision: 1, sessions: [],
            projectFacetKind: [:], approvals: [:])
        for _ in 0..<(1 + random.int(12)) {
            let session = makeSession(in: host, &random)
            host.sessions.append(session)
        }
        for project in ["p0", "p1", "p2"] { host.projectFacetKind[project] = random.int(4) }
        return host
    }

    mutating func makeSession(in host: Host, _ random: inout MemoRandom) -> Session {
        serial += 1
        let parent = host.sessions.isEmpty || random.chance(2)
            ? nil : host.sessions[random.int(host.sessions.count)]
        return Session(
            id: "\(host.id)-s\(serial)",
            project: "p\(random.int(3))",
            title: "chat \(serial)",
            status: Self.statuses[random.int(Self.statuses.count)],
            archived: random.chance(5),
            pendingApprovals: random.int(3),
            pendingQuestions: random.chance(3) ? random.int(2) : nil,
            workerParent: parent?.id,
            workerRoot: parent.map { $0.workerRoot ?? $0.id },
            facetKind: random.int(5),
            createdAt: TimeInterval(serial))
    }

    mutating func mutate(using random: inout MemoRandom) {
        switch random.int(10) {
        case 0:
            // A quiet publish: nothing moves.
            return
        case 1:
            // Forget a host and bring it back with new rows at revision 1.
            let index = random.int(hosts.count)
            let host = makeHost(hosts[index].id, using: &random)
            hosts[index] = host
        case 2:
            localHostID = hosts[random.int(hosts.count)].id
        case 3:
            if hosts.count > 1, random.chance(2) {
                hosts.remove(at: random.int(hosts.count))
            } else {
                let host = makeHost("h\(10 + random.int(5))-\(serial)", using: &random)
                hosts.append(host)
            }
        case 4:
            mutateOverlays(using: &random)
        case 5:
            mutateTallies(using: &random)
        default:
            // Content changes on one or two hosts, each advancing that host's revision.
            for _ in 0..<(1 + random.int(2)) {
                let index = random.int(hosts.count)
                var host = hosts[index]
                mutateContent(of: &host, using: &random)
                host.revision += 1
                hosts[index] = host
            }
        }
        globalRevision += 1
    }

    mutating func mutateContent(of host: inout Host, using random: inout MemoRandom) {
        switch random.int(7) {
        case 0:
            let session = makeSession(in: host, &random)
            host.sessions.append(session)
        case 1 where host.sessions.count > 1:
            host.sessions.remove(at: random.int(host.sessions.count))
        case 2:
            host.ready.toggle()
        case 3:
            let project = "p\(random.int(3))"
            host.projectFacetKind[project] = random.int(4)
        case 4 where !host.sessions.isEmpty:
            let session = host.sessions[random.int(host.sessions.count)]
            let approvalID = "\(session.id)-a\(serial)"
            serial += 1
            host.approvals[session.id, default: []].append(approvalID)
            if let root = session.workerRoot {
                host.approvals[root, default: []].append(approvalID)
            }
        default:
            guard !host.sessions.isEmpty else { return }
            let index = random.int(host.sessions.count)
            switch random.int(5) {
            case 0: host.sessions[index].title = "retitled \(serial)"
            case 1: host.sessions[index].status = Self.statuses[random.int(Self.statuses.count)]
            case 2: host.sessions[index].archived.toggle()
            case 3: host.sessions[index].facetKind = random.int(5)
            default: host.sessions[index].pendingApprovals = random.int(3)
            }
            serial += 1
        }
    }

    mutating func mutateOverlays(using random: inout MemoRandom) {
        guard let host = hosts.randomElement(using: &random),
            let session = host.sessions.randomElement(using: &random)
        else { return }
        let key = NucleicProjectionSessionKey(
            hostID: host.id, sessionID: SessionID(rawValue: session.id))
        var sessions = overlays.sessions
        if random.chance(3) {
            sessions[key] = nil
        } else {
            let answered = (host.approvals[session.id] ?? []).filter { _ in random.chance(2) }
            sessions[key] = NucleicViewerSessionOverlay(
                unseenCompletion: random.chance(2),
                keywords: random.chance(2) ? ["kw\(random.int(3))"] : [],
                answeredApprovalIDs: Set(answered.map(ApprovalID.init(rawValue:))))
        }
        overlays = NucleicViewerOverlays(sessions: sessions)
    }

    mutating func mutateTallies(using random: inout MemoRandom) {
        if tallies == nil || random.chance(6) {
            tallies = tallies == nil ? [:] : nil
            return
        }
        guard let host = hosts.randomElement(using: &random),
            let session = host.sessions.randomElement(using: &random)
        else { return }
        tallies?[NucleicProjectionSessionKey(
            hostID: host.id, sessionID: SessionID(rawValue: session.id))] = random.int(5_000)
    }

    func snapshot() -> HydrangeaProjectionSnapshot {
        ProjectionFixture.snapshot(hosts.map(projected), revision: globalRevision)
    }

    private func projected(_ host: Host) -> HydrangeaHostProjection {
        let sessions = host.sessions.map { session in
            let facet: NucleicSessionFacet?
            var raw: [String: JSONValue]?
            switch session.facetKind {
            case 0: facet = nil
            case 1: facet = NucleicSessionFacet(orchestra: false)
            case 2: facet = NucleicSessionFacet(orchestra: true, autoShip: true)
            case 3:
                facet = nil
                raw = [NucleicFacetNamespace.session: .string("garbage")]
            default: facet = NucleicSessionFacet(orchestra: false, autoShipFailed: true)
            }
            return ProjectionFixture.session(
                session.id, project: session.project, title: session.title,
                status: session.status, createdAt: session.createdAt,
                archived: session.archived, pendingApprovals: session.pendingApprovals,
                pendingQuestions: session.pendingQuestions,
                workerParent: session.workerParent, workerRoot: session.workerRoot,
                facet: facet, rawFacets: raw)
        }
        let projects = host.projectFacetKind.keys.sorted().map { id -> WireProject in
            switch host.projectFacetKind[id] ?? 0 {
            case 0: return ProjectionFixture.project(id, facet: nil)
            case 1: return ProjectionFixture.project(id)
            case 2:
                return ProjectionFixture.project(
                    id, facet: NucleicProjectFacet(isNucleicControlled: false, nvrsionActive: true))
            default:
                return ProjectionFixture.project(
                    id, rawFacets: [NucleicFacetNamespace.project: .array([.null])])
            }
        }
        var approvals: [SessionID: [ApprovalRequest]] = [:]
        for (subscription, ids) in host.approvals {
            approvals[SessionID(rawValue: subscription)] = ids.enumerated().map { offset, id in
                // The approval belongs to the session named in its id prefix.
                let owner = String(id[..<id.range(of: "-a")!.lowerBound])
                return ProjectionFixture.approval(
                    id, session: owner, at: TimeInterval(offset),
                    questions: id.hasSuffix("7") ? 1 : nil)
            }
        }
        return ProjectionFixture.host(
            host.id, label: "Mac \(host.id)", sessions: sessions, projects: projects,
            approvals: approvals, capabilities: ProjectionFixture.capabilities(host.ready),
            revision: host.revision)
    }
}

extension MemoRandom: RandomNumberGenerator {
    mutating func next() -> UInt64 {
        UInt64(int(Int(Int32.max))) << 32 | UInt64(int(Int(Int32.max)))
    }
}

// MARK: - Rows, pools, templates and merged tables

/// The memo's per-row level: a re-folded host rebuilds only the rows whose inputs changed, and the
/// merged tables follow each host's share. Ordering at scale is `NucleicProjectionFoldOrderingTests`.
extension NucleicProjectionFoldMemoTests {
    private static func memoFold(
        _ snapshot: HydrangeaProjectionSnapshot, local: String = "a",
        _ memo: NucleicProjectionFoldMemo,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> NucleicProjection {
        let memoized = NucleicProjectionFold.fold(rows: snapshot, localHostID: local, memo: memo)
        let reference = NucleicProjectionFold.fold(rows: snapshot, localHostID: local)
        #expect(memoized == reference, sourceLocation: sourceLocation)
        #expect(memoized.sessionRowsByID == reference.sessionRowsByID, sourceLocation: sourceLocation)
        return memoized
    }

    @Test("instrumentation records nothing unless a test turns it on")
    func instrumentationIsOptIn() {
        let memo = NucleicProjectionFoldMemo()
        _ = Self.memoFold(ProjectionFixture.snapshot([Self.host("a", sessions: 4, revision: 1)]), memo)
        #expect(memo.testInstrumentation == nil)
        memo.testInstrumentation = .init()
        _ = Self.memoFold(ProjectionFixture.snapshot([Self.host("a", sessions: 4, revision: 2)]), memo)
        // A revision bump alone re-folds the host but rebuilds and moves nothing.
        let counts = memo.testInstrumentation
        #expect(counts?.rowConstructions == 0)
        #expect(counts?.reinsertions == 0)
        #expect(counts?.workerTemplateBuilds == 0)
        #expect(counts?.workerTemplateReuses == 1, "one tree, anchored at a-0")
        #expect(memo.statistics.hostFolds == 2)
    }

    @Test("a re-folded host rebuilds only the rows whose inputs changed")
    func onlyChangedRowsAreRebuilt() throws {
        let memo = NucleicProjectionFoldMemo()
        _ = Self.memoFold(ProjectionFixture.snapshot([Self.host("a", sessions: 8, revision: 1)]), memo)

        // A worker's title: that row, and its supervisor's tree, are rebuilt; nothing moves.
        memo.testInstrumentation = .init()
        let retitled = Self.memoFold(
            ProjectionFixture.snapshot([Self.host("a", sessions: 8, revision: 2, retitle: 5)]), memo)
        var counts = try #require(memo.testInstrumentation)
        #expect(counts.rowConstructions == 1)
        #expect(counts.reinsertions == 0)
        #expect(counts.orderComparisons == 0)
        #expect(counts.indexWrites == 1)
        #expect(counts.workerTemplateBuilds == 1)
        #expect(
            retitled.sessionRow(.init(hostID: "a", sessionID: SessionID(rawValue: "a-5")))?.title
                == "renamed")

        // A facet change on one row: the same.
        memo.testInstrumentation = .init()
        _ = Self.memoFold(
            ProjectionFixture.snapshot([
                Self.host("a", sessions: 8, revision: 3, retitle: 5, orchestraAt: 6)
            ]), memo)
        counts = try #require(memo.testInstrumentation)
        #expect(counts.rowConstructions == 1)
    }

    @Test("a worker's rollup change rebuilds the worker and its supervisor, not their neighbours")
    func rollupChangeReachesTheSupervisor() throws {
        func host(_ revision: UInt64, pending: Int) -> HydrangeaHostProjection {
            ProjectionFixture.host(
                "a",
                sessions: [
                    ProjectionFixture.session("boss", status: .running),
                    ProjectionFixture.session(
                        "worker", status: .running, createdAt: 1, pendingApprovals: pending,
                        workerParent: "boss", workerRoot: "boss"),
                    ProjectionFixture.session("other", createdAt: 2),
                ],
                revision: revision)
        }
        let memo = NucleicProjectionFoldMemo()
        _ = Self.memoFold(ProjectionFixture.snapshot([host(1, pending: 0)]), memo)
        memo.testInstrumentation = .init()
        let projection = Self.memoFold(ProjectionFixture.snapshot([host(2, pending: 1)]), memo)
        #expect(memo.testInstrumentation?.rowConstructions == 2)
        let boss = NucleicProjectionSessionKey(hostID: "a", sessionID: SessionID(rawValue: "boss"))
        #expect(projection.sessionRow(boss)?.workerApprovalCount == 1)
        #expect(projection.workerTrees[boss]?.progress.blocked == 1)
    }

    @Test("the merged tables follow hosts that leave, return and stop being ready")
    func mergedTablesFollowHosts() throws {
        let memo = NucleicProjectionFoldMemo()
        let a = Self.host("a", sessions: 5, revision: 1)
        let b = Self.host("b", sessions: 6, revision: 1)
        let c = Self.host("c", sessions: 7, revision: 1)
        _ = Self.memoFold(ProjectionFixture.snapshot([a, b, c]), memo)

        memo.testInstrumentation = .init()
        let withoutB = Self.memoFold(ProjectionFixture.snapshot([a, c]), memo)
        #expect(memo.testInstrumentation?.indexWrites == 6, "only b's keys leave")
        #expect(!withoutB.sessionRowsByID.keys.contains { $0.hostID == "b" })
        #expect(!withoutB.workerTrees.keys.contains { $0.hostID == "b" })

        let blocked = ProjectionFixture.host(
            "c", sessions: [ProjectionFixture.session("c-0")],
            capabilities: ProjectionFixture.capabilities(false), revision: 2)
        let cBlocked = Self.memoFold(ProjectionFixture.snapshot([a, b, blocked]), memo)
        #expect(!cBlocked.sessionRowsByID.keys.contains { $0.hostID == "c" })
        #expect(cBlocked.sessionRowsByID.keys.contains { $0.hostID == "b" })

        _ = Self.memoFold(ProjectionFixture.snapshot([a, b, c]), memo)
        #expect(memo.hostEntryCount == 3)
        memo.removeAll()
        _ = Self.memoFold(ProjectionFixture.snapshot([b, c]), memo)
    }

    @Test("a repeated session id or ready host id still folds exactly as the reference does")
    func repeatedIDsMatchTheReference() {
        let memo = NucleicProjectionFoldMemo()
        func host(_ revision: UInt64, title: String) -> HydrangeaHostProjection {
            ProjectionFixture.host(
                "a",
                sessions: [
                    ProjectionFixture.session("x", title: "first"),
                    ProjectionFixture.session("y", createdAt: 1, lastUserMessageAt: 5),
                    ProjectionFixture.session("x", title: title, createdAt: 2),
                ],
                revision: revision)
        }
        _ = Self.memoFold(ProjectionFixture.snapshot([host(1, title: "second")]), memo)
        _ = Self.memoFold(ProjectionFixture.snapshot([host(2, title: "third")]), memo)
        // …and the host after the repeat is gone sorts and indexes cleanly again.
        _ = Self.memoFold(
            ProjectionFixture.snapshot([Self.host("a", sessions: 4, revision: 3)]), memo)

        // Two ready hosts under one id: the merged tables are rebuilt for that fold only.
        let first = Self.host("d", sessions: 3, revision: 1)
        let second = ProjectionFixture.host(
            "d", sessions: [ProjectionFixture.session("d-other")], revision: 1)
        _ = Self.memoFold(ProjectionFixture.snapshot([first, second]), memo)
        _ = Self.memoFold(ProjectionFixture.snapshot([first]), memo)
        _ = Self.memoFold(ProjectionFixture.snapshot([second, first]), memo)
        _ = Self.memoFold(ProjectionFixture.snapshot([second]), memo)
    }

    @Test("a local-host change rebuilds every row of every host")
    func localHostChangeRebuildsRows() {
        let memo = NucleicProjectionFoldMemo()
        let snapshot = ProjectionFixture.snapshot(
            ["a", "b"].map { Self.host($0, sessions: 5, revision: 1) })
        _ = Self.memoFold(snapshot, local: "a", memo)
        memo.testInstrumentation = .init()
        _ = Self.memoFold(snapshot, local: "b", memo)
        #expect(memo.testInstrumentation?.rowConstructions == 10)
    }

    // MARK: - Readiness needs evidence (atlas 2026-10-28)
    //
    // A peer that stopped answering showed "Update Nucleic on <peer>" although it ran a current
    // build: a disconnect clears the facets the product half of readiness is decided on, so the
    // missing metadata read as an old build. Only a live, authenticated connection can prove one.

    /// `host` with its connectivity replaced (the fixture builds connected hosts).
    private static func relinked(
        _ host: HydrangeaHostProjection, _ connectivity: HydrangeaProjectionConnectivity
    ) -> HydrangeaHostProjection {
        HydrangeaHostProjection(
            id: host.id, hostLabel: host.hostLabel, capabilities: host.capabilities,
            projects: host.projects, sessions: host.sessions, dashboard: host.dashboard,
            approvalsBySubscription: host.approvalsBySubscription, peerFacets: host.peerFacets,
            connectivity: connectivity, availability: host.availability, revision: host.revision,
            tree: host.tree, dependencyTree: host.dependencyTree,
            sessionsByProject: host.sessionsByProject)
    }

    @Test("a failing verdict is update-required only on a live connection, else unknown")
    func readinessNeedsALiveConnection() {
        let capabilities = ProjectionFixture.capabilities()
        let noFacets: [String: JSONValue]? = nil
        let connected = HydrangeaProjectionConnectivity.connected(transport: .lan)
        #expect(
            NucleicProjectionReadiness.evaluate(
                capabilities: capabilities, peerFacets: noFacets, connectivity: connected)
                == .requiresUpdate(.missingProductFacet))
        #expect(
            NucleicProjectionReadiness.evaluate(
                capabilities: ProjectionFixture.capabilities(false), peerFacets: noFacets,
                connectivity: connected) == .requiresUpdate(.missingGenericCapability))
        for link in [HydrangeaProjectionConnectivity.disconnected, .connecting] {
            #expect(
                NucleicProjectionReadiness.evaluate(
                    capabilities: capabilities, peerFacets: noFacets, connectivity: link)
                    == .unknown(.notConnected))
            #expect(
                NucleicProjectionReadiness.evaluate(
                    capabilities: nil, peerFacets: noFacets, connectivity: link)
                    == .unknown(.notConnected))
        }
        // Metadata that evaluates ready stays ready on any link: held rows keep showing.
        #expect(
            NucleicProjectionReadiness.evaluate(
                capabilities: capabilities, peerFacets: ProjectionFixture.readyPeerFacets,
                connectivity: .connecting) == .ready)
    }

    @Test("a dropped peer with cleared metadata is unknown: no entry, no rows, nothing claimed")
    func aDisconnectedPeerIsNotUpdateRequired() {
        let dropped = Self.relinked(
            ProjectionFixture.host(
                "atlas", label: "atlas", sessions: [ProjectionFixture.session("a")],
                peerFacets: nil),
            .disconnected)
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([dropped]), localHostID: "me")

        #expect(projection.updateRequiredEntries.isEmpty)
        #expect(projection.sessionRows.isEmpty)
        let host = projection.hosts.first
        #expect(host?.id == "atlas")
        #expect(host?.readiness == .unknown(.notConnected))
        #expect(host?.updateRequired == nil)
        #expect(host?.isReady == false)
    }

    @Test("an unsupported version on a live connection is still proven update-required")
    func aLivePeerWithAnUnsupportedVersionRequiresUpdate() {
        let future: [String: JSONValue] = [
            NucleicFacetNamespace.projection: [
                "version": 99, "sessionFacet": 1, "projectFacet": 1,
            ]
        ]
        let live = ProjectionFixture.host("new", label: "New Mac", sessions: [], peerFacets: future)
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([live]), localHostID: "me")
        #expect(projection.updateRequiredEntries.map(\.hostID) == ["new"])
        #expect(projection.updateRequiredEntries.first?.reason == .unsupportedProductFacetVersion)

        // The same metadata, once the link drops, proves nothing about the build.
        let dropped = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([Self.relinked(live, .disconnected)]),
            localHostID: "me")
        #expect(dropped.updateRequiredEntries.isEmpty)
        #expect(dropped.hosts.first?.readiness == .unknown(.notConnected))
    }

    @Test("a peer held through its reconnect grace keeps folding its rows")
    func aHeldReadyPeerStaysReady() {
        let held = Self.relinked(
            ProjectionFixture.host("studio", sessions: [ProjectionFixture.session("a")]),
            .connecting)
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([held]), localHostID: "me")
        #expect(projection.updateRequiredEntries.isEmpty)
        #expect(projection.sessionRows.map(\.sessionID.rawValue) == ["a"])
        #expect(projection.hosts.first?.readiness == .ready)
    }

    @Test("an unknown host folds identically with and without the memo and is not memoized")
    func unknownHostsAgreeWithTheReferenceFold() {
        let memo = NucleicProjectionFoldMemo()
        let dropped = Self.relinked(
            ProjectionFixture.host("atlas", sessions: [], peerFacets: nil), .disconnected)
        let snapshot = ProjectionFixture.snapshot([
            dropped, ProjectionFixture.host("ok", sessions: [ProjectionFixture.session("a")]),
        ])
        // `memoFold` itself asserts equality with the reference fold.
        let memoized = Self.memoFold(snapshot, memo)
        #expect(memo.hostEntryCount == 1)
        #expect(memoized.hosts.map(\.readiness) == [.unknown(.notConnected), .ready])
    }
}
