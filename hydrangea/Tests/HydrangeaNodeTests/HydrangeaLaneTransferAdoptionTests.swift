import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// The host's own worktree staging of an arrival, counting its calls: a checkout of the
/// destination from the third Mac's checkout, which is what the adoption must save.
private final class CountingArrivalRepository: HydrangeaTransferRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var staged = 0
    private let repo: String

    init(repo: String) { self.repo = repo }

    var stageCalls: Int { lock.withLock { staged } }

    func createBundle(_ request: TransferBundleRequest) async throws -> URL { request.destinationURL }
    func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        TransferDestinationRepositoryFacts(branchExists: false, presentSHAs: [])
    }
    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree {
        lock.withLock { staged += 1 }
        _ = try await GitRunner().checked(
            ["worktree", "add", "-q", "-b", "nucleic/arrived-\(UUID().uuidString.prefix(8))",
                request.destinationURL.path, "HEAD"],
            in: repo)
        return TransferStagedWorktree(
            path: request.destinationURL, branch: request.branch, baseSHA: request.baseSHA)
    }
    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {}
}

/// B9 W4, transfer adoption: a session that arrives by worktree transfer where this Mac already
/// keeps its lane (a mirror at the final path) adopts the tree in place when the lane is clean,
/// keeping its cursor and checking nothing out; a lane that is not clean is kept aside and the
/// arrival is staged afresh; no lane there is today's arrival. Over the fake mesh of
/// `HydrangeaLaneMirrorTests`, the third Mac mirroring `alpha-lead` at `mirror-base/alpha-lead`.
@Suite(.serialized, .localGitTransport) struct HydrangeaLaneTransferAdoptionTests {
    typealias Mesh = HydrangeaLaneMirrorTests.Mesh
    typealias Member = HydrangeaLaneMirrorTests.Member
    typealias Placement = HydrangeaLaneMirrorPlacementTests
    static let session = sid("alpha-lead")

    /// The arriving transfer's request for the third Mac: the owner's branch, as a bundle.
    private static func request(
        _ mesh: Mesh, destination: URL
    ) async throws -> TransferStageWorktreeRequest {
        let bundle = URL(fileURLWithPath: mesh.path("alpha.bundle"))
        let git = GitRunner()
        try? FileManager.default.removeItem(at: bundle)
        _ = try await git.checked(["bundle", "create", bundle.path, "nucleic/alpha"], in: mesh.path("alpha"))
        let tip = try await git.checked(["rev-parse", "HEAD"], in: mesh.path("alpha"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TransferStageWorktreeRequest(
            transferID: "t-alpha", sessionID: session, projectRoot: URL(fileURLWithPath: mesh.mirrorRepo),
            bundleURL: bundle, branch: "nucleic/alpha", baseSHA: tip, destinationURL: destination)
    }

    /// The yielding repository as the node wires it, bound to the third Mac's lane service.
    private static func repository(
        _ mesh: Mesh, wrapped: CountingArrivalRepository
    ) -> HydrangeaStagedLaneYieldingRepository {
        let yield = HydrangeaStagedLaneYield()
        yield.bind { [mirror = mesh.mirror] url in await mirror.yieldStagedLane(at: url) }
        yield.bindAdopt { [mirror = mesh.mirror] arrival in await mirror.adoptForTransfer(arrival) }
        return HydrangeaStagedLaneYieldingRepository(wrapping: wrapped, yield: yield)
    }

    /// The session's kept slots on the third Mac (`sessions/<name>.kept-<ms>/state`).
    private static func keptStates(_ mesh: Mesh) -> [URL] {
        let directories = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot)
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: directories.sessionsRoot.path)) ?? []
        return names.sorted()
            .filter { $0.hasPrefix("alpha-lead" + HydrangeaLaneSessionDirectories.keptInfix) }
            .map { directories.state(named: $0) }
    }

    private static func transferLines(_ mesh: Mesh) -> [String] {
        mesh.mirrorLog.starting("lane transfer: ")
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    // MARK: - A clean lane is adopted

    @Test func aCleanMirrorStateIsAdoptedAndItsCursorSurvives() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let live = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        let cursor = try #require(live.cursor)
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(Self.session)

        let adoption = await mesh.mirror.adoptExistingLaneState(for: Self.session, role: .mirror)
        guard case .adopted(let replica) = adoption else {
            Issue.record("expected the clean mirror state to be adopted, got \(adoption)")
            return
        }
        // The very replica of the live follow, its cursor as it was, the state in place.
        #expect(replica === live)
        #expect(replica.cursor == cursor)
        #expect(HydrangeaLaneSessionDirectories.role(atState: state) == .mirror)
        #expect(Placement.exists(state.appendingPathComponent("mirror.json").path))
        #expect(Self.keptStates(mesh).isEmpty)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(Self.transferLines(mesh) == [
            "lane transfer: session=alpha-lead adopted existing mirror state, cursor kept",
        ])
        #expect(Placement.exists(tree.appendingPathComponent("README.md").path))
    }

    @Test func aTransferOntoACleanMirrorAdoptsTheTreeInPlaceWithoutACheckout() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(Self.session)
        let filesBefore = LaneTestMesh.files(under: tree.path)
        let wrapped = CountingArrivalRepository(repo: mesh.mirrorRepo)
        let request = try await Self.request(mesh, destination: tree)

        let staged = try await Self.repository(mesh, wrapped: wrapped).stageWorktree(request)

        // No checkout: the host's own staging never ran, and the files are the mirror's own.
        #expect(wrapped.stageCalls == 0)
        #expect(Self.same(staged.path, tree))
        #expect(staged.branch == "nucleic/alpha")
        #expect(LaneTestMesh.files(under: tree.path) == filesBefore)
        // The path is the session's worktree on the transferred branch: registered, unlocked,
        // HEAD on the branch at the transferred commit, nothing modified.
        let git = GitRunner()
        let head = try await git.checked(["symbolic-ref", "HEAD"], in: tree.path)
        #expect(head.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/nucleic/alpha")
        let commit = try await git.checked(["rev-parse", "HEAD"], in: tree.path)
        #expect(commit.trimmingCharacters(in: .whitespacesAndNewlines) == request.baseSHA)
        let status = try await git.checked(["status", "--porcelain"], in: tree.path)
        #expect(status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!LaneWorktree.isLocked(tree))
        let list = try await Placement.worktreeList(mesh.mirrorRepo)
        #expect(list.contains("branch refs/heads/nucleic/alpha"))
        #expect(!list.contains("locked"))
        // The lane ended: no follow, no state, not mirrored again while the arrival lands.
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(!Placement.exists(state.path))
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == nil)
        await Placement.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(Self.transferLines(mesh) == [
            "lane transfer: session=alpha-lead adopted existing mirror state, cursor kept",
            "lane transfer: session=alpha-lead adopted the mirror tree in place at "
                + "\(tree.standardizedFileURL.path) on nucleic/alpha",
        ])
    }

    // MARK: - A lane that is not clean is kept aside and the arrival is staged afresh

    @Test func aMirrorStateWithALocalEditIsKeptAsideAndTheArrivalIsStagedAfresh() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // A local version the lane did not write.
        try Data("# edited here\n".utf8).write(to: tree.appendingPathComponent("README.md"))

        let adoption = await mesh.mirror.adoptExistingLaneState(for: Self.session, role: .mirror)
        guard case .keptAside(let parked, let stale) = adoption else {
            Issue.record("expected the edited mirror state to be kept aside, got \(adoption)")
            return
        }
        #expect(parked == 1 && stale == 0)
        // A kept slot holds a copy of the state with no tree record; the original is untouched.
        let kept = try #require(Self.keptStates(mesh).first)
        #expect(Self.keptStates(mesh).count == 1)
        #expect(Placement.exists(kept.appendingPathComponent("lane.json").path))
        #expect(!Placement.exists(kept.appendingPathComponent("mirror.json").path))
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(Self.session)
        #expect(Placement.exists(state.appendingPathComponent("mirror.json").path))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)

        // The arrival: nothing is adopted, the mirror yields (its edit set aside whole) and the
        // host stages the destination afresh; the kept slot survives the yield.
        let wrapped = CountingArrivalRepository(repo: mesh.mirrorRepo)
        let request = try await Self.request(mesh, destination: tree)
        let staged = try await Self.repository(mesh, wrapped: wrapped).stageWorktree(request)
        #expect(wrapped.stageCalls == 1)
        #expect(Self.same(staged.path, tree))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        // The arrival asks `adoptExistingLaneState` again, which keeps the still-unclean state
        // aside a second time; the first kept slot survives the yield.
        let keptAfter = Self.keptStates(mesh)
        #expect(keptAfter.count == 2 && keptAfter.first == kept)
        #expect(Placement.exists(kept.appendingPathComponent("lane.json").path))
        let asides = Placement.asides(mesh)
        #expect(asides.count == 1)
        let aside = try #require(asides.first)
        #expect(Placement.contents(aside.appendingPathComponent("README.md")) == Data("# edited here\n".utf8))
        // The arrival's own checkout stands at the path, on its own branch.
        let list = try await Placement.worktreeList(mesh.mirrorRepo)
        #expect(list.contains("branch refs/heads/nucleic/arrived-"))
        // One line for the direct call above, one for the arrival's own.
        let notClean = "lane transfer: session=alpha-lead existing mirror state not clean (parked=1 stale=0), "
            + "kept aside, recloning"
        #expect(Self.transferLines(mesh) == [notClean, notClean])
    }

    // MARK: - No lane there

    @Test func anArrivalWithNoLaneStateFallsThroughToTheHostsOwnStaging() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        // Nothing is mirrored: no state directory exists for the session.
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(Self.session)
        #expect(!Placement.exists(state.path))
        let adoption = await mesh.mirror.adoptExistingLaneState(for: Self.session, role: .mirror)
        guard case .none = adoption else {
            Issue.record("expected no adoption without a state, got \(adoption)")
            return
        }

        let destination = URL(fileURLWithPath: mesh.path("mirror-base/alpha-lead"))
        let wrapped = CountingArrivalRepository(repo: mesh.mirrorRepo)
        let request = try await Self.request(mesh, destination: destination)
        let staged = try await Self.repository(mesh, wrapped: wrapped).stageWorktree(request)
        #expect(wrapped.stageCalls == 1)
        #expect(Self.same(staged.path, destination))
        #expect(Placement.exists(destination.appendingPathComponent("README.md").path))
        #expect(Self.transferLines(mesh).isEmpty)
        #expect(Self.keptStates(mesh).isEmpty)
        #expect(await mesh.mirror.stats.stagedLanesYielded == 0)
    }

    @Test func aFailedAdoptionStepLogsItAndYieldsAsBefore() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        let tree = try await Placement.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let wrapped = CountingArrivalRepository(repo: mesh.mirrorRepo)
        let good = try await Self.request(mesh, destination: tree)
        // A bundle that is no bundle: the first step fails before the lane is touched.
        let broken = URL(fileURLWithPath: mesh.path("broken.bundle"))
        try Data("not a bundle".utf8).write(to: broken)
        let request = TransferStageWorktreeRequest(
            transferID: good.transferID, sessionID: good.sessionID, projectRoot: good.projectRoot,
            bundleURL: broken, branch: good.branch, baseSHA: good.baseSHA,
            destinationURL: good.destinationURL)

        let staged = try await Self.repository(mesh, wrapped: wrapped).stageWorktree(request)
        #expect(wrapped.stageCalls == 1)
        #expect(Self.same(staged.path, tree))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        let lines = Self.transferLines(mesh)
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix(
            "lane transfer: session=alpha-lead adoption failed (bundle verify: ") == true)
        #expect(lines.first?.hasSuffix("), yielding") == true)
    }
}
