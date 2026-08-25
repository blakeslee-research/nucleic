import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §15 phase 2 acceptance: a killed worktree restores byte- and
/// stage-identical (porcelain=v2 equality) from local shards, thin packs complete on a
/// receiver holding only the origin objects, and the producer provably never mutates
/// user-visible git state.
@Suite("Hydrangea snapshot + restore", .serialized)
struct HydrangeaSnapshotRestoreTests {
    private let projectUUID = UUID(uuidString: "D1E2F3A4-B5C6-4789-8ABC-DEF012345678")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))

    // MARK: - Fixture

    /// A hermetic origin repo + session worktree + Hydrangea store rooted in one temp dir.
    private struct Fixture {
        let git = GitRunner()
        let root: URL
        var repoA: String { root.appendingPathComponent("repoA").path }
        var sessionWT: String { root.appendingPathComponent("wt-session").path }
        var repoB: String { root.appendingPathComponent("repoB").path }
        var restoredWT: String { root.appendingPathComponent("wt-restored").path }
        var storeRoot: URL { root.appendingPathComponent("hydrangea-store") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func write(_ name: String, _ contents: String, in dir: String) throws {
            try Data(contents.utf8).write(
                to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }

        /// The full user-visible state fingerprint the producer must never change and the
        /// restore must reproduce: porcelain=v2 (hashes, modes, staged/unstaged split) + tip.
        func fingerprint(of worktree: String, branch: String) async throws -> String {
            let status = try await git.checked(
                ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"],
                in: worktree)
            let tip = try await git.checked(["rev-parse", "refs/heads/\(branch)"], in: worktree)
            return status + "\n@tip:" + tip
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-restore-\(UUID().uuidString)", isDirectory: true)
        let f = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repoA), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repoA)
        try await f.sh(["config", "user.name", "Fixture"], in: f.repoA)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: f.repoA)
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repoA)
        try f.write("README.md", "hello hydrangea\n", in: f.repoA)
        try f.write("doomed.txt", "this file will be deleted\n", in: f.repoA)
        try await f.sh(["add", "-A"], in: f.repoA)
        try await f.sh(["commit", "-m", "init"], in: f.repoA)
        return f
    }

    private func makeStore(_ f: Fixture) -> HydrangeaShardStore {
        HydrangeaShardStore(root: f.storeRoot, keyProvider: { [key] _ in key })
    }

    private func projectRef() -> HydrangeaManifest.ProjectRef {
        .init(uuid: projectUUID, localOnly: false)
    }

    private func sessionContext(_ f: Fixture, baseSHA: String) -> HydrangeaSnapshotter.SessionContext {
        .init(
            sessionID: "sess-1", worktreePath: f.sessionWT, branch: "nucleic/test-session",
            baseSHA: baseSHA, project: projectRef(), ownerDeviceID: "host-A", ownerGeneration: 1)
    }

    /// Session worktree forked from main, one committed change, then a dirty spread: staged
    /// new file, unstaged modification, untracked file, tracked deletion.
    private func populateSession(_ f: Fixture) async throws -> (baseSHA: String, ctx: HydrangeaSnapshotter.SessionContext) {
        let baseSHA = try await f.sh(["rev-parse", "main"], in: f.repoA)
        try await f.sh(
            ["worktree", "add", f.sessionWT, "-b", "nucleic/test-session", "main"], in: f.repoA)
        try f.write("committed.txt", "landed on the session branch\n", in: f.sessionWT)
        try await f.sh(["add", "committed.txt"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "session work"], in: f.sessionWT)

        try f.write("staged.txt", "staged but uncommitted\n", in: f.sessionWT)
        try await f.sh(["add", "staged.txt"], in: f.sessionWT)
        try f.write("README.md", "hello hydrangea — modified, unstaged\n", in: f.sessionWT)
        try f.write("untracked.txt", "never added\n", in: f.sessionWT)
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: f.sessionWT).appendingPathComponent("doomed.txt"))
        return (baseSHA, sessionContext(f, baseSHA: baseSHA))
    }

    /// Produce the session's history + snapshot manifests (the D1 pair a restore needs).
    private func produce(
        _ f: Fixture, _ ctx: HydrangeaSnapshotter.SessionContext, baseSHA: String,
        snapshotter: HydrangeaSnapshotter
    ) async throws -> String {
        _ = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let id) = outcome else {
            Issue.record("expected snapshot, got \(outcome)")
            throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
        }
        return id
    }

    private func anchorRef(
        current: Bool, sessionID: String, leaf: HydrangeaAnchorRefLeaf
    ) -> String {
        "refs/nucleic/\(current ? "hydrangea" : "carbon")/\(sessionID)/\(leaf.rawValue)"
    }

    private func refValue(_ ref: String, in repoPath: String, git: GitRunner) async throws
        -> String?
    {
        let result = try await git.run(["rev-parse", "--verify", "--quiet", ref], in: repoPath)
        if result.ok { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        if result.status == 1 { return nil }
        throw GitError.commandFailed(
            command: "git rev-parse --verify --quiet \(ref)", status: result.status,
            stderr: result.stderr)
    }

    /// A receiver that holds ONLY origin's objects (single-branch clone of main) — restoring
    /// here is the honest device-died scenario AND proves the thin packs complete (§16).
    private func cloneReceiver(_ f: Fixture) async throws {
        try await f.sh(
            ["clone", "--quiet", "--single-branch", "--branch", "main", f.repoA, f.repoB],
            in: f.root.path)
        try await f.sh(["config", "user.name", "Receiver"], in: f.repoB)
        try await f.sh(["config", "user.email", "receiver@test.local"], in: f.repoB)
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repoB)
    }

    // MARK: - The headline round-trip

    @Test func killedWorktreeRestoresStageIdenticalOnFreshClone() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)

        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        let readmeBefore = try Data(
            contentsOf: URL(fileURLWithPath: f.sessionWT).appendingPathComponent("README.md"))

        // Produce — and prove the producer changed nothing the user can see.
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let after = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        #expect(before == after)

        // The device dies; a fresh clone (origin objects only) restores from shards.
        try await cloneReceiver(f)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        let restored = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)

        #expect(restored.branch == ctx.branch)
        #expect(restored.baseSHA == baseSHA)
        #expect(restored.indexUnavailable == false)

        // Stage- and byte-identical: porcelain=v2 (staged hashes, unstaged split, untracked,
        // deletions) plus tip must match the dead worktree exactly.
        let restoredPrint = try await f.fingerprint(of: f.restoredWT, branch: ctx.branch)
        #expect(restoredPrint == before)
        let readmeRestored = try Data(
            contentsOf: URL(fileURLWithPath: f.restoredWT).appendingPathComponent("README.md"))
        #expect(readmeRestored == readmeBefore)
        #expect(
            try Data(
                contentsOf: URL(fileURLWithPath: f.restoredWT)
                    .appendingPathComponent("untracked.txt"))
                == Data("never added\n".utf8))
        #expect(
            !FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: f.restoredWT).appendingPathComponent("doomed.txt")
                    .path))
    }

    // MARK: - Producer behavior

    @Test func cleanAndIdenticalTicksNoOp() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        // Same trees again ⇒ .identical, no new manifest.
        #expect(try await snapshotter.snapshotWorktree(ctx) == .identical)

        // A further edit produces seq 2 chained to seq 1.
        try f.write("README.md", "hello hydrangea — edited again\n", in: f.sessionWT)
        guard case .snapshotted(let second) = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected second snapshot")
            return
        }
        let m2 = try await store.manifest(id: second, projectUUID: projectUUID)
        #expect(m2?.snapshotSeq == 2)
        #expect(m2?.parentManifest != nil)

        // Fully committed + clean ⇒ .clean.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "land everything"], in: f.sessionWT)
        #expect(try await snapshotter.snapshotWorktree(ctx) == .clean)
    }

    @Test func scratchIndexPersistsAcrossTicksAndIsDroppedOnArchive() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)

        // The persistent scratch index (and any stale lock) lives in the worktree's own git
        // dir — invisible to porcelain, reclaimed with the worktree. One file per session,
        // reused across ticks so `add -A` only re-hashes what changed since the last tick.
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        let scratch = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        #expect(FileManager.default.fileExists(atPath: scratch))

        // A killed tick can leave `index.lock` behind (SIGKILL skips git's cleanup); the next
        // tick must sweep it and still capture the new state through the reused index.
        FileManager.default.createFile(atPath: scratch + ".lock", contents: Data())
        try f.write("README.md", "hello hydrangea — second tick\n", in: f.sessionWT)
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected a snapshot through the persisted scratch index")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: scratch + ".lock"))
        // User-visible git state is untouched by a tick through the persistent index (the §16
        // producer invariant, re-pinned on the reuse path).
        let after = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        #expect(after == before)

        // Archive drops the scratch index along with the anchor refs.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        #expect(!FileManager.default.fileExists(atPath: scratch))
    }

    // MARK: - Dormant local-ABI spelling migrations

    @Test func localABISwitchesStartDown() {
        #expect(HydrangeaProjectKeyServiceMigration.newServiceActivated == false)
        #expect(HydrangeaSnapshotRefMigration.dualMaintenanceActivated == false)
        #expect(HydrangeaScratchIndexMigration.newNameActivated == false)
    }

    @Test func dormantSnapshotUsesOnlyFrozenRefsAndScratchName() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let legacyIDX = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .idx)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        let currentIDX = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .idx)
        try await f.sh(["update-ref", currentWT, baseSHA], in: f.sessionWT)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        let legacyScratch = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")
        let currentScratch = (gitDir as NSString).appendingPathComponent(
            "nucleic-hydrangea-index")

        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) != nil)
        #expect(try await refValue(legacyIDX, in: f.sessionWT, git: f.git) != nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == baseSHA)
        #expect(try await refValue(currentIDX, in: f.sessionWT, git: f.git) == nil)
        #expect(FileManager.default.fileExists(atPath: legacyScratch))
        #expect(FileManager.default.fileExists(atPath: currentScratch) == false)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(legacyIDX, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == baseSHA)
    }

    @Test func activatedSnapshotMaintainsBothRefSpellingsOnEveryUpdate() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let legacyIDX = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .idx)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        let currentIDX = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .idx)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let firstWT = try #require(
            try await refValue(legacyWT, in: f.sessionWT, git: f.git))
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == firstWT)
        #expect(
            try await refValue(currentIDX, in: f.sessionWT, git: f.git)
                == refValue(legacyIDX, in: f.sessionWT, git: f.git))

        try f.write("README.md", "dual ref second tick\n", in: f.sessionWT)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected activated second snapshot")
            return
        }
        let secondWT = try #require(
            try await refValue(legacyWT, in: f.sessionWT, git: f.git))
        #expect(secondWT != firstWT)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == secondWT)
        #expect(
            try await refValue(currentIDX, in: f.sessionWT, git: f.git)
                == refValue(legacyIDX, in: f.sessionWT, git: f.git))
    }

    @Test func activatedDropDeletesBothRefSpellings() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)

        for current in [false, true] {
            for leaf in HydrangeaAnchorRefLeaf.allCases {
                #expect(try await refValue(
                    anchorRef(current: current, sessionID: ctx.sessionID, leaf: leaf),
                    in: f.sessionWT, git: f.git) == nil)
            }
        }
    }

    @Test func reactivatedRefResolverKeepsLegacyAuthoritativeAfterDownWindowUpdate()
        async throws
    {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let active = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: active)
        let activatedCommit = try #require(
            try await refValue(currentWT, in: f.sessionWT, git: f.git))
        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) == activatedCommit)

        let dormant = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        try f.write("README.md", "down-window legacy update\n", in: f.sessionWT)
        guard case .snapshotted = try await dormant.snapshotWorktree(ctx) else {
            Issue.record("expected dormant snapshot")
            return
        }
        let legacyAdvanced = try #require(
            try await refValue(legacyWT, in: f.sessionWT, git: f.git))
        #expect(legacyAdvanced != activatedCommit)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == activatedCommit)
        #expect(try await active.anchorCommit(
            sessionID: ctx.sessionID, leaf: .wt, repoPath: f.sessionWT) == legacyAdvanced)
    }

    @Test func reactivatedRefResolverDoesNotResurrectAfterDownWindowDeletion() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let active = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: active)
        let activatedCommit = try #require(
            try await refValue(currentWT, in: f.sessionWT, git: f.git))

        let dormant = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        await dormant.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)

        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == activatedCommit)
        #expect(try await active.anchorCommit(
            sessionID: ctx.sessionID, leaf: .wt, repoPath: f.sessionWT) == nil)
    }

    @Test func refRollbackResidueIsIgnoredDownAndReconvergesOnNextActivatedTouch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let dormant = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        try await f.sh(["update-ref", currentWT, baseSHA], in: f.sessionWT)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: dormant)
        let dormantCommit = try #require(
            try await refValue(legacyWT, in: f.sessionWT, git: f.git))
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == baseSHA)
        #expect(try await dormant.anchorCommit(
            sessionID: ctx.sessionID, leaf: .wt, repoPath: f.sessionWT) == dormantCommit)

        let active = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        try f.write("README.md", "reactivated ref touch\n", in: f.sessionWT)
        guard case .snapshotted = try await active.snapshotWorktree(ctx) else {
            Issue.record("expected reactivated snapshot")
            return
        }
        let reconciled = try #require(
            try await refValue(legacyWT, in: f.sessionWT, git: f.git))
        #expect(reconciled != dormantCommit)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == reconciled)
    }

    @Test func activatedScratchIndexUsesNewNameAndCleansLegacy() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            newScratchIndexNameActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        let legacy = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")
        let current = (gitDir as NSString).appendingPathComponent("nucleic-hydrangea-index")
        _ = FileManager.default.createFile(atPath: legacy, contents: Data("old".utf8))
        _ = FileManager.default.createFile(atPath: legacy + ".lock", contents: Data())

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        #expect(FileManager.default.fileExists(atPath: legacy) == false)
        #expect(FileManager.default.fileExists(atPath: legacy + ".lock") == false)
        #expect(FileManager.default.fileExists(atPath: current))
        _ = FileManager.default.createFile(atPath: legacy, contents: Data())
        _ = FileManager.default.createFile(atPath: legacy + ".lock", contents: Data())
        _ = FileManager.default.createFile(atPath: current + ".lock", contents: Data())

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        for path in [legacy, legacy + ".lock", current, current + ".lock"] {
            #expect(FileManager.default.fileExists(atPath: path) == false)
        }
    }

    @Test func refAndScratchActivationsAreIndependent() async throws {
        let refsFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: refsFixture.root) }
        let refsStore = makeStore(refsFixture)
        let refsSnapshotter = HydrangeaSnapshotter(
            store: refsStore, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true,
            newScratchIndexNameActivated: false)
        let (refsBase, refsContext) = try await populateSession(refsFixture)
        _ = try await produce(
            refsFixture, refsContext, baseSHA: refsBase, snapshotter: refsSnapshotter)
        let refsGitDir = try await refsFixture.sh(
            ["rev-parse", "--absolute-git-dir"], in: refsFixture.sessionWT)
        #expect(try await refValue(
            anchorRef(current: true, sessionID: refsContext.sessionID, leaf: .wt),
            in: refsFixture.sessionWT, git: refsFixture.git) != nil)
        #expect(FileManager.default.fileExists(
            atPath: (refsGitDir as NSString).appendingPathComponent("nucleic-carbon-index")))
        #expect(FileManager.default.fileExists(
            atPath: (refsGitDir as NSString).appendingPathComponent(
                "nucleic-hydrangea-index")) == false)

        let scratchFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: scratchFixture.root) }
        let scratchStore = makeStore(scratchFixture)
        let scratchSnapshotter = HydrangeaSnapshotter(
            store: scratchStore, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: false,
            newScratchIndexNameActivated: true)
        let (scratchBase, scratchContext) = try await populateSession(scratchFixture)
        _ = try await produce(
            scratchFixture, scratchContext, baseSHA: scratchBase,
            snapshotter: scratchSnapshotter)
        let scratchGitDir = try await scratchFixture.sh(
            ["rev-parse", "--absolute-git-dir"], in: scratchFixture.sessionWT)
        #expect(try await refValue(
            anchorRef(current: false, sessionID: scratchContext.sessionID, leaf: .wt),
            in: scratchFixture.sessionWT, git: scratchFixture.git) != nil)
        #expect(try await refValue(
            anchorRef(current: true, sessionID: scratchContext.sessionID, leaf: .wt),
            in: scratchFixture.sessionWT, git: scratchFixture.git) == nil)
        #expect(FileManager.default.fileExists(
            atPath: (scratchGitDir as NSString).appendingPathComponent(
                "nucleic-hydrangea-index")))
        #expect(FileManager.default.fileExists(
            atPath: (scratchGitDir as NSString).appendingPathComponent(
                "nucleic-carbon-index")) == false)
    }

    @Test func hiddenAnchorRefsSurviveGC() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let id = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let manifest = try #require(try await store.manifest(id: id, projectUUID: projectUUID))
        let wtCommit = try #require(manifest.wtCommitSHA)

        try await f.sh(["gc", "--prune=now", "--quiet"], in: f.repoA)
        // The anchor ref kept the snapshot objects alive; porcelain still shows nothing.
        try await f.sh(["cat-file", "-e", wtCommit], in: f.repoA)
        let porcelain = try await f.sh(["status", "--porcelain"], in: f.repoA)
        #expect(porcelain.isEmpty)
    }

    @Test func unmergedIndexFallsBackToSingleTree() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        // Land the dirty state so a conflicting merge is possible, then manufacture a
        // conflict: main and the session branch both rewrite README.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "land"], in: f.sessionWT)
        try f.write("README.md", "main's divergent take\n", in: f.repoA)
        try await f.sh(["commit", "-am", "diverge main"], in: f.repoA)
        _ = try await f.git.run(["merge", "main"], in: f.sessionWT)  // exits 1: conflict

        guard case .snapshotted(let id) = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected snapshot despite unmerged index")
            return
        }
        let manifest = try await store.manifest(id: id, projectUUID: projectUUID)
        #expect(manifest?.indexUnavailable == true)
        #expect(manifest?.indexTreeSHA == nil)

        // Restore on a fresh clone: working files (conflict markers included) come back;
        // everything is unstaged; the honest flag rides through.
        _ = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        try await cloneReceiver(f)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        let restored = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(restored.indexUnavailable == true)
        let readme = try String(
            contentsOf: URL(fileURLWithPath: f.restoredWT).appendingPathComponent("README.md"),
            encoding: .utf8)
        #expect(readme.contains("<<<<<<<"))
    }

    @Test func gitignoredFilesAreNotCaptured() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        try f.write(".gitignore", "ignored.log\n", in: f.sessionWT)
        try f.write("ignored.log", "gigabytes of build noise\n", in: f.sessionWT)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        try await cloneReceiver(f)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        _ = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        // .gitignore itself (untracked-unignored) travels; the ignored file does not.
        #expect(
            FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: f.restoredWT).appendingPathComponent(".gitignore")
                    .path))
        #expect(
            !FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: f.restoredWT).appendingPathComponent("ignored.log")
                    .path))
    }

    // MARK: - History chain

    @Test func historyChainExtendsPerTipMoveAndSkipsCovered() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)

        let first = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        #expect(first != nil)
        // Tip unchanged ⇒ covered ⇒ no manifest.
        let repeated = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        #expect(repeated == nil)

        // Another commit ⇒ chain extends with only the delta.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "more work"], in: f.sessionWT)
        let second = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        let m2 = try await store.manifest(id: try #require(second), projectUUID: projectUUID)
        #expect(m2?.snapshotSeq == 2)
        #expect(m2?.parentManifest == first)
    }

    // MARK: - Native transcript chain

    @Test func nativeTranscriptSegmentsAndRebaseRoundTrip() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, _) = try await populateSession(f)
        let ctx = sessionContext(f, baseSHA: baseSHA)
        let native = f.root.appendingPathComponent("native.jsonl")
        let restoredFile = f.root.appendingPathComponent("native-restored.jsonl")
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })

        // Segment 1 + growth segment 2 ⇒ concatenation restores the full file.
        try Data("line-1\n".utf8).write(to: native)
        _ = try await snapshotter.snapshotNativeTranscript(
            context: ctx, fileURL: native, backendSessionID: "backend-1")
        try Data("line-1\nline-2\n".utf8).write(to: native)
        _ = try await snapshotter.snapshotNativeTranscript(
            context: ctx, fileURL: native, backendSessionID: "backend-1")
        // Unchanged ⇒ no-op.
        let unchanged = try await snapshotter.snapshotNativeTranscript(
            context: ctx, fileURL: native, backendSessionID: "backend-1")
        #expect(unchanged == nil)

        var backendID = try await restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: ctx.sessionID, to: restoredFile)
        #expect(backendID == "backend-1")
        #expect(try Data(contentsOf: restoredFile) == Data("line-1\nline-2\n".utf8))

        // The CLI compacts the file (shrinks) ⇒ rebase manifest restarts the chain.
        try Data("compacted\n".utf8).write(to: native)
        _ = try await snapshotter.snapshotNativeTranscript(
            context: ctx, fileURL: native, backendSessionID: "backend-1")
        backendID = try await restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: ctx.sessionID, to: restoredFile)
        #expect(backendID == "backend-1")
        #expect(try Data(contentsOf: restoredFile) == Data("compacted\n".utf8))
    }

    // MARK: - Restore guards

    @Test func branchCollisionAborts() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        try await cloneReceiver(f)
        // The receiver already has a DIFFERENT branch of the same name — another live copy
        // may exist; restore must refuse rather than force.
        try await f.sh(["branch", ctx.branch, "main"], in: f.repoB)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        await #expect(throws: (any Error).self) {
            _ = try await restore.materializeWorktree(
                projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
                at: f.restoredWT)
        }
    }

    // MARK: - Archive-time retirement (§7.3 rule 6 / §7.4)

    @Test func retireOfASessionThatNeverSnapshottedIsANoOp() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        let scratch = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")

        // Never produced: nothing to drop, and nothing may throw.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)

        for leaf in HydrangeaAnchorRefLeaf.allCases {
            #expect(try await refValue(
                anchorRef(current: false, sessionID: ctx.sessionID, leaf: leaf),
                in: f.sessionWT, git: f.git) == nil)
        }
        #expect(FileManager.default.fileExists(atPath: scratch) == false)
        // …and the session still captures normally afterwards.
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        #expect(try await refValue(
            anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt),
            in: f.sessionWT, git: f.git) != nil)
    }

    @Test func retireIsIdempotent() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)

        for leaf in HydrangeaAnchorRefLeaf.allCases {
            #expect(try await refValue(
                anchorRef(current: false, sessionID: ctx.sessionID, leaf: leaf),
                in: f.sessionWT, git: f.git) == nil)
        }
    }

    /// The hazard the archive wiring creates, and the reason `snapshotWorktree` probes the
    /// previous anchor commits. Without the probe the `-p prev` / `^prev` references would fail
    /// against a gc'd repo, `HydrangeaService.produce` would swallow the throw as `.clean`, and
    /// an un-archived chat would silently never snapshot again.
    @Test func snapshotAfterRetireRestartsTheChainWhenAnchorObjectsAreGone() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let firstID = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let first = try #require(try await store.manifest(id: firstID, projectUUID: projectUUID))

        // Archive, then let the repo's own gc actually reclaim what the refs were pinning.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        try await f.sh(["reflog", "expire", "--expire=now", "--all"], in: f.repoA)
        try await f.sh(["gc", "--prune=now", "--quiet"], in: f.repoA)
        let goneResult = try await f.git.run(
            ["cat-file", "-e", try #require(first.wtCommitSHA) + "^{commit}"], in: f.sessionWT)
        #expect(goneResult.ok == false)  // precondition: the chain's anchor really is gone

        // Un-archive and capture again: it must succeed, as a restarted chain.
        try f.write("README.md", "changed after the retire\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let secondID) = outcome else {
            Issue.record("expected a snapshot after retire+gc, got \(outcome)")
            return
        }
        let second = try #require(try await store.manifest(id: secondID, projectUUID: projectUUID))
        #expect(second.parentManifest == nil)  // chain restarted, not linked to a doomed commit
        #expect(second.snapshotSeq == first.snapshotSeq + 1)  // …but the sequence continues
        #expect(try await refValue(
            anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt),
            in: f.sessionWT, git: f.git) != nil)  // re-anchored

        // And the restart is self-sufficient: it still restores onto an origin-only receiver.
        try await cloneReceiver(f)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        _ = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(
            try await f.fingerprint(of: f.restoredWT, branch: ctx.branch)
                == f.fingerprint(of: f.sessionWT, branch: ctx.branch))
    }

    /// The common un-archive-soon case: git's default `gc.pruneExpire` is two weeks, so the
    /// objects are usually still there and the chain must simply continue — no gratuitous
    /// full-pack restart just because the refs were dropped.
    @Test func snapshotAfterRetireKeepsTheChainWhenAnchorObjectsSurvive() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let firstID = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        // No gc — the objects are unreferenced but still present.
        try f.write("README.md", "changed after the retire, pre-gc\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let secondID) = outcome else {
            Issue.record("expected a snapshot after retire, got \(outcome)")
            return
        }
        let second = try #require(try await store.manifest(id: secondID, projectUUID: projectUUID))
        #expect(second.parentManifest == firstID)  // chain intact
        #expect(try await refValue(
            anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt),
            in: f.sessionWT, git: f.git) != nil)  // re-anchored
    }

    /// The resurrection race, driven deterministically. A producer pass that was already in
    /// flight when the archive landed must not re-create the refs the retire just dropped, nor
    /// persist a chain link to objects it doomed. The interleaving is forced with a git shim
    /// that parks the capture inside `commit-tree` — after the epoch is read, before the anchor
    /// write — rather than raced on timing.
    /// A git shim that parks the FIRST invocation whose argv contains `token` and lets every
    /// later call — including the retire's own `update-ref -d` — through, so a `dropAnchorRefs`
    /// can land at a chosen point inside a capture and complete while that capture waits.
    private func parkingShim(
        _ f: Fixture, token: String, parked: String, release: String
    ) throws -> String {
        let shim = f.root.appendingPathComponent("git-shim-\(token).sh").path
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "\(token)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)
        return shim
    }

    /// The window the epoch pre-check alone cannot close: the retire lands *inside*
    /// `updateAnchorRefs`, so the anchor write does happen and really does resurrect the refs the
    /// drop removed. Only the compensating delete after the write can undo that.
    @Test func aRetireInsideTheAnchorWriteIsCompensated() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let (_, ctx) = try await populateSession(f)

        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = try parkingShim(f, token: "update-ref", parked: parked, release: release)

        let snapshotter = HydrangeaSnapshotter(
            git: GitRunner(executable: shim), store: store, keyProvider: { [key] _ in key })
        let capture = Task { try await snapshotter.snapshotWorktree(ctx) }

        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Parked mid-anchor-write: the epoch pre-check has already passed. Retire underneath it.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        _ = FileManager.default.createFile(atPath: release, contents: Data())

        #expect(try await capture.value == .abortedSessionRetired)
        for leaf in HydrangeaAnchorRefLeaf.allCases {
            #expect(try await refValue(
                anchorRef(current: false, sessionID: ctx.sessionID, leaf: leaf),
                in: f.sessionWT, git: f.git) == nil)  // written, then compensated away
        }
        let head = await store.heads(projectUUID: projectUUID)[
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: ctx.sessionID)]
        #expect(head == nil)
    }

    /// …and the window after the anchor write: a retire during the long pack/shard stretch must
    /// stop the manifest from being persisted, or the chain gains a link naming commits nothing
    /// pins any more.
    @Test func aRetireDuringPackingLeavesNoChainLink() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let (_, ctx) = try await populateSession(f)

        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = try parkingShim(f, token: "pack-objects", parked: parked, release: release)

        let snapshotter = HydrangeaSnapshotter(
            git: GitRunner(executable: shim), store: store, keyProvider: { [key] _ in key })
        let capture = Task { try await snapshotter.snapshotWorktree(ctx) }

        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // The anchors are already written at this point — the retire deletes them, and the
        // pre-persist re-check has to notice.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        _ = FileManager.default.createFile(atPath: release, contents: Data())

        #expect(try await capture.value == .abortedSessionRetired)
        for leaf in HydrangeaAnchorRefLeaf.allCases {
            #expect(try await refValue(
                anchorRef(current: false, sessionID: ctx.sessionID, leaf: leaf),
                in: f.sessionWT, git: f.git) == nil)
        }
        let head = await store.heads(projectUUID: projectUUID)[
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: ctx.sessionID)]
        #expect(head == nil)
    }

    /// §7.4 hardening: session IDs reach the snapshotter from the app, and under dual maintenance
    /// they are embedded in a `git update-ref` transaction — so an ID carrying a newline used to
    /// be able to append commands of its own. The name guard refuses such an ID outright, and no
    /// ref belonging to anyone else is touched on the way to that refusal.
    @Test func aHostileSessionIDIsRefusedAndTouchesNoForeignRef() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let (baseSHA, benign) = try await populateSession(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true, newScratchIndexNameActivated: true)

        // A bystander ref the injected command below aims at.
        let victim = "refs/nucleic/carbon/victim/wt"
        let tip = try await f.sh(["rev-parse", "refs/heads/\(benign.branch)"], in: f.sessionWT)
        try await f.sh(["update-ref", victim, tip], in: f.sessionWT)

        let hostileID = "evil\ndelete \(victim)"
        let hostile = HydrangeaSnapshotter.SessionContext(
            sessionID: hostileID, worktreePath: f.sessionWT, branch: benign.branch,
            baseSHA: baseSHA, project: projectRef(), ownerDeviceID: "host-A", ownerGeneration: 1)

        await #expect(throws: HydrangeaAnchorRefError.unsafeSessionID) {
            _ = try await snapshotter.snapshotWorktree(hostile)
        }
        // The drop path refuses too — best-effort, so it swallows and simply does nothing.
        await snapshotter.dropAnchorRefs(sessionID: hostileID, repoPath: f.sessionWT)

        #expect(try await refValue(victim, in: f.sessionWT, git: f.git) == tip)
        #expect(try await snapshotter.anchorCommit(
            sessionID: hostileID, leaf: .wt, repoPath: f.sessionWT) == nil)

        // The second attacker: a *case variant* of a real session's ID. Loose refs are files, and
        // on the case-insensitive filesystem macOS ships by default `…/carbon/<uuid>/wt` and
        // `…/carbon/<UUID>/wt` are one path — so a character-only whitelist would let a chosen ID
        // address someone else's anchor. Real IDs are canonical uppercase UUIDs, so the lowercase
        // spelling is refused and the victim's ref is untouched.
        // A literal rather than `UUID()`, so the case variants below are fixed strings and the
        // table cannot accidentally sample an ID whose variant collapses back onto itself.
        let uuidVictimID = "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D"
        let uuidVictim = "refs/nucleic/carbon/\(uuidVictimID)/wt"
        try await f.sh(["update-ref", uuidVictim, tip], in: f.sessionWT)
        let caseVariantID = uuidVictimID.lowercased()
        let caseVariant = HydrangeaSnapshotter.SessionContext(
            sessionID: caseVariantID, worktreePath: f.sessionWT, branch: benign.branch,
            baseSHA: baseSHA, project: projectRef(), ownerDeviceID: "host-A", ownerGeneration: 1)
        await #expect(throws: HydrangeaAnchorRefError.unsafeSessionID) {
            _ = try await snapshotter.snapshotWorktree(caseVariant)
        }
        await snapshotter.dropAnchorRefs(sessionID: caseVariantID, repoPath: f.sessionWT)
        #expect(try await refValue(uuidVictim, in: f.sessionWT, git: f.git) == tip)

        // The whitelist itself, spelled out: everything git treats specially is outside it, and
        // — the two case rules — a UUID-shaped ID must be canonical uppercase while anything else
        // must carry no uppercase at all, so no two accepted IDs share a case-fold.
        for bad in [
            "", "a b", "a\tb", "a\nb", "a\u{01}b", "a~b", "a^b", "a:b", "a?b", "a*b", "a[b",
            "a\\b", "a..b", "a@{b", ".lead", "trail.", "ref.lock", "a/b", "a'b", "a;b", "a$b",
            "A", "Abc", "sess-A", caseVariantID, "a1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D",
        ] {
            #expect(
                HydrangeaSnapshotter.isSafeAnchorRefComponent(bad) == false,
                "expected \(bad.debugDescription) to be refused")
        }
        for good in ["sess-1", "a", "0", "a.b", "a_b", uuidVictimID, UUID().uuidString] {
            #expect(HydrangeaSnapshotter.isSafeAnchorRefComponent(good))
        }
    }

    @Test func aCaptureStraddlingARetireAbortsWithoutResurrectingRefs() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let (_, ctx) = try await populateSession(f)

        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the FIRST commit-tree only; every other git call (including the retire's own
        // `update-ref -d`) passes straight through, so the drop can land while we wait.
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "commit-tree" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: shim)

        let snapshotter = HydrangeaSnapshotter(
            git: GitRunner(executable: shim), store: store, keyProvider: { [key] _ in key })
        let capture = Task { try await snapshotter.snapshotWorktree(ctx) }

        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // The capture is now past its epoch read and has not yet anchored. Retire underneath it.
        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        _ = FileManager.default.createFile(atPath: release, contents: Data())

        #expect(try await capture.value == .abortedSessionRetired)
        for leaf in HydrangeaAnchorRefLeaf.allCases {
            #expect(try await refValue(
                anchorRef(current: false, sessionID: ctx.sessionID, leaf: leaf),
                in: f.sessionWT, git: f.git) == nil)  // not resurrected
        }
        // …and nothing was persisted for the aborted attempt.
        let head = await store.heads(projectUUID: projectUUID)[
            HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: ctx.sessionID)]
        #expect(head == nil)
    }

    /// The retire/re-snapshot cycle under dual maintenance: both spellings go, and a later
    /// capture re-anchors both — the migration switch does not interact with the epoch guard.
    @Test func activatedRetireThenSnapshotReAnchorsBothRefSpellings() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true, newScratchIndexNameActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        for name in ["nucleic-carbon-index", "nucleic-hydrangea-index"] {
            #expect(
                FileManager.default.fileExists(
                    atPath: (gitDir as NSString).appendingPathComponent(name)) == false)
        }

        try f.write("README.md", "activated retire then resume\n", in: f.sessionWT)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected a snapshot after an activated retire")
            return
        }
        for current in [false, true] {
            for leaf in HydrangeaAnchorRefLeaf.allCases {
                #expect(try await refValue(
                    anchorRef(current: current, sessionID: ctx.sessionID, leaf: leaf),
                    in: f.sessionWT, git: f.git) != nil)
            }
        }
    }
}
