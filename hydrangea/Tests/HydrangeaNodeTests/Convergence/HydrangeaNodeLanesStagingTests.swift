import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// An arrival's own worktree staging, the way a host repository does it: the destination must not
/// exist yet.
private struct ArrivalRepository: HydrangeaTransferRepository {
    struct Taken: Error {}

    func createBundle(_ request: TransferBundleRequest) async throws -> URL { request.destinationURL }
    func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        TransferDestinationRepositoryFacts(branchExists: false, presentSHAs: [])
    }
    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: request.destinationURL.path) else { throw Taken() }
        try fm.createDirectory(at: request.destinationURL, withIntermediateDirectories: true)
        try Data("arrived\n".utf8).write(to: request.destinationURL.appendingPathComponent("arrived.txt"))
        return TransferStagedWorktree(path: request.destinationURL, branch: request.branch, baseSHA: "b")
    }
    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {}
}

/// B6 slice 2 in the node: an elected standby's lane staged at the session's final path, adopting
/// into it against what it last applied (a differing local file is parked, never overwritten), its
/// native file kept where the backend resumes it (a Codex rollout too), promotion in place, the
/// lane set down on demotion and yielding to an arriving transfer, over the lane fake mesh.
@Suite(.serialized) struct HydrangeaNodeLanesStagingTests {
    private typealias Mesh = LaneTestMesh
    private static let thread = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"

    private func git(_ args: [String], in path: String) async throws -> String {
        try await GitRunner().checked(args, in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func text(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    private func inode(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let number = attributes?[.systemFileNumber] as? NSNumber { return number.uint64Value }
        return attributes?[.systemFileNumber] as? UInt64
    }

    private func same(_ a: URL?, _ b: URL) -> Bool {
        a?.standardizedFileURL.path == b.standardizedFileURL.path
    }

    /// The standby's host stages the session at `<container>/standby-worktrees/lane-chat`, a
    /// Claude JSONL under `<container>/standby-claude/projects/final/`, a Codex rollout under
    /// `codexHome`.
    @discardableResult
    private func stage(_ mesh: Mesh, codexHome: URL? = nil) -> URL {
        let container = URL(fileURLWithPath: mesh.container)
        let final = container.appendingPathComponent("standby-worktrees/lane-chat", isDirectory: true)
        let claude = container.appendingPathComponent("standby-claude/projects/final", isDirectory: true)
        mesh.standbyDelegate.setStaging(HydrangeaStandbyStaging(
            worktreePath: final.path,
            nativePlacement: { relative in
                if relative.hasPrefix("sessions/"), let codexHome {
                    let name = (relative as NSString).lastPathComponent.dropLast(".jsonl".count)
                    return HydrangeaStagedNativePlacement(
                        url: codexHome.appendingPathComponent(relative),
                        backendSessionID: String(name.suffix(36)))
                }
                let parts = relative.split(separator: "/")
                guard parts.count == 3, parts[0] == "projects" else { return nil }
                let id = String(parts[2].dropLast(".jsonl".count))
                return HydrangeaStagedNativePlacement(
                    url: claude.appendingPathComponent("\(id).jsonl"), backendSessionID: id)
            }))
        return final
    }

    private func candidate(standby: String?) -> HydrangeaStandbyCandidate {
        HydrangeaStandbyCandidate(
            sessionID: Mesh.session, ownerDeviceID: Mesh.ownerID, ownerGeneration: 1,
            complete: true, projectUUID: Mesh.projectUUID, branch: "nucleic/lane-chat",
            standbyDeviceID: standby)
    }

    // MARK: - Placement and adoption

    @Test func anElectedStandbysLaneIsStagedAtTheFinalPathAndParksADifferingLocalFile() async throws {
        let mesh = try await Mesh.make(
            files: ["README.md": Data("# lane\n".utf8), "notes.txt": Data("owner v1\n".utf8)],
            committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        let final = stage(mesh)
        await mesh.advance(0)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(same(replica.treeRoot, final))
        #expect(replica.options.parkRoot != nil)
        #expect(same(await mesh.standby.stagedTree(Mesh.session), final))
        #expect(await mesh.standbyMatchesOwner())
        // h3-sdk-fix-7 (harness wait, no expectation changed): the attach may land after the frames stop moving.
        await mesh.settle(until: { LaneWorktree.isAttached(final) })
        #expect(LaneWorktree.isAttached(final))
        let prepared = try #require(await mesh.standby.preparedCheckout(Mesh.session))
        #expect(same(prepared.tree, final))
        #expect(prepared.workspaceGeneration != nil)
        #expect(prepared.native == nil)  // no native file on the lane: not material yet

        // Step 1 is accepted, then a local edit on the standby meets an owner edit of that file.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: 1))
        // h3-sdk-int-4 (harness wait, no expectation changed): the first fence may land after the frames stop moving.
        await mesh.settle(until: { replica.state.checkpoint?.stepIndex == 1 })
        #expect(replica.state.checkpoint?.stepIndex == 1)
        try Data("local edit\n".utf8).write(to: final.appendingPathComponent("notes.txt"))
        try mesh.write("notes.txt", "owner v2\n")
        try mesh.write("README.md", "# owner edit\n")
        await mesh.advance(2)

        // Common-ancestor adoption: the local version stays, the untouched file follows the owner.
        #expect(text(final.appendingPathComponent("notes.txt")) == "local edit\n")
        #expect(text(final.appendingPathComponent("README.md")) == "# owner edit\n")
        let parked = try #require(await mesh.standby.stagedParked[Mesh.session])
        #expect(parked.map(\.path) == ["notes.txt"])
        let aside = try #require(parked.first?.aside)
        let parkRoot = try #require(replica.options.parkRoot)
        #expect(text(parkRoot.appendingPathComponent(aside)) == "owner v2\n")
        #expect(await mesh.standby.stats.standbyParked == 1)
        // The lane moved on as if applied: its tree is the owner's.
        #expect(await mesh.owner.servedTreeID(Mesh.subject) == replica.treeID)

        // A rollback across the parked path would not be exact: the promotion keeps the tip.
        let promoted = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: final,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: true, nativePlacement: nil)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        #expect(promotion.adopted.inPlace)
        #expect(!promotion.adopted.rolledBack)
        #expect(text(final.appendingPathComponent("notes.txt")) == "local edit\n")
        await mesh.standby.finishPromotion(Mesh.session, committed: true)
    }

    @Test func theStandbyMacFallbackAndATakenPathNeverStage() async throws {
        // Named by nobody, standing by through its own "Standby Mac": not staged, not even asked.
        let pinned = try await Mesh.make(committed: true)
        defer { pinned.cleanup() }
        let final = stage(pinned)
        await pinned.advance(0)
        let lane = try #require(await pinned.standby.replica(Mesh.subject))
        #expect(!same(lane.treeRoot, final))
        #expect(lane.options.parkRoot == nil)
        #expect(pinned.standbyDelegate.stagingAskCount == 0)
        #expect(!FileManager.default.fileExists(atPath: final.path))

        // Elected, but something that is not this lane holds the final path: left alone.
        let taken = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { taken.cleanup() }
        let occupied = stage(taken)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: occupied.appendingPathComponent("README.md"))
        await taken.advance(0)
        let other = try #require(await taken.standby.replica(Mesh.subject))
        #expect(!same(other.treeRoot, occupied))
        #expect(await taken.standby.stagedTree(Mesh.session) == nil)
        #expect(text(occupied.appendingPathComponent("README.md")) == "mine\n")
        #expect(await taken.standbyMatchesOwner())
    }

    // MARK: - Promotion in place

    @Test func promotionAtTheStagedPathMovesNothingAndLeavesTheStagedNativeFileAlone() async throws {
        let mesh = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        let final = stage(mesh)
        let ownerNative = URL(fileURLWithPath: mesh.container)
            .appendingPathComponent("owner-claude/projects/wt/backend-1.jsonl")
        try FileManager.default.createDirectory(
            at: ownerNative.deletingLastPathComponent(), withIntermediateDirectories: true)
        let first = Data("{\"type\":\"user\"}\n".utf8)
        try first.write(to: ownerNative)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: ownerNative, backendSessionID: "backend-1",
                relativePath: "projects/wt/backend-1.jsonl"),
            for: Mesh.session)
        await mesh.advance(0)
        await mesh.advance(1)
        let staged = try #require(await mesh.standby.stagedNativeFile(Mesh.session))
        let placement = staged.placement.url
        #expect(placement.lastPathComponent == "backend-1.jsonl")
        #expect(staged.placement.backendSessionID == "backend-1")
        #expect(FileManager.default.contents(atPath: placement.path) == first)
        #expect(staged.revision == HydrangeaLaneKey.digest(first))
        let prepared = try #require(await mesh.standby.preparedCheckout(Mesh.session))
        #expect(prepared.native == staged)

        // The owner's file grows: appended in place, so a process holding it keeps the same file.
        let placed = try #require(inode(placement))
        var whole = first
        whole.append(Data("{\"type\":\"assistant\"}\n".utf8))
        try whole.write(to: ownerNative)
        await mesh.advance(1)
        // h3-sdk-int-4 (harness wait, no expectation changed): the standby stages the grown file with its next fence.
        await mesh.settle(until: {
            let revision = await mesh.standby.preparedCheckout(Mesh.session)?.native?.revision
            return FileManager.default.contents(atPath: placement.path) == whole
                && revision == HydrangeaLaneKey.digest(whole)
        })
        #expect(FileManager.default.contents(atPath: placement.path) == whole)
        #expect(inode(placement) == placed)
        #expect(await mesh.standby.preparedCheckout(Mesh.session)?.native?.revision
            == HydrangeaLaneKey.digest(whole))
        let tree = try #require(inode(final))

        let promoted = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: final,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: false, nativePlacement: placement)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        #expect(promotion.adopted.inPlace)
        #expect(same(promotion.adopted.worktree, final))
        #expect(promotion.adopted.nativeTranscript == placement)
        #expect(inode(final) == tree)
        #expect(inode(placement) == placed)
        #expect(FileManager.default.contents(atPath: placement.path) == whole)
        #expect(try await git(["symbolic-ref", "HEAD"], in: final.path) == "refs/heads/nucleic/lane-chat")
        await mesh.standby.finishPromotion(Mesh.session, committed: true)
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(FileManager.default.fileExists(atPath: final.appendingPathComponent("README.md").path))
    }

    @Test func anAbortedInPlacePromotionKeepsTheTreeAndTheLaneFollowsAgain() async throws {
        let mesh = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        let final = stage(mesh)
        await mesh.advance(0)
        await mesh.advance(1)
        let before = try #require(await mesh.standby.preparedCheckout(Mesh.session)?.workspaceGeneration)
        let promoted = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: final,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: false, nativePlacement: nil)
        guard case .success = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        await mesh.standby.finishPromotion(Mesh.session, committed: false)
        #expect(FileManager.default.fileExists(atPath: final.appendingPathComponent("README.md").path))
        #expect((try? await git(["symbolic-ref", "-q", "HEAD"], in: final.path)) == nil)
        try mesh.write("after.txt", "late\n")
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(text(final.appendingPathComponent("after.txt")) == "late\n")
        let after = try #require(await mesh.standby.preparedCheckout(Mesh.session)?.workspaceGeneration)
        #expect(after > before)
    }

    // MARK: - Demotion and transfers

    @Test func demotionSetsTheStagedTreeDownAndAReelectionResumesItByCursor() async throws {
        let mesh = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let final = stage(mesh)
        await mesh.advance(0)
        await mesh.advance(1)
        let held = Mesh.files(under: final.path)
        #expect(!held.isEmpty)

        // The owner elects another standby: the lane stops, its tree stays as it was.
        mesh.standbyDelegate.setCandidates([candidate(standby: "another-mac")])
        await mesh.advance(1)
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(await mesh.standby.isSetDown(Mesh.session))
        #expect(await mesh.standby.preparedCheckout(Mesh.session) == nil)
        #expect(Mesh.files(under: final.path) == held)

        // Elected again: resumed at the final path from its cursor, with no reset.
        mesh.standbyDelegate.setCandidates([candidate(standby: Mesh.standbyID)])
        try mesh.write("later.txt", "after\n")
        await mesh.advance(1)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(same(replica.treeRoot, final))
        #expect(replica.resetsCompleted == 0)
        #expect(text(final.appendingPathComponent("later.txt")) == "after\n")
        #expect(!(await mesh.standby.isSetDown(Mesh.session)))

        // Gone from the ledger altogether: the set-down lane goes with it.
        mesh.standbyDelegate.setCandidates([candidate(standby: "another-mac")])
        await mesh.advance(1)
        #expect(await mesh.standby.isSetDown(Mesh.session))
        mesh.standbyDelegate.setCandidates([])
        await mesh.advance(1)
        #expect(!(await mesh.standby.isSetDown(Mesh.session)))
        #expect(!FileManager.default.fileExists(atPath: final.path))
    }

    @Test func anArrivingTransferSucceedsOnceTheStagedLaneMakesWay() async throws {
        let mesh = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let final = stage(mesh)
        await mesh.advance(0)
        await mesh.advance(1)
        #expect(same(await mesh.standby.stagedTree(Mesh.session), final))
        let request = TransferStageWorktreeRequest(
            transferID: "t1", sessionID: Mesh.session, projectRoot: URL(fileURLWithPath: mesh.worktree),
            bundleURL: URL(fileURLWithPath: mesh.container).appendingPathComponent("b.bundle"),
            branch: "nucleic/lane-chat", baseSHA: "b", destinationURL: final)

        // The host's repository alone finds the destination taken.
        await #expect(throws: ArrivalRepository.Taken.self) {
            _ = try await ArrivalRepository().stageWorktree(request)
        }
        let yield = HydrangeaStagedLaneYield()
        yield.bind { [standby = mesh.standby] url in await standby.yieldStagedLane(at: url) }
        let repository = HydrangeaStagedLaneYieldingRepository(
            wrapping: ArrivalRepository(), yield: yield)
        let staged = try await repository.stageWorktree(request)
        #expect(same(staged.path, final))
        #expect(text(final.appendingPathComponent("arrived.txt")) == "arrived\n")
        #expect(await mesh.standby.stats.stagedLanesYielded == 1)

        // Not staged again at this owner generation: the lane follows where promotion moves it.
        await mesh.advance(1)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(!same(replica.treeRoot, final))
        #expect(Set(Mesh.files(under: final.path).keys) == ["arrived.txt"])
    }

    // MARK: - The Codex rollout on the lane

    @Test func aCodexRolloutWrittenMidTurnIsStagedOnTheStandbyByTheNextBoundary() async throws {
        let mesh = try await Mesh.make(committed: true, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let container = URL(fileURLWithPath: mesh.container)
        let codexHome = container.appendingPathComponent("standby-codex", isDirectory: true)
        stage(mesh, codexHome: codexHome)
        let relative = "sessions/2026/10/20/rollout-2026-10-20T10-00-00-\(Self.thread).jsonl"
        let rollout = container.appendingPathComponent("owner-codex").appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let opening = Data("{\"type\":\"session_meta\"}\n".utf8)
        try opening.write(to: rollout)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: rollout, backendSessionID: Self.thread, relativePath: relative),
            for: Mesh.session)
        await mesh.advance(0)
        await mesh.advance(1)
        let staged = codexHome.appendingPathComponent(relative)
        #expect(FileManager.default.contents(atPath: staged.path) == opening)
        let placed = try #require(inode(staged))

        // Mid-turn: the rollout gains a tool call and its output, with no boundary yet.
        let handle = try FileHandle(forWritingTo: rollout)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data(
            "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\"}}\n".utf8))
        try handle.write(contentsOf: Data(
            "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\"}}\n".utf8))
        try handle.close()
        let whole = try #require(FileManager.default.contents(atPath: rollout.path))

        // The step's durable boundary names the rollout's length: the standby has those bytes
        // staged where `thread/resume` reads them, appended to the same file.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: Self.thread, relativePath: relative,
                byteLength: UInt64(whole.count), sha256: HydrangeaLaneKey.digest(whole),
                stepIndex: 1))
        await mesh.settle()
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        // h3-sdk-int-4 (harness wait, no expectation changed): the fence may land after the frames stop moving.
        await mesh.settle(until: { replica.state.checkpoint?.nativeCut?.byteLength == UInt64(whole.count) })
        #expect(replica.state.checkpoint?.nativeCut?.byteLength == UInt64(whole.count))
        #expect(FileManager.default.contents(atPath: staged.path) == whole)
        #expect(inode(staged) == placed)
        let prepared = try #require(await mesh.standby.preparedCheckout(Mesh.session))
        #expect(prepared.native?.placement.backendSessionID == Self.thread)
        #expect(prepared.native?.revision == HydrangeaLaneKey.digest(whole))
    }
}
