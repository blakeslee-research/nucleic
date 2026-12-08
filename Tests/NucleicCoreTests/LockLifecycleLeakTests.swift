import Foundation
import Testing
import HydrangeaCore
import HydrangeaTestSupport

@testable import NucleicCore

/// Regression: a chat must never release a file lock on work that has NOT landed in its parent
/// (LOCKING invariant 4 — "release only on merge-into-parent … never on a bare commit").
///
/// The reported integrity failure came from `AppStore.reconcileLocks`'s lifecycle branch, which
/// called `lockManager.releaseAll(sid)` for any holder whose `session.status.isTerminal` — with no
/// landing check at all. `SessionStatus.error` is terminal, and a conversational chat reaches it
/// whenever a turn ends `runFinished(.errored)` (an API/CLI failure, a crashed tool, a rate-limit
/// abort). That chat is *not* over: the user replies and it keeps working from the very worktree
/// whose locks had just been dropped, while a sibling was free to take those files and diverge.
/// `.error`/`.interrupted` are now treated as resumable and fall through to the content-verified
/// landed check, with the idle backstop still reaping a genuinely abandoned chat.
@MainActor
@Suite("Lock lifecycle", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct LockLifecycleLeakTests {
    private func waitForAsync(_ condition: @escaping () async -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while await !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }
    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// A store whose scripted agent just completes a turn without touching files — these tests
    /// drive the worktree themselves so they control exactly what git sees.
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

    /// An errored turn must NOT drop locks on work that is still unmerged — the chat is resumable
    /// and its dirty edits are still on disk.
    @Test func erroredTurnKeepsLocksOnUnmergedWork() async throws {
        let repo = try await GitTestRepo(controlled: true)  // locking applies only to Control projects
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Turn 1 writes made.txt and completes. Turn 2 (driven by a follow-up message) ERRORS.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: transcriptsDir, now: now
        ) { session in
            let wtPath = session.worktreePath ?? ""
            // `resume` re-runs the body per turn, so count turns: turn 1 writes and completes,
            // turn 2 blows up — the ordinary "the CLI/API fell over" case.
            let turn = LockedBox(0)
            return ScriptedBackend(multiTurn: { e, _, _ in
                turn.set(turn.get() + 1)
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                guard turn.get() == 1 else {
                    e.emit(.runFinished(RunFinished(outcome: .errored)))
                    return
                }
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent("made.txt"),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            })
        }
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let sibling = try await store.createSession(in: project, title: "sibling", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == sibling }?.status == .awaitingInput
        }

        // The doer holds made.txt, and that work genuinely has NOT landed in its parent.
        #expect(await store.arbitrate(
            sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)
        store.openSessionID = doer
        await waitFor { store.openSession?.id == doer && store.openSession?.worktreePath != nil }
        let worktree = try #require(store.openSession?.worktreePath)
        /// What `unmergedFiles` measures: the worktree's made.txt differs from the parent — here as
        /// an untracked add, which `git diff` doesn't list, so ask `status` (as `unmergedFiles`
        /// does by unioning in `untrackedPaths`).
        func stillUnmerged() async throws -> Bool {
            try await repo.git.checked(
                ["status", "--porcelain", "--", "made.txt"], in: worktree).contains("made.txt")
        }
        #expect(try await stillUnmerged())  // precondition: the work has NOT landed

        // The poll leaves it alone while the chat is alive — the correct behavior.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"])

        // The chat's next turn errors out. Nothing has merged; the worktree is untouched.
        // `sendToSession` can await the turn, so don't block this test body on it.
        Task { await store.sendToSession(doer, "keep going") }
        await waitFor(
            { store.summaries.first { $0.id == doer }?.status == .error }, timeoutMs: 8000)
        #expect(store.summaries.first { $0.id == doer }?.status == .error)  // reached .error

        // The work is STILL unmerged …
        #expect(try await stillUnmerged())

        // … so the lock must survive. Give the reconcile poll (20 ms here) many passes to get it
        // wrong before asserting, so this fails loudly on a regression rather than racing past it.
        await waitForAsync({ await store.lockQueueSnapshot().files.isEmpty })
        let snapshot = await store.lockQueueSnapshot()
        #expect(
            snapshot.files.map(\.path) == ["made.txt"],
            "INTEGRITY VIOLATION: made.txt is unmerged, yet its lock was released because the errored turn made the session status terminal.")
        // …and it must still be held by the doer, so a sibling is still excluded from it.
        #expect(
            snapshot.files.first { $0.path == "made.txt" }?.holders
                .contains { $0.sessionID == doer } == true)
        #expect(await store.lockQueueSnapshot().files.first { $0.path == "made.txt" }?.holders
            .contains { $0.sessionID == sibling } != true)
    }

    /// Regression (HYDRANGEA_SHARDING §17.5): the wire release verb must be authorized.
    ///
    /// `hydrangeaLockRelease` took the session id straight off the frame and released, never reading
    /// the authenticated `deviceID`. Any control-scope peer could therefore free ANY session's
    /// locks — including a session running locally on this host, mid-edit — by naming its id.
    /// Release is now honored only from the device recorded as the session's origin, and a remote
    /// acquire can't claim that origin for a locally-running session either.
    @Test func wireLockReleaseIsRefusedFromANonOwningDevice() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .seconds(3600)  // isolate from the poll
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let local = try await store.createSession(in: project, title: "local", prompt: "go")
        await waitFor { store.summaries.first { $0.id == local }?.status == .awaitingInput }
        store.openSessionID = local
        await waitFor { store.openSession?.id == local && store.openSession?.worktreePath != nil }
        let worktree = try #require(store.openSession?.worktreePath)
        // The real project UUID, so the refusal is proven to come from ownership — not from the
        // request naming the wrong project.
        let projectUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)

        // A locally-running chat is mid-edit on made.txt and holds its lock.
        try repo.write("made.txt", "by the local agent\n", in: worktree)
        #expect(await store.arbitrate(
            sessionID: local, task: "edit made", files: ["made.txt"]).resolution == .proceed)
        #expect(await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"])

        func request(paths: [String]?) -> HydrangeaLockRequest {
            HydrangeaLockRequest(
                requestID: "r1", projectUUID: projectUUID, domainRef: "main",
                sessionID: local.rawValue, paths: paths, requiredHeads: nil)
        }

        // A hostile/confused peer names that session and asks for a release. Refused outright.
        #expect(await store.hydrangeaLockRelease(
            request(paths: nil), from: "peer-device") == false)
        #expect(
            await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"],
            "INTEGRITY VIOLATION: a peer released a local session's lock over the wire.")
        #expect(await store.hydrangeaLockRelease(
            request(paths: ["made.txt"]), from: "peer-device") == false)
        #expect(await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"])

        // Nor can the peer launder it by first claiming the session id via the acquire verb: a
        // session with a local controller is never a remote session.
        let claim = await store.hydrangeaLockAcquire(
            request(paths: ["other.txt"]), from: "peer-device")
        #expect(claim == .cancelled)
        #expect(await store.hydrangeaLockRelease(
            request(paths: nil), from: "peer-device") == false)
        #expect(
            await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"],
            "INTEGRITY VIOLATION: a peer claimed a local session id and then released its lock.")
    }

}
