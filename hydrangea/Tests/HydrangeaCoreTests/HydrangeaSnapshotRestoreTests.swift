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

    // MARK: - Stage 2a producer checkpoints (§10)

    /// This project's on-disk store directory — `heads.json` and `retention-roots.json` live
    /// here. Tests that need to *plant* a pre-Stage-2a state edit these files directly and then
    /// build a fresh store, because a live one caches both.
    private func projectDir(_ f: Fixture) -> URL {
        f.storeRoot.appendingPathComponent(projectUUID.uuidString)
    }

    private func worktreeKey(_ sessionID: String) -> HydrangeaStreamKey {
        HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
    }

    /// Rewrite `heads.json` through `transform` and remove the retention ledger beside it —
    /// exactly the shape a store written by a build that predates the vocabulary has on disk.
    private func plantHeads(
        _ f: Fixture, _ transform: ([HydrangeaHead]) -> [HydrangeaHead]
    ) throws {
        let url = projectDir(f).appendingPathComponent("heads.json")
        let heads = try JSONDecoder().decode([HydrangeaHead].self, from: Data(contentsOf: url))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(transform(heads)).write(to: url, options: .atomic)
        try? FileManager.default.removeItem(
            at: projectDir(f).appendingPathComponent("retention-roots.json"))
    }

    private func retainedRecord(
        _ ledger: HydrangeaRetentionLedger?, _ key: HydrangeaStreamKey, _ manifestID: String
    ) -> HydrangeaRetainedRootRecord? {
        ledger?[key]?.ledger.first { $0.root.manifestID == manifestID }
    }

    /// A chain whose head says nothing about what it retains is a chain nobody has checkpointed:
    /// what it keeps reachable is *unknown*, and unknown never expires on its own. So the next
    /// tick cuts a checkpoint — deliberately even with a spotless worktree, because a quiet
    /// session otherwise never reaches a path that produces anything and would stay unknown for
    /// as long as it stayed quiet.
    @Test func aLegacyChainIsCheckpointedOnTheNextTickEvenWhenClean() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyStore = makeStore(f)
        let firstID = try await produce(
            f, ctx, baseSHA: baseSHA,
            snapshotter: HydrangeaSnapshotter(
                store: legacyStore, keyProvider: { [key] _ in key }))

        try plantHeads(f) { heads in
            heads.map {
                HydrangeaHead(
                    key: $0.key, manifestID: $0.manifestID, ownerGeneration: $0.ownerGeneration,
                    snapshotSeq: $0.snapshotSeq, keyMissing: $0.keyMissing, retention: nil)
            }
        }
        // Nothing left for a dirty check to find: only the unknown chain can trigger this.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "land everything"], in: f.sessionWT)

        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let secondID) = outcome else {
            Issue.record("expected a forced initial checkpoint, got \(outcome)")
            return
        }
        let second = try #require(try await store.manifest(id: secondID, projectUUID: projectUUID))
        #expect(second.parentManifest == nil)  // self-contained
        #expect(second.snapshotSeq == 2)  // …but the sequence continues

        let wtKey = worktreeKey(ctx.sessionID)
        let head = try #require(await store.heads(projectUUID: projectUUID)[wtKey])
        #expect(head.manifestID == secondID)
        #expect(head.retention?.v == HydrangeaHeadRetention.version)
        // …and it *says so on the wire*. A pin only this member knows about protects only this
        // member: every mirror learns the segment is deliberately severed from the head it syncs,
        // and one that never hears it would eventually reclaim what this one is holding.
        #expect(head.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            head.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID == secondID)

        // The segment this cut loose is pinned, and names the checkpoint that cut it — both
        // halves of what a later restore or GC pass needs to tell "pinned" from "unreachable".
        let record = try #require(
            retainedRecord(await store.retentionLedger(project: projectUUID), wtKey, firstID))
        #expect(record.state == .active)
        #expect(record.root.snapshotSeq == 1)
        #expect(record.root.successorCheckpointManifestID == secondID)

        // One-shot by construction: the head written above speaks the vocabulary, so the next
        // clean tick is as free as it ever was.
        #expect(try await snapshotter.snapshotWorktree(ctx) == .clean)

        // And the claim does not lapse the moment the chain resumes. A chained head re-advertises
        // the ledger's advertised set, so the severed root keeps being gossiped until this
        // producer deliberately drops it — a mirror that syncs only this later head still learns
        // the segment is held.
        try f.write("README.md", "an ordinary edit after the checkpoint\n", in: f.sessionWT)
        guard case .snapshotted(let thirdID) = try await snapshotter.snapshotWorktree(ctx) else {
            Issue.record("expected an ordinary chained snapshot after the checkpoint")
            return
        }
        let third = try #require(try await store.manifest(id: thirdID, projectUUID: projectUUID))
        #expect(third.parentManifest == secondID)
        let chained = try #require(await store.heads(projectUUID: projectUUID)[wtKey])
        #expect(chained.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            chained.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == secondID)
    }

    /// The cadence is counted in manifests and never in wall time, so a session that snapshots
    /// twice a minute and one that snapshots twice a day get their self-contained restore point
    /// at the same segment depth. Measured on what precedes the capture, so the manifest that
    /// *reaches* the depth still chains and the one after it is cut.
    @Test func periodicCheckpointsCutExactlyAtTheSegmentDepth() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        func capture(_ n: Int) async throws -> HydrangeaManifest {
            try f.write("churn.txt", "tick \(n)\n", in: f.sessionWT)
            let outcome = try await snapshotter.snapshotWorktree(ctx)
            guard case .snapshotted(let id) = outcome else {
                Issue.record("expected a snapshot on tick \(n), got \(outcome)")
                throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
            }
            return try #require(try await store.manifest(id: id, projectUUID: projectUUID))
        }

        let depth = HydrangeaSnapshotter.checkpointSegmentDepth
        #expect(depth == 32)  // the owner-approved Stage 2a cadence
        for n in 2..<depth { _ = try await capture(n) }
        // depth-1 links behind it is one short: still a chained manifest.
        let atDepth = try await capture(depth)
        #expect(atDepth.parentManifest != nil)
        #expect(atDepth.snapshotSeq == UInt64(depth))
        // One deeper, and the segment is cut.
        let checkpoint = try await capture(depth + 1)
        #expect(checkpoint.parentManifest == nil)
        #expect(checkpoint.snapshotSeq == UInt64(depth + 1))
        // …and the count restarts from it, rather than firing on every tick from here on.
        #expect(try await capture(depth + 2).parentManifest != nil)
    }

    /// The anchor-loss restart (a chat un-archived after the repo's own gc reclaimed what the
    /// dropped refs pinned) was already parentless; what is new is that it commits through the
    /// retained-root transaction, so the segment it abandons is recorded rather than merely
    /// orphaned.
    @Test func anAnchorLossRestartIsCommittedAsACheckpointWithItsSeveredRoot() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let firstID = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let first = try #require(try await store.manifest(id: firstID, projectUUID: projectUUID))

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        try await f.sh(["reflog", "expire", "--expire=now", "--all"], in: f.repoA)
        try await f.sh(["gc", "--prune=now", "--quiet"], in: f.repoA)
        let goneResult = try await f.git.run(
            ["cat-file", "-e", try #require(first.wtCommitSHA) + "^{commit}"], in: f.sessionWT)
        #expect(goneResult.ok == false)  // precondition: the anchor really is gone

        try f.write("README.md", "changed after the anchors went away\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let secondID) = outcome else {
            Issue.record("expected a restart capture, got \(outcome)")
            return
        }
        let second = try #require(try await store.manifest(id: secondID, projectUUID: projectUUID))
        #expect(second.parentManifest == nil)
        #expect(second.snapshotSeq == first.snapshotSeq + 1)

        let wtKey = worktreeKey(ctx.sessionID)
        #expect(
            await store.heads(projectUUID: projectUUID)[wtKey]?.retention?.v
                == HydrangeaHeadRetention.version)
        let record = try #require(
            retainedRecord(await store.retentionLedger(project: projectUUID), wtKey, firstID))
        #expect(record.state == .active)
        #expect(record.root.successorCheckpointManifestID == secondID)

        // Ordering, asserted where a test can see it: the root is on *disk*, not merely in a
        // cache, by the time the head is visible. The transaction writes `retention-roots.json`
        // before `heads.json` and throws rather than proceeding when it cannot, and the producer
        // propagates that throw — see `anUnreadableRetentionLedgerStopsTheCaptureWithoutAdvancing`
        // for the other half, that a failed transaction moves no head at all.
        let onDisk = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self,
            from: Data(
                contentsOf: projectDir(f).appendingPathComponent("retention-roots.json")))
        #expect(retainedRecord(onDisk, wtKey, firstID)?.state == .active)

        // The other half of the same ordering, and the half that leaves the machine: `heads.json`
        // is what gossip serves, so the assertion has to be *there* — not merely in the ledger a
        // mirror never sees. What this member promises itself and what it tells the mesh are the
        // same sentence.
        let storedHeads = try JSONDecoder().decode(
            [HydrangeaHead].self,
            from: Data(contentsOf: projectDir(f).appendingPathComponent("heads.json")))
        let storedHead = try #require(storedHeads.first { $0.key == wtKey })
        #expect(storedHead.manifestID == secondID)
        #expect(storedHead.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            storedHead.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == secondID)
        #expect(onDisk[wtKey]?.advertisedRoots == [firstID])
    }

    /// Fail closed: a ledger this member cannot read is not an empty one, and a checkpoint whose
    /// retention never reached disk is precisely the state that would let a later pass delete the
    /// root it severed. So the capture stops — no head, no advance — and the service ticks past
    /// it with ordinary backoff.
    @Test func anUnreadableRetentionLedgerStopsTheCaptureWithoutAdvancing() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        let wtKey = worktreeKey(ctx.sessionID)
        let before = try #require(await store.heads(projectUUID: projectUUID)[wtKey])
        // An unrecognised vocabulary version: readable JSON this member must not interpret.
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: projectDir(f).appendingPathComponent("retention-roots.json"), options: .atomic)

        try f.write("README.md", "edited while the ledger is unreadable\n", in: f.sessionWT)
        await #expect(throws: (any Error).self) {
            _ = try await snapshotter.snapshotWorktree(ctx)
        }
        #expect(await store.heads(projectUUID: projectUUID)[wtKey] == before)
    }

    /// A chained advance is not a checkpoint, but it still has to say what it keeps: dropping the
    /// assertion between checkpoints would read as "nothing is pinned here" and license deleting
    /// the roots an earlier checkpoint promised to hold. Roots go out sorted, so two members
    /// retaining the same set gossip the same bytes.
    @Test func aChainedAdvanceCarriesTheAdvertisedRootsForwardSorted() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let (baseSHA, ctx) = try await populateSession(f)
        let firstStore = makeStore(f)
        let firstID = try await produce(
            f, ctx, baseSHA: baseSHA,
            snapshotter: HydrangeaSnapshotter(
                store: firstStore, keyProvider: { [key] _ in key }))

        // Two roots, declared out of order. The vocabulary asserts nothing about whether a root
        // names a manifest this member holds, and adoption preserves what a head declares rather
        // than auditing it, so fabricated ids are the honest fixture here.
        let deeper = HydrangeaRetainedRestoreRoot(
            manifestID: String(repeating: "a", count: 64), ownerGeneration: 1, snapshotSeq: 7,
            successorCheckpointManifestID: firstID)
        let shallower = HydrangeaRetainedRestoreRoot(
            manifestID: String(repeating: "b", count: 64), ownerGeneration: 1, snapshotSeq: 3,
            successorCheckpointManifestID: firstID)
        let wtKey = worktreeKey(ctx.sessionID)
        try plantHeads(f) { heads in
            heads.map { head in
                guard head.key == wtKey else { return head }
                return HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing,
                    retention: HydrangeaHeadRetention(
                        retainedRestoreRoots: [deeper, shallower]))
            }
        }

        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        try f.write("README.md", "an ordinary edit on a known chain\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let secondID) = outcome else {
            Issue.record("expected an ordinary chained snapshot, got \(outcome)")
            return
        }
        let second = try #require(try await store.manifest(id: secondID, projectUUID: projectUUID))
        #expect(second.parentManifest == firstID)  // a known chain is not checkpointed

        let head = try #require(await store.heads(projectUUID: projectUUID)[wtKey])
        #expect(
            head.retention?.retainedRestoreRoots.map(\.manifestID)
                == [shallower.manifestID, deeper.manifestID])
    }

    @Test func aLegacyWriterGapFallsBackToThePreviousHeadsOwnAssertion() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        let misleading = HydrangeaRetainedRestoreRoot(
            manifestID: String(repeating: "c", count: 64), ownerGeneration: 1,
            snapshotSeq: 999, successorCheckpointManifestID: cut.checkpointID)
        try plantLedger(f) { ledger in
            var ledger = ledger
            let key = worktreeKey(cut.ctx.sessionID)
            var page = ledger[key] ?? HydrangeaRetentionStreamLedger(key: key)
            page.legacyWriterGap = true
            page.advertisedRoots = [misleading.manifestID]
            page.record(misleading, as: .active)
            ledger.upsert(page)
            return ledger
        }

        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        try f.write("gap-fallback.txt", "ordinary chained capture\n", in: f.sessionWT)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(cut.ctx) else {
            Issue.record("expected a chained snapshot")
            return
        }

        let head = try #require(
            await store.heads(projectUUID: projectUUID)[worktreeKey(cut.ctx.sessionID)])
        #expect(head.retention?.retainedRestoreRoots.map(\.manifestID) == [cut.rootID])
    }

    /// A checkpoint is self-contained *within its stream*: it keeps `-p branchTip` and the
    /// `^branchTip` negative, so it is the whole worktree and index delta against the tip and no
    /// larger — restorable on a receiver holding only the origin objects, conditional as ever on
    /// the history stream that independently ships the tip.
    @Test func aCheckpointHeadRestoresStageIdenticalOnAFreshClone() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(
            f, ctx, baseSHA: baseSHA,
            snapshotter: HydrangeaSnapshotter(
                store: makeStore(f), keyProvider: { [key] _ in key }))
        try plantHeads(f) { heads in
            heads.map {
                HydrangeaHead(
                    key: $0.key, manifestID: $0.manifestID, ownerGeneration: $0.ownerGeneration,
                    snapshotSeq: $0.snapshotSeq, keyMissing: $0.keyMissing, retention: nil)
            }
        }

        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        try f.write("README.md", "hello hydrangea — checkpointed\n", in: f.sessionWT)
        try f.write("late.txt", "written just before the checkpoint\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let checkpointID) = outcome else {
            Issue.record("expected a checkpoint, got \(outcome)")
            return
        }
        #expect(
            try await store.manifest(id: checkpointID, projectUUID: projectUUID)?.parentManifest
                == nil)

        try await cloneReceiver(f)
        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        _ = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(
            try await f.fingerprint(of: f.restoredWT, branch: ctx.branch)
                == f.fingerprint(of: f.sessionWT, branch: ctx.branch))
    }

    /// Stage 2a checkpoints the worktree stream and nothing else. The other producer streams are
    /// never severed and have no roots to pin, so their heads stay retention-`nil` — the maximal
    /// reading, "unknown", which licenses no deletion — rather than claiming an empty set nobody
    /// asked them for.
    @Test func onlyTheWorktreeStreamAdvertisesRetention() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let native = f.root.appendingPathComponent("native.jsonl")
        try Data("line-1\n".utf8).write(to: native)
        _ = try await snapshotter.snapshotNativeTranscript(
            context: ctx, fileURL: native, backendSessionID: "backend-1")

        let heads = await store.heads(projectUUID: projectUUID)
        #expect(
            heads[worktreeKey(ctx.sessionID)]?.retention?.v == HydrangeaHeadRetention.version)
        for stream in [HydrangeaStreamKind.history, .nativeTranscript] {
            let key = HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: ctx.sessionID)
            #expect(heads[key] != nil)
            #expect(heads[key]?.retention == nil)
        }
    }

    /// The native transcript's own restart — a shrunken file, rebased to offset 0 — is a
    /// different mechanism that happens to share a shape, and checkpointing must not have
    /// reached it: still parentless, still retention-`nil`, still round-trips.
    @Test func aNativeTranscriptRebaseIsUntouchedByCheckpointing() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        let native = f.root.appendingPathComponent("native.jsonl")
        let restoredFile = f.root.appendingPathComponent("native-restored.jsonl")
        try Data("line-1\nline-2\n".utf8).write(to: native)
        let abandonedID = try #require(
            try await snapshotter.snapshotNativeTranscript(
                context: ctx, fileURL: native, backendSessionID: "backend-1"))
        // Shorter than what was already shipped — the CLI compacted the file.
        try Data("compacted\n".utf8).write(to: native)
        let rebaseID = try #require(
            try await snapshotter.snapshotNativeTranscript(
                context: ctx, fileURL: native, backendSessionID: "backend-1"))

        let rebase = try #require(try await store.manifest(id: rebaseID, projectUUID: projectUUID))
        #expect(rebase.parentManifest == nil)
        #expect(rebase.segmentOffset == 0)
        #expect(rebase.snapshotSeq == 2)
        let transcriptKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .nativeTranscript, sessionID: ctx.sessionID)
        let head = try #require(await store.heads(projectUUID: projectUUID)[transcriptKey])
        #expect(head.manifestID == rebaseID)
        #expect(head.retention == nil)
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(ledger[transcriptKey] == nil)

        // Adoption is worktree-only in Stage 2a. The transcript's parentless shrink rebase
        // deliberately abandons its old segment, which must remain a Stage-1 GC candidate.
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .reportOnly,
            now: Date().addingTimeInterval(3600))
        #expect(report.outcome == .reportOnly)
        #expect(report.manifestFilesEligible == 1)
        #expect(await store.manifestBlob(id: abandonedID, projectUUID: projectUUID) != nil)

        let restore = HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
        #expect(
            try await restore.restoreNativeTranscript(
                projectUUID: projectUUID, sessionID: ctx.sessionID, to: restoredFile)
                == "backend-1")
        #expect(try Data(contentsOf: restoredFile) == Data("compacted\n".utf8))
    }

    // MARK: - Stage 2a restore points (§10)

    private func makeRestore(_ store: HydrangeaShardStore) -> HydrangeaRestore {
        HydrangeaRestore(store: store, keyProvider: { [key] _ in key })
    }

    /// A second receiver holding ONLY origin's objects, at a path of the caller's choosing.
    /// Restoring two different points of one session needs two repos: a branch name cannot be
    /// checked out into two worktrees of the same clone.
    private func receiverClone(_ f: Fixture, at path: String) async throws {
        try await f.sh(
            ["clone", "--quiet", "--single-branch", "--branch", "main", f.repoA, path],
            in: f.root.path)
        try await f.sh(["config", "user.name", "Receiver"], in: path)
        try await f.sh(["config", "user.email", "receiver@test.local"], in: path)
        try await f.sh(["config", "commit.gpgsign", "false"], in: path)
    }

    /// Rewrite `retention-roots.json` through `transform`, leaving `heads.json` exactly as it is
    /// — the point is to vary what the *ledger* says about roots the head has already stopped
    /// advertising, which is where every state other than `.active` lives. A reconcile re-declares
    /// what the head still advertises and leaves the rest of the page alone.
    private func plantLedger(
        _ f: Fixture, _ transform: (HydrangeaRetentionLedger) -> HydrangeaRetentionLedger
    ) throws {
        let url = projectDir(f).appendingPathComponent("retention-roots.json")
        let ledger = try JSONDecoder().decode(
            HydrangeaRetentionLedger.self, from: Data(contentsOf: url))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(transform(ledger)).write(to: url, options: .atomic)
    }

    /// Pin one root in the ledger, with (`held`) or without a manifest behind it. Discovery
    /// probes reachability and deliberately not the whole closure — the closure audit belongs to
    /// `materializeWorktree`, which fails typed rather than half-restoring — so a shardless stub
    /// is the honest minimum for testing what the ledger alone decides.
    @discardableResult
    private func plantRoot(
        _ f: Fixture, _ store: HydrangeaShardStore, sessionID: String, seq: UInt64,
        gen: UInt64 = 1, state: HydrangeaRetainedRootState, successor: String, held: Bool = true
    ) async throws -> String {
        var pinned = String(format: "%064llx", seq)
        if held {
            let manifest = HydrangeaManifest(
                project: projectRef(), stream: .worktreeSnapshot, sessionID: sessionID,
                ownerDeviceID: "host-A", ownerGeneration: gen, snapshotSeq: seq,
                payloadKind: .gitPack, shards: [], createdAtMs: seq)
            let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
            try await store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            pinned = sealed.id
        }
        let manifestID = pinned
        try plantLedger(f) { ledger in
            var ledger = ledger
            let streamKey = worktreeKey(sessionID)
            var page = ledger[streamKey] ?? HydrangeaRetentionStreamLedger(key: streamKey)
            page.ledger.append(
                HydrangeaRetainedRootRecord(
                    root: HydrangeaRetainedRestoreRoot(
                        manifestID: manifestID, ownerGeneration: gen, snapshotSeq: seq,
                        successorCheckpointManifestID: successor),
                    state: state))
            ledger.upsert(page)
            return ledger
        }
        return manifestID
    }

    /// Produce a session, then sever it. The anchor-loss restart is the deterministic way to cut
    /// a checkpoint in a single tick — the periodic cut needs `checkpointSegmentDepth` of them —
    /// and it commits through exactly the same retained-root transaction.
    private func checkpointedSession(
        _ f: Fixture, _ store: HydrangeaShardStore
    ) async throws -> (
        ctx: HydrangeaSnapshotter.SessionContext, rootID: String, checkpointID: String,
        rootPrint: String
    ) {
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let rootID = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let rootPrint = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        try await f.sh(["reflog", "expire", "--expire=now", "--all"], in: f.repoA)
        try await f.sh(["gc", "--prune=now", "--quiet"], in: f.repoA)
        try f.write("README.md", "changed after the anchors went away\n", in: f.sessionWT)
        // An untracked file too: porcelain=v2 reports an unstaged edit by its HEAD and index
        // hashes and never by the working-tree content, so a README rewrite alone leaves the two
        // points' fingerprints identical and the round-trip below would prove nothing.
        try f.write("after-the-cut.txt", "written after the anchors went away\n", in: f.sessionWT)
        let outcome = try await snapshotter.snapshotWorktree(ctx)
        guard case .snapshotted(let checkpointID) = outcome else {
            Issue.record("expected a checkpoint capture, got \(outcome)")
            throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
        }
        return (ctx, rootID, checkpointID, rootPrint)
    }

    /// The list a restore browser draws: the live head first, then every segment a checkpoint
    /// severed and the ledger still pins, newest first. A retained point is a *locator* — it
    /// carries no retention of its own, because being restorable asserts nothing about what
    /// anyone keeps — and it names the checkpoint that cut it loose.
    @Test func restorePointsListTheCurrentHeadAndEveryPinnedSegmentNewestFirst() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let cut = try await checkpointedSession(f, store)

        let points = try await makeRestore(store).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        #expect(points.count == 2)
        #expect(points[0].isCurrent)
        #expect(points[0].head.manifestID == cut.checkpointID)
        #expect(points[0].checkpointManifestID == cut.checkpointID)
        #expect(points[1].isCurrent == false)
        #expect(points[1].head.manifestID == cut.rootID)
        #expect(points[1].checkpointManifestID == cut.checkpointID)
        #expect(points[1].head.key == worktreeKey(cut.ctx.sessionID))
        #expect(points[1].head.retention == nil)
        #expect(points[0].head.snapshotSeq > points[1].head.snapshotSeq)
    }

    @Test func restorePointDiscoveryLeavesHeadsAndLedgerByteIdentical() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        let headsURL = projectDir(f).appendingPathComponent("heads.json")
        let ledgerURL = projectDir(f).appendingPathComponent("retention-roots.json")

        // Plant the old-writer round-trip shape that reconciliation would repair by writing.
        let heads = try JSONDecoder().decode(
            [HydrangeaHead].self, from: Data(contentsOf: headsURL)).map { head in
                guard head.key == worktreeKey(cut.ctx.sessionID) else { return head }
                return HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing, retention: nil)
            }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(heads).write(to: headsURL, options: .atomic)
        let headsBefore = try Data(contentsOf: headsURL)
        let ledgerBefore = try Data(contentsOf: ledgerURL)

        let points = try await makeRestore(makeStore(f)).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        #expect(points.map(\.head.manifestID) == [cut.checkpointID, cut.rootID])
        #expect(try Data(contentsOf: headsURL) == headsBefore)
        #expect(try Data(contentsOf: ledgerURL) == ledgerBefore)
    }

    /// K bounds the *routine* points — this generation's periodic checkpoints, of which a long
    /// session accumulates many and the newest are the ones anyone reaches for. It deliberately
    /// does not bound an archived root (an earlier owner generation: the device that died) or a
    /// permanent one (`legacyPreserved`: adopted from a build that could not say what it kept).
    /// Those are rare and irreplaceable, and eliding them would quietly answer "gone".
    @Test func restorePointsAreBoundedAtTheActiveGenerationLimitButKeepArchivedAndPermanentRoots()
        async throws
    {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        let planting = makeStore(f)
        for seq in UInt64(100)...UInt64(111) {
            try await plantRoot(
                f, planting, sessionID: cut.ctx.sessionID, seq: seq, state: .active,
                successor: cut.checkpointID)
        }
        let archived = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 50, gen: 0, state: .active,
            successor: cut.checkpointID)
        let permanent = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 200, state: .legacyPreserved,
            successor: cut.checkpointID)

        #expect(HydrangeaRestore.defaultRestorePointLimit == 8)
        let points = try await makeRestore(makeStore(f)).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        // K = 8 active-generation manifests total: 1 current + 7 roots, then both unbounded.
        #expect(points.count == 10)
        #expect(points[0].head.manifestID == cut.checkpointID)
        #expect(
            points[1...7].map { $0.head.snapshotSeq } == [111, 110, 109, 108, 107, 106, 105])
        #expect(points[8].head.manifestID == permanent)
        #expect(points[9].head.manifestID == archived)
        #expect(points[9].head.ownerGeneration == 0)

        // The bound is the caller's to tighten, and tightening it still cannot elide those two.
        let tight = try await makeRestore(makeStore(f)).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID, limit: 2)
        #expect(tight.count == 4)
        #expect(tight.map { $0.head.manifestID }.contains(permanent))
        #expect(tight.map { $0.head.manifestID }.contains(archived))
    }

    /// The full-mode K unit is manifests, not only ledger roots. Once a live segment itself holds
    /// K snapshots, retirement may drop every boundary root, but discovery must still expose all K
    /// live manifests and the explicit older-target path must restore any one of them.
    @Test func restorePointsEnumerateKLiveSegmentManifestsAfterBoundaryRetirement() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let cut = try await checkpointedSession(f, store)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        var liveIDs = [cut.checkpointID]
        var fingerprints: [String: String] = [
            cut.checkpointID: try await f.fingerprint(of: f.sessionWT, branch: cut.ctx.branch)
        ]
        for depth in 2...HydrangeaRetention.defaultSnapshotManifestsPerChain {
            try f.write(
                "live-\(depth).txt", "live checkpoint segment depth \(depth)\n",
                in: f.sessionWT)
            guard case .snapshotted(let id) = try await snapshotter.snapshotWorktree(cut.ctx) else {
                Issue.record("expected live-segment snapshot at depth \(depth)")
                return
            }
            liveIDs.append(id)
            fingerprints[id] = try await f.fingerprint(
                of: f.sessionWT, branch: cut.ctx.branch)
        }

        let restore = makeRestore(store)
        let before = try await restore.restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        #expect(before.count == HydrangeaRetention.defaultSnapshotManifestsPerChain)
        #expect(before.map(\.head.manifestID) == liveIDs.reversed())

        let now = Date().addingTimeInterval(3600)
        let devices = ["fleet-mac"]
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0),
            mode: .full, now: now,
            fullModePolicy: HydrangeaGCFullModePolicy(
                fleetSnapshotAt: now,
                rosterDigest: HydrangeaGCFullModePolicy.rosterDigest(for: devices),
                applicableDeviceIDs: devices,
                localDeviceID: "host-A",
                projectLifecycle: .active,
                sessionLifecycles: [.init(sessionID: cut.ctx.sessionID, lifecycle: .active)],
                snapshotManifestsPerChain:
                    HydrangeaRetention.defaultSnapshotManifestsPerChain))
        #expect(report.outcome == .completed)
        #expect(report.fullMode?.kProtectedManifests
            == HydrangeaRetention.defaultSnapshotManifestsPerChain)
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        #expect(try #require(ledger[worktreeKey(cut.ctx.sessionID)]).ledger
            .allSatisfy { $0.state == .retired })

        let after = try await restore.restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        #expect(after.count == HydrangeaRetention.defaultSnapshotManifestsPerChain)
        #expect(after.map(\.head.manifestID) == liveIDs.reversed())
        #expect(after.filter(\.isCurrent).count == 1)
        #expect(after.allSatisfy { $0.checkpointManifestID == cut.checkpointID })

        let olderID = liveIDs[3]
        try await cloneReceiver(f)
        _ = try await restore.materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID,
            sessionID: cut.ctx.sessionID, at: f.restoredWT, manifestID: olderID)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: cut.ctx.branch)
            == fingerprints[olderID])
    }

    /// `.retired` is the one state that licenses deletion, so a retired root is a closure this
    /// member has stopped promising and must not be offered as somewhere to go back to.
    /// `.retirementEligible` has *not* been retired — the handshake is a later stage's — and is
    /// still offered. A root pinned in the ledger whose manifest this member does not hold is not
    /// a restore point here either: offering it would only move the failure to after the user
    /// picked it.
    @Test func aRetiredRootIsNotARestorePointAndNeitherIsOneWeDoNotHold() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        let planting = makeStore(f)
        let retired = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 300, state: .retired,
            successor: cut.checkpointID)
        let eligible = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 301, state: .retirementEligible,
            successor: cut.checkpointID)
        let unheld = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 302, state: .active,
            successor: cut.checkpointID, held: false)

        let ids = try await makeRestore(makeStore(f)).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID
        ).map { $0.head.manifestID }
        #expect(ids.contains(eligible))
        #expect(ids.contains(cut.rootID))
        #expect(!ids.contains(retired))
        #expect(!ids.contains(unheld))
    }

    /// Fail closed. A ledger this member cannot read is not an empty one, and answering "here is
    /// what you can still get back" with a *shorter* list than the truth is indistinguishable
    /// from lost history — it invites giving up on a session that is in fact intact.
    @Test func anUnreadableRetentionLedgerFailsDiscoveryClosed() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: projectDir(f).appendingPathComponent("retention-roots.json"), options: .atomic)

        let restore = makeRestore(makeStore(f))
        await #expect(throws: (any Error).self) {
            _ = try await restore.restorePoints(
                projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        }
    }

    /// A store that has never checkpointed has no ledger, and discovery adopts nothing to give
    /// itself one: it offers exactly the current head — exactly what a build predating the
    /// vocabulary could restore.
    @Test func aLedgerlessStoreOffersExactlyTheCurrentHead() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        try plantHeads(f) { $0 }  // strips nothing, but removes the ledger beside heads.json

        let store = makeStore(f)
        let points = try await makeRestore(store).restorePoints(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID)
        #expect(points.count == 1)
        #expect(points[0].isCurrent)
        #expect(points[0].head.manifestID == cut.checkpointID)
        #expect(await store.retentionLedger(project: projectUUID) == nil)
    }

    // MARK: - Restoring a retained root

    /// The headline: a segment a checkpoint severed restores its own worktree bytes, stage for
    /// stage, on a receiver holding only origin's objects — which is only possible because every
    /// history closure goes in ahead of it. A checkpoint is parentless but still *thin against
    /// the branch tip*, so a restore that applied only the selected segment would leave
    /// `index-pack --fix-thin` without its bases.
    @Test func aRetainedRootRestoresItsOwnWorktreeBytesWithEveryHistoryClosureApplied()
        async throws
    {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let cut = try await checkpointedSession(f, store)
        let headPrint = try await f.fingerprint(of: f.sessionWT, branch: cut.ctx.branch)
        #expect(headPrint != cut.rootPrint)  // precondition: the two points really differ

        // The current head, on one fresh clone.
        try await cloneReceiver(f)
        let atHead = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
            at: f.restoredWT)
        #expect(atHead.branch == cut.ctx.branch)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: cut.ctx.branch) == headPrint)

        // The retained root, on another.
        let repoC = f.root.appendingPathComponent("repoC").path
        let wtC = f.root.appendingPathComponent("wt-root").path
        try await receiverClone(f, at: repoC)
        let atRoot = try await makeRestore(store).materializeWorktree(
            projectRepoPath: repoC, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
            at: wtC, manifestID: cut.rootID)
        #expect(atRoot.branch == cut.ctx.branch)
        #expect(try await f.fingerprint(of: wtC, branch: cut.ctx.branch) == cut.rootPrint)
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: wtC).appendingPathComponent("README.md"))
                == Data("hello hydrangea — modified, unstaged\n".utf8))
        // What the checkpoint captured is *not* here: this really is the older segment, not the
        // current head wearing an older manifest id.
        #expect(
            !FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: wtC).appendingPathComponent("after-the-cut.txt")
                    .path))
        #expect(
            FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: f.restoredWT)
                    .appendingPathComponent("after-the-cut.txt").path))
    }

    @Test func aBrokenRetainedHistoryClosureDoesNotBlockAnUnrelatedTarget() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let cut = try await checkpointedSession(f, store)
        let missingShardID = String(repeating: "b", count: 64)
        let broken = HydrangeaManifest(
            project: projectRef(), stream: .history, sessionID: cut.ctx.sessionID,
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: 999,
            payloadKind: .gitPack,
            shards: [.init(id: missingShardID, byteCount: 1)], createdAtMs: 999)
        let sealed = try broken.sealed(with: HydrangeaCrypto(projectKey: key))
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try plantLedger(f) { ledger in
            var ledger = ledger
            let historyKey = HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: cut.ctx.sessionID)
            var page = ledger[historyKey] ?? HydrangeaRetentionStreamLedger(key: historyKey)
            page.record(
                HydrangeaRetainedRestoreRoot(
                    manifestID: sealed.id, ownerGeneration: 1, snapshotSeq: 999,
                    successorCheckpointManifestID: cut.checkpointID),
                as: .legacyPreserved)
            ledger.upsert(page)
            return ledger
        }

        try await cloneReceiver(f)
        _ = try await makeRestore(makeStore(f)).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
            at: f.restoredWT, manifestID: cut.rootID)
        #expect(
            try await f.fingerprint(of: f.restoredWT, branch: cut.ctx.branch) == cut.rootPrint)
    }

    /// A target whose closure this store cannot complete fails *typed*, and fails before the
    /// first pack lands — never a worktree built from part of a snapshot, which is the one
    /// outcome a restore may not produce.
    @Test func aRestoreTargetWithAnIncompleteClosureFailsTypedAndLeavesNoWorktree() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = makeStore(f)
        let cut = try await checkpointedSession(f, store)
        let root = try #require(try await store.manifest(id: cut.rootID, projectUUID: projectUUID))
        let shardID = try #require(root.shards.first?.id)

        // The root's payload goes missing — a partial mirror, a half-finished backfill.
        try FileManager.default.removeItem(
            at: projectDir(f).appendingPathComponent("objects")
                .appendingPathComponent(String(shardID.prefix(2)))
                .appendingPathComponent(shardID))

        try await cloneReceiver(f)
        let restore = makeRestore(makeStore(f))
        await #expect(throws: HydrangeaRestoreError.missingShard(shardID)) {
            _ = try await restore.materializeWorktree(
                projectRepoPath: f.repoB, projectUUID: projectUUID,
                sessionID: cut.ctx.sessionID, at: f.restoredWT, manifestID: cut.rootID)
        }
        #expect(!FileManager.default.fileExists(atPath: f.restoredWT))
    }

    /// An explicitly older target reads the ledger, so an unreadable one fails it closed for the
    /// same reason discovery fails: a root we cannot enumerate is one we cannot promise a base
    /// for. The current head is untouched by any of it — restoring what this member is holding
    /// right now never consults retention, and a damaged ledger must not take it away.
    @Test func anOlderRestoreFailsClosedWhenTheLedgerIsUnreadableAndTheHeadStillRestores()
        async throws
    {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cut = try await checkpointedSession(f, makeStore(f))
        let headPrint = try await f.fingerprint(of: f.sessionWT, branch: cut.ctx.branch)
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: projectDir(f).appendingPathComponent("retention-roots.json"), options: .atomic)

        let repoC = f.root.appendingPathComponent("repoC").path
        try await receiverClone(f, at: repoC)
        let restore = makeRestore(makeStore(f))
        await #expect(throws: (any Error).self) {
            _ = try await restore.materializeWorktree(
                projectRepoPath: repoC, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
                at: f.root.appendingPathComponent("wt-root").path, manifestID: cut.rootID)
        }

        try await cloneReceiver(f)
        _ = try await makeRestore(makeStore(f)).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: cut.ctx.branch) == headPrint)
    }

    // MARK: - Remote back-fill before materialization

    private func backfillCoordinator(
        receiver: HydrangeaShardStore, holder: HydrangeaShardStore
    ) -> HydrangeaSyncCoordinator {
        HydrangeaSyncCoordinator(
            store: receiver, keyProvider: { [key] _ in key },
            transport: .init(
                fetchHeads: { _, project in
                    Array(await holder.heads(projectUUID: project ?? self.projectUUID).values)
                },
                fetchManifests: { _, project, ids in
                    var result: [String: Data] = [:]
                    for id in ids {
                        if let blob = await holder.manifestBlob(id: id, projectUUID: project) {
                            result[id] = blob
                        }
                    }
                    return result
                },
                fetchShards: { _, project, ids in
                    var result: [String: Data] = [:]
                    for id in ids {
                        if let blob = await holder.shard(id: id, projectUUID: project) {
                            result[id] = blob
                        }
                    }
                    return result
                }))
    }

    @Test func remoteBackfillThenMaterializeRestoresTipAndDirtyIndexSplit() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let holder = makeStore(f)
        let receiver = HydrangeaShardStore(
            root: f.root.appendingPathComponent("receiver-hydrangea"),
            keyProvider: { [key] _ in key })
        let snapshotter = HydrangeaSnapshotter(
            store: holder, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        let manifestID = try await produce(
            f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        try await cloneReceiver(f)

        let preparation = try await backfillCoordinator(
            receiver: receiver, holder: holder
        ).prepareRestore(
            projectUUID: projectUUID, sessionID: ctx.sessionID, manifestID: nil,
            candidates: ["holder"], progress: { _ in })
        #expect(preparation == .ready(manifestID: manifestID))
        let restored = try await HydrangeaRestore(
            store: receiver, keyProvider: { [key] _ in key }
        ).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT, manifestID: manifestID)

        #expect(restored.branch == ctx.branch)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
    }

    @Test func retainedOlderPointBackfillsFromHolderThenMaterializes() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let holder = makeStore(f)
        let cut = try await checkpointedSession(f, holder)
        let receiver = HydrangeaShardStore(
            root: f.root.appendingPathComponent("receiver-retained-hydrangea"),
            keyProvider: { [key] _ in key })
        try await cloneReceiver(f)

        let preparation = try await backfillCoordinator(
            receiver: receiver, holder: holder
        ).prepareRestore(
            projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
            manifestID: cut.rootID, candidates: ["holder"], progress: { _ in })
        #expect(preparation == .ready(manifestID: cut.rootID))
        _ = try await HydrangeaRestore(
            store: receiver, keyProvider: { [key] _ in key }
        ).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID,
            sessionID: cut.ctx.sessionID, at: f.restoredWT, manifestID: cut.rootID)

        #expect(
            try await f.fingerprint(of: f.restoredWT, branch: cut.ctx.branch) == cut.rootPrint)
    }
}
