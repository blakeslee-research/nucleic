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

    // MARK: - A tree the replica cannot describe is kept aside

    // MARK: - Only a tombstone adopts

    // MARK: - A mirror an earlier run left

    // MARK: - The session returns

}
