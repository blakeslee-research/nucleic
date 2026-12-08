import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// B6 slice 2 in the node: an elected standby's lane staged at the session's final path, adopting
/// into it against what it last applied (a differing local file is parked, never overwritten), its
/// native file kept where the backend resumes it (a Codex rollout too), promotion in place, the
/// lane set down on demotion and yielding to an arriving transfer, over the lane fake mesh.
@Suite(.serialized) struct HydrangeaNodeLanesStagingTests {
    private typealias Mesh = LaneTestMesh

    private func text(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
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

    // MARK: - Promotion in place

    // MARK: - Demotion and transfers

    // MARK: - The Codex rollout on the lane

}
