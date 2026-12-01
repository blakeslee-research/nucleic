import Foundation
import Testing

@testable import NucleicCore

/// Phrases that turn a lock refusal into an instruction to *stop*. A Claude agent obeys one
/// literally: it ends the turn and reports a failure, abandoning work that had nothing to do with
/// the locked file. That is never what we want from this seam — real contention doesn't reach a
/// denial at all (`LockManager.acquire` parks the call until the holder's work lands, which is the
/// behavior Claude agents already get right), so every denial an agent can actually read is either
/// a user's own decision or a recoverable merge, and both leave the rest of the turn worth doing.
///
/// Returns the offending phrase, or nil when the text is clean. Returning rather than asserting
/// keeps `#expect` failures anchored at the call site.
func stopDirective(in text: String) -> String? {
    let lowered = text.lowercased()
    let banned = [
        "stop now", "do not edit", "do not retry", "do not proceed", "do not continue",
        "end your turn", "abandon", "halt",
    ]
    if let hit = banned.first(where: { lowered.contains($0) }) { return hit }
    // Any other mention of stopping has to be the reassurance ("do not stop"), never a directive.
    var rest = lowered[...]
    while let hit = rest.range(of: "stop") {
        let before = rest[..<hit.lowerBound]
        guard before.hasSuffix("do not ") || before.hasSuffix("don't ") else { return "stop" }
        rest = rest[hit.upperBound...]
    }
    return nil
}

/// The agent-facing wording of a lock refusal, at the two gates that can be driven without a live
/// backend: the shared raw-shell seam and the Codex `PreToolUse` hook. The Claude and Grok edit
/// gates read from the same `ArbitrationOutcome` and are worded to match.
@Suite("Lock denial wording", .hostGitTestTrust)
struct LockDenialWordingTests {
    /// Both generic contention refusals must say what happened and what to do next — and must not
    /// tell the agent to stop. These fire only when the *user* deferred or declined an overlapping
    /// edit, so the rest of the turn is still the agent's to finish.
    @Test @MainActor func genericShellDenialsNeverTellTheAgentToStop() async {
        for resolution in [ConflictResolution.deferred, .cancelled] {
            let coordinator = ConflictCoordinator()
            let arbiter = StubArbiter(resolution: resolution)  // held weakly — keep it alive here
            await coordinator.setArbiter(arbiter)
            let clearance = await coordinator.arbitrateShellWrites(
                sessionID: SessionID(rawValue: "s"), command: "echo x > Foo.swift",
                workdir: "/w/repo", toolUseID: nil)
            guard case .deny(let reason) = clearance else {
                Issue.record("expected a denial for \(resolution)")
                return
            }
            #expect(stopDirective(in: reason) == nil, "\(resolution): \(reason)")
            #expect(reason.contains("Foo.swift"))  // names what didn't happen
            #expect(reason.contains("carry on with the rest of your task"))  // …and what still can
        }
    }

    /// The Codex patch gate's generic refusals, same contract. Codex agents wait briefly and then
    /// press on regardless, so the wording here is written for the Claude reading of it.
    @Test @MainActor func genericCodexPatchDenialsNeverTellTheAgentToStop() async {
        for resolution in [ConflictResolution.deferred, .cancelled] {
            let coordinator = ConflictCoordinator()
            let arbiter = StubArbiter(resolution: resolution)  // held weakly — keep it alive here
            await coordinator.setArbiter(arbiter)
            let call = MCPApprovalServer.PreToolUseCall(
                toolName: "apply_patch",
                input: ["command": .string(
                    "*** Begin Patch\n*** Update File: Foo.swift\n*** End Patch\n")],
                toolUseID: "exec-1", cwd: "/work/tree")
            let decision = await CodexToolGate.arbitrate(
                call, sessionID: SessionID(rawValue: "s1"), worktreeRoot: "/work/tree",
                coordinator: coordinator)
            guard case .deny(let reason) = decision else {
                Issue.record("expected a denial for \(resolution), got \(decision)")
                return
            }
            #expect(stopDirective(in: reason) == nil, "\(resolution): \(reason)")
            #expect(reason.contains("carry on with the rest of your task"))
        }
    }

    /// A refusal that arrives with its own notice is relayed verbatim — the notice is the precise
    /// reason (an Orchestra scope denial, an update-on-grant conflict) and always beats the generic
    /// contention text, which would describe a holder that doesn't exist.
    @Test @MainActor func aCarriedNoticeIsRelayedVerbatimByTheCodexGate() async {
        let coordinator = ConflictCoordinator()
        let arbiter = StubArbiter(  // held weakly — keep it alive here
            resolution: .cancelled, denialNotice: "Out of scope: you own only Bar.swift.")
        await coordinator.setArbiter(arbiter)
        let call = MCPApprovalServer.PreToolUseCall(
            toolName: "apply_patch",
            input: ["command": .string(
                "*** Begin Patch\n*** Update File: Foo.swift\n*** End Patch\n")],
            toolUseID: "exec-1", cwd: "/work/tree")
        let decision = await CodexToolGate.arbitrate(
            call, sessionID: SessionID(rawValue: "s1"), worktreeRoot: "/work/tree",
            coordinator: coordinator)
        #expect(decision == .deny(reason: "Out of scope: you own only Bar.swift."))
    }
}

/// Update-on-grant hit a merge conflict (LOCKING §4.5), end to end through a real git repo.
///
/// The regression: this branch returned a bare `ArbitrationOutcome(.cancelled)` with no notice, so
/// every gate fell through to its generic contention text and told the agent its edit "conflicts
/// with another active Nucleic agent and the user cancelled it — stop now and do not edit". Every
/// clause of that is false here: the lock was *granted*, this session still holds it, no sibling is
/// contending, and nobody cancelled anything. `LockManagerTests` covered the `LockManager` return
/// value but never the sentence the agent reads, which is how it survived.
@MainActor
@Suite("Update-on-grant conflict notice", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct UpdateOnGrantConflictNoticeTests {
    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 5000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// A store whose scripted agent completes a turn without touching files — this test drives the
    /// worktree itself so it controls exactly what git sees.
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: transcriptsDir, now: now
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    @Test func aConflictingParentMergeDeniesWithAnActionableNotice() async throws {
        let repo = try await GitTestRepo(controlled: true)  // locking applies only to Control projects
        defer { repo.cleanup() }
        // A file both sides will edit, committed before the session forks so they share a base.
        try repo.write("hot.txt", "base\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "seed hot.txt"])

        let store = makeStore(repo: repo)
        await store.activateConflictArbitration()  // installs the update-on-grant hook
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let sid = try await store.createSession(in: project, title: "editor", prompt: "go")
        await waitFor { store.summaries.first { $0.id == sid }?.status == .awaitingInput }
        store.openSessionID = sid
        await waitFor { store.openSession?.id == sid && store.openSession?.worktreePath != nil }
        let worktree = try #require(store.openSession?.worktreePath)

        // Diverge: the session commits one version of hot.txt, main commits another.
        try repo.write("hot.txt", "session\n", in: worktree)
        try await repo.run(["add", "-A"], in: worktree)
        try await repo.run(["commit", "-m", "session edit"], in: worktree)
        try repo.write("hot.txt", "parent\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent edit"])

        let outcome = await store.arbitrate(
            sessionID: sid, task: "edit hot.txt", files: ["hot.txt"])

        // The edit is refused …
        #expect(outcome.resolution == .cancelled)
        // … but it must carry its own notice rather than falling through to contention wording.
        let notice = try #require(
            outcome.denialNotice,
            """
            an update-on-grant conflict must explain itself; a nil notice hands the agent a false \
            "another agent cancelled this" from the gate's generic fallback
            """)
        #expect(stopDirective(in: notice) == nil, "\(notice)")
        #expect(notice.contains("do not stop"))  // the reassurance the reground notice already gives
        #expect(notice.contains("hot.txt"))  // names the file to reconcile
        #expect(notice.contains("git merge main"))  // the command that actually redoes the merge
        #expect(!notice.lowercased().contains("another active nucleic agent"))
        // The lock was GRANTED and is still held — the retry after reconciling proceeds at once.
        #expect(await store.lockQueueSnapshot().files.map(\.path) == ["hot.txt"])

        // `updateFromParent` aborts the merge before reporting, so the worktree is clean: no
        // conflict markers, no MERGE_HEAD. This is why the old "resolve in the worktree" advice
        // was unfollowable, and why the notice now tells the agent to redo the merge.
        #expect(repo.read("hot.txt", in: worktree) == "session\n")
        let status = try await repo.run(["status", "--porcelain"], in: worktree)
        #expect(status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
