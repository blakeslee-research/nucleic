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

    // MARK: - Decoded-facet cache

    // MARK: - Bounds

    // MARK: - Measurement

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
    // MARK: - Readiness needs evidence (atlas 2026-10-28)
    //
    // A peer that stopped answering showed "Update Nucleic on <peer>" although it ran a current
    // build: a disconnect clears the facets the product half of readiness is decided on, so the
    // missing metadata read as an old build. Only a live, authenticated connection can prove one.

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

}
