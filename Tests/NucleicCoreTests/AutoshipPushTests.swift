import Foundation
import Testing

@testable import NucleicCore

/// End-to-end autoship in **push** mode: drive a real worktree at a real remote (a bare repo on
/// disk, so no credentials or network are involved) and prove the `.push` ship destination
/// publishes the session's own branch, merges nothing, and refuses to force away a moved remote.
@Suite("Autoship push — git-backed, through the queue", .localGitTransport)
struct AutoshipPushTests {
    private func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    /// A queue whose integrator mirrors `AppStore.performShip`'s push branch: finalize the
    /// worktree, then push it — no merge, whatever the request's `target` says.
    private func pushQueue(
        manager: GitWorktreeManager, worktrees: [SessionID: Worktree]
    ) async -> MergeQueue {
        let q = MergeQueue()
        await q.setIntegrator { req in
            guard let wt = worktrees[req.sessionID] else { return .skipped("no worktree") }
            guard req.mode == .push else { return .failed("expected a push request") }
            do {
                try await manager.finalize(wt, commit: .auto(message: "work \(req.sessionID.rawValue)"))
                switch try await manager.push(wt, pin: nil) {
                case .pushed(let remote, let branch, let commit):
                    return .pushed(remote: "\(remote)/\(branch)", commit: commit)
                case .upToDate: return .skipped("already pushed")
                case .rejected(let detail): return .failed(detail)
                }
            } catch { return .failed("\(error)") }
        }
        return q
    }

    private func firstTerminal(_ stream: AsyncStream<ShipUpdate>) async -> ShipUpdate? {
        for await update in stream where update.status.isTerminal { return update }
        return nil
    }

    /// The bare remote's tip for a branch, or nil when it doesn't have that branch at all.
    private func remoteTip(_ repo: GitTestRepo, _ bare: String, _ branch: String) async -> String? {
        let result = try? await repo.run(["rev-parse", "refs/heads/\(branch)"], in: bare)
        guard let result, result.ok else { return nil }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func firstShipPublishesTheBranchAndMergesNothing() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let bare = try await repo.addBareRemote()
        let manager = manager()
        let project = repo.project()

        let s1 = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: s1, in: project, base: "main", slug: "alpha")
        try repo.write("alpha.txt", "a\n", in: wt.path)
        var unpushed = try await manager.hasUnpushedWork(wt, pin: nil)
        #expect(unpushed)  // uncommitted work counts

        let queue = await pushQueue(manager: manager, worktrees: [s1: wt])
        let stream = await queue.updates()
        // A push request carries the session's OWN branch as its target — nothing merges into it.
        #expect(await queue.enqueue(ShipRequest(
            sessionID: s1, projectID: project.id, target: GitRef(wt.branch), strategy: .squash,
            mode: .push)))
        let terminal = await firstTerminal(stream)

        guard case .pushed(let remote, let commit) = terminal?.status else {
            Issue.record("expected pushed, got \(String(describing: terminal?.status))")
            return
        }
        #expect(remote == "origin/\(wt.branch)")
        // The remote now has the branch at exactly the commit we reported.
        let head = try await repo.revParse("HEAD", in: wt.path)
        #expect(commit == head)
        #expect(await remoteTip(repo, bare, wt.branch) == commit)
        // …and nothing was merged: the destination branch never moved, and it isn't on the
        // remote either (only the session branch was published).
        let mainTip = try await repo.revParse("main")
        #expect(mainTip == wt.baseSHA)
        #expect(repo.read("alpha.txt") == nil)
        #expect(await remoteTip(repo, bare, "main") == nil)

        // The first push established tracking, so a later ship follows the same upstream.
        let upstream = try await repo.run(
            ["rev-parse", "--abbrev-ref", "\(wt.branch)@{upstream}"], in: wt.path).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(upstream == "origin/\(wt.branch)")
        unpushed = try await manager.hasUnpushedWork(wt, pin: nil)
        #expect(!unpushed)
    }

    @Test func reshipWithNothingNewIsUpToDate() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try await repo.addBareRemote()
        let manager = manager()
        let project = repo.project()

        let s1 = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: s1, in: project, base: "main", slug: "alpha")
        try repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        guard case .pushed(_, _, let commit) = try await manager.push(wt, pin: nil) else {
            Issue.record("expected the first push to publish")
            return
        }

        // A turn that changed nothing: the gate says there's nothing to push, and pushing anyway
        // reports up-to-date at the same commit rather than making a pointless remote write.
        var unpushed = try await manager.hasUnpushedWork(wt, pin: nil)
        #expect(!unpushed)
        guard case .upToDate(let remote, let branch, let tip) = try await manager.push(wt, pin: nil) else {
            Issue.record("expected upToDate on a re-ship with no new work")
            return
        }
        #expect(remote == "origin")
        #expect(branch == wt.branch)
        #expect(tip == commit)

        // New work reopens the gate.
        try repo.write("beta.txt", "b\n", in: wt.path)
        unpushed = try await manager.hasUnpushedWork(wt, pin: nil)
        #expect(unpushed)
    }

    @Test func movedRemoteIsRejectedNotForced() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let bare = try await repo.addBareRemote()
        let manager = manager()
        let project = repo.project()

        let s1 = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: s1, in: project, base: "main", slug: "alpha")
        try repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        guard case .pushed = try await manager.push(wt, pin: nil) else {
            Issue.record("expected the first push to publish")
            return
        }

        // Someone else moves the remote branch to unrelated history (another machine, a rewrite).
        try repo.write("elsewhere.txt", "e\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "elsewhere"])
        try await repo.run(["push", "--force", "origin", "HEAD:refs/heads/\(wt.branch)"])
        let hijacked = try await repo.revParse("HEAD")
        #expect(await remoteTip(repo, bare, wt.branch) == hijacked)

        // Our next ship is refused, and reported — never force-pushed over.
        try repo.write("gamma.txt", "g\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "more work"))
        guard case .rejected(let detail) = try await manager.push(wt, pin: nil) else {
            Issue.record("expected a non-fast-forward push to be rejected")
            return
        }
        #expect(detail.lowercased().contains("rejected"))
        // The remote still holds the other side's commit: nothing was overwritten.
        #expect(await remoteTip(repo, bare, wt.branch) == hijacked)
        // …and our local work is intact, still waiting to be pushed.
        #expect(repo.read("gamma.txt", in: wt.path) == "g\n")
        let unpushed = try await manager.hasUnpushedWork(wt, pin: nil)
        #expect(unpushed)
    }

    @Test func pushWithNoRemoteFailsTyped() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()

        let s1 = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: s1, in: project, base: "main", slug: "alpha")
        try repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))

        // No `origin` at all (a purely local project) → a typed failure naming the problem,
        // not an opaque transport error.
        await #expect(throws: GitError.self) { try await manager.push(wt, pin: nil) }
    }
}
