import Foundation
import HydrangeaMesh
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing

@testable import NucleicCore

/// The sidebar's presentation snapshot (`AppStore+SidebarPresentation.swift`): what is in it, what
/// is deliberately not, and that its equality — the gate that decides whether a fold invalidates
/// the sidebar — covers exactly the fields a row draws, selects on or acts on.
///
/// These build rows through the same public initialisers the fold uses and derive through the
/// snapshot's pure initialiser, so they need no store. The store-level half (the assignment count
/// across real publications) is `AppStoreSidebarPresentationPublicationTests`.
@MainActor
@Suite("Sidebar presentation snapshot")
struct SidebarPresentationSnapshotTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let local = "mac-local"

    // MARK: Fixtures

    /// One wire summary with every knob the tests turn. Defaults are a quiet running chat.
    private func wire(
        _ id: String,
        title: String = "chat",
        status: SessionStatus = .running,
        disposition: TurnDisposition? = nil,
        favorite: Bool = false,
        archived: Bool = false,
        pendingApprovals: Int = 0,
        diff: DiffStat? = nil,
        lastSeq: UInt64 = 10,
        updatedAt: Date? = nil,
        lastUserMessageAt: Date? = nil,
        contextInputTokens: Int? = nil,
        parent: String? = nil,
        auto: Bool = false
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "Demo",
            backend: .claudeCode, status: status, disposition: disposition, title: title,
            branch: "nucleic/x", lastSeq: lastSeq, diffStat: diff,
            pendingApprovalCount: pendingApprovals, favorite: favorite, archived: archived,
            auto: auto, contextInputTokens: contextInputTokens, updatedAt: updatedAt ?? t0,
            lastUserMessageAt: lastUserMessageAt ?? t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)), createdAt: t0)
    }

    private func row(
        _ summary: WireSessionSummary, host: String? = nil, hostLabel: String = "Studio",
        overlay: NucleicViewerSessionOverlay? = nil, workerApprovals: Int = 0
    ) -> NucleicSessionRow {
        NucleicSessionRow(
            summary: summary, hostID: host ?? local, hostLabel: hostLabel, localHostID: local,
            overlay: overlay, workerApprovalCount: workerApprovals)
    }

    private func projection(_ rows: [NucleicSessionRow]) -> NucleicProjection {
        NucleicProjection(
            revision: 1, localHostID: local, hosts: [], projects: [], sessionRows: rows,
            workerTrees: [:], supervisorRollups: [:], presentedApprovalsBySession: [:],
            openSessions: [:], updateRequiredEntries: [], diagnostics: [])
    }

    /// The pools the store's bridged reads would hand the snapshot for one project: active
    /// (non-archived, non-worker, `sidebarOrder`) and archived (newest activity first).
    private func snapshot(
        _ rows: [NucleicSessionRow], controlled: Bool = false
    ) -> SidebarPresentationSnapshot {
        let project = ProjectSummary(
            id: ProjectID(rawValue: "p1"), name: "Demo", isNucleicControlled: controlled)
        func summaries(_ rows: [NucleicSessionRow]) -> [NucleicCore.SessionSummary] {
            rows.map { NucleicCore.SessionSummary(row: $0, localHostID: local) }
        }
        let active = rows.filter { !$0.archived && !$0.isWorker }
            .sorted(by: NucleicProjectProjection.sidebarOrder)
        let archived = rows.filter { $0.archived && !$0.isWorker }
            .sorted { $0.updatedAt > $1.updatedAt }
        return SidebarPresentationSnapshot(
            projects: [project],
            pools: { _ in (summaries(active), summaries(archived)) },
            recents: Array(summaries(active).prefix(8)),
            recentCount: active.count,
            projection: projection(rows),
            localHostID: local,
            resolveProject: { _ in project },
            arrivedByResuscitation: { _ in false })
    }

    private func base() -> [NucleicSessionRow] {
        [
            row(wire("a", title: "alpha", lastUserMessageAt: t0.addingTimeInterval(30))),
            row(wire("b", title: "beta", lastUserMessageAt: t0.addingTimeInterval(20))),
            row(wire("c", title: "gamma", archived: true)),
            row(wire("peer", title: "remote", lastUserMessageAt: t0.addingTimeInterval(10)),
                host: "peer-host", hostLabel: "Peer Mac"),
        ]
    }

    private func presentation(_ rows: [NucleicSessionRow], _ id: String) throws
        -> SidebarSessionPresentation
    {
        let snap = snapshot(rows)
        let all = snap.sections.flatMap { $0.active + $0.archived }
        return try #require(all.first { $0.sessionID.rawValue == id })
    }

    // MARK: Prose-only events leave the snapshot alone

    @Test("a streamed turn — hundreds of events — is the same snapshot throughout")
    func streamedTurnKeepsOneSnapshot() {
        let first = snapshot(base())
        for event in 1...200 {
            var rows = base()
            rows[0] = row(wire(
                "a", title: "alpha", lastSeq: UInt64(10 + event),
                updatedAt: t0.addingTimeInterval(Double(event)),
                lastUserMessageAt: t0.addingTimeInterval(30),
                contextInputTokens: 1_000 * event))
            #expect(snapshot(rows) == first)
        }
    }

    // MARK: Meaningful changes do change it

    private func changed(_ mutate: (inout [NucleicSessionRow]) -> Void) -> Bool {
        var rows = base()
        mutate(&rows)
        return snapshot(rows) != snapshot(base())
    }

    // MARK: Equality covers every rendered field

    /// The documented list. Every stored property of the row is on exactly one side: compared
    /// (the row draws, selects on or acts on it) or carried (handed to the existing row view and
    /// store verbs, never read for what is drawn).
    private static let documentedCompared: Set<String> = [
        "rowID", "listID", "sessionID", "hostID", "projectID", "project", "title", "keywords", "status",
        "disposition", "statusLabel", "favorite", "archived", "auto", "isOrchestraActive",
        "diffStat", "movedTo", "arrivedFromDeviceID", "arrivedByResuscitation", "foldedHostLabel",
        "unseenCompletion", "completionAcknowledgedAt", "needsAttention", "blockingApprovalCount",
        "autoShipFailed", "autoShipConflict", "lastEventWasAutoship", "waitingForAccess",
        "hasProjectedRow",
    ]
    @Test("every compared field participates in ==; the carried values do not")
    func everyComparedFieldChangesEquality() throws {
        let sample = try presentation(base(), "a")
        let mutations: [String: (inout SidebarSessionPresentation) -> Void] = [
            "rowID": { $0.rowID += "x" },
            "listID": { $0.listID = SidebarListID(key: $0.listID.key, generation: 99) },
            "sessionID": { $0.sessionID = SessionID(rawValue: "other") },
            "hostID": { $0.hostID = "some-host" },
            "projectID": { $0.projectID = ProjectID(rawValue: "other") },
            "project": { $0.project = ProjectSummary(id: ProjectID(rawValue: "p1"), name: "Other") },
            "title": { $0.title += "x" },
            "keywords": { $0.keywords = "kw" },
            "status": { $0.status = $0.status == .finished ? .running : .finished },
            "disposition": { $0.disposition = .completed },
            "statusLabel": { $0.statusLabel += "x" },
            "favorite": { $0.favorite.toggle() },
            "archived": { $0.archived.toggle() },
            "auto": { $0.auto.toggle() },
            "isOrchestraActive": { $0.isOrchestraActive.toggle() },
            "diffStat": { $0.diffStat = DiffStat(filesChanged: 9, added: 9, removed: 9) },
            "movedTo": { $0.movedTo = MovedDestination(deviceID: "d", deviceName: "n") },
            "arrivedFromDeviceID": { $0.arrivedFromDeviceID = "from" },
            "arrivedByResuscitation": { $0.arrivedByResuscitation.toggle() },
            "foldedHostLabel": { $0.foldedHostLabel = "label" },
            "unseenCompletion": { $0.unseenCompletion.toggle() },
            "completionAcknowledgedAt": { $0.completionAcknowledgedAt = Date(timeIntervalSince1970: 5) },
            "needsAttention": { $0.needsAttention.toggle() },
            "blockingApprovalCount": { $0.blockingApprovalCount += 1 },
            "autoShipFailed": { $0.autoShipFailed.toggle() },
            "autoShipConflict": { $0.autoShipConflict.toggle() },
            "lastEventWasAutoship": { $0.lastEventWasAutoship.toggle() },
            "waitingForAccess": { $0.waitingForAccess = true },
            "hasProjectedRow": { $0.hasProjectedRow.toggle() },
        ]
        // The table covers the documented list exactly — a new compared field fails here until
        // someone writes the mutation that proves `==` reads it.
        #expect(Set(mutations.keys) == Self.documentedCompared)
        for (name, mutate) in mutations {
            var other = sample
            mutate(&other)
            #expect(other != sample, "changing \(name) must change the row")
        }

        // The carried values are not compared: a fresher updatedAt / lastSeq on the carried
        // summary and projected row is the same row.
        var carried = sample
        carried.summary.updatedAt = t0.addingTimeInterval(86_400)
        carried.summary.effort = "max"
        carried.projected = nil
        #expect(carried == sample)
    }

    // MARK: List identity — no update is ever a move (`MoveFreeListIdentity`)
    //
    // AppKit raises (and the app terminates) when SwiftUI moves a row whose swipe is animating,
    // so the published snapshots must never present a change as a move.

    /// Every identity in the snapshot, in drawing order: each section, then its rows.
    private func listIDs(_ snapshot: SidebarPresentationSnapshot) -> [SidebarListID] {
        snapshot.recents.map(\.listID)
            + snapshot.sections.flatMap { [$0.listID] + $0.active.map(\.listID) + $0.archived.map(\.listID) }
    }

    /// Whether the identities `before` and `after` share appear in the same relative order in
    /// both lists — i.e. whether a diff of the two could contain a move.
    private func isMoveFree(_ before: [SidebarListID], _ after: [SidebarListID]) -> Bool {
        let common = Set(before).intersection(after)
        return before.filter(common.contains) == after.filter(common.contains)
    }

    private func id(_ rows: [SidebarSessionPresentation], _ session: String) -> SidebarListID? {
        rows.first { $0.sessionID.rawValue == session }?.listID
    }

    @Test("re-deriving an unchanged sidebar keeps every identity, so publication is unaffected")
    func unchangedSidebarKeepsIdentities() {
        var generation: UInt64 = 0
        let published = snapshot(base()).assigningListIdentities(after: .empty, nextGeneration: &generation)
        let issued = generation
        let again = snapshot(base()).assigningListIdentities(after: published, nextGeneration: &generation)
        #expect(again == published)
        #expect(generation == issued)
    }

    @Test("favoriting re-keys only the chat that moved")
    func favoriteReKeysTheMovedChat() throws {
        var generation: UInt64 = 0
        let before = snapshot(base()).assigningListIdentities(after: .empty, nextGeneration: &generation)
        var rows = base()
        rows[3] = row(wire("peer", title: "remote", favorite: true,
                           lastUserMessageAt: t0.addingTimeInterval(10)),
                      host: "peer-host", hostLabel: "Peer Mac")
        let after = snapshot(rows).assigningListIdentities(after: before, nextGeneration: &generation)

        let was = try #require(before.sections.first).active
        let now = try #require(after.sections.first).active
        #expect(now.map(\.sessionID.rawValue) == ["peer", "a", "b"])
        #expect(id(now, "a") == id(was, "a"))
        #expect(id(now, "b") == id(was, "b"))
        #expect(id(now, "peer") != id(was, "peer"))
        #expect(isMoveFree(listIDs(before), listIDs(after)))
    }

    @Test("archiving into the expanded Archived group arrives under an identity never drawn")
    func archivingArrivesUnderAFreshIdentity() throws {
        var generation: UInt64 = 0
        let before = snapshot(base()).assigningListIdentities(after: .empty, nextGeneration: &generation)
        var rows = base()
        rows[1] = row(wire("b", title: "beta", archived: true,
                           lastUserMessageAt: t0.addingTimeInterval(20)))
        let after = snapshot(rows).assigningListIdentities(after: before, nextGeneration: &generation)

        let section = try #require(after.sections.first)
        let previousActive = try #require(before.sections.first).active
        let archived = try #require(id(section.archived, "b"))
        #expect(!listIDs(before).contains(archived))
        #expect(id(section.active, "a") == id(previousActive, "a"))
        #expect(isMoveFree(listIDs(before), listIDs(after)))
    }

    @Test("identities are unique across the whole List, Recents included")
    func identitiesAreUniqueAcrossTheList() {
        var generation: UInt64 = 0
        let published = snapshot(base()).assigningListIdentities(after: .empty, nextGeneration: &generation)
        let all = listIDs(published)
        #expect(Set(all).count == all.count)
        // The same chat is in Recents and under its project; the two rows must stay distinct.
        #expect(published.recents.contains { $0.sessionID.rawValue == "a" })
    }

    @Test("a section that moves is re-keyed together with its rows; the other keeps its own")
    func movedSectionReKeysItsRows() throws {
        let rows = try #require(snapshot(base()).sections.first).active
        let p1 = ProjectSummary(id: ProjectID(rawValue: "p1"), name: "One")
        let p2 = ProjectSummary(id: ProjectID(rawValue: "p2"), name: "Two")
        func sidebar(_ order: [ProjectSummary]) -> SidebarPresentationSnapshot {
            SidebarPresentationSnapshot(
                sections: order.map { project in
                    SidebarProjectSection(
                        project: project,
                        active: project == p1 ? [rows[0]] : [rows[1], rows[2]], archived: [])
                },
                recents: [], recentsCaption: "", updateRequired: [])
        }
        var generation: UInt64 = 0
        let before = sidebar([p1, p2]).assigningListIdentities(after: .empty, nextGeneration: &generation)
        let after = sidebar([p2, p1]).assigningListIdentities(after: before, nextGeneration: &generation)

        let kept = before.sections.filter { old in after.sections.contains { $0.listID == old.listID } }
        #expect(kept.count == 1)
        let keptSection = try #require(kept.first)
        let keptNow = try #require(after.sections.first { $0.listID == keptSection.listID })
        #expect(keptNow.active.map(\.listID) == keptSection.active.map(\.listID))
        let moved = try #require(after.sections.first { $0.listID != keptSection.listID })
        #expect(moved.active.allSatisfy { !listIDs(before).contains($0.listID) })
        #expect(isMoveFree(listIDs(before), listIDs(after)))
    }

    // MARK: Derivation is pure over the fold output

    // MARK: Search and collapse over presentation rows

    // MARK: Recents

    // MARK: Lookups for the detail view

    // MARK: Unreachable peers (atlas 2026-10-28)
    //
    // A refused connection read "atlas is offline…" with no reason, and a current build read "Update
    // Nucleic on atlas…" because a dropped peer's cleared metadata was taken for an old one.

    private func refusal(
        attempts: Int, lastAttemptAt: Date, endpoint: String? = "lan 192.168.1.5:43763"
    ) -> PeerDialFailure {
        PeerDialFailure(
            reason: .refused, endpoint: endpoint, errnoCode: ECONNREFUSED, attempts: attempts,
            firstFailureAt: t0.addingTimeInterval(1), lastAttemptAt: lastAttemptAt)
    }

}

// MARK: - Pools grouped once, archived rows on demand

/// This file imports `HydrangeaProtocol`, whose wire `SessionSummary` shares the name.
private typealias SessionSummary = NucleicCore.SessionSummary

/// `SidebarPoolIndex` against a copy of the pool algorithm it replaced.
///
/// The old derive built each project's pool from the whole projection (`sessionPool(of:)`), sorted
/// whole `SessionSummary` values, and did it twice a project; the oracle below is that algorithm,
/// kept verbatim as the definition of "the same output".
@MainActor
@Suite("Sidebar pools grouped once")
struct SidebarPoolGroupingTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let local = "mac-local"

    private func wire(
        _ id: String, project: String, name: String, index i: Int, archived: Bool,
        favorite: Bool, worker: Bool
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project, projectName: name,
            backend: .claudeCode, status: .running, title: "chat \(id)",
            branch: "nucleic/x", lastSeq: UInt64(i), diffStat: nil, favorite: favorite,
            archived: archived,
            updatedAt: t0.addingTimeInterval(Double((i * 104_729) % 20_011)),
            // Every sort key is unique across the fixture, so order never depends on a tie.
            lastUserMessageAt: i % 4 == 0 ? nil : t0.addingTimeInterval(Double((i * 7_919) % 10_007)),
            workerParentSessionID: worker ? SessionID(rawValue: "s0") : nil,
            workerRootSessionID: worker ? SessionID(rawValue: "s0") : nil,
            createdAt: t0.addingTimeInterval(Double(i) * 3 + 0.5))
    }

    private struct Fixture {
        var rows: [NucleicSessionRow] = []
        var projects: [ProjectSummary] = []
        var cloud: [SessionSummary] = []
    }

    /// 1,000 rows over this Mac and two peers: six local projects, peer chats that fold under them
    /// by id or by name, two peer-only projects, workers, favorites, ~70% archived, duplicated
    /// session ids across peers, and cloud-runner summaries on the first project.
    private func fixture(count: Int = 1_000) -> Fixture {
        var f = Fixture()
        let localIDs = (0..<6).map { ProjectID(rawValue: "L\($0)") }
        for (offset, id) in localIDs.enumerated() {
            f.projects.append(ProjectSummary(id: id, name: "Project \(offset)"))
        }
        for k in 0..<2 {
            f.projects.append(ProjectSummary(
                id: ProjectID(rawValue: "R\(k)"), name: "Remote \(k)", hostID: "peer-1",
                hostLabel: "Peer 1"))
        }
        func add(_ summary: WireSessionSummary, host: String) {
            f.rows.append(NucleicSessionRow(
                summary: summary, hostID: host, hostLabel: host, localHostID: local,
                overlay: nil, workerApprovalCount: 0))
        }
        for i in 0..<count {
            let archived = i % 10 < 7
            let favorite = i % 17 == 0
            let worker = i != 0 && i % 23 == 0
            let id = "s\(i)"
            switch i % 5 {
            case 0, 1:
                add(wire(id, project: "L\(i % 6)", name: "Project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: local)
            case 2:   // a peer's chat on a project it names like ours: folds by id
                add(wire(id, project: "L\(i % 6)", name: "Project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-1")
            case 3:   // ...and by name only, under the peer's own project id
                add(wire(id, project: "px\(i % 6)", name: "project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-2")
            default:  // a project this Mac does not hold
                add(wire(id, project: "R\(i % 2)", name: "Remote \(i % 2)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-1")
            }
        }
        // One session id on two peers (the later origin wins), and on this Mac and a peer (both
        // stay: only the folded side is deduped).
        for k in 0..<5 {
            add(wire("dup\(k)", project: "L1", name: "Project 1", index: count + 2 * k,
                     archived: k % 2 == 0, favorite: false, worker: false), host: "peer-1")
            add(wire("dup\(k)", project: "L1", name: "Project 1", index: count + 2 * k + 1,
                     archived: false, favorite: false, worker: false), host: "peer-2")
        }
        add(wire("both", project: "L2", name: "Project 2", index: count + 20, archived: false,
                 favorite: false, worker: false), host: local)
        add(wire("both", project: "L2", name: "Project 2", index: count + 21, archived: false,
                 favorite: false, worker: false), host: "peer-2")
        // Cloud-runner summaries offered to every local project; "s7" shares an id with a peer chat
        // folding under L1, which wins there.
        for (k, id) in ["cloud0", "cloud1", "s7"].enumerated() {
            var summary = SessionSummary(
                row: NucleicSessionRow(
                    summary: wire(id, project: "L0", name: "Project 0", index: count + 30 + k,
                                  archived: false, favorite: false, worker: false),
                    hostID: "runner", hostLabel: "Runner", localHostID: local, overlay: nil,
                    workerApprovalCount: 0),
                localHostID: local)
            summary.foldedHostLabel = "Runner"
            f.cloud.append(summary)
        }
        return f
    }

    /// `AppStore.localProjectID(forPeerProject:on:named:)`, reduced to this fixture's naming.
    private func localProject(_ row: NucleicSessionRow) -> ProjectID? {
        if row.projectID.rawValue.hasPrefix("L") { return row.projectID }
        let folded = row.projectName.lowercased()
        return (0..<6).first { "project \($0)" == folded }.map { ProjectID(rawValue: "L\($0)") }
    }

    private func hostLabel(_ host: String) -> String { "label-\(host)" }

    // MARK: The oracle — the algorithm the index replaced

    private func oraclePool(
        _ project: ProjectSummary, _ f: Fixture
    ) -> (active: [SessionSummary], archived: [SessionSummary]) {
        let pool: [SessionSummary]
        if let hostID = project.hostID {
            pool = f.rows.filter { $0.hostID == hostID && $0.projectID == project.id }
                .map { SessionSummary(row: $0, localHostID: local) }
        } else {
            var folded: [SessionID: SessionSummary] = [:]
            for cached in f.cloud { folded[cached.id] = cached }
            for row in f.rows where row.hostID != local {
                guard localProject(row) == project.id else { continue }
                var summary = SessionSummary(row: row, localHostID: local)
                summary.foldedHostLabel = hostLabel(row.hostID)
                folded[summary.id] = summary
            }
            let own = f.rows.filter { $0.hostID == local && $0.projectID == project.id }
                .map { SessionSummary(row: $0, localHostID: local) }
            pool = own + Array(folded.values)
        }
        let active = pool.filter { !$0.archived && !$0.isWorker }.sorted {
            let lhs = ($0.favorite ? 0 : 1, $0.lastUserMessageAt ?? $0.createdAt)
            let rhs = ($1.favorite ? 0 : 1, $1.lastUserMessageAt ?? $1.createdAt)
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 > rhs.1
        }
        let archived = pool.filter { $0.archived && !$0.isWorker }
            .sorted { $0.updatedAt > $1.updatedAt }
        return (active, archived)
    }

    private func makeIndex(_ f: Fixture) -> SidebarPoolIndex {
        SidebarPoolIndex(
            rows: f.rows, localHostID: local, localProject: { localProject($0) },
            hostLabel: { hostLabel($0) })
    }

    @Test("every project's pool equals the old algorithm's, order included, on a 1,000-row store")
    func poolsEqualTheOldAlgorithm() {
        let f = fixture()
        #expect(f.rows.count > 1_000)
        let index = makeIndex(f)
        var totalActive = 0, totalArchived = 0
        for project in f.projects {
            let expected = oraclePool(project, f)
            let pool = index.pool(for: project, cloud: f.cloud, wantsArchivedRows: true)
            #expect(pool.active == expected.active, "\(project.name): active pool")
            let archived = SidebarPoolIndex.archivedSummaries(
                from: pool.candidates, localHostID: local)
            #expect(archived == expected.archived, "\(project.name): archived pool")
            #expect(pool.archivedCount == expected.archived.count)
            #expect(index.archivedCandidates(for: project) == pool.candidates)
            totalActive += expected.active.count
            totalArchived += expected.archived.count
        }
        // The fixture exercises what it claims to: plenty of both, favorites ahead of the rest,
        // and the cloud rows (one displaced by the peer chat sharing its id).
        #expect(totalActive > 200 && totalArchived > 500)
        let zero = index.pool(for: f.projects[0], cloud: f.cloud, wantsArchivedRows: false)
        #expect(zero.active.contains { $0.id.rawValue == "cloud0" })
        let one = index.pool(for: f.projects[1], cloud: f.cloud, wantsArchivedRows: false)
        let displaced = one.active.filter { $0.id.rawValue == "s7" }
        #expect(displaced.count == 1 && displaced[0].foldedHostLabel == "label-peer-1")
    }

}

/// The store-level half: archived rows follow the view's expansion and search, the fold telemetry
/// carries the derive time, and the archived memo survives folds that leave the archive alone.
@MainActor
@Suite("Sidebar archived rows on demand", .serialized, .isolatedContainerSettings)
struct SidebarArchiveDemandTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() -> AppStore {
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("sidebar-demand-\(UUID().uuidString)", isDirectory: true),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionLocalReady = true
        return store
    }

    /// A peer chat on `project`; it folds under this Mac's section of that project.
    private func chat(
        _ id: String, project: ProjectID, title: String = "chat", index: Int = 0,
        archived: Bool = false, lastSeq: UInt64 = 1
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project.rawValue, projectName: "demo",
            backend: .claudeCode, status: .running, title: title, branch: "nucleic/x",
            lastSeq: lastSeq, diffStat: nil, archived: archived,
            updatedAt: t0.addingTimeInterval(Double(index)),
            lastUserMessageAt: t0.addingTimeInterval(Double(index)), createdAt: t0)
    }

    private func connect(_ store: AppStore, _ sessions: [WireSessionSummary]) async
        -> HydrangeaProjectionConnectionID
    {
        let connection = await store.projectionStore.connect(
            hostID: "peer-a", hostLabel: "Mac peer-a",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: "peer-a", connection: connection)
        await store.projectionStore.replaceSessions(sessions, for: "peer-a", connection: connection)
        return connection
    }

    /// A local project with 30 active and `archived` archived peer chats folded under it.
    private func populated(archived: Int = 120) async throws
        -> (store: AppStore, project: ProjectSummary, connection: HydrangeaProjectionConnectionID,
            repo: GitTestRepo)
    {
        let repo = try await GitTestRepo()
        let store = makeStore()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let summary = ProjectSummary(project)
        let sessions = (0..<30).map { chat("act-\($0)", project: project.id, index: 1_000 + $0) }
            + (0..<archived).map {
                chat("arc-\($0)", project: project.id, title: "old \($0)", index: $0, archived: true)
            }
        let connection = await connect(store, sessions)
        await store.projectionPublish()
        return (store, summary, connection, repo)
    }

}
