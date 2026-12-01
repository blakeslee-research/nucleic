import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// The trees the node told the host it adopted (`mirrorAdoptedTree`): what a tombstone row of the
/// session stops naming.
private final class AdoptedTreeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(session: SessionID, path: String)] = []
    func add(_ session: SessionID, _ path: String) { lock.withLock { stored.append((session, path)) } }
    var all: [(session: SessionID, path: String)] { lock.withLock { stored } }
}

/// The third Mac's host, recording `mirrorAdoptedTree` and answering everything else as the mesh's
/// own host does.
private final class TombstoneRecordingHost: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let base: any HydrangeaConvergenceHostDelegate
    private let adopted: AdoptedTreeLog
    private let rowTombstoned: Bool

    /// `rowTombstoned`: whether this Mac's local row of every session moved away or was
    /// superseded (`localRowIsTombstoned`), the host's half of a tombstone.
    init(wrapping base: any HydrangeaConvergenceHostDelegate, log: AdoptedTreeLog, rowTombstoned: Bool) {
        self.base = base
        self.adopted = log
        self.rowTombstoned = rowTombstoned
    }

    func localRowIsTombstoned(session: SessionID) async -> Bool { rowTombstoned }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] {
        await base.convergenceProjects()
    }
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { await base.treeChangeSource() }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { await base.standbyCandidates() }
    func standbySessions() async -> [HydrangeaStandbySession] { await base.standbySessions() }
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        await base.sessionWorktree(id)
    }
    func mirrorWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        await base.mirrorWorktree(id)
    }
    var sessionWorktreeGeneration: UInt64? { base.sessionWorktreeGeneration }
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String? {
        await base.laneCheckoutPath(project: project, session: session)
    }
    func standbyStaging(
        project: UUID, session: SessionID, branch: String?
    ) async -> HydrangeaStandbyStaging? {
        await base.standbyStaging(project: project, session: session, branch: branch)
    }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> { await base.laneLeaseHolders(id) }
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        await base.nativeTranscript(id)
    }
    func followsRootLanes() async -> Bool { await base.followsRootLanes() }
    func implicitPathLocks() async -> Bool { await base.implicitPathLocks() }
    func followsSessionMirrors() async -> Bool { await base.followsSessionMirrors() }

    func mirrorAdoptedTree(session: SessionID, path: String) async {
        adopted.add(session, path)
        await base.mirrorAdoptedTree(session: session, path: path)
    }
}

/// B9 W4, tombstone adoption: when a session leaves the ledger and this Mac's own row of it is a
/// tombstone (moved away, or superseded after a failover: `localRowIsTombstoned`; a session that
/// was only archived or deleted is removed as before) the third Mac keeps the mirror's tree, read as the disk holds it,
/// as its own owner-less local copy, its state kept under `sessions/<name>/state/` with the
/// mirror role, and tells the host so a tombstone row stops naming the path; a tree the replica
/// cannot describe is kept aside and the mirror is removed as before. Over the fake mesh of
/// `HydrangeaLaneMirrorTests`, the third Mac mirroring `alpha-lead` at `mirror-base/alpha-lead`.
@Suite(.serialized, .localGitTransport) struct HydrangeaLaneTombstoneAdoptionTests {
    typealias Mesh = HydrangeaLaneMirrorTests.Mesh
    typealias Member = HydrangeaLaneMirrorTests.Member
    typealias Placement = HydrangeaLaneMirrorPlacementTests
    static let session = sid("alpha-lead")

    /// The mesh whose third Mac reports to `log` what it adopted, its host answering
    /// `rowTombstoned` for every session's local row.
    private static func make(_ log: AdoptedTreeLog, rowTombstoned: Bool = true) async throws -> Mesh {
        try await Placement.make(tune: { id, environment in
            guard id == HydrangeaLaneMirrorTests.mirrorID else { return }
            environment.delegate = TombstoneRecordingHost(
                wrapping: environment.delegate, log: log, rowTombstoned: rowTombstoned)
        })
    }

    private static func directories(_ mesh: Mesh) -> HydrangeaLaneSessionDirectories {
        HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot)
    }

    /// The session's kept slots on the third Mac (`sessions/<name>.kept-<ms>/state`).
    private static func keptStates(_ mesh: Mesh) -> [URL] {
        let directories = Self.directories(mesh)
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: directories.sessionsRoot.path)) ?? []
        return names.sorted()
            .filter { $0.hasPrefix("alpha-lead" + HydrangeaLaneSessionDirectories.keptInfix) }
            .map { directories.state(named: $0) }
    }

    private static func tombstoneLines(_ mesh: Mesh) -> [String] {
        mesh.mirrorLog.starting("lane tombstone: ")
    }

    /// The owner tombstoned the session: the third Mac's ledger no longer offers it.
    private static func tombstone(_ mesh: Mesh) async {
        mesh.mirrorHost.setCandidates([])
        await Placement.advance(mesh, times: 3)
    }

    // MARK: - A clean mirror is adopted from the disk

    @Test func aTombstonedMirrorIsAdoptedFromDiskAndItsStateAndTreeSurvive() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let directories = Self.directories(mesh)
        let state = directories.state(Self.session)
        let cursor = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.cursor)
        // The user edited a file of the mirror, and the former owner left backups here.
        let readme = tree.appendingPathComponent("README.md")
        try Data("my edit\n".utf8).write(to: readme)
        let backups = directories.backups(Self.session)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        try Data("older\n".utf8).write(to: backups.appendingPathComponent("keep.txt"))

        await Self.tombstone(mesh)

        // No longer followed, the tree and the edit where they were: nothing moved aside.
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(Placement.exists(tree.path))
        #expect(Placement.contents(readme) == Data("my edit\n".utf8))
        #expect(Placement.asides(mesh).isEmpty)
        // The state is the session's own, with its role, record and cursor, and the mark.
        #expect(HydrangeaLaneSessionDirectories.role(atState: state) == .mirror)
        #expect(Placement.exists(state.appendingPathComponent("mirror.json").path))
        let mark = try #require(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state))
        #expect(mark.sessionID == "alpha-lead")
        #expect(mark.treePath == tree.standardizedFileURL.path)
        #expect(mark.entries > 0)
        let saved = try #require(HydrangeaNodeLanes.savedLaneState(state))
        #expect(saved.cursor == cursor)
        // The edit is a local version of the replica's own now: `reseed(origin: .disk)`.
        #expect(saved.seededPaths?.contains("README.md") == true)
        #expect(saved.entries["README.md"] != nil)
        #expect(Self.keptStates(mesh).isEmpty)
        // The former owner's backups are neither pruned nor held by it.
        #expect(Placement.exists(backups.appendingPathComponent("keep.txt").path))
        #expect(directories.backupHold(Self.session) == nil)
        // The host is told, once, which tree a tombstone row must stop naming.
        #expect(adopted.all.map(\.session) == [Self.session])
        #expect(adopted.all.map(\.path) == [tree.standardizedFileURL.path])
        #expect(Self.tombstoneLines(mesh) == [
            "lane tombstone: session=alpha-lead adopted \(mark.entries) entries from disk, parked=0",
        ])
    }

    @Test func anAdoptedTreeSurvivesTheMirrorSweepsGrace() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = Self.directories(mesh).state(Self.session)
        await Self.tombstone(mesh)
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) != nil)

        // The sweep collects a mirror no pass wants once the grace is out: not this one.
        await mesh.advance(HydrangeaNodeLanes.mirrorCollectGrace + 1)
        await Placement.advance(mesh, times: 3)

        #expect(Placement.exists(tree.path))
        #expect(Placement.exists(state.appendingPathComponent("mirror.json").path))
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) != nil)
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's").isEmpty)
        #expect(Placement.asides(mesh).isEmpty)
        #expect(adopted.all.count == 1)
    }

    // MARK: - A tree the replica cannot describe is kept aside

    @Test func aTombstonedMirrorWhoseTreeTheReplicaCannotDescribeIsKeptAsideAndRemovedAsBefore() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = Self.directories(mesh).state(Self.session)
        // A file the mirror holds is replaced by a directory: no listing of the disk can take it
        // as a version of that file, so `reseed` parks it.
        let readme = tree.appendingPathComponent("README.md")
        try FileManager.default.removeItem(at: readme)
        try FileManager.default.createDirectory(at: readme, withIntermediateDirectories: true)
        try Data("inner\n".utf8).write(to: readme.appendingPathComponent("inner.txt"))

        await Self.tombstone(mesh)

        #expect(Self.tombstoneLines(mesh) == [
            "lane tombstone: session=alpha-lead disk state not clean (parked=1 stale=0), kept aside, "
                + "removing the mirror as before",
        ])
        // Kept aside as a slot with no tree record; the mirror is removed as it always was: its
        // tree (holding what the lane did not write) moved aside whole, never deleted.
        let kept = Self.keptStates(mesh)
        #expect(kept.count == 1)
        #expect(kept.allSatisfy { !Placement.exists($0.appendingPathComponent("mirror.json").path) })
        #expect(!Placement.exists(tree.path))
        #expect(Placement.asides(mesh).count == 1)
        #expect(!Placement.exists(state.path))
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) == nil)
        // Nothing was adopted: no row has anything to stop naming.
        #expect(adopted.all.isEmpty)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
    }

    // MARK: - Only a tombstone adopts

    @Test func aMirrorSwitchedOffIsRemovedAsBeforeAndTheHostIsNotTold() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = Self.directories(mesh).state(Self.session)

        // The session is still in the ledger; this Mac's switch goes off.
        mesh.mirrorHost.setMirrors(false)
        await Placement.advance(mesh, times: 3)

        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(!Placement.exists(tree.path))
        #expect(!Placement.exists(state.path))
        #expect(Self.tombstoneLines(mesh).isEmpty)
        #expect(adopted.all.isEmpty)
    }

    @Test func aSessionThatOnlyLeftTheLedgerIsSetDownAndRemovedNotAdopted() async throws {
        // This Mac holds no moved-away or superseded row of the session: its owner archived or
        // deleted it, which is no tombstone to adopt (B9 plan, "Collisions").
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted, rowTombstoned: false)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = Self.directories(mesh).state(Self.session)

        await Self.tombstone(mesh)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        // Past the sweep's grace it goes as before: tree, state and worktree registration.
        await mesh.advance(HydrangeaNodeLanes.mirrorCollectGrace + 1)
        await Placement.advance(mesh, times: 3)

        #expect(!Placement.exists(tree.path))
        #expect(!Placement.exists(state.path))
        #expect(!(try await Placement.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) == nil)
        #expect(Self.tombstoneLines(mesh).isEmpty)
        #expect(Self.keptStates(mesh).isEmpty)
        #expect(adopted.all.isEmpty)
    }

    // MARK: - A mirror an earlier run left

    @Test func aMirrorAnEarlierRunLeftForATombstonedSessionIsAdoptedOnceTheGraceIsOut() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = Self.directories(mesh).state(Self.session)
        let cursor = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.cursor)
        let readme = tree.appendingPathComponent("README.md")
        try Data("my edit\n".utf8).write(to: readme)

        // The third Mac is down while the owner tombstones the session; relaunched, no lane
        // follows the mirror it left, and the sweep finds its record.
        await mesh.mirror.stop()
        mesh.mirrorHost.setCandidates([])
        let relaunched = await mesh.relaunchMirror()
        await Placement.advance(mesh, times: 3)
        #expect(await relaunched.replica(lane("alpha-lead")) == nil)
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) == nil)
        await mesh.advance(HydrangeaNodeLanes.mirrorCollectGrace + 1)
        await Placement.advance(mesh, times: 2)

        #expect(Placement.exists(tree.path))
        #expect(Placement.contents(readme) == Data("my edit\n".utf8))
        let mark = try #require(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state))
        #expect(mark.treePath == tree.standardizedFileURL.path)
        #expect(HydrangeaLaneSessionDirectories.role(atState: state) == .mirror)
        #expect(HydrangeaNodeLanes.savedLaneState(state)?.cursor == cursor)
        #expect(adopted.all.map(\.path) == [tree.standardizedFileURL.path])
        #expect(Self.tombstoneLines(mesh).count == 1)
        #expect(Self.tombstoneLines(mesh).first?.hasPrefix(
            "lane tombstone: session=alpha-lead adopted ") == true)
        #expect(Placement.asides(mesh).isEmpty)
    }

    // MARK: - The session returns

    @Test func aSessionThatReturnsAfterItsTombstoneIsMirroredAgainFromTheAdoptedTree() async throws {
        let adopted = AdoptedTreeLog()
        let mesh = try await Self.make(adopted)
        defer { mesh.cleanup() }
        let members = [Member("alpha-lead", mesh.path("alpha"), created: 0)]
        let tree = try await Placement.mirroredAtFinalPath(mesh, members)
        let state = Self.directories(mesh).state(Self.session)
        await Self.tombstone(mesh)
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) != nil)

        // The owner lists the session again (a failover, a move that landed): the adopted tree
        // is where its mirror goes, and the mark of the adoption goes with the next sweep.
        mesh.publish(members)
        await Placement.advance(mesh, times: 4)

        let again = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(again.treeRoot.standardizedFileURL.path == tree.standardizedFileURL.path)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(HydrangeaNodeLanes.tombstoneAdoptionMark(atState: state) == nil)
        #expect(Placement.exists(tree.path))
    }
}
