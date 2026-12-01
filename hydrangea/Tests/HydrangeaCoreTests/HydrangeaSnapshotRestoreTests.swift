import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §15 phase 2 acceptance: a killed worktree restores byte- and
/// stage-identical (porcelain=v2 equality) from local shards, thin packs complete on a
/// receiver holding only the origin objects, and the producer provably never mutates
/// user-visible git state.
@Suite("Hydrangea snapshot + restore", .serialized, .localGitTransport)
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
        try await f.sh(["commit", "--allow-empty", "-m", "init"], in: f.repoA)
        return f
    }

    private func makeStore(_ f: Fixture) async -> HydrangeaShardStore {
        let store = HydrangeaShardStore(root: f.storeRoot, keyProvider: { [key] _ in key })
        // 1038 Q: record no unchanged mark here, so the second pass of a multi-pass test is never skipped.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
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
        try await f.sh(["commit", "--allow-empty", "-m", "session work"], in: f.sessionWT)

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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        try await f.sh(["commit", "--allow-empty", "-m", "land everything"], in: f.sessionWT)
        #expect(try await snapshotter.snapshotWorktree(ctx) == .clean)
    }

    @Test func scratchIndexPersistsAcrossTicksAndIsDroppedOnArchive() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        // Pins the persistent-index mechanics under the legacy name (switch explicitly off).
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            newScratchIndexNameActivated: false)
        let (baseSHA, ctx) = try await populateSession(f)

        // The persistent scratch index (and any stale lock) is the package's own file for the
        // worktree's git dir (H3, review MF1), never one under it — invisible to porcelain. One
        // file per session, reused across ticks so `add -A` only re-hashes what changed since
        // the last tick.
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        let scratch = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot"))

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        #expect(FileManager.default.fileExists(atPath: scratch))
        #expect(try FileManager.default.contentsOfDirectory(atPath: gitDir).filter { $0.hasPrefix("nucleic-") }.isEmpty)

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

    /// The three local spellings default on since the fleet gate passed (runbook §5.3,
    /// 2026-10-10). This pins the compiled default rather than the launch-time statics, which
    /// read the environment and defaults; the resolver itself is covered by
    /// `HydrangeaCutoverSwitchTests`.
    @Test func localABISwitchesStartUp() {
        #expect(HydrangeaCutoverSwitch.keychainDualWrite.defaultEnabled == true)
        #expect(HydrangeaCutoverSwitch.refDualWrite.defaultEnabled == true)
        #expect(HydrangeaCutoverSwitch.scratchIndexName.defaultEnabled == true)
    }

    @Test func dormantSnapshotUsesOnlyFrozenRefsAndScratchName() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        // The dark state is the kill-switched one now that the defaults are on: set it explicitly.
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: false, newScratchIndexNameActivated: false)
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let legacyIDX = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .idx)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        let currentIDX = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .idx)
        try await f.sh(["update-ref", currentWT, baseSHA], in: f.sessionWT)

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        // H3 (review MF1): whatever the name switch says, the scratch index is the package's
        // file; nothing is ever written under the git directory by a scratch name.
        let packageScratch = try #require(
            HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot"))

        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) != nil)
        #expect(try await refValue(legacyIDX, in: f.sessionWT, git: f.git) != nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == baseSHA)
        #expect(try await refValue(currentIDX, in: f.sessionWT, git: f.git) == nil)
        #expect(FileManager.default.fileExists(atPath: packageScratch))
        #expect(try FileManager.default.contentsOfDirectory(atPath: gitDir).filter { $0.hasPrefix("nucleic-") }.isEmpty)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(legacyIDX, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == baseSHA)
    }

    @Test func activatedSnapshotMaintainsBothRefSpellingsOnEveryUpdate() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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

        // "Down" is the kill-switched state; the defaults are on now, so say so explicitly.
        let dormant = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: false, newScratchIndexNameActivated: false)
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
        let store = await makeStore(f)
        let active = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let legacyWT = anchorRef(current: false, sessionID: ctx.sessionID, leaf: .wt)
        let currentWT = anchorRef(current: true, sessionID: ctx.sessionID, leaf: .wt)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: active)
        let activatedCommit = try #require(
            try await refValue(currentWT, in: f.sessionWT, git: f.git))

        // "Down" is the kill-switched state; the defaults are on now, so say so explicitly.
        let dormant = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: false, newScratchIndexNameActivated: false)
        await dormant.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)

        #expect(try await refValue(legacyWT, in: f.sessionWT, git: f.git) == nil)
        #expect(try await refValue(currentWT, in: f.sessionWT, git: f.git) == activatedCommit)
        #expect(try await active.anchorCommit(
            sessionID: ctx.sessionID, leaf: .wt, repoPath: f.sessionWT) == nil)
    }

    @Test func refRollbackResidueIsIgnoredDownAndReconvergesOnNextActivatedTouch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        // "Down" is the kill-switched state; the defaults are on now, so say so explicitly.
        let dormant = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: false, newScratchIndexNameActivated: false)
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
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            newScratchIndexNameActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        // H3 (review MF1): an earlier version's scratch files in the git directory are never
        // read, written or removed again; the scratch index is the package's file.
        let legacy = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")
        _ = FileManager.default.createFile(atPath: legacy, contents: Data("old".utf8))
        _ = FileManager.default.createFile(atPath: legacy + ".lock", contents: Data())
        func scratchNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: gitDir).filter { $0.hasPrefix("nucleic-") }.sorted()
        }
        let namesBefore = try scratchNames()
        let current = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot"))

        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        #expect(try scratchNames() == namesBefore)
        #expect(FileManager.default.contents(atPath: legacy) == Data("old".utf8))
        #expect(FileManager.default.fileExists(atPath: current))
        _ = FileManager.default.createFile(atPath: current + ".lock", contents: Data())

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        for path in [current, current + ".lock"] {
            #expect(FileManager.default.fileExists(atPath: path) == false)
        }
        #expect(try scratchNames() == namesBefore)
    }

    @Test func refAndScratchActivationsAreIndependent() async throws {
        let refsFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: refsFixture.root) }
        let refsStore = await makeStore(refsFixture)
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
        // H3 (review MF1): the scratch index is the package's file under either name switch;
        // nothing is written under the git directory by a scratch name.
        #expect(FileManager.default.fileExists(
            atPath: try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: refsGitDir, purpose: "snapshot"))))
        #expect(try FileManager.default.contentsOfDirectory(atPath: refsGitDir)
            .filter { $0.hasPrefix("nucleic-") }.isEmpty)

        let scratchFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: scratchFixture.root) }
        let scratchStore = await makeStore(scratchFixture)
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
            atPath: try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: scratchGitDir, purpose: "snapshot"))))
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratchGitDir)
            .filter { $0.hasPrefix("nucleic-") }.isEmpty)
    }

    @Test func hiddenAnchorRefsSurviveGC() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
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
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        // Land the dirty state so a conflicting merge is possible, then manufacture a
        // conflict: main and the session branch both rewrite README.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "--allow-empty", "-m", "land"], in: f.sessionWT)
        try f.write("README.md", "main's divergent take\n", in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-am", "diverge main"], in: f.repoA)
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
        let store = await makeStore(f)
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

    @Test func untrackedBuildOutputIsLeftUnstagedButTrackedFilesNeverAre() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let fm = FileManager.default
        func put(_ path: String, _ contents: String = "x\n") throws {
            let url = URL(fileURLWithPath: f.repoA).appendingPathComponent(path)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        // Tracked under a generated-output name: still staged when it changes.
        try put("node_modules/vendored.js", "v1\n")
        try put("App/App.csproj", "<Project/>\n")
        try await f.sh(["add", "-A"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "tracked"], in: f.repoA)
        try put("node_modules/vendored.js", "v2\n")

        try put("Sources/new.swift")                      // new source: staged
        try put("bin/tool.sh")                            // `bin` with no project beside it
        try put(".build/debug/app")                       // tool-owned name
        try put(".linux-verify/spm/CACHEDIR.TAG")         // tagged scratch, nested
        try put(".linux-verify/spm/out/big.o")
        try put(".linux-verify/notes.txt")                // its untagged sibling: staged
        try put("App/bin/App.dll")                        // .NET output beside App.csproj
        try put("App/obj/project.assets.json")
        try put("web/node_modules/dep/index.js")          // generated, one level down

        // H3 (review MF2): staging takes an index outside the repository, never the repository's own.
        let index = f.root.appendingPathComponent("staging.index").path
        try fm.copyItem(atPath: f.repoA + "/.git/index", toPath: index)
        let skipped = try await GeneratedOutputGuard.stageAll(
            in: f.repoA, git: f.git, env: ["GIT_INDEX_FILE": index])
        #expect(Set(skipped) == [
            ".build", ".linux-verify/spm", "App/bin", "App/obj", "web/node_modules",
        ])
        let staged = try await f.git.checked(
            ["diff", "--cached", "--name-only"], in: f.repoA, env: ["GIT_INDEX_FILE": index])
        #expect(Set(staged.split(separator: "\n").map(String.init)) == [
            "node_modules/vendored.js", "Sources/new.swift", "bin/tool.sh",
            ".linux-verify/notes.txt",
        ])
    }

    /// An untracked vendored package whose own `.gitignore` already covers its build output: the
    /// filesystem walk finds `.build` beneath it, but naming an ignored path in `add`'s pathspec —
    /// even as an exclude — makes git refuse the whole add. Every root-checkout capture of a repo
    /// shaped like this failed, so dispatch fell back to a git clone.
    @Test func buildOutputANestedGitignoreAlreadyCoversDoesNotFailTheStage() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let fm = FileManager.default
        func put(_ path: String, _ contents: String = "x\n") throws {
            let url = URL(fileURLWithPath: f.repoA).appendingPathComponent(path)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        try put("third_party/Kit/.gitignore", ".build/\n")
        try put("third_party/Kit/.build/debug/kit.o")
        try put("third_party/Kit/Package.swift")
        try put("third_party/Kit/node_modules/dep/index.js")  // not ignored: still skipped

        // H3 (review MF2): staging takes an index outside the repository, never the repository's own.
        let index = f.root.appendingPathComponent("staging.index").path
        try fm.copyItem(atPath: f.repoA + "/.git/index", toPath: index)
        let skipped = try await GeneratedOutputGuard.stageAll(
            in: f.repoA, git: f.git, env: ["GIT_INDEX_FILE": index])
        #expect(skipped == ["third_party/Kit/node_modules"])
        let staged = try await f.git.checked(
            ["diff", "--cached", "--name-only"], in: f.repoA, env: ["GIT_INDEX_FILE": index])
        #expect(Set(staged.split(separator: "\n").map(String.init)) == [
            "third_party/Kit/.gitignore", "third_party/Kit/Package.swift",
        ])
    }

    // MARK: - History chain

    @Test func historyChainExtendsPerTipMoveAndSkipsCovered() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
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
        try await f.sh(["commit", "--allow-empty", "-m", "more work"], in: f.sessionWT)
        let second = try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "host-A", ownerGeneration: 1)
        let m2 = try await store.manifest(id: try #require(second), projectUUID: projectUUID)
        #expect(m2?.snapshotSeq == 2)
        #expect(m2?.parentManifest == first)
    }

    @Test func projectHistoryResumesItsWriterLaneBesideAnotherWriter() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })

        let first = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: nil, repoPath: f.repoA,
            ref: "refs/heads/main", originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        let foreignManifest = HydrangeaManifest(
            project: projectRef(), stream: .history, sessionID: nil,
            ownerDeviceID: "host-B", ownerGeneration: 20, snapshotSeq: 4,
            payloadKind: .gitPack, shards: [], createdAtMs: 20)
        let sealedForeign = try foreignManifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await store.putManifest(
            ciphertext: sealedForeign.ciphertext, expectedID: sealedForeign.id,
            projectUUID: projectUUID)
        try await store.advanceHead(foreignManifest.head(manifestID: sealedForeign.id))

        try f.write("second.txt", "writer A moves\n", in: f.repoA)
        try await f.sh(["add", "second.txt"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "writer A second"], in: f.repoA)
        let second = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: nil, repoPath: f.repoA,
            ref: "refs/heads/main", originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        let secondManifest = try #require(
            try await store.manifest(id: second, projectUUID: projectUUID))
        #expect(secondManifest.snapshotSeq == 2)
        #expect(secondManifest.parentManifest == first)
        let heads = await store.writerHeads(projectUUID: projectUUID)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        #expect(heads[HydrangeaStoredHeadKey(
            streamKey: streamKey, writerDeviceID: "host-A")]?.manifestID == second)
        #expect(heads[HydrangeaStoredHeadKey(
            streamKey: streamKey, writerDeviceID: "host-B")]?.manifestID
            == sealedForeign.id)
    }

    /// A project lane holding `main` (with an incompressible payload), then a session forked from
    /// it and captured with no origin bound — the `localOnly` / never-fetched case.
    private func captureLaneThenOriginlessSession(
        _ f: Fixture, snapshotter: HydrangeaSnapshotter
    ) async throws -> (lane: String, session: String, ctx: HydrangeaSnapshotter.SessionContext) {
        try Data((0..<262_144).map { _ in UInt8.random(in: 0...255) }).write(
            to: URL(fileURLWithPath: f.repoA).appendingPathComponent("blob.bin"))
        try await f.sh(["add", "blob.bin"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "large history"], in: f.repoA)
        let lane = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: nil, repoPath: f.repoA,
            ref: "refs/heads/main", originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        let (baseSHA, ctx) = try await populateSession(f)
        let session = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
        }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repoB), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repoB)
        return (lane, session, ctx)
    }

    @Test func anOriginlessSessionPackIsThinAgainstItsOwnersProjectLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (lane, session, ctx) = try await captureLaneThenOriginlessSession(
            f, snapshotter: snapshotter)

        // The session's first pack no longer re-ships the repository the lane already holds.
        func bytes(_ id: String) async throws -> UInt64 {
            try #require(try await store.manifest(id: id, projectUUID: projectUUID))
                .shards.reduce(0) { $0 + $1.byteCount }
        }
        #expect(try await bytes(lane) > 200_000)
        #expect(try await bytes(session) < 20_000)

        // An empty repository restores it from the lane plus the session chain alone.
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        _ = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
    }

    @Test func aSecondProjectWriterDoesNotStrandASessionThinAgainstTheFirstLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (_, _, ctx) = try await captureLaneThenOriginlessSession(f, snapshotter: snapshotter)

        // Another device's lane appears afterwards: the legacy projection now names no project
        // lane, so the restore must reach the session owner's lane on its own.
        let foreign = HydrangeaManifest(
            project: projectRef(), stream: .history, sessionID: nil,
            ownerDeviceID: "host-B", ownerGeneration: 20, snapshotSeq: 4,
            payloadKind: .gitPack, shards: [], createdAtMs: 20)
        let sealed = try foreign.sealed(with: HydrangeaCrypto(projectKey: key))
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try await store.advanceHead(foreign.head(manifestID: sealed.id))
        #expect(await store.heads(projectUUID: projectUUID)[
            HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)] == nil)

        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        _ = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
    }

    // MARK: - Session history compaction

    /// A chain cut the pre-lane way: the session's first pack carries the whole repository, and
    /// the branch is then rewound and recommitted, so the chain's first tip is *not* an ancestor
    /// of its head. Returns the rewound-away tip alongside the context.
    private func captureLegacyRewoundSessionChain(
        _ f: Fixture, snapshotter: HydrangeaSnapshotter
    ) async throws -> (rewoundTip: String, ctx: HydrangeaSnapshotter.SessionContext) {
        try Data((0..<262_144).map { _ in UInt8.random(in: 0...255) }).write(
            to: URL(fileURLWithPath: f.repoA).appendingPathComponent("blob.bin"))
        try await f.sh(["add", "blob.bin"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "large history"], in: f.repoA)
        let (baseSHA, ctx) = try await populateSession(f)
        let sessionRef = "refs/heads/\(ctx.branch)"
        _ = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: sessionRef, baseSHA: baseSHA, originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        _ = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: nil, repoPath: f.repoA,
            ref: "refs/heads/main", originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        let rewoundTip = try await f.sh(["rev-parse", sessionRef], in: f.sessionWT)
        try await f.sh(["reset", "--soft", "HEAD~1"], in: f.sessionWT)
        try await f.sh(["commit", "--allow-empty", "-m", "session work, reworded"], in: f.sessionWT)
        _ = try #require(try await snapshotter.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: sessionRef, baseSHA: baseSHA, originSafeSHA: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1))
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
        }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repoB), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repoB)
        return (rewoundTip, ctx)
    }

    @Test func compactingAWholeRepoSessionChainIsLosslessAndLetsOrphanGCReclaimIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (rewoundTip, ctx) = try await captureLegacyRewoundSessionChain(
            f, snapshotter: snapshotter)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: ctx.sessionID)
        let oldHead = try #require(await store.heads(projectUUID: projectUUID)[chainKey])

        let compaction = try #require(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000).compaction)
        #expect(compaction.supersededBytes > 200_000)
        #expect(compaction.packBytes < 20_000)
        let newHead = try #require(await store.heads(projectUUID: projectUUID)[chainKey])
        #expect(newHead.manifestID == compaction.manifestID)
        #expect(newHead.snapshotSeq == oldHead.snapshotSeq + 1)
        let compacted = try #require(
            try await store.manifest(id: compaction.manifestID, projectUUID: projectUUID))
        #expect(compacted.parentManifest == nil)

        // A head already compacted is not repacked on the next sweep.
        #expect(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000).compaction == nil)

        // The superseded chain is orphaned, so orphan-only GC past its floor takes it...
        let gc = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly, now: Date().addingTimeInterval(3 * 86_400))
        #expect(gc.outcome == .completed)
        #expect(gc.manifestFilesRemoved == 2)
        #expect(gc.shardBytesRemoved > 200_000)
        #expect((try? await store.manifest(id: oldHead.manifestID, projectUUID: projectUUID)) == nil)

        // ...and the lane plus the compacted chain still restore the session exactly, including
        // the tip the branch was rewound away from.
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        _ = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
        try await f.sh(["cat-file", "-e", "\(rewoundTip)^{commit}"], in: f.repoB)
    }

    /// An archived chat's chain once archive has retired its anchors and the branch is gone: the
    /// repository's own gc has collected every tip, so compaction must read them back out of the
    /// chain's packs — without growing the repository by the chain it already let go.
    @Test func compactionRecutsAChainWhoseTipsTheRepositoryHasCollected() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (rewoundTip, ctx) = try await captureLegacyRewoundSessionChain(
            f, snapshotter: snapshotter)
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        let headTip = try await f.sh(["rev-parse", "refs/heads/\(ctx.branch)"], in: f.sessionWT)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        try await f.sh(["worktree", "remove", "--force", f.sessionWT], in: f.repoA)
        try await f.sh(["branch", "-D", ctx.branch], in: f.repoA)
        try await f.sh(["reflog", "expire", "--expire=now", "--all"], in: f.repoA)
        try await f.sh(["gc", "--prune=now", "--quiet"], in: f.repoA)
        for tip in [headTip, rewoundTip] {
            await #expect(throws: (any Error).self) {
                try await f.sh(["cat-file", "-e", "\(tip)^{commit}"], in: f.repoA)
            }
        }
        let packDir = f.repoA + "/.git/objects/pack"
        let packsBefore = try FileManager.default.contentsOfDirectory(atPath: packDir).sorted()

        let compaction = try #require(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.repoA,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000).compaction)
        #expect(compaction.supersededBytes > 200_000)
        #expect(compaction.packBytes < 20_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: packDir).sorted() == packsBefore)
        await #expect(throws: (any Error).self) {
            try await f.sh(["cat-file", "-e", "\(headTip)^{commit}"], in: f.repoA)
        }

        let gc = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly, now: Date().addingTimeInterval(3 * 86_400))
        #expect(gc.shardBytesRemoved > 200_000)
        _ = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
        try await f.sh(["cat-file", "-e", "\(rewoundTip)^{commit}"], in: f.repoB)
    }

    @Test func aSessionChainAlreadyThinAgainstTheLaneIsNotRecompacted() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (_, session, ctx) = try await captureLaneThenOriginlessSession(
            f, snapshotter: snapshotter)

        for minimumSavings in [HydrangeaSnapshotter.historyCompactionMinimumSavings, 1] {
            #expect(try await snapshotter.compactSessionHistory(
                project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
                originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
                minimumSavings: minimumSavings).compaction == nil)
        }
        #expect(await store.heads(projectUUID: projectUUID)[
            HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: ctx.sessionID)
        ]?.manifestID == session)
    }

    /// A chain an older build cut into fixed 2 MiB slices shares no shard with anything cut since,
    /// so it is re-cut once — with nothing for a pack to drop, and far below the usual saving —
    /// and, once content-defined, is left alone.
    @Test func aFixedSizeCutChainIsRecutOnceIntoContentDefinedShards() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        var random = SystemRandomNumberGenerator()
        let words = (0..<(10 << 20) / 8).map { _ in random.next() as UInt64 }
        try words.withUnsafeBytes { Data($0) }.write(
            to: URL(fileURLWithPath: f.repoA).appendingPathComponent("blob.bin"))
        try await f.sh(["add", "blob.bin"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "large history"], in: f.repoA)
        let (baseSHA, ctx) = try await populateSession(f)
        try await HydrangeaChunker.$fixedSizeForTesting.withValue(true) {
            _ = try #require(try await snapshotter.snapshotHistory(
                project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
                ref: "refs/heads/\(ctx.branch)", baseSHA: baseSHA, originSafeSHA: nil,
                ownerDeviceID: "host-A", ownerGeneration: 1))
        }
        guard case .snapshotted = try await snapshotter.snapshotWorktree(ctx) else {
            throw HydrangeaRestoreError.noSnapshotForSession(ctx.sessionID)
        }
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: ctx.sessionID)
        let legacyHead = try #require(await store.heads(projectUUID: projectUUID)[chainKey])
        let legacy = try #require(
            try await store.manifest(id: legacyHead.manifestID, projectUUID: projectUUID))
        #expect(HydrangeaChunker.isFixedSizeCut(legacy.shards))

        // No lane and no origin: the pack drops nothing, and the chain is well under 64 MiB.
        let compaction = try #require(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1).compaction)
        #expect(compaction.rechunked)
        #expect(compaction.addedBytes <= compaction.supersededBytes + compaction.supersededBytes / 8)
        let recut = try #require(
            try await store.manifest(id: compaction.manifestID, projectUUID: projectUUID))
        #expect(!HydrangeaChunker.isFixedSizeCut(recut.shards))
        #expect(Set(recut.shards.map(\.id)).isDisjoint(with: legacy.shards.map(\.id)))

        #expect(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1).compaction == nil)

        let gc = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly, now: Date().addingTimeInterval(3 * 86_400))
        #expect(gc.shardBytesRemoved >= UInt64(8 << 20))
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repoB), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repoB)
        let before = try await f.fingerprint(of: f.sessionWT, branch: ctx.branch)
        _ = try await makeRestore(store).materializeWorktree(
            projectRepoPath: f.repoB, projectUUID: projectUUID, sessionID: ctx.sessionID,
            at: f.restoredWT)
        #expect(try await f.fingerprint(of: f.restoredWT, branch: ctx.branch) == before)
    }

    // MARK: - Compaction judgements (canary 1034)

    private func compactionLedgerURL(_ f: Fixture) -> URL {
        f.root.appendingPathComponent(HydrangeaCompactionLedger.fileName)
    }

    private func compactionSnapshotter(
        _ f: Fixture, store: HydrangeaShardStore
    ) -> HydrangeaSnapshotter {
        HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            compactionLedgerURL: compactionLedgerURL(f))
    }

    /// A chain the lane-pack test above compacts (more than 200 kB of whole-repository history) is
    /// declined *before anything is staged* once the project has eight real passes that netted
    /// nothing: the outcome is `.estimated`, not `.deferred` with staging held off.
    @Test func theEstimatorDeclinesAnUnprofitableChainWithoutStagingIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        // Eight real passes that freed nothing, in both chain shapes, as a prior launch left them.
        var seeded = HydrangeaCompactionLedger()
        for shape in HydrangeaCompactionShape.allCases {
            for _ in 0..<HydrangeaCompactionEstimator.minimumSamples {
                seeded.recordSample(
                    projectUUID: projectUUID, shape: shape, chainDistinctBytes: 300_000,
                    freedBytes: 2_707_809, addedBytes: 2_707_811)
            }
        }
        #expect(seeded.save(to: compactionLedgerURL(f)))
        let snapshotter = compactionSnapshotter(f, store: store)
        let (_, ctx) = try await captureLegacyRewoundSessionChain(f, snapshotter: snapshotter)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: ctx.sessionID)
        let head = try #require(await store.heads(projectUUID: projectUUID)[chainKey])
        let packDir = f.repoA + "/.git/objects/pack"
        let packsBefore = try FileManager.default.contentsOfDirectory(atPath: packDir).sorted()

        // Staging allowed, and it would pay on a fresh project (the test below): yet it is declined
        // by estimate, with the repository and the chain exactly as they were.
        let outcome = try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000)
        guard case .declined(.estimated(let expected, let chainBytes)) = outcome else {
            Issue.record("expected an estimated decline, got \(outcome)")
            return
        }
        #expect(chainBytes > 200_000 && expected < 100_000)
        #expect(await store.heads(projectUUID: projectUUID)[chainKey]?.manifestID == head.manifestID)
        #expect(try FileManager.default.contentsOfDirectory(atPath: packDir).sorted() == packsBefore)

        // Remembered at this head, durably.
        let ledger = HydrangeaCompactionLedger.load(from: compactionLedgerURL(f))
        #expect(ledger.entries[
            HydrangeaCompactionLedger.entryKey(projectUUID: projectUUID, sessionID: ctx.sessionID)
        ]?.reason == .estimated)
    }

    /// The same chain on a project with no history of real passes is not estimated away: the real
    /// pass decides, and it accepts.
    @Test func theEstimatorLeavesAProfitableChainToTheRealPass() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = compactionSnapshotter(f, store: store)
        let (_, ctx) = try await captureLegacyRewoundSessionChain(f, snapshotter: snapshotter)

        // With staging held off, a chain that needs the real pass says so (and is not remembered)...
        let held = try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000, allowStaging: false)
        #expect(held == .declined(.deferred))
        // ...and once staging is allowed it runs and compacts.
        let compaction = try #require(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000).compaction)
        #expect(compaction.supersededBytes > 200_000)

        // Its sample taught the project's bucket what a real pass nets.
        let ledger = HydrangeaCompactionLedger.load(from: compactionLedgerURL(f))
        let samples = HydrangeaCompactionShape.allCases.compactMap {
            ledger.buckets[HydrangeaCompactionLedger.bucketKey(projectUUID: projectUUID, shape: $0)]
        }
        #expect(samples.map(\.samples).reduce(0, +) == 1)
        #expect(samples.map(\.maxNetRatio).max() ?? 0 > 0.5)
    }

    /// What this device compacted is thin against the lane by construction; the next launch must
    /// not stage and re-pack it again (most of canary 1034's 58 real passes).
    @Test func aCompactedHeadIsRememberedAcrossLaunches() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let first = compactionSnapshotter(f, store: store)
        let (_, ctx) = try await captureLegacyRewoundSessionChain(f, snapshotter: first)
        let compaction = try #require(try await first.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000).compaction)

        let relaunched = compactionSnapshotter(f, store: store)
        #expect(try await relaunched.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 1) == .declined(.alreadyDeclined))
        let entry = try #require(HydrangeaCompactionLedger.load(from: compactionLedgerURL(f)).entries[
            HydrangeaCompactionLedger.entryKey(projectUUID: projectUUID, sessionID: ctx.sessionID)])
        #expect(entry.reason == .compacted && entry.head == compaction.manifestID)
    }

    /// A decline is honoured by a later launch for as long as the chain's head is the one judged,
    /// and not a head longer.
    @Test func aPersistedDeclineHoldsAtTheNextLaunchUntilTheChainAdvances() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let first = compactionSnapshotter(f, store: store)
        let (_, session, ctx) = try await captureLaneThenOriginlessSession(f, snapshotter: first)
        func compact(_ snapshotter: HydrangeaSnapshotter) async throws
            -> HydrangeaSnapshotter.HistoryCompactionOutcome
        {
            try await snapshotter.compactSessionHistory(
                project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
                originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1)
        }

        // The chain is far under the 64 MiB floor: judged once, recorded at its head.
        guard case .declined(.belowMinimum) = try await compact(first) else {
            Issue.record("expected the chain to be below the minimum")
            return
        }
        let entryKey = HydrangeaCompactionLedger.entryKey(
            projectUUID: projectUUID, sessionID: ctx.sessionID)
        let recorded = try #require(
            HydrangeaCompactionLedger.load(from: compactionLedgerURL(f)).entries[entryKey])
        #expect(recorded.head == session && recorded.reason == .belowMinimum)

        // A launch later (a new snapshotter over the same file) does not judge it again...
        #expect(try await compact(compactionSnapshotter(f, store: store))
            == .declined(.alreadyDeclined))

        // ...until the chain advances past the judged head, which is judged afresh.
        try f.write("later.txt", "more work after the decline\n", in: f.sessionWT)
        try await f.sh(["add", "later.txt"], in: f.sessionWT)
        try await f.sh(["commit", "--allow-empty", "-m", "later"], in: f.sessionWT)
        let advanced = try #require(try await first.snapshotHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            ref: "refs/heads/\(ctx.branch)", baseSHA: try await f.sh(["rev-parse", "main"], in: f.repoA),
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1))
        #expect(advanced != session)
        guard case .declined(.belowMinimum) = try await compact(compactionSnapshotter(f, store: store))
        else {
            Issue.record("an advanced chain must be judged again, not honoured")
            return
        }
        #expect(HydrangeaCompactionLedger.load(from: compactionLedgerURL(f)).entries[entryKey]?.head
            == advanced)
    }

    /// A verdict that depends on the lane lapses after seven days even with the head unchanged: the
    /// lane may by then hold what the chain carries.
    @Test func aLaneDependentDeclineLapsesAfterSevenDaysAtTheSameHead() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = compactionSnapshotter(f, store: store)
        let (_, _, ctx) = try await captureLaneThenOriginlessSession(f, snapshotter: snapshotter)
        let day: UInt64 = 24 * 3600 * 1000
        let judgedAt: UInt64 = 1_700_000_000_000
        func compact(at nowMs: UInt64) async throws
            -> HydrangeaSnapshotter.HistoryCompactionOutcome
        {
            try await snapshotter.compactSessionHistory(
                project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
                originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
                minimumSavings: 1, nowMs: nowMs)
        }

        // Already thin against the lane: a real pass finds nothing worth it.
        let first = try await compact(at: judgedAt)
        guard case .declined = first, first != .declined(.alreadyDeclined) else {
            Issue.record("expected a first, real decline, got \(first)")
            return
        }
        let entry = try #require(HydrangeaCompactionLedger.load(from: compactionLedgerURL(f)).entries[
            HydrangeaCompactionLedger.entryKey(projectUUID: projectUUID, sessionID: ctx.sessionID)])
        #expect(entry.reason.isLaneDependent)

        #expect(try await compact(at: judgedAt + 6 * day) == .declined(.alreadyDeclined))
        #expect(try await compact(at: judgedAt + 8 * day) != .declined(.alreadyDeclined))
    }

    // MARK: - Session fence generation (AGENT_RESUSCITATION §4.3)

    @Test func aResuscitatorsNewerGenerationChainTakesTheHeadFromALongerOldOne() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, original) = try await populateSession(f)
        let snapshotKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: original.sessionID)

        // The original owner snapshots twice at generation 1.
        _ = try await snapshotter.snapshotWorktree(original)
        try f.write("README.md", "second edit on the original owner\n", in: f.sessionWT)
        _ = try await snapshotter.snapshotWorktree(original)
        let old = try #require(await store.heads(projectUUID: projectUUID)[snapshotKey])
        #expect(old.ownerGeneration == 1 && old.snapshotSeq >= 2)

        // It dies; host-B resuscitates at generation 2 and snapshots once. A fresh chain starts at
        // a lower seq, so only the generation lets it win.
        let resuscitated = HydrangeaSnapshotter.SessionContext(
            sessionID: original.sessionID, worktreePath: f.sessionWT, branch: original.branch,
            baseSHA: baseSHA, project: projectRef(), ownerDeviceID: "host-B", ownerGeneration: 2)
        try f.write("README.md", "first edit after resuscitation\n", in: f.sessionWT)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(resuscitated) else {
            Issue.record("the resuscitator's first snapshot should land")
            return
        }
        let new = try #require(await store.heads(projectUUID: projectUUID)[snapshotKey])
        #expect(new.ownerGeneration == 2)
        #expect(new.snapshotSeq < old.snapshotSeq)
        #expect(try await store.manifest(id: new.manifestID, projectUUID: projectUUID)?
            .ownerDeviceID == "host-B")

        // Whose chat it is follows the head at any generation.
        #expect(await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: "host-B", ownerGeneration: nil)
            == [original.sessionID])
        #expect(await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: "host-A", ownerGeneration: nil).isEmpty)
    }

    @Test func sessionInputCarriesItsGenerationAndPreFenceInputsAreBaseline() throws {
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "P", rootPath: "/repo", defaultBranch: "main")
        let input = HydrangeaService.SessionInput(
            sessionID: "s", worktreePath: "/wt", branch: "b", baseSHA: nil, project: project,
            ownerGeneration: 3)
        let data = try JSONEncoder().encode(input)
        #expect(try JSONDecoder().decode(HydrangeaService.SessionInput.self, from: data) == input)

        var legacy = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["ownerGeneration"] = nil
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        #expect(try JSONDecoder().decode(HydrangeaService.SessionInput.self, from: legacyData)
            .ownerGeneration == 1)

        let moved = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "P", rootPath: "/elsewhere", defaultBranch: "main")
        #expect(input.with(project: moved).ownerGeneration == 3)
        #expect(input.with(project: moved).project == moved)
    }

    // MARK: - Session stream retirement

    @Test func deletingASessionRetiresItsStreamsAndLetsOrphanGCReclaimThem() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (_, ctx) = try await captureLegacyRewoundSessionChain(f, snapshotter: snapshotter)
        let historyKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: ctx.sessionID)
        let laneKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)
        let oldHead = try #require(await store.heads(projectUUID: projectUUID)[historyKey])
        let lane = try #require(await store.heads(projectUUID: projectUUID)[laneKey])
        #expect(await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: "host-A", ownerGeneration: 1)
            == [ctx.sessionID])

        let retired = try await snapshotter.retireSessionStreams(
            project: projectRef(), sessionID: ctx.sessionID, ownerDeviceID: "host-A",
            ownerGeneration: 1)
        #expect(Set(retired) == [.history, .worktreeSnapshot])
        let tombstoneHead = try #require(await store.heads(projectUUID: projectUUID)[historyKey])
        #expect(tombstoneHead.snapshotSeq == oldHead.snapshotSeq + 1)
        let tombstone = try #require(
            try await store.manifest(id: tombstoneHead.manifestID, projectUUID: projectUUID))
        #expect(HydrangeaSnapshotter.isRetiredStream(tombstone))
        #expect(await store.heads(projectUUID: projectUUID)[laneKey]?.manifestID == lane.manifestID)

        // Deleted chats are neither listed as owned nor retired twice, and never re-cut.
        #expect(await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: "host-A", ownerGeneration: 1).isEmpty)
        #expect(try await snapshotter.retireSessionStreams(
            project: projectRef(), sessionID: ctx.sessionID, ownerDeviceID: "host-A",
            ownerGeneration: 1).isEmpty)
        #expect(try await snapshotter.compactSessionHistory(
            project: projectRef(), sessionID: ctx.sessionID, repoPath: f.sessionWT,
            originSafeSHA: nil, ownerDeviceID: "host-A", ownerGeneration: 1,
            minimumSavings: 100_000) == .declined(.retired))

        // The 48 h floor holds: a freshly orphaned chain is still on disk a day later, so a shard
        // that landed ahead of its manifest (or a peer mid-fetch) is never raced.
        let early = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly, now: Date().addingTimeInterval(86_400))
        #expect(early.outcome == .completed)
        #expect(early.shardBytesRemoved == 0)
        #expect(try await store.manifest(id: oldHead.manifestID, projectUUID: projectUUID) != nil)

        // Past it the whole chain is orphaned; the project lane is untouched.
        let gc = await store.collectGarbage(
            project: projectUUID, mode: .orphanOnly, now: Date().addingTimeInterval(3 * 86_400))
        #expect(gc.outcome == .completed)
        #expect(gc.shardBytesRemoved > 200_000)
        #expect((try? await store.manifest(id: oldHead.manifestID, projectUUID: projectUUID)) == nil)
        #expect(try await store.manifest(id: lane.manifestID, projectUUID: projectUUID) != nil)
    }

    @Test func retirementNeverTouchesAChainAnotherOwnerWrites() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (_, ctx) = try await captureLegacyRewoundSessionChain(f, snapshotter: snapshotter)
        let before = await store.heads(projectUUID: projectUUID)

        #expect(await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: "host-B", ownerGeneration: 1).isEmpty)
        #expect(try await snapshotter.retireSessionStreams(
            project: projectRef(), sessionID: ctx.sessionID, ownerDeviceID: "host-B",
            ownerGeneration: 1).isEmpty)
        #expect(try await snapshotter.retireSessionStreams(
            project: projectRef(), sessionID: ctx.sessionID, ownerDeviceID: "host-A",
            ownerGeneration: 2).isEmpty)
        #expect(await store.heads(projectUUID: projectUUID) == before)
    }

    // MARK: - Native transcript chain

    @Test func nativeTranscriptSegmentsAndRebaseRoundTrip() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
        let (baseSHA, ctx) = try await populateSession(f)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        // H3 (review MF1): the session's scratch index is the package's file for its git dir.
        let scratch = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot"))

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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
    /// Writes an executable shim whose descriptor cannot escape into a concurrent child.
    ///
    /// `Data.write(to:)` followed by a chmod leaves a writable descriptor on the shim open for a
    /// moment, and these tests fork git children the whole time: a child that inherits that
    /// descriptor holds the shim open for writing, and the `execve` of the shim then fails with
    /// `ETXTBSY`. `O_CLOEXEC` keeps the descriptor out of every child, and `fchmod` sets the mode
    /// on the descriptor rather than relying on the umask, so the file is complete, executable,
    /// and closed before anything runs it.
    private func writeExecutableShim(_ contents: String, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o755)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o755) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.write(contentsOf: Data(contents.utf8))
    }

    /// A git shim that parks the FIRST invocation whose argv contains `token` and lets every
    /// later call — including the retire's own `update-ref -d` — through, so a `dropAnchorRefs`
    /// can land at a chosen point inside a capture and complete while that capture waits.
    private func parkingShim(
        _ f: Fixture, token: String, parked: String, release: String
    ) throws -> String {
        let shim = f.root.appendingPathComponent("git-shim-\(token).sh").path
        try writeExecutableShim(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "\(token)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """,
            to: URL(fileURLWithPath: shim))
        return shim
    }

    /// The window the epoch pre-check alone cannot close: the retire lands *inside*
    /// `updateAnchorRefs`, so the anchor write does happen and really does resurrect the refs the
    /// drop removed. Only the compensating delete after the write can undo that.
    @Test func aRetireInsideTheAnchorWriteIsCompensated() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
        let (_, ctx) = try await populateSession(f)

        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the FIRST commit-tree only; every other git call (including the retire's own
        // `update-ref -d`) passes straight through, so the drop can land while we wait.
        try writeExecutableShim(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "commit-tree" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """,
            to: URL(fileURLWithPath: shim))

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
        let store = await makeStore(f)
        let snapshotter = HydrangeaSnapshotter(
            store: store, keyProvider: { [key] _ in key },
            dualRefMaintenanceActivated: true, newScratchIndexNameActivated: true)
        let (baseSHA, ctx) = try await populateSession(f)
        _ = try await produce(f, ctx, baseSHA: baseSHA, snapshotter: snapshotter)

        await snapshotter.dropAnchorRefs(sessionID: ctx.sessionID, repoPath: f.sessionWT)
        let gitDir = try await f.sh(["rev-parse", "--absolute-git-dir"], in: f.sessionWT)
        // H3 (review MF1): the archive removed the package's scratch file; nothing under the
        // git directory carries a scratch name.
        #expect(FileManager.default.fileExists(
            atPath: try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot")))
            == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: gitDir)
            .filter { $0.hasPrefix("nucleic-") }.isEmpty)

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
        let legacyStore = await makeStore(f)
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
        try await f.sh(["commit", "--allow-empty", "-m", "land everything"], in: f.sessionWT)

        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let firstStore = await makeStore(f)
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

        let store = await makeStore(f)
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
        let cut = try await checkpointedSession(f, await makeStore(f))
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

        let store = await makeStore(f)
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
                store: await makeStore(f), keyProvider: { [key] _ in key }))
        try plantHeads(f) { heads in
            heads.map {
                HydrangeaHead(
                    key: $0.key, manifestID: $0.manifestID, ownerGeneration: $0.ownerGeneration,
                    snapshotSeq: $0.snapshotSeq, keyMissing: $0.keyMissing, retention: nil)
            }
        }

        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let cut = try await checkpointedSession(f, await makeStore(f))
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

        let points = try await makeRestore(await makeStore(f)).restorePoints(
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
        let cut = try await checkpointedSession(f, await makeStore(f))
        let planting = await makeStore(f)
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
        let points = try await makeRestore(await makeStore(f)).restorePoints(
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
        let tight = try await makeRestore(await makeStore(f)).restorePoints(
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
        let store = await makeStore(f)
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
        let cut = try await checkpointedSession(f, await makeStore(f))
        let planting = await makeStore(f)
        let retired = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 300, state: .retired,
            successor: cut.checkpointID)
        let eligible = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 301, state: .retirementEligible,
            successor: cut.checkpointID)
        let unheld = try await plantRoot(
            f, planting, sessionID: cut.ctx.sessionID, seq: 302, state: .active,
            successor: cut.checkpointID, held: false)

        let ids = try await makeRestore(await makeStore(f)).restorePoints(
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
        let cut = try await checkpointedSession(f, await makeStore(f))
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: projectDir(f).appendingPathComponent("retention-roots.json"), options: .atomic)

        let restore = makeRestore(await makeStore(f))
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
        let cut = try await checkpointedSession(f, await makeStore(f))
        try plantHeads(f) { $0 }  // strips nothing, but removes the ledger beside heads.json

        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        let store = await makeStore(f)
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
        _ = try await makeRestore(await makeStore(f)).materializeWorktree(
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
        let store = await makeStore(f)
        let cut = try await checkpointedSession(f, store)
        let root = try #require(try await store.manifest(id: cut.rootID, projectUUID: projectUUID))
        let shardID = try #require(root.shards.first?.id)

        // The root's payload goes missing — a partial mirror, a half-finished backfill.
        try FileManager.default.removeItem(
            at: projectDir(f).appendingPathComponent("objects")
                .appendingPathComponent(String(shardID.prefix(2)))
                .appendingPathComponent(shardID))

        try await cloneReceiver(f)
        let restore = makeRestore(await makeStore(f))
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
        let cut = try await checkpointedSession(f, await makeStore(f))
        let headPrint = try await f.fingerprint(of: f.sessionWT, branch: cut.ctx.branch)
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: projectDir(f).appendingPathComponent("retention-roots.json"), options: .atomic)

        let repoC = f.root.appendingPathComponent("repoC").path
        try await receiverClone(f, at: repoC)
        let restore = makeRestore(await makeStore(f))
        await #expect(throws: (any Error).self) {
            _ = try await restore.materializeWorktree(
                projectRepoPath: repoC, projectUUID: projectUUID, sessionID: cut.ctx.sessionID,
                at: f.root.appendingPathComponent("wt-root").path, manifestID: cut.rootID)
        }

        try await cloneReceiver(f)
        _ = try await makeRestore(await makeStore(f)).materializeWorktree(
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
        let holder = await makeStore(f)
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
        let holder = await makeStore(f)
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

    // MARK: - Segmented self-contained project history

    /// The relay's per-manifest ciphertext ceiling, restated here so a segment assertion reads as
    /// the limit it is about rather than as a magic number.
    private var relayLimit: UInt64 { HydrangeaSyncCoordinator.defaultRelayPayloadLimit }

    /// Deterministic pseudo-random bytes: incompressible, so an object's packed size stays close
    /// to its stored size and the segmentation arithmetic is exercised for real.
    private func randomish(_ count: Int, seed: UInt64) -> Data {
        var state = seed | 1
        var out = Data(capacity: count + 8)
        while out.count < count {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            withUnsafeBytes(of: state.littleEndian) { out.append(contentsOf: $0) }
        }
        return Data(out.prefix(count))
    }

    private func commitBlobs(
        _ f: Fixture, count: Int, bytes: Int, compressible: Bool, prefix: String, seed: UInt64 = 1,
        message: String = "bulk"
    ) async throws {
        for index in 0..<count {
            let payload = compressible
                ? Data(String(repeating: "\(prefix)-\(index) ", count: bytes / 8).utf8.prefix(bytes))
                : randomish(bytes, seed: seed &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15)
            try payload.write(
                to: URL(fileURLWithPath: f.repoA).appendingPathComponent("\(prefix)-\(index).bin"))
        }
        try await f.sh(["add", "-A"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", message], in: f.repoA)
    }

    private func snapshotter(_ store: HydrangeaShardStore) -> HydrangeaSnapshotter {
        HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
    }

    private func captureHistory(
        _ f: Fixture, _ snapshotter: HydrangeaSnapshotter, ref: String = "refs/heads/main",
        device: String = "host-A", generation: UInt64 = 1, keyGeneration: UInt64? = nil,
        reseed: Bool = false, repoPath: String? = nil
    ) async throws -> HydrangeaSnapshotter.ProjectHistoryOutcome {
        try await snapshotter.snapshotProjectHistoryGroup(
            project: projectRef(), sessionID: nil, repoPath: repoPath ?? f.repoA, ref: ref,
            ownerDeviceID: device, ownerGeneration: generation, keyGeneration: keyGeneration,
            reseed: reseed)
    }

    private func captured(
        _ outcome: HydrangeaSnapshotter.ProjectHistoryOutcome
    ) throws -> HydrangeaSnapshotter.ProjectHistoryGroup {
        guard case .captured(let group) = outcome else {
            Issue.record("expected a captured group, got \(outcome)")
            throw HydrangeaProjectHistoryError.emptyGroup
        }
        return group
    }

    private func prepared(
        _ outcome: HydrangeaSnapshotter.PreparedProjectHistoryCaptureOutcome
    ) throws -> HydrangeaSnapshotter.PreparedProjectHistoryCapture {
        guard case .prepared(let capture) = outcome else {
            Issue.record("expected a prepared history capture, got \(outcome)")
            throw HydrangeaProjectHistoryError.emptyGroup
        }
        return capture
    }

    private func budget(
        objects: UInt64 = .max, expanded: UInt64 = .max, single: UInt64 = .max,
        ciphertext: UInt64 = .max, segments: UInt32 = .max, elapsed: UInt64 = 60
    ) -> HydrangeaProjectHistoryCaptureBudget {
        HydrangeaProjectHistoryCaptureBudget(
            maxTraversedObjects: objects, maxExpandedObjectBytes: expanded,
            maxSingleObjectBytes: single, maxCiphertextBytes: ciphertext,
            maxSegments: segments, maxElapsedSeconds: elapsed)
    }

    private func prepareHistory(
        _ f: Fixture, store: HydrangeaShardStore, refs: [String] = ["refs/heads/main"],
        budget: HydrangeaProjectHistoryCaptureBudget, reseed: Bool = true,
        git: GitRunner = GitRunner()
    ) async throws -> HydrangeaSnapshotter.PreparedProjectHistoryCaptureOutcome {
        try await HydrangeaSnapshotter(
            git: git, store: store, keyProvider: { [key] _ in key }
        ).prepareProjectHistoryCapture(
            project: projectRef(), repoPath: f.repoA, refs: refs,
            ownerDeviceID: "host-A", ownerGeneration: 1, reseed: reseed, budget: budget)
    }

    @Test func historyCaptureStopsAtTheConfiguredObjectBudgetBeforePublishing() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)

        await #expect(throws: HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension: .objectCount, limit: 0, observedAtLeast: 1)
        ) {
            _ = try await self.prepareHistory(
                f, store: store, budget: self.budget(objects: 0))
        }
        #expect(await store.writerHeads(projectUUID: projectUUID).isEmpty)
        #expect(await store.historyBranchIndex(projectUUID: projectUUID) == nil)
    }

    @Test func sharedBudgetCountsTraversalsAcrossRefsNotGlobalUniqueObjects() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await f.sh(["branch", "work", "main"], in: f.repoA)
        let traversal = try await f.sh(
            ["rev-list", "--objects", "--no-object-names", "refs/heads/main"], in: f.repoA)
        let perRef = UInt64(traversal.split(whereSeparator: \.isNewline).count)
        #expect(perRef > 0)
        #expect(HydrangeaProjectHistoryCaptureBudget.standard.maxTraversedObjects == 2_000_000)

        // Force the second ref traversal to expose the same object IDs as the first. The meter is
        // intentionally shared across refs and charges traversal work, not global cardinality.
        let shim = f.root.appendingPathComponent("git-repeat-traversal.sh")
        try writeExecutableShim(
            "#!/bin/sh\n"
                + "if [ \"$1\" = rev-list ] && [ \"$2\" = --objects ] "
                + "&& [ \"$3\" = --no-object-names ]; then \n"
                + "  exec /usr/bin/git rev-list --objects --no-object-names \"$4\"\n"
                + "fi\nexec /usr/bin/git \"$@\"\n",
            to: shim)

        await #expect(throws: HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension: .objectCount, limit: perRef, observedAtLeast: perRef + 1)
        ) {
            _ = try await self.prepareHistory(
                f, store: store, refs: ["refs/heads/main", "refs/heads/work"],
                budget: self.budget(objects: perRef),
                git: GitRunner(executable: shim.path))
        }
    }

    @Test func historyCaptureStopsAtTheConfiguredExpandedAndSingleObjectBudgets() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let expandedStore = HydrangeaShardStore(
            root: f.root.appendingPathComponent("expanded-budget"),
            keyProvider: { [key] _ in key })
        do {
            _ = try await prepareHistory(
                f, store: expandedStore, budget: budget(expanded: 0))
            Issue.record("expected the expanded-byte budget to refuse capture")
        } catch let HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension, limit, observedAtLeast)
        {
            #expect(dimension == .expandedObjectBytes)
            #expect(limit == 0)
            #expect(observedAtLeast > 0)
        }

        let singleStore = HydrangeaShardStore(
            root: f.root.appendingPathComponent("single-object-budget"),
            keyProvider: { [key] _ in key })
        do {
            _ = try await prepareHistory(
                f, store: singleStore, budget: budget(single: 0))
            Issue.record("expected the single-object budget to refuse capture")
        } catch let HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension, limit, observedAtLeast)
        {
            #expect(dimension == .singleObjectBytes)
            #expect(limit == 0)
            #expect(observedAtLeast > 0)
        }
        #expect(await expandedStore.writerHeads(projectUUID: projectUUID).isEmpty)
        #expect(await singleStore.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    @Test func historyCaptureNeverPreparesMoreThanTheConfiguredSegmentBudget() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        await #expect(throws: HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension: .segmentCount, limit: 0, observedAtLeast: 1)
        ) {
            _ = try await self.prepareHistory(
                f, store: store, budget: self.budget(segments: 0))
        }
        #expect(await store.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    @Test func ciphertextBudgetIsAggregateAcrossDefaultAndCurrentBranches() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.sh(["checkout", "-q", "-b", "work"], in: f.repoA)
        try f.write("work.txt", "branch-only\n", in: f.repoA)
        try await f.sh(["add", "work.txt"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "work"], in: f.repoA)
        let refs = ["refs/heads/main", "refs/heads/work"]

        let measuringStore = HydrangeaShardStore(
            root: f.root.appendingPathComponent("cipher-measure"),
            keyProvider: { [key] _ in key })
        let measured = try prepared(try await prepareHistory(
            f, store: measuringStore, refs: refs, budget: budget()))
        #expect(measured.groups.count == 2)
        let firstBranchBytes = measured.groups[0].totalCiphertextBytes

        let limitedStore = HydrangeaShardStore(
            root: f.root.appendingPathComponent("cipher-limited"),
            keyProvider: { [key] _ in key })
        do {
            _ = try await prepareHistory(
                f, store: limitedStore, refs: refs,
                budget: budget(ciphertext: firstBranchBytes))
            Issue.record("expected aggregate ciphertext budget refusal on the second branch")
        } catch let HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension, limit, observedAtLeast)
        {
            #expect(dimension == .ciphertextBytes)
            #expect(limit == firstBranchBytes)
            #expect(observedAtLeast > limit)
        }
        #expect(await limitedStore.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    @Test func elapsedBudgetCancelsTheGitProcessGroupAndAllStreamingPumps() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let marker = f.root.appendingPathComponent("elapsed-git-started")
        let shim = f.root.appendingPathComponent("elapsed-git.sh")
        try writeExecutableShim(
            """
            #!/bin/sh
            : > "\(marker.path)"
            trap '' TERM
            /bin/sleep 30
            """,
            to: shim)

        do {
            _ = try await prepareHistory(
                f, store: store, budget: budget(elapsed: 1), git: GitRunner(executable: shim.path))
            Issue.record("expected the whole-attempt deadline")
        } catch let HydrangeaProjectHistoryError.captureBudgetExceeded(
            dimension, limit, observedAtLeast)
        {
            #expect(dimension == .elapsedSeconds)
            #expect(limit == 1)
            #expect(observedAtLeast >= 2)
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(await store.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    private func segmentManifests(
        _ group: HydrangeaSnapshotter.ProjectHistoryGroup, store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest] {
        var out: [HydrangeaManifest] = []
        for id in group.segmentManifestIDs {
            out.append(try #require(await store.manifest(id: id, projectUUID: projectUUID)))
        }
        return out
    }

    private func packBytes(
        _ manifest: HydrangeaManifest, store: HydrangeaShardStore
    ) async throws -> Data {
        try await HydrangeaPayload.assemble(
            manifest.shards, projectUUID: projectUUID,
            crypto: HydrangeaCrypto(projectKey: key), store: store)
    }

    /// The load-bearing claim of the whole design: hand each segment's bytes to git in a repo that
    /// holds nothing else and let git index it. A thin pack — one whose deltas lean on objects it
    /// does not carry — fails here with unresolved deltas, which is the failure this proves absent.
    private func expectIndexesStandalone(_ pack: Data, _ f: Fixture, _ label: String) async throws {
        let dir = f.root.appendingPathComponent("indexpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await f.sh(["init", "--bare", "-b", "main", "."], in: dir.path)
        let packURL = dir.appendingPathComponent("segment.pack")
        try pack.write(to: packURL)
        let result = try await f.git.run(["index-pack", packURL.path], in: dir.path)
        #expect(result.ok, "\(label): git index-pack rejected the segment: \(result.stderr)")
    }

    /// A repo whose history is far larger than the relay limit but compresses to almost nothing:
    /// batching is driven by git's reported object sizes, so this still segments, and every segment
    /// lands comfortably under the ciphertext ceiling.
    @Test func compressibleHistorySegmentsAndEachSegmentIndexesAlone() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 9, bytes: 1 << 20, compressible: true, prefix: "text", message: "bulk text")

        let group = try captured(try await captureHistory(f, snapshotter(store)))
        #expect(group.coverage == .full)
        #expect(group.ref == "refs/heads/main")
        #expect(group.segmentManifestIDs.count > 1)

        let manifests = try await segmentManifests(group, store: store)
        for (index, manifest) in manifests.enumerated() {
            let segment = try #require(manifest.historySegment)
            #expect(segment.captureID == group.captureID)
            #expect(segment.index == UInt32(index))
            #expect(segment.count == UInt32(manifests.count))
            #expect(segment.coverage == .full)
            #expect(manifest.branch == "refs/heads/main")
            #expect(manifest.branchTipSHA == group.branchTipSHA)
            #expect(manifest.snapshotSeq == group.firstSnapshotSeq + UInt64(index))
            #expect(manifest.parentManifest == (index == 0 ? nil : group.segmentManifestIDs[index - 1]))

            let bytes = manifest.shards.reduce(UInt64(0)) { $0 + $1.byteCount }
            #expect(bytes <= relayLimit)
            try await expectIndexesStandalone(
                try await packBytes(manifest, store: store), f, "segment \(index)")
        }
        #expect(group.directLinkRequiredSegments.isEmpty)

        // One head for the whole group, and it is the last segment.
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        let key = HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            writerDeviceID: "host-A")
        #expect(heads[key]?.manifestID == group.headManifestID)
        #expect(heads[key]?.snapshotSeq == group.lastSnapshotSeq)
        #expect(heads.count == 1)

        // Re-running against the unchanged tip is a no-op, not a second group.
        #expect(try await captureHistory(f, snapshotter(store)) == .unchanged)
    }

    /// Incompressible objects put the bisection on the hook: a candidate that seals above the
    /// ceiling is *repacked* at the exact midpoint of its sorted ID interval, so two independent
    /// runs over one history agree on every boundary — checked here by the deterministic AEAD's
    /// shard IDs, which are equal only if the packs are byte-identical.
    @Test func incompressibleHistoryBisectsDeterministically() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await commitBlobs(
            f, count: 3, bytes: 2 << 20, compressible: false, prefix: "rand", seed: 0x5EED,
            message: "bulk random")

        let first = await makeStore(f)
        let a = try captured(try await captureHistory(f, snapshotter(first)))
        let second = HydrangeaShardStore(
            root: f.root.appendingPathComponent("store-b"), keyProvider: { [key] _ in key })
        let b = try captured(try await captureHistory(f, snapshotter(second)))

        #expect(a.segmentManifestIDs.count >= 2)
        let shardsA = try await segmentManifests(a, store: first).map { $0.shards.map(\.id) }
        let shardsB = try await segmentManifests(b, store: second).map { $0.shards.map(\.id) }
        #expect(shardsA == shardsB)

        for (index, manifest) in try await segmentManifests(a, store: first).enumerated() {
            try await expectIndexesStandalone(
                try await packBytes(manifest, store: first), f, "segment \(index)")
        }
    }

    /// A single object bigger than the relay limit cannot be split by repacking — slicing its
    /// ciphertext would not make the manifest relay-safe either. It stays whole and is reported as
    /// direct-link-only rather than silently dropped or endlessly bisected.
    @Test func oversizedSingleObjectStaysWholeAndIsReportedDirectOnly() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 1, bytes: 5 << 20, compressible: false, prefix: "huge", seed: 0xC0FFEE,
            message: "one huge blob")

        let group = try captured(try await captureHistory(f, snapshotter(store)))
        let manifests = try await segmentManifests(group, store: store)
        #expect(group.directLinkRequiredSegments.count == 1)
        let oversized = try #require(group.directLinkRequiredSegments.first)
        let manifest = manifests[Int(oversized)]
        #expect(manifest.shards.reduce(UInt64(0)) { $0 + $1.byteCount } > relayLimit)
        // Every shard is still a ≤ 2 MiB slice; it is the manifest that is oversized, not a shard.
        for shard in manifest.shards {
            #expect(shard.byteCount <= UInt64(HydrangeaPayload.maxShardPlaintextBytes) + 4096)
        }
        try await expectIndexesStandalone(
            try await packBytes(manifest, store: store), f, "oversized segment")
        for other in manifests.indices where UInt32(other) != oversized {
            #expect(manifests[other].shards.reduce(UInt64(0)) { $0 + $1.byteCount } <= relayLimit)
        }
    }

    /// A ref that moved onto history the lane already holds still produces a capture: one
    /// zero-shard segment that says "this ref now points here", rather than the group vanishing
    /// and the promise going unrecorded.
    @Test func emptyDeltaProducesOneZeroShardSegment() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        _ = try captured(try await captureHistory(f, snapshotter(store)))

        try await f.sh(["branch", "dup", "main"], in: f.repoA)
        let group = try captured(
            try await captureHistory(f, snapshotter(store), ref: "refs/heads/dup"))

        #expect(group.coverage == .selfContainedDelta)
        #expect(group.segmentManifestIDs.count == 1)
        #expect(group.totalCiphertextBytes == 0)
        let manifest = try #require(
            await store.manifest(id: group.headManifestID, projectUUID: projectUUID))
        #expect(manifest.shards.isEmpty)
        #expect(manifest.branch == "refs/heads/dup")
        #expect(manifest.historySegment?.index == 0)
        #expect(manifest.historySegment?.count == 1)
        #expect(
            manifest.branchTipSHA == (try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)))
    }

    /// The head is published exactly once, for the final segment. This forces a throw *after* a
    /// nonfinal segment has already been stored (the sequence space runs out mid-group) and checks
    /// that the lane head is byte-for-byte what it was — the stored segment is an unheaded orphan,
    /// not a half-published group.
    @Test func throwAfterNonfinalSegmentLeavesOldHeadByteIdentical() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let crypto = HydrangeaCrypto(projectKey: key)
        let oldTip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)

        // Plant a lane head one sequence below the ceiling: the next group gets exactly one more.
        let planted = HydrangeaManifest(
            project: projectRef(), stream: .history, sessionID: nil, branch: "refs/heads/main",
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: UInt64.max - 1,
            branchTipSHA: oldTip, payloadKind: .gitPack, shards: [], createdAtMs: 1)
        let sealed = try planted.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try await store.advanceHead(planted.head(manifestID: sealed.id))
        let digestBefore = try await store.headsDigest(project: projectUUID)

        // A delta big enough to need more than one segment: segment 0 takes UInt64.max, segment 1
        // has nowhere to go.
        try await commitBlobs(
            f, count: 3, bytes: 2 << 20, compressible: false, prefix: "over", seed: 0xBEEF,
            message: "overflowing delta")
        await #expect(throws: HydrangeaProjectHistoryError.sequenceOverflow) {
            _ = try await captureHistory(f, snapshotter(store))
        }

        #expect(try await store.headsDigest(project: projectUUID) == digestBefore)
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        let headKey = HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            writerDeviceID: "host-A")
        #expect(heads[headKey]?.manifestID == sealed.id)
        #expect(heads[headKey]?.snapshotSeq == UInt64.max - 1)
    }

    /// A session's history keeps its origin-safe thin-pack behavior; segmented semantics are for
    /// project lanes only, so a session ID here is refused rather than quietly reinterpreted.
    @Test func projectHistoryProducerRefusesSessionScope() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        await #expect(throws: HydrangeaProjectHistoryError.sessionScoped) {
            _ = try await self.snapshotter(store).snapshotProjectHistoryGroup(
                project: self.projectRef(), sessionID: "sess-1", repoPath: f.repoA,
                ref: "refs/heads/main", ownerDeviceID: "host-A", ownerGeneration: 1)
        }
        await #expect(throws: HydrangeaProjectHistoryError.invalidBranchRef("main")) {
            _ = try await self.captureHistory(f, self.snapshotter(store), ref: "main")
        }
    }

    /// The producer's footprint must track one 2 MiB chunk, never the size of the history it is
    /// capturing — and *does not scale* is a claim about two sizes, so this captures a small
    /// history and a ten-times-larger one through the same code and compares the maxima.
    ///
    /// The witness is ``HydrangeaStreamingInstrumentation``, not peak RSS. `VmHWM` was the witness
    /// here and was wrong twice over: it is process-global, so a sibling test allocating in
    /// parallel was charged to the capture under measurement (this test tripped under load and
    /// passed only in a warmed process), and `/proc` does not exist on Darwin, so the assertion was
    /// silently skipped on half the platforms it was supposed to protect. The counters measure the
    /// claim itself — plaintext bytes alive at once — exactly and identically everywhere.
    @Test func producerMemoryDoesNotScaleWithHistorySize() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let chunk = HydrangeaPayload.maxShardPlaintextBytes

        // Incompressible, so the packs are about as big as the blobs and the two captures really
        // are an order of magnitude apart rather than two piles of zlib.
        try await commitBlobs(
            f, count: 1, bytes: 4 << 20, compressible: false, prefix: "mem-small", seed: 0xD00D,
            message: "small history")
        let (smallOutcome, small) = try await HydrangeaStreamingInstrumentation.measure {
            try await self.captureHistory(f, self.snapshotter(store))
        }
        _ = try captured(smallOutcome)

        // Few, enormous objects on purpose: each lands in a segment of its own, so any producer
        // that held a whole pack — or a whole shard list's plaintext — would show a 20 MiB step.
        let blobBytes = 20 << 20
        let blobs = 2
        try await commitBlobs(
            f, count: blobs, bytes: blobBytes, compressible: false, prefix: "mem", seed: 0xBEEF,
            message: "memory budget")
        let (largeOutcome, large) = try await HydrangeaStreamingInstrumentation.measure {
            try await self.captureHistory(f, self.snapshotter(store))
        }
        let group = try captured(largeOutcome)
        #expect(group.segmentManifestIDs.count >= blobs)

        // The premise: the second capture really did push an order of magnitude more plaintext
        // through. Without this the bound below would be satisfied by a producer that did nothing.
        #expect(large.totalPlaintextBytes > UInt64(32 << 20))
        #expect(large.totalPlaintextBytes > small.totalPlaintextBytes * 5)

        // The claim: identical maxima despite that. `shard(fileURL:)` holds exactly one slice, so
        // once a payload exceeds one chunk the high-water mark is the chunk size, forever.
        #expect(small.maxHeldPlaintextBytes == chunk)
        #expect(large.maxHeldPlaintextBytes == chunk)
        // No pack-sized `Data` was ever allocated: the largest single plaintext is a slice.
        #expect(large.maxPlaintextChunkBytes == chunk)
        #expect(
            large.plaintextChunkCount > small.plaintextChunkCount,
            "the large capture should be more slices, not bigger ones")
    }

    // MARK: - history-branch-index.json

    private func branchCacheURL(_ f: Fixture) -> URL {
        f.storeRoot.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent(HydrangeaHistoryBranchIndex.fileName)
    }

    /// The cache is an accelerator, never an authority: deleted or corrupted, the next capture
    /// rebuilds it by walking the writer's own lane and still produces a delta — the negatives came
    /// from manifests this store holds, not from the file that was destroyed.
    @Test func missingOrCorruptBranchCacheRebuildsFromTheExactLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 2, bytes: 1 << 20, compressible: false, prefix: "base", seed: 0xA11CE,
            message: "base history")
        let full = try captured(try await captureHistory(f, snapshotter(store)))
        #expect(full.coverage == .full)
        try await f.sh(["branch", "side", "main"], in: f.repoA)
        _ = try captured(try await captureHistory(f, snapshotter(store), ref: "refs/heads/side"))

        let cached = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(cached.writers.count == 1)
        #expect(cached.writers[0].branches.map(\.ref) == ["refs/heads/main", "refs/heads/side"])

        for corruption in ["", "{\"v\":1,\"writers\":[", "{\"v\":2,\"writers\":[]}"] {
            try Data(corruption.utf8).write(to: branchCacheURL(f))
            #expect(await store.historyBranchIndex(projectUUID: projectUUID) == nil)
        }
        try FileManager.default.removeItem(at: branchCacheURL(f))
        #expect(await store.historyBranchIndex(projectUUID: projectUUID) == nil)

        try await commitBlobs(
            f, count: 1, bytes: 4096, compressible: true, prefix: "tiny", message: "one small step")
        let delta = try captured(try await captureHistory(f, snapshotter(store)))
        #expect(delta.coverage == .selfContainedDelta)
        // The negatives really applied: a rebuilt-from-lane delta carries the new commit, not the
        // 2 MiB of history the full group already covered.
        #expect(delta.totalCiphertextBytes < full.totalCiphertextBytes / 4)
        #expect(delta.segmentManifestIDs.count == 1)

        let rebuilt = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(rebuilt.writers.count == 1)
        #expect(rebuilt.writers[0].branches.map(\.ref) == ["refs/heads/main", "refs/heads/side"])
        let main = try #require(
            rebuilt.branch(
                ref: "refs/heads/main", writerDeviceID: "host-A", ownerGeneration: 1,
                keyGeneration: 1))
        #expect(main.manifestID == delta.headManifestID)
        #expect(main.tipSHA == delta.branchTipSHA)
        #expect(main.snapshotSeq == delta.lastSnapshotSeq)
    }

    /// One writer's cache entry can never license another writer's negative. A second device
    /// capturing the same repo into the same store starts from nothing — even when the cache is
    /// hand-forged to hand it the first writer's manifest.
    @Test func twoWritersCachesNeverCrossAuthorizeNegatives() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 2, bytes: 1 << 20, compressible: false, prefix: "shared", seed: 0xF00D,
            message: "shared history")

        let a = try captured(try await captureHistory(f, snapshotter(store), device: "host-A"))
        #expect(a.coverage == .full)

        // Forge B a cache entry that names A's manifest and A's tip, alongside A's genuine one. It
        // is well-formed, so it survives decoding and validation — and must still be rejected when
        // the lane it claims is actually inspected.
        let real = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        let forged = real.replacing(
            writer: HydrangeaHistoryBranchIndex.Writer(
                writerDeviceID: "host-B", ownerGeneration: 1, keyGeneration: 1,
                branches: [
                    HydrangeaHistoryBranchIndex.Branch(
                        ref: "refs/heads/main", manifestID: a.headManifestID,
                        tipSHA: a.branchTipSHA, snapshotSeq: a.lastSnapshotSeq)
                ]))
        try await store.replaceHistoryBranchIndex(forged, projectUUID: projectUUID)
        #expect(await store.historyBranchIndex(projectUUID: projectUUID) == (try forged.validated()))

        let b = try captured(try await captureHistory(f, snapshotter(store), device: "host-B"))
        #expect(b.coverage == .full)
        #expect(b.branchTipSHA == a.branchTipSHA)
        // Full means full: B shipped the history itself, it did not ride on A's objects.
        #expect(b.totalCiphertextBytes >= a.totalCiphertextBytes / 2)

        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads.count == 2)
        let cache = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(cache.writers.map(\.writerDeviceID) == ["host-A", "host-B"])
        #expect(
            cache.branch(
                ref: "refs/heads/main", writerDeviceID: "host-B", ownerGeneration: 1,
                keyGeneration: 1)?.manifestID == b.headManifestID)
        #expect(
            cache.branch(
                ref: "refs/heads/main", writerDeviceID: "host-A", ownerGeneration: 1,
                keyGeneration: 1)?.manifestID == a.headManifestID)
    }

    /// A different key generation is a different lane: nothing sealed under the old one may be
    /// extended or negated from the new one.
    @Test func keyGenerationChangeStartsAFullLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        _ = try captured(try await captureHistory(f, snapshotter(store), keyGeneration: 1))
        try await commitBlobs(
            f, count: 1, bytes: 4096, compressible: true, prefix: "gen", message: "next gen")

        let next = try captured(try await captureHistory(f, snapshotter(store), keyGeneration: 2))
        #expect(next.coverage == .full)
        let manifest = try #require(
            await store.manifest(id: next.headManifestID, projectUUID: projectUUID))
        #expect(manifest.keyGeneration == 2)
        #expect(manifest.parentManifest == nil)

        let cache = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(cache.writers.map(\.keyGeneration) == [1, 2])
    }

    /// `reseed` forces a parentless full group on a lane that already has a head, and the sequence
    /// keeps climbing in the same epoch rather than restarting under the old head.
    @Test func reseedProducesParentlessFullGroupAboveTheOldSeq() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let first = try captured(try await captureHistory(f, snapshotter(store)))

        let reseeded = try captured(try await captureHistory(f, snapshotter(store), reseed: true))
        #expect(reseeded.coverage == .full)
        #expect(reseeded.firstSnapshotSeq == first.lastSnapshotSeq + 1)
        let manifest = try #require(
            await store.manifest(id: reseeded.segmentManifestIDs[0], projectUUID: projectUUID))
        #expect(manifest.parentManifest == nil)
        #expect(manifest.historySegment?.coverage == .full)
    }

    /// A reseed severs the chain, so every cache entry that described the severed part has to go
    /// with it. The entries were still *there* — same writer, same generations, sequence below
    /// the new head — and the next capture of a second branch negated against a tip its own chain
    /// no longer contained. The group said `selfContainedDelta`, was not self-contained, and the
    /// pin that rested on it was declared ready: a receiver applying it would be handed a delta
    /// against objects nobody ever sent.
    ///
    /// Two rules close it, and both are exercised here: a `full` group restarts the writer's cache
    /// lane from empty, and a cache entry is trusted only when the same bounded parent walk the
    /// rebuild performs actually reaches it.
    @Test func aReseedRestartsTheBranchCacheRatherThanLeavingSeveredNegatives() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 2, bytes: 1 << 20, compressible: false, prefix: "base", seed: 0xA11CE,
            message: "base history")
        let base = try captured(try await captureHistory(f, snapshotter(store)))
        #expect(base.coverage == .full)

        // A second branch carrying a megabyte that exists nowhere on `main`. That asymmetry is
        // what makes the negatives visible later: a pack that omits it is riding the severed
        // chain, and a pack that carries it is not.
        try await f.sh(["switch", "-q", "-c", "feature", "main"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 1 << 20, compressible: false, prefix: "feat", seed: 0xBEEF,
            message: "feature history")
        let firstFeature = try captured(
            try await captureHistory(f, snapshotter(store), ref: "refs/heads/feature"))
        #expect(firstFeature.coverage == .selfContainedDelta)
        let severedFeatureTip = firstFeature.branchTipSHA
        let preReseed = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(
            preReseed.writers[0].branches.map(\.ref) == ["refs/heads/feature", "refs/heads/main"])

        let reseeded = try captured(
            try await captureHistory(f, snapshotter(store), reseed: true))
        #expect(reseeded.coverage == .full)

        // (a) The lane restarted from empty: the entry describing the severed feature tip is gone
        // rather than sitting below the new head looking valid.
        let restarted = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(restarted.writers[0].branches.map(\.ref) == ["refs/heads/main"])
        #expect(restarted.writers[0].branches[0].tipSHA == reseeded.branchTipSHA)
        #expect(restarted.writers[0].branches[0].manifestID == reseeded.headManifestID)
        #expect(!restarted.writers[0].branches.contains { $0.tipSHA == severedFeatureTip })

        // Move the feature tip so its next capture cannot be answered by the unchanged fast path,
        // and must therefore choose negatives.
        try await f.sh(["switch", "-q", "feature"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 4096, compressible: true, prefix: "tiny",
            message: "one small step on feature")
        let secondFeature = try captured(
            try await captureHistory(f, snapshotter(store), ref: "refs/heads/feature"))
        #expect(secondFeature.coverage == .selfContainedDelta)
        // The reseeded full group covers `main` alone, so a delta on `feature` that is genuinely
        // self-contained has to ship the feature megabyte again. Negating against the severed tip
        // would have shipped only the 4 KiB commit.
        #expect(secondFeature.totalCiphertextBytes > firstFeature.totalCiphertextBytes / 2)

        // And it really is applicable on its own: the reseeded chain alone, into a repository
        // that has never held one of these objects, with both promised tips closed.
        let mainTip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)
        let featureTip = try await f.sh(["rev-parse", "refs/heads/feature"], in: f.repoA)
        let dest = try await emptyDestination(f, named: "dest-after-reseed")
        try await makeRestore(store).applyProjectHistory(
            materializationPin(
                history: secondFeature.headManifestID, seq: secondFeature.lastSnapshotSeq,
                branches: [
                    HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: mainTip),
                    HydrangeaPinnedBranch(ref: "refs/heads/feature", tipSHA: featureTip),
                ], headBranch: "refs/heads/feature"),
            repoPath: dest)
        let traversal = try await f.git.run(
            ["rev-list", "--objects", "--no-object-names", "--missing=print", mainTip, featureTip],
            in: dest)
        #expect(traversal.ok, "\(traversal.stderr)")
        #expect(traversal.stdout.contains("?") == false, "the applied graph is not closed")

        // (b) The cache path and the rebuild path agree, entry for entry, on the same lane. The
        // cache is an accelerator: if it could ever report a lane the walk would not, it would be
        // an authority, which is exactly the bug above.
        let viaCache = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        try FileManager.default.removeItem(at: branchCacheURL(f))
        try await f.sh(["switch", "-q", "-c", "side"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 4096, compressible: true, prefix: "aside",
            message: "forces a rebuild")
        _ = try captured(try await captureHistory(f, snapshotter(store), ref: "refs/heads/side"))
        let viaRebuild = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        #expect(
            viaRebuild.writers[0].branches.filter { $0.ref != "refs/heads/side" }
                == viaCache.writers[0].branches)
    }

    /// Restarting the lane on a `full` group only protects stores this build wrote. A store carried
    /// over from a build without that rule already has the severed entries on disk, and they pass
    /// every field check: right writer, right generations, sequence below the head, a real manifest
    /// ID and a real tip. Only reachability tells them apart from a live entry — which is why
    /// validity is decided by the same bounded parent walk the rebuild performs, not by the fields.
    @Test func aSeveredCacheEntryLeftByAnEarlierBuildIsNotTrusted() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 2, bytes: 1 << 20, compressible: false, prefix: "base", seed: 0x5EED,
            message: "base history")
        _ = try captured(try await captureHistory(f, snapshotter(store)))

        try await f.sh(["switch", "-q", "-c", "feature", "main"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 1 << 20, compressible: false, prefix: "feat", seed: 0xF00D,
            message: "feature history")
        let firstFeature = try captured(
            try await captureHistory(f, snapshotter(store), ref: "refs/heads/feature"))
        let severed = try #require(
            (await store.historyBranchIndex(projectUUID: projectUUID))?.branch(
                ref: "refs/heads/feature", writerDeviceID: "host-A", ownerGeneration: 1,
                keyGeneration: 1))
        #expect(severed.tipSHA == firstFeature.branchTipSHA)

        // Reseed `main`. The new chain covers `main` alone: the feature megabyte is in no manifest
        // the lane still reaches, so a delta negated against the severed tip cannot be applied.
        _ = try captured(try await captureHistory(f, snapshotter(store), reseed: true))

        // Now put the severed entry back exactly as an older build would have left it.
        let restarted = try #require(await store.historyBranchIndex(projectUUID: projectUUID))
        try await store.replaceHistoryBranchIndex(
            restarted.replacing(
                writer: try #require(restarted.writers.first).replacing(branch: severed)),
            projectUUID: projectUUID)
        #expect(
            await store.historyBranchIndex(projectUUID: projectUUID)?.branch(
                ref: "refs/heads/feature", writerDeviceID: "host-A", ownerGeneration: 1,
                keyGeneration: 1) == severed)

        try await f.sh(["switch", "-q", "feature"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 4096, compressible: true, prefix: "tiny",
            message: "one small step on feature")
        let nextFeature = try captured(
            try await captureHistory(f, snapshotter(store), ref: "refs/heads/feature"))
        #expect(nextFeature.coverage == .selfContainedDelta)
        // Trusting the stale entry would have shipped the 4 KiB commit alone; refusing it re-ships
        // the megabyte the reseeded chain no longer carries.
        #expect(nextFeature.totalCiphertextBytes > firstFeature.totalCiphertextBytes / 2)

        let mainTip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)
        let dest = try await emptyDestination(f, named: "dest-after-upgrade")
        try await makeRestore(store).applyProjectHistory(
            materializationPin(
                history: nextFeature.headManifestID, seq: nextFeature.lastSnapshotSeq,
                branches: [
                    HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: mainTip),
                    HydrangeaPinnedBranch(
                        ref: "refs/heads/feature", tipSHA: nextFeature.branchTipSHA),
                ], headBranch: "refs/heads/feature"),
            repoPath: dest)
        let traversal = try await f.git.run(
            ["rev-list", "--objects", "--no-object-names", "--missing=print", mainTip,
             nextFeature.branchTipSHA], in: dest)
        #expect(traversal.ok, "\(traversal.stderr)")
        #expect(
            traversal.stdout.contains("?") == false,
            "a severed cache entry from an earlier build licensed an unreachable negative")
    }

    // MARK: - Receiver validation of a pinned project history

    /// A stand-in tip: `validateHistorySegments` compares refs and tips for agreement and never
    /// resolves them, so a structural test wants a value that is obviously not a real commit.
    private static let tipA = String(repeating: "a", count: 40)
    private static let tipB = String(repeating: "b", count: 40)

    private func pinnedHead(
        _ manifestID: String, stream: HydrangeaStreamKind = .history, writer: String = "host-A",
        generation: UInt64 = 1, seq: UInt64 = 1, keyGeneration: UInt64? = nil
    ) -> HydrangeaPinnedHead {
        HydrangeaPinnedHead(
            projectUUID: projectUUID, stream: stream, writerDeviceID: writer,
            manifestID: manifestID, ownerGeneration: generation, snapshotSeq: seq,
            keyGeneration: keyGeneration)
    }

    private func materializationPin(
        history: String, seq: UInt64 = 1, writer: String = "host-A", generation: UInt64 = 1,
        keyGeneration: UInt64? = nil, branches: [HydrangeaPinnedBranch],
        headBranch: String = "refs/heads/main"
    ) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: projectUUID,
            history: pinnedHead(
                history, writer: writer, generation: generation, seq: seq,
                keyGeneration: keyGeneration),
            rootCheckout: pinnedHead(
                "root-\(history)", stream: .worktreeSnapshot, writer: writer,
                generation: generation, seq: seq, keyGeneration: keyGeneration),
            branches: branches, headBranch: headBranch,
            headTipSHA: branches.first?.tipSHA ?? Self.tipA)
    }

    /// A destination that holds nothing at all — the honest shape of a member materializing a
    /// project it has never seen, and the only place a self-containment claim can be tested,
    /// since a clone of the origin would supply the very objects a broken group omitted.
    private func emptyDestination(_ f: Fixture, named name: String) async throws -> String {
        let path = f.root.appendingPathComponent(name, isDirectory: true).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: path)
        try await f.sh(["config", "user.name", "Empty"], in: path)
        try await f.sh(["config", "user.email", "empty@test.local"], in: path)
        try await f.sh(["config", "commit.gpgsign", "false"], in: path)
        return path
    }

    @discardableResult
    private func plant(
        _ manifest: HydrangeaManifest, in store: HydrangeaShardStore
    ) async throws -> String {
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return sealed.id
    }

    /// One entry of a closure, built to order.
    ///
    /// `validateHistorySegments` takes `(id, manifest)` pairs and treats the id purely as the
    /// link target its successor must name — it never re-derives it from the manifest. That is
    /// what makes missing, duplicated and reordered segments testable as pure structure, with no
    /// store, no sealing and no walk to stage them.
    private func laneEntry(
        _ id: String, seq: UInt64, capture: String, index: UInt32, count: UInt32,
        coverage: HydrangeaHistoryCoverage = .full, parent: String? = nil,
        branch: String? = "refs/heads/main", tip: String? = HydrangeaSnapshotRestoreTests.tipA,
        writer: String = "host-A", generation: UInt64 = 1, keyGeneration: UInt64? = nil,
        sessionID: String? = nil, payload: HydrangeaPayloadKind = .gitPack,
        marked: Bool = true, project: UUID? = nil
    ) -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: project ?? projectUUID, localOnly: false), stream: .history,
            sessionID: sessionID, branch: branch, ownerDeviceID: writer,
            ownerGeneration: generation, snapshotSeq: seq, parentManifest: parent,
            branchTipSHA: tip, payloadKind: payload, shards: [], createdAtMs: seq,
            keyGeneration: keyGeneration,
            historySegment: marked
                ? HydrangeaHistorySegment(
                    captureID: capture, index: index, count: count, coverage: coverage)
                : nil)
        return (id: id, manifest: manifest)
    }

    private func validationError(
        _ entries: [(id: String, manifest: HydrangeaManifest)], pin: HydrangeaMaterializationPin
    ) -> HydrangeaRestoreError? {
        do {
            _ = try HydrangeaRestore.validateHistorySegments(entries, pin: pin)
            return nil
        } catch let error as HydrangeaRestoreError {
            return error
        } catch {
            Issue.record("expected a HydrangeaRestoreError, got \(error)")
            return nil
        }
    }

    private func isInvalidSegments(_ error: HydrangeaRestoreError?) -> Bool {
        guard let error else { return false }
        if case .invalidHistorySegments = error { return true }
        return false
    }

    /// The headline of the receiver side: a full group and a self-contained delta on a second
    /// branch, applied into a repository that has never held a single one of these objects, with
    /// both promised tips reachable afterwards.
    ///
    /// The destination is `git init` rather than a clone on purpose — a clone would already hold
    /// everything the delta legitimately omits, so it could not tell a self-contained delta from
    /// a thin one. Connectivity is then re-asked here, independently of the check the restore
    /// makes internally, so the test fails on a genuinely incomplete graph and not merely on the
    /// implementation agreeing with itself.
    @Test func aPreparedFullGroupAndCurrentBranchDeltaApplyIntoAnEmptyRepository() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 3, bytes: 512 << 10, compressible: false, prefix: "hist", seed: 0x1234,
            message: "project history")

        let mainTip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)

        try await f.sh(["checkout", "-q", "-b", "work"], in: f.repoA)
        try await commitBlobs(
            f, count: 1, bytes: 256 << 10, compressible: false, prefix: "wip", seed: 0x99,
            message: "work in progress")
        let workTip = try await f.sh(["rev-parse", "refs/heads/work"], in: f.repoA)
        let prepared = try prepared(try await prepareHistory(
            f, store: store, refs: ["refs/heads/main", "refs/heads/work"], budget: budget()))
        #expect(prepared.groups.map(\.coverage) == [.full, .selfContainedDelta])
        let fullFirst = try #require(prepared.groups[0].segmentManifestIDs.first)
        let fullLast = try #require(prepared.groups[0].segmentManifestIDs.last)
        let deltaFirst = try #require(prepared.groups[1].segmentManifestIDs.first)
        #expect(try #require(await store.manifest(
            id: fullFirst, projectUUID: projectUUID)).parentManifest == nil)
        #expect(try #require(await store.manifest(
            id: deltaFirst, projectUUID: projectUUID)).parentManifest == fullLast)
        #expect(await store.writerHeads(projectUUID: projectUUID).isEmpty)

        let pin = materializationPin(
            history: prepared.head.manifestID, seq: prepared.head.snapshotSeq,
            branches: [
                HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: mainTip),
                HydrangeaPinnedBranch(ref: "refs/heads/work", tipSHA: workTip),
            ], headBranch: "refs/heads/work")

        let dest = try await emptyDestination(f, named: "dest-pinned")
        try await makeRestore(store).applyProjectHistory(pin, repoPath: dest)

        for tip in [mainTip, workTip] {
            let present = try await f.git.run(["cat-file", "-e", "\(tip)^{commit}"], in: dest)
            #expect(present.ok, "tip \(tip) did not survive the restore")
        }
        let traversal = try await f.git.run(
            ["rev-list", "--objects", "--no-object-names", "--missing=print", mainTip, workTip],
            in: dest)
        #expect(traversal.ok, "\(traversal.stderr)")
        #expect(traversal.stdout.contains("?") == false, "the applied graph is not closed")
    }

    /// The fail-closed preflight cannot see this one coming: `missingShards` asks the file system
    /// whether a blob is *there*, while reading one authenticates it. A shard that rotted in
    /// place therefore passes the audit and detonates midstream, with a prefix of the pack already
    /// inside `index-pack`'s stdin — which is exactly the case that must leave nothing behind.
    @Test func aCorruptShardMidstreamFailsTheApplyAndLeavesNoPackBehind() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await commitBlobs(
            f, count: 1, bytes: 3 << 20, compressible: false, prefix: "rot", seed: 0x5A5A,
            message: "history that needs two shards")

        let group = try captured(try await captureHistory(f, snapshotter(store)))
        let head = try #require(
            await store.manifest(id: group.headManifestID, projectUUID: projectUUID))
        #expect(head.shards.count >= 2, "need a multi-shard segment to fail midstream")
        let victim = head.shards[1].id

        let blob = projectDir(f).appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(victim.prefix(2)), isDirectory: true)
            .appendingPathComponent(victim)
        #expect(FileManager.default.fileExists(atPath: blob.path))
        try Data(repeating: 0x00, count: 4096).write(to: blob)

        let tip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)
        let pin = materializationPin(
            history: group.headManifestID, seq: group.lastSnapshotSeq,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)])
        let dest = try await emptyDestination(f, named: "dest-rot")

        await #expect(throws: HydrangeaRestoreError.missingShard(victim)) {
            try await self.makeRestore(store).applyProjectHistory(pin, repoPath: dest)
        }

        // The child was torn down mid-pack, so it never finished an index: the destination is as
        // empty as it started rather than holding a truncated fragment of the history.
        let present = try await f.git.run(["cat-file", "-e", "\(tip)^{commit}"], in: dest)
        #expect(present.ok == false)
    }

    /// Segment bookkeeping, tested where it is decidable: a group is complete, in order, and
    /// counted, or it is refused.
    @Test func missingDuplicatedOrReorderedSegmentsAreRefused() async throws {
        let pin = materializationPin(
            history: "head",
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA)])

        // One segment claiming to be one of two: the missing half might carry anything.
        #expect(
            isInvalidSegments(
                validationError(
                    [laneEntry("s0", seq: 1, capture: "cap", index: 0, count: 2)], pin: pin)))

        // The same index twice — a duplicate, not a group of two.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry("s0", seq: 1, capture: "cap", index: 0, count: 2),
                        laneEntry("s0-again", seq: 2, capture: "cap", index: 0, count: 2, parent: "s0"),
                    ], pin: pin)))

        // Present, complete, and in the wrong order.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry("s1", seq: 1, capture: "cap", index: 1, count: 2),
                        laneEntry("s0", seq: 2, capture: "cap", index: 0, count: 2, parent: "s1"),
                    ], pin: pin)))

        // A capture that comes back after its group closed is two interleaved groups wearing one
        // name, never a single longer one.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry("a0", seq: 1, capture: "cap-a", index: 0, count: 1),
                        laneEntry(
                            "b0", seq: 2, capture: "cap-b", index: 0, count: 1,
                            coverage: .selfContainedDelta, parent: "a0"),
                        laneEntry(
                            "a1", seq: 3, capture: "cap-a", index: 0, count: 1,
                            coverage: .selfContainedDelta, parent: "b0"),
                    ], pin: pin)))
    }

    /// Everything else the receiver refuses to take on trust: a group whose segments disagree
    /// about what they are, a link that does not hold, and a manifest that is simply not on the
    /// lane the pin addresses.
    @Test func inconsistentGroupFieldsAndOffLaneManifestsAreRefused() async throws {
        let pin = materializationPin(
            history: "head",
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA)])
        func pair(
            _ mutate: (inout (id: String, manifest: HydrangeaManifest)) -> Void
        ) -> [(id: String, manifest: HydrangeaManifest)] {
            let first = laneEntry("g0", seq: 1, capture: "cap", index: 0, count: 2)
            var second = laneEntry(
                "g1", seq: 2, capture: "cap", index: 1, count: 2, parent: "g0")
            mutate(&second)
            return [first, second]
        }

        // Segments of one group must agree on what the group *is*.
        #expect(isInvalidSegments(validationError(pair { $0.manifest.historySegment =
            HydrangeaHistorySegment(captureID: "cap", index: 1, count: 3, coverage: .full) },
            pin: pin)))
        #expect(isInvalidSegments(validationError(pair { $0.manifest.historySegment =
            HydrangeaHistorySegment(
                captureID: "cap", index: 1, count: 2, coverage: .selfContainedDelta) },
            pin: pin)))
        #expect(isInvalidSegments(validationError(pair { $0.manifest.branchTipSHA = Self.tipB },
            pin: pin)))
        #expect(isInvalidSegments(validationError(pair { $0.manifest.branch = "refs/heads/other" },
            pin: pin)))
        // Adjacency and linkage inside a group.
        #expect(isInvalidSegments(validationError(pair { $0.manifest.snapshotSeq = 3 }, pin: pin)))
        #expect(
            isInvalidSegments(validationError(pair { $0.manifest.parentManifest = "elsewhere" },
                pin: pin)))
        // An anchor with no ref or tip names nothing the pin could be checked against.
        #expect(
            isInvalidSegments(
                validationError(
                    [laneEntry("g0", seq: 1, capture: "cap", index: 0, count: 1, tip: nil)],
                    pin: pin)))

        // The base of a closure is the one thing that cannot lean on anything else.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry(
                            "d0", seq: 1, capture: "cap", index: 0, count: 1,
                            coverage: .selfContainedDelta)
                    ], pin: pin)))
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry(
                            "d0", seq: 1, capture: "cap", index: 0, count: 1, parent: "unseen")
                    ], pin: pin)))
        // ...and a full reseed *inside* a closure would silently discard the groups before it.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry("a0", seq: 1, capture: "cap-a", index: 0, count: 1),
                        laneEntry(
                            "b0", seq: 2, capture: "cap-b", index: 0, count: 1, parent: "a0"),
                    ], pin: pin)))

        // Off-lane manifests. The pin addresses one writer's lane, and nothing else may ride in
        // on it — a foreign writer, epoch, key generation, session or project is refused even
        // though each of these would otherwise form a perfectly well-shaped group.
        func offLane(
            _ entry: (id: String, manifest: HydrangeaManifest)
        ) -> HydrangeaRestoreError? {
            validationError([entry], pin: pin)
        }
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry("x", seq: 1, capture: "c", index: 0, count: 1, writer: "host-B"))))
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry("x", seq: 1, capture: "c", index: 0, count: 1, generation: 2))))
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry("x", seq: 1, capture: "c", index: 0, count: 1, keyGeneration: 2))))
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry(
                        "x", seq: 1, capture: "c", index: 0, count: 1, sessionID: "sess-1"))))
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry("x", seq: 1, capture: "c", index: 0, count: 1, project: UUID()))))
        #expect(
            isInvalidSegments(
                offLane(
                    laneEntry(
                        "x", seq: 1, capture: "c", index: 0, count: 1,
                        payload: .jsonlSegment))))
        // A position that does not advance means the walk is not a chain.
        #expect(
            isInvalidSegments(
                validationError(
                    [
                        laneEntry("a0", seq: 1, capture: "cap-a", index: 0, count: 1),
                        laneEntry(
                            "b0", seq: 1, capture: "cap-b", index: 0, count: 1,
                            coverage: .selfContainedDelta, parent: "a0"),
                    ], pin: pin)))
        #expect(isInvalidSegments(validationError([], pin: pin)))

        // The positive control, and the normalization it depends on: an absent key generation is
        // generation 1, so a nil-keyed manifest satisfies a pin that says 1 out loud.
        let explicit = materializationPin(
            history: "head", keyGeneration: 1,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA)])
        let groups = try HydrangeaRestore.validateHistorySegments(
            [
                laneEntry("a0", seq: 1, capture: "cap-a", index: 0, count: 2),
                laneEntry("a1", seq: 2, capture: "cap-a", index: 1, count: 2, parent: "a0"),
                laneEntry(
                    "b0", seq: 3, capture: "cap-b", index: 0, count: 1,
                    coverage: .selfContainedDelta, parent: "a1"),
            ], pin: explicit)
        #expect(groups.map(\.count) == [2, 1])
        #expect(groups[0].map(\.id) == ["a0", "a1"])
        #expect(groups[1][0].segment.coverage == .selfContainedDelta)
    }

    /// The reason `validateHistorySegments` decides from manifests alone rather than from what
    /// the repository can be talked into accepting.
    ///
    /// A marker-less base is a legacy manifest whose pack may negate objects only the origin
    /// held. Here the destination is a clone that *does* hold them, so `index-pack` would swallow
    /// every byte and the restore would look like a success — right up until this member relayed
    /// the same closure to someone who had nothing. The claim is refused for what it fails to
    /// prove, not for what it happens to fail at.
    @Test func anUnmarkedBaseIsRefusedEvenWhereTheDestinationAlreadyHoldsTheObjects() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await cloneReceiver(f)

        let group = try captured(try await captureHistory(f, snapshotter(store)))
        #expect(group.segmentManifestIDs.count == 1)
        let real = try #require(
            await store.manifest(id: group.headManifestID, projectUUID: projectUUID))

        // The same capture, stripped of its marker: byte-identical pack, no self-containment
        // claim.
        var legacy = real
        legacy.historySegment = nil
        let legacyID = try await plant(legacy, in: store)

        // An impeccable delta on top of it — well-formed in every way this closure can check,
        // which is the point: the flaw is underneath it.
        var delta = real
        delta.parentManifest = legacyID
        delta.snapshotSeq = real.snapshotSeq + 1
        delta.historySegment = HydrangeaHistorySegment(
            captureID: "cap-after-legacy", index: 0, count: 1, coverage: .selfContainedDelta)
        let deltaID = try await plant(delta, in: store)

        let tip = try #require(real.branchTipSHA)
        let pin = materializationPin(
            history: deltaID, seq: delta.snapshotSeq,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)])

        // The clone already has every object, so nothing about git would object.
        let alreadyHere = try await f.git.run(["cat-file", "-e", "\(tip)^{commit}"], in: f.repoB)
        #expect(alreadyHere.ok)
        await #expect(throws: HydrangeaRestoreError.incompleteHistoryBase) {
            try await self.makeRestore(store).applyProjectHistory(pin, repoPath: f.repoB)
        }
    }

    /// The receiver's half of the bounded-memory claim, and the mirror of
    /// ``producerMemoryDoesNotScaleWithHistorySize()``: a small restore and a ten-times-larger one
    /// hold the same maximum. Streaming shard-by-shard into `index-pack --stdin` is the only shape
    /// that holds this — assembling a segment's payload, or writing a temporary pack, would step by
    /// the size of the pack.
    ///
    /// Counters rather than peak RSS, for the reasons the producer test records. They also reach
    /// one step further than RSS ever could: `maxPumpBufferedBytes` is the Git stdin pump's own
    /// high-water mark, so "the decrypted chunk is not re-accumulated on its way to the child" is
    /// asserted rather than assumed.
    @Test func restoreMemoryDoesNotScaleWithHistorySize() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let chunk = HydrangeaPayload.maxShardPlaintextBytes

        try await commitBlobs(
            f, count: 1, bytes: 4 << 20, compressible: false, prefix: "rmem-small", seed: 0xBEAD,
            message: "small restore")
        let smallGroup = try captured(try await captureHistory(f, snapshotter(store)))
        let smallTip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)
        let smallPin = materializationPin(
            history: smallGroup.headManifestID, seq: smallGroup.lastSnapshotSeq,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: smallTip)])
        let smallDest = try await emptyDestination(f, named: "dest-mem-small")

        let blobBytes = 20 << 20
        let blobs = 2
        try await commitBlobs(
            f, count: blobs, bytes: blobBytes, compressible: false, prefix: "rmem", seed: 0xD1CE,
            message: "restore memory budget")
        let group = try captured(try await captureHistory(f, snapshotter(store)))
        let tip = try await f.sh(["rev-parse", "refs/heads/main"], in: f.repoA)
        let pin = materializationPin(
            history: group.headManifestID, seq: group.lastSnapshotSeq,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)])
        let dest = try await emptyDestination(f, named: "dest-mem")

        let (_, small) = try await HydrangeaStreamingInstrumentation.measure {
            try await self.makeRestore(store).applyProjectHistory(smallPin, repoPath: smallDest)
        }
        let (_, large) = try await HydrangeaStreamingInstrumentation.measure {
            try await self.makeRestore(store).applyProjectHistory(pin, repoPath: dest)
        }

        let present = try await f.git.run(["cat-file", "-e", "\(tip)^{commit}"], in: dest)
        #expect(present.ok)

        // The premise, then the claim — the same pair the producer test makes. Shards are cut at
        // content-defined boundaries, so the bound is the shard limit rather than one exact size.
        #expect(large.totalPlaintextBytes > UInt64(32 << 20))
        #expect(large.totalPlaintextBytes > small.totalPlaintextBytes * 5)
        #expect(small.maxHeldPlaintextBytes <= chunk)
        #expect(large.maxHeldPlaintextBytes <= chunk)
        #expect(large.maxPlaintextChunkBytes <= chunk)
        // Nothing re-accumulated between the shard walk and the child: the pump is capacity one,
        // and the largest thing it ever parked is one decrypted shard.
        #expect(large.maxPumpBufferedBytes <= chunk)
        #expect(large.maxPumpBufferedBytes == large.maxPlaintextChunkBytes)
    }

    // MARK: - Streaming stdin: the idle deadline and shard-granular cancellation

    /// The bound `runStreamingInput` applies is *idle*, not total: a producer that keeps making
    /// progress may outlive it many times over. This one streams for five windows' worth of time
    /// and must still succeed — under the old total bound, which is what a restore fetching a large
    /// pack across a slow mesh actually hit, it would have been killed as a timeout at 1 s.
    @Test func steadyStreamingProgressOutlivesTheIdleTimeout() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let window = 1.0
        let writes = 10
        let gap: UInt64 = 200_000_000  // comfortably inside the window, ten times over its total
        let started = DispatchTime.now()
        let result = try await f.git.runStreamingInput(
            ["hash-object", "-w", "--stdin"], in: f.repoA, timeout: window
        ) { sink in
            for _ in 0..<writes {
                try await Task.sleep(nanoseconds: gap)
                try await sink.write(Data(repeating: 0x61, count: 16 << 10))
            }
        }
        let elapsed = Self.secondsSince(started)

        #expect(result.ok)
        #expect(
            elapsed > window,
            "the point of this case is a run longer than its own timeout; it took \(elapsed)s")
        // The whole stream really did arrive: git hashed every byte, not a truncated prefix.
        #expect(
            result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).count == 40)
    }

    /// The other half of the same bound: a producer that stops making progress *is* caught, and in
    /// about a window rather than whenever the child happens to give up. The child here never reads
    /// its stdin at all, so the producer parks inside `write(2)` on a full pipe — the exact shape of
    /// the hang this exists to detect, and one only the abort self-pipe can unwind.
    @Test func aChildThatStopsReadingTripsTheIdleTimeout() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let window = 0.6
        // `sleep` and not a shell running one: a shell would fork the sleep, and an orphaned
        // grandchild holding the inherited pipes is a *different* hang (the one the abort signal
        // and the bounded drains cover). This case is about the deadline itself.
        let stubborn = GitRunner(executable: "/bin/sleep")
        let started = DispatchTime.now()
        var caught: Error?
        do {
            // Far more than any pipe buffer, handed to a child that will never read a byte of it.
            _ = try await stubborn.runStreamingInput(
                ["30"], in: f.repoA, timeout: window
            ) { sink in
                try await sink.write(Data(repeating: 0x62, count: 8 << 20))
            }
        } catch {
            caught = error
        }
        let elapsed = Self.secondsSince(started)

        guard case .timedOut(_, let seconds)? = caught as? GitError else {
            Issue.record("expected a timeout, got \(String(describing: caught))")
            return
        }
        #expect(seconds == window)
        // Bounded by the window and the teardown, not by the child's own 30 s sleep.
        #expect(elapsed < 15, "the stall took \(elapsed)s to surface")
    }

    /// Sharding a multi-gigabyte pack is minutes of work, so a capture the caller has abandoned
    /// must stop at the next shard boundary rather than seal and store its way to the end of a file
    /// nobody is waiting for. The file here is far more slices than the walk can reach before the
    /// cancellation lands, and the last one must never be stored.
    @Test func shardingAFileStopsAtAShardBoundaryWhenCancelled() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let crypto = HydrangeaCrypto(projectKey: key)
        let slices = 48
        let url = try Self.writeSlicedFile(
            at: f.root.appendingPathComponent("cancel-source.bin"), slices: slices)

        // The AEAD is deterministic, so both ends of the walk are addressable before it starts.
        let firstID = try crypto.seal(Self.distinctSlice(0)).id
        let lastID = try crypto.seal(Self.distinctSlice(slices - 1)).id

        let uuid = projectUUID
        let walk = Task {
            try await HydrangeaPayload.shard(
                fileURL: url, projectUUID: uuid, crypto: crypto, store: store)
        }
        // Cancel once the walk is demonstrably under way, so this is about stopping it mid-file
        // rather than about never starting it.
        while await store.shard(id: firstID, projectUUID: uuid) == nil {
            try await Task.sleep(nanoseconds: 500_000)
        }
        walk.cancel()

        await #expect(throws: CancellationError.self) { _ = try await walk.value }
        #expect(await store.shard(id: lastID, projectUUID: uuid) == nil)
    }

    /// The restore-side mirror: `decryptedChunks` re-checks cancellation at every shard, so a
    /// restore that is given up on stops between shards instead of walking the whole payload.
    ///
    /// The consumer parks *without* throwing and is released only after the cancellation lands, so
    /// the walk's own check — not a `consume` that happened to fail — is the thing under test.
    @Test func decryptedChunksStopsAtAShardBoundaryWhenCancelled() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let crypto = HydrangeaCrypto(projectKey: key)
        let refs = try await HydrangeaPayload.shard(
            randomish(3 * HydrangeaPayload.maxShardPlaintextBytes, seed: 0xC0FFEE),
            projectUUID: projectUUID, crypto: crypto, store: store)
        #expect(refs.count >= 3)

        let gate = ChunkGate()
        let uuid = projectUUID
        let walk = Task {
            try await HydrangeaPayload.decryptedChunks(
                refs, projectUUID: uuid, crypto: crypto, store: store
            ) { _ in
                await gate.announce()
                await gate.waitForRelease()
            }
        }
        await gate.waitForFirstChunk()
        walk.cancel()
        await gate.release()

        await #expect(throws: CancellationError.self) { try await walk.value }
        #expect(await gate.chunks == 1, "the walk should not have reached a second shard")
    }

    /// A one-shot rendezvous for the cancellation cases: the walk announces a chunk and parks until
    /// the test releases it, so "cancel between shard 1 and shard 2" is a hand-off rather than a
    /// sleep long enough to probably work.
    private actor ChunkGate {
        private var firstWaiter: CheckedContinuation<Void, Never>?
        private var arrived = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private(set) var chunks = 0

        func announce() {
            chunks += 1
            arrived = true
            firstWaiter?.resume()
            firstWaiter = nil
        }

        func waitForFirstChunk() async {
            if arrived { return }
            await withCheckedContinuation { firstWaiter = $0 }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters = []
            for waiter in waiters { waiter.resume() }
        }

        func waitForRelease() async {
            if released { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    /// Slice `index` of the synthetic file below: exactly one shard's plaintext, and distinct from
    /// every other slice so the deterministic AEAD gives each one its own shard ID. A run of one
    /// byte holds no content-defined cut point, so the chunker slices it at the shard limit.
    private static func distinctSlice(_ index: Int) -> Data {
        var slice = Data(
            repeating: UInt8(index & 0xFF), count: HydrangeaPayload.maxShardPlaintextBytes)
        withUnsafeBytes(of: UInt64(index).bigEndian) { slice.replaceSubrange(0..<8, with: $0) }
        return slice
    }

    /// Write `slices` shard-sized slices, one at a time, so the fixture costs one slice of memory
    /// rather than the size of the file it is producing.
    private static func writeSlicedFile(at url: URL, slices: Int) throws -> URL {
        try distinctSlice(0).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for index in 1..<slices { try handle.write(contentsOf: distinctSlice(index)) }
        return url
    }

    private static func secondsSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    // MARK: - The project root checkout (nil-session worktreeSnapshot)

    /// The root lane's stored key for one writer. Every head assertion below is about this exact
    /// coordinate — `(project, worktreeSnapshot, nil session)` discriminated by the writing
    /// device — because the bare stream key is shared by every device that holds the project.
    private func rootStoredKey(
        writer: String = "host-A", project: UUID? = nil
    ) -> HydrangeaStoredHeadKey {
        HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: project ?? projectUUID, stream: .worktreeSnapshot, sessionID: nil),
            writerDeviceID: writer)
    }

    /// The root lane's anchor ref, spelled out here rather than derived, so a rename of the
    /// component has to be made deliberately in two places.
    private func rootAnchorRef(_ leaf: HydrangeaAnchorRefLeaf, project: UUID? = nil) -> String {
        "refs/nucleic/carbon/root-checkout/\((project ?? projectUUID).uuidString)/\(leaf.rawValue)"
    }

    private func captureRoot(
        _ f: Fixture, _ snapshotter: HydrangeaSnapshotter, at rootPath: String? = nil,
        project: UUID? = nil, device: String = "host-A", generation: UInt64 = 1,
        keyGeneration: UInt64? = nil
    ) async throws -> HydrangeaSnapshotter.RootCheckoutOutcome {
        try await snapshotter.captureStableRootCheckout(
            project: .init(uuid: project ?? projectUUID, localOnly: false),
            rootPath: rootPath ?? f.repoA, ownerDeviceID: device, ownerGeneration: generation,
            keyGeneration: keyGeneration)
    }

    private func capturedRoot(
        _ outcome: HydrangeaSnapshotter.RootCheckoutOutcome
    ) throws -> HydrangeaSnapshotter.RootCheckout {
        guard case .captured(let root) = outcome else {
            Issue.record("expected a captured root checkout, got \(outcome)")
            throw HydrangeaRestoreError.missingManifest("root-checkout")
        }
        return root
    }

    /// The typed refusal a root capture produced, or nil when it did not refuse at all.
    private func rootRefusal(
        _ body: () async throws -> Void
    ) async -> HydrangeaProjectCaptureError.Ineligibility? {
        do {
            try await body()
            return nil
        } catch let error as HydrangeaProjectCaptureError {
            guard case .ineligible(let why) = error else {
                Issue.record("expected an ineligibility, got \(error)")
                return nil
            }
            return why
        } catch {
            Issue.record("expected a HydrangeaProjectCaptureError, got \(error)")
            return nil
        }
    }

    /// The four states an exact root capture has to tell apart, in the project's own checkout:
    /// staged-new, unstaged-modified, untracked, and a tracked file gone from disk but still in
    /// the index. Any capture that collapses the index and the working tree into one loses at
    /// least two of them.
    private func dirtyRoot(_ f: Fixture) async throws {
        try f.write("staged.txt", "staged at the root\n", in: f.repoA)
        try await f.sh(["add", "staged.txt"], in: f.repoA)
        try f.write("README.md", "hello hydrangea — modified, unstaged\n", in: f.repoA)
        try f.write("untracked.txt", "never added\n", in: f.repoA)
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: f.repoA).appendingPathComponent("doomed.txt"))
    }

    /// `main` and `other` with one file each side changed, so every mid-step operation below
    /// conflicts on demand instead of completing.
    @discardableResult
    private func forkConflictingBranches(_ f: Fixture) async throws -> String {
        try f.write("c.txt", "base\n", in: f.repoA)
        try await f.sh(["add", "-A"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "conflict base"], in: f.repoA)
        let base = try await f.sh(["rev-parse", "HEAD"], in: f.repoA)
        try await f.sh(["switch", "-q", "-c", "other"], in: f.repoA)
        try f.write("c.txt", "theirs\n", in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-qam", "theirs"], in: f.repoA)
        try await f.sh(["switch", "-q", "main"], in: f.repoA)
        try f.write("c.txt", "ours\n", in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-qam", "ours"], in: f.repoA)
        return base
    }

    /// Run a command expected to stop mid-operation. The failure *is* the fixture, so a
    /// non-zero status is accepted and only an unexpected success is worth reporting.
    private func expectConflict(_ args: [String], in path: String, _ f: Fixture) async throws {
        let result = try await f.git.run(args, in: path)
        #expect(result.ok == false, "`git \(args.joined(separator: " "))` was meant to conflict")
    }

    /// The headline of the lane: one capture records *both* trees under the writing device's own
    /// key, anchors both commits under the project's UUID, and changes nothing a person can see.
    @Test func aRootCaptureRecordsBothTreesUnderTheWritersOwnLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        try await dirtyRoot(f)
        let tip = try await f.sh(["rev-parse", "HEAD"], in: f.repoA)
        let before = try await f.fingerprint(of: f.repoA, branch: "main")

        let root = try capturedRoot(try await captureRoot(f, snap))
        let manifest = try #require(
            await store.manifest(id: root.manifestID, projectUUID: projectUUID))
        #expect(manifest.stream == .worktreeSnapshot)
        #expect(manifest.sessionID == nil)
        // The root lane stores the SHORT branch name, exactly as `symbolic-ref --short` reported
        // it. Only project *history* stores a full `refs/heads/...` ref.
        #expect(manifest.branch == "main")
        #expect(manifest.branchTipSHA == tip)
        #expect(manifest.parentManifest == nil)  // nothing to chain onto yet
        #expect(manifest.ownerDeviceID == "host-A")
        #expect(manifest.snapshotSeq == 1)
        // Two trees, and genuinely two: the index holds `staged.txt` and still holds
        // `doomed.txt`, while the working tree holds `untracked.txt` and has lost `doomed.txt`.
        #expect(manifest.worktreeTreeSHA != nil)
        #expect(manifest.indexTreeSHA != nil)
        #expect(manifest.worktreeTreeSHA != manifest.indexTreeSHA)
        #expect(root.branch == "main")
        #expect(root.tipSHA == tip)

        // Published on the writer-discriminated key, and on no other. A head written to the bare
        // key would be a second device's capture waiting to overwrite this one.
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[rootStoredKey()]?.manifestID == root.manifestID)
        #expect(HydrangeaStoredHeadKey(head: root.head) == rootStoredKey())
        #expect(heads[HydrangeaStoredHeadKey(streamKey: root.head.key, writerDeviceID: nil)] == nil)

        // Both anchor commits are reachable under the project's own UUID scope, which is what
        // keeps the pack's bases alive against the repository's own `git gc`.
        let wtAnchor = try await refValue(rootAnchorRef(.wt), in: f.repoA, git: f.git)
        let idxAnchor = try await refValue(rootAnchorRef(.idx), in: f.repoA, git: f.git)
        #expect(wtAnchor == manifest.wtCommitSHA)
        #expect(idxAnchor == manifest.idxCommitSHA)

        // The producer is invisible: the user's branch, index and working tree are untouched.
        let after = try await f.fingerprint(of: f.repoA, branch: "main")
        #expect(before == after)

        // Nothing changed, so nothing is written — and the unchanged answer still names the
        // lane's current manifest, which is what makes an unchanged root pin-worthy.
        let again = try await captureRoot(f, snap)
        guard case .unchanged(let same) = again else {
            Issue.record("expected an unchanged root, got \(again)")
            return
        }
        #expect(same.manifestID == root.manifestID)
        #expect(same.tipSHA == tip)
        #expect(same.branch == "main")
        let settled = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(settled[rootStoredKey()]?.snapshotSeq == 1)
    }

    /// A project nobody has touched must not re-hash its own checkout to discover that. Every
    /// tick used to run the two `.freshValidation` observations unconditionally — two
    /// stat-cache-less `add -A` passes over every tracked and untracked byte, forever, on a
    /// project last edited a week ago. The stat-cached probe answers "has anything moved?" first,
    /// and only a probe that says yes reaches the observations a publish rests on.
    ///
    /// Counted rather than timed: a fixture this small re-hashes in microseconds, so wall-clock
    /// measurement would prove nothing on any machine. `freshValidationTreeBuilds` is the seam.
    @Test func aQuietProjectsNextRootTickRebuildsNoFreshValidationTree() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        try await dirtyRoot(f)

        let root = try capturedRoot(try await captureRoot(f, snap))
        let afterPublish = await snap.freshValidationTreeBuilds
        #expect(afterPublish >= 2, "a publish still rests on two independent fresh observations")

        // The quiet tick: same branch, same tip, same trees, nothing touched. It answers from the
        // probe and the lane alone.
        let again = try await captureRoot(f, snap)
        guard case .unchanged(let same) = again else {
            Issue.record("expected an unchanged root, got \(again)")
            return
        }
        #expect(same.manifestID == root.manifestID)
        #expect(await snap.freshValidationTreeBuilds == afterPublish)

        // A fast path, not a blindfold: one new untracked file and the observations run again.
        try f.write("appeared.txt", "written after the quiet tick\n", in: f.repoA)
        let moved = try capturedRoot(try await captureRoot(f, snap))
        #expect(moved.manifestID != root.manifestID)
        let afterChange = await snap.freshValidationTreeBuilds
        #expect(afterChange > afterPublish)

        // And an *exact* capture — the dispatch barrier's — never takes the fast path, however
        // quiet the project is. Someone is waiting on that answer.
        _ = try await snap.captureStableRootCheckout(
            project: .init(uuid: projectUUID, localOnly: false), rootPath: f.repoA,
            ownerDeviceID: "host-A", ownerGeneration: 1, exact: true)
        #expect(await snap.freshValidationTreeBuilds > afterChange)
    }

    /// §9.1 replay for the *root* lane: staged, unstaged, untracked and deleted state comes back
    /// byte- and stage-identical on a receiver holding only origin's objects.
    ///
    /// `redirtyExistingWorktree` is the whole surface — it creates no repository, no branch and
    /// no worktree, so this is exactly the step a materialization performs after the project
    /// history has landed and the checkout already sits on the pinned tip.
    @Test func aRootSnapshotReplaysStagedUnstagedUntrackedAndDeletedStateExactly() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        try await dirtyRoot(f)
        let before = try await f.fingerprint(of: f.repoA, branch: "main")
        let readmeBefore = try Data(
            contentsOf: URL(fileURLWithPath: f.repoA).appendingPathComponent("README.md"))

        let root = try capturedRoot(try await captureRoot(f, snapshotter(store)))

        try await cloneReceiver(f)
        let clean = try await f.fingerprint(of: f.repoB, branch: "main")
        #expect(clean != before)  // precondition: the receiver really is a spotless checkout

        try await makeRestore(store).redirtyExistingWorktree(
            projectUUID: projectUUID, manifestID: root.manifestID, at: f.repoB)

        let replayed = try await f.fingerprint(of: f.repoB, branch: "main")
        #expect(replayed == before)
        let readmeAfter = try Data(
            contentsOf: URL(fileURLWithPath: f.repoB).appendingPathComponent("README.md"))
        #expect(readmeAfter == readmeBefore)
        // The deletion is a deletion on disk and still a staged file in the index — the one pair
        // of facts a single-tree snapshot cannot carry at the same time.
        #expect(
            FileManager.default.fileExists(
                atPath: (f.repoB as NSString).appendingPathComponent("doomed.txt")) == false)
        let staged = try await f.sh(["ls-files", "--", "doomed.txt"], in: f.repoB)
        #expect(staged == "doomed.txt")
    }

    /// The reason the barrier builds the working tree twice instead of comparing status text.
    ///
    /// `status --porcelain=v2` prints HEAD's blob hash and the *index's* blob hash for a tracked
    /// path — never a hash of the bytes on disk. A clean filter that is not a function of its
    /// input therefore leaves the status bytes, the real index file and its tree all identical
    /// across two passes while the working tree's own tree changes underneath. Only the second,
    /// independently built worktree tree can see it, and seeing it must throw the capture away.
    ///
    /// Seam T6 (H3, section 3.12.7): the repository-local filter is carried into the SDK's profile for the whole test.
    @Test func aContentChangeInvisibleToPorcelainIsCaughtByTheIndependentTreeBuild() async throws {
        #if DEBUG
        try await HostGitHardening.$testCarriesRepositoryFilters.withValue(true) {
            try await aContentChangeInvisibleToPorcelainIsCaughtByTheIndependentTreeBuildBody()
        }
        #else
        try await aContentChangeInvisibleToPorcelainIsCaughtByTheIndependentTreeBuildBody()
        #endif
    }

    private func aContentChangeInvisibleToPorcelainIsCaughtByTheIndependentTreeBuildBody() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)

        // The filter lives outside the repository so it is not itself part of the snapshot.
        let filter = f.root.appendingPathComponent("nonce-filter.sh")
        try writeExecutableShim("#!/bin/sh\ncat\nod -An -N16 -tx1 /dev/urandom\n", to: filter)
        try f.write(".gitattributes", "flaky.txt filter=nonce\n", in: f.repoA)
        try f.write("flaky.txt", "settled\n", in: f.repoA)
        try await f.sh(["add", ".gitattributes", "flaky.txt"], in: f.repoA)
        try await f.sh(["commit", "--allow-empty", "-m", "a file whose clean filter is not a function"], in: f.repoA)
        // The filter goes into the repository's own config, as a user's own git would write it. Not through the SDK
        // runner: there `git config filter.nonce.clean` writes the profile's `S/config` only, the replay never copies a
        // `filter.**` key into `<C>/config` (never carried), and the next refresh rebuilds `S/config` from `<C>/config`
        // without it, seam T6 or not (integration finding I5).
        let config = try FileHandle(forWritingTo: URL(fileURLWithPath: f.repoA).appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[filter \"nonce\"]\n\tclean = \"\(filter.path)\"\n".utf8))
        try config.close()
        // A stat-cache hit would serve the entry without re-running the filter, which is the one
        // way this fixture could accidentally be stable.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: URL(fileURLWithPath: f.repoA).appendingPathComponent("flaky.txt").path)

        // Prove the fixture is what this test claims, and not merely a capture that failed for
        // some other reason: the text says nothing changed, the fresh trees disagree.
        let statusArgs = ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"]
        let firstStatus = try await f.sh(statusArgs, in: f.repoA)
        let secondStatus = try await f.sh(statusArgs, in: f.repoA)
        #expect(firstStatus == secondStatus)

        func scratchWorktreeTree() async throws -> String {
            let index = f.root.appendingPathComponent("scratch-\(UUID().uuidString)").path
            defer { try? FileManager.default.removeItem(atPath: index) }
            let env = ["GIT_INDEX_FILE": index]
            try await f.git.checked(["read-tree", "HEAD"], in: f.repoA, env: env)
            try await f.git.checked(["add", "-A"], in: f.repoA, env: env)
            return try await f.git.checked(["write-tree"], in: f.repoA, env: env)
        }
        let treeA = try await scratchWorktreeTree()
        let treeB = try await scratchWorktreeTree()
        #expect(treeA != treeB)

        let outcome = try await captureRoot(f, snapshotter(store))
        #expect(outcome == .unstable)
        // Nothing was published: no head, and therefore nothing any peer could ever pin.
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[rootStoredKey()] == nil)
    }

    /// The probe names the operation git actually left behind, from real git states rather than
    /// from markers this test planted — the marker names belong to git, not to Hydrangea.
    @Test func theProbeNamesEveryMidStepOperationGitCanLeaveBehind() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let base = try await forkConflictingBranches(f)

        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == nil)

        try await expectConflict(["merge", "other"], in: f.repoA, f)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == .merge)
        try await f.sh(["merge", "--abort"], in: f.repoA)

        try await expectConflict(["cherry-pick", "other"], in: f.repoA, f)
        #expect(
            HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA)
                == .cherryPick)
        try await f.sh(["cherry-pick", "--abort"], in: f.repoA)

        try await expectConflict(["revert", "--no-edit", base], in: f.repoA, f)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == .revert)
        try await f.sh(["revert", "--abort"], in: f.repoA)

        try await expectConflict(["rebase", "other"], in: f.repoA, f)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == .rebase)
        try await f.sh(["rebase", "--abort"], in: f.repoA)

        // `git bisect` leaves no `*_HEAD` at all: without `BISECT_LOG`/`BISECT_START` in the
        // table, a bisecting checkout reads as settled and gets snapshotted at a probe point.
        try await f.sh(["bisect", "start"], in: f.repoA)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == .bisect)
        try await f.sh(["bisect", "reset"], in: f.repoA)

        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == nil)
        // A path that is not a worktree at all has no Git directory to answer from.
        let plain = f.root.appendingPathComponent("not-a-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree: plain.path) == nil)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: plain.path) == nil)
    }

    /// Every mid-step operation refuses the root capture, and the refusal carries git's own name
    /// for it so the reason can be shown rather than guessed at.
    ///
    /// `rebase` is the one that answers differently, and honestly so: a rebase detaches `HEAD`
    /// onto the commit it is replaying, and the barrier asks about `HEAD` (step 2) before it asks
    /// about markers (step 3). The earlier refusal wins. What matters is that it *is* a refusal —
    /// the capture never proceeds, which the probe assertions above pin independently.
    @Test func aMidStepGitOperationRefusesTheRootCaptureUnderItsOwnName() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        let base = try await forkConflictingBranches(f)

        func refusal() async -> HydrangeaProjectCaptureError.Ineligibility? {
            await rootRefusal { _ = try await self.captureRoot(f, snap) }
        }

        try await expectConflict(["merge", "other"], in: f.repoA, f)
        var why = await refusal()
        #expect(why == .operationInProgress("merge"))
        try await f.sh(["merge", "--abort"], in: f.repoA)

        try await expectConflict(["cherry-pick", "other"], in: f.repoA, f)
        why = await refusal()
        #expect(why == .operationInProgress("cherry-pick"))
        try await f.sh(["cherry-pick", "--abort"], in: f.repoA)

        try await expectConflict(["revert", "--no-edit", base], in: f.repoA, f)
        why = await refusal()
        #expect(why == .operationInProgress("revert"))
        try await f.sh(["revert", "--abort"], in: f.repoA)

        try await expectConflict(["rebase", "other"], in: f.repoA, f)
        why = await refusal()
        #expect(why == .detachedHEAD)  // see the note above: rebase detaches, step 2 answers first
        try await f.sh(["rebase", "--abort"], in: f.repoA)

        try await f.sh(["bisect", "start"], in: f.repoA)
        why = await refusal()
        #expect(why == .operationInProgress("bisect"))
        try await f.sh(["bisect", "reset"], in: f.repoA)

        // A detached HEAD on its own, with no operation running at all.
        try await f.sh(["switch", "--detach", "HEAD"], in: f.repoA)
        why = await refusal()
        #expect(why == .detachedHEAD)
        try await f.sh(["switch", "main"], in: f.repoA)

        // Neither a bare repository nor a plain directory is a snapshot subject. Git answers
        // `is-inside-work-tree = false` for a bare repository before `is-bare-repository` is ever
        // reached, so `.notGitWorktree` is what both produce here; the `.bareRepository` guard
        // behind it covers the `GIT_DIR`-style shapes where git answers the other way round.
        let bare = f.root.appendingPathComponent("bare.git", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
        try await f.sh(["init", "--bare", "-b", "main", "."], in: bare)
        why = await rootRefusal { _ = try await self.captureRoot(f, snap, at: bare) }
        #expect(why == .notGitWorktree)

        let plain = f.root.appendingPathComponent("plain", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        why = await rootRefusal { _ = try await self.captureRoot(f, snap, at: plain) }
        #expect(why == .notGitWorktree)

        // Nothing above published anything.
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[rootStoredKey()] == nil)
    }

    /// A registered root that is a *linked* worktree answers from its own Git directory.
    ///
    /// A linked worktree's `.git` is a pointer FILE, and its in-progress state lives in the
    /// directory that file names. Treating `.git` as a directory reports "settled" for every
    /// linked worktree — fail-open, and precisely the shape that would snapshot a bisect probe
    /// point as a person's work.
    @Test func aLinkedRootResolvesAndCapturesThroughItsOwnGitDirectory() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        let linked = f.root.appendingPathComponent("linked-root", isDirectory: true).path
        try await f.sh(["worktree", "add", "-q", linked, "-b", "linked-root", "main"], in: f.repoA)

        var isDirectory: ObjCBool = false
        let dotGit = (linked as NSString).appendingPathComponent(".git")
        #expect(FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue == false)  // a pointer file — the whole hazard
        let resolved = try #require(
            HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree: linked))
        #expect(resolved.hasSuffix("/.git/worktrees/linked-root"))
        #expect(
            HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree: f.repoA)
                == (f.repoA as NSString).appendingPathComponent(".git"))

        // The shared repository's own mid-step state is not this root's state…
        try await f.sh(["bisect", "start"], in: f.repoA)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == .bisect)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: linked) == nil)
        let root = try capturedRoot(try await captureRoot(f, snap, at: linked))
        #expect(root.branch == "linked-root")
        try await f.sh(["bisect", "reset"], in: f.repoA)

        // …and this root's state is not the shared repository's either.
        try await f.sh(["bisect", "start"], in: linked)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: linked) == .bisect)
        #expect(HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: f.repoA) == nil)
        let why = await rootRefusal { _ = try await self.captureRoot(f, snap, at: linked) }
        #expect(why == .operationInProgress("bisect"))
        try await f.sh(["bisect", "reset"], in: linked)

        // The refusal changed nothing: the lane still names the capture that succeeded.
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        #expect(heads[rootStoredKey()]?.manifestID == root.manifestID)
    }

    /// Two separately registered roots of one repository keep distinct anchors.
    ///
    /// Linked worktrees share one object database *and one ref namespace*, so an anchor name that
    /// did not carry the project UUID would have the second root's capture silently overwrite the
    /// first root's — dropping the objects the first capture's pack leans on.
    @Test func twoLinkedRootsOfOneRepositoryKeepDistinctProjectAnchors() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        let second = UUID(uuidString: "B2C3D4E5-F6A7-4890-9BCD-EF0123456789")!
        #expect(second != projectUUID)

        let rootOnePath = f.root.appendingPathComponent("root-one", isDirectory: true).path
        let rootTwoPath = f.root.appendingPathComponent("root-two", isDirectory: true).path
        try await f.sh(["worktree", "add", "-q", rootOnePath, "-b", "root-one", "main"], in: f.repoA)
        try await f.sh(["worktree", "add", "-q", rootTwoPath, "-b", "root-two", "main"], in: f.repoA)
        try f.write("one.txt", "first root\n", in: rootOnePath)
        try f.write("two.txt", "second root\n", in: rootTwoPath)

        let one = try capturedRoot(try await captureRoot(f, snap, at: rootOnePath))
        let two = try capturedRoot(
            try await captureRoot(f, snap, at: rootTwoPath, project: second))
        #expect(one.manifestID != two.manifestID)
        #expect(one.branch == "root-one")
        #expect(two.branch == "root-two")

        let oneManifest = try #require(
            await store.manifest(id: one.manifestID, projectUUID: projectUUID))
        let twoManifest = try #require(await store.manifest(id: two.manifestID, projectUUID: second))
        #expect(oneManifest.wtCommitSHA != twoManifest.wtCommitSHA)

        // Both anchors resolve, from either worktree, to their own project's commit.
        for reader in [f.repoA, rootOnePath, rootTwoPath] {
            let anchorOne = try await refValue(rootAnchorRef(.wt), in: reader, git: f.git)
            let anchorTwo = try await refValue(
                rootAnchorRef(.wt, project: second), in: reader, git: f.git)
            #expect(anchorOne == oneManifest.wtCommitSHA)
            #expect(anchorTwo == twoManifest.wtCommitSHA)
            #expect(anchorOne != anchorTwo)
        }

        // Two lanes in the store as well, one per project, neither shadowing the other.
        let headsOne = try await store.strictWriterHeads(projectUUID: projectUUID)
        let headsTwo = try await store.strictWriterHeads(projectUUID: second)
        #expect(headsOne[rootStoredKey()]?.manifestID == one.manifestID)
        #expect(headsTwo[rootStoredKey(project: second)]?.manifestID == two.manifestID)
    }

    /// The root lane checkpoints on the same cadence every other Hydrangea chain does, and it is
    /// classified as a project root — which is what binds it to the fixed retention K rather than
    /// to a policy-supplied one, since a root lane has no session whose lifecycle could answer.
    @Test func aRootLaneCheckpointsAtTheCadenceAndClassifiesAsAProjectRoot() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = await makeStore(f)
        let snap = snapshotter(store)
        let cadence = HydrangeaSnapshotter.checkpointSegmentDepth

        // One changed group per capture: the segment counts manifests, and one root capture is
        // exactly one group. `cadence + 1` captures is the first one that has to cut.
        var ids: [String] = []
        for index in 0...cadence {
            try f.write("n-\(index).txt", "\(index)\n", in: f.repoA)
            ids.append(try capturedRoot(try await captureRoot(f, snap)).manifestID)
        }
        #expect(ids.count == cadence + 1)
        #expect(Set(ids).count == ids.count)

        let last = try #require(await store.manifest(id: ids[cadence], projectUUID: projectUUID))
        let penultimate = try #require(
            await store.manifest(id: ids[cadence - 1], projectUUID: projectUUID))
        #expect(last.parentManifest == nil)  // the checkpoint: self-contained
        #expect(penultimate.parentManifest == ids[cadence - 2])  // …and its predecessor was not
        #expect(last.snapshotSeq == UInt64(cadence + 1))  // …but the sequence continues

        let head = try #require(
            try await store.strictWriterHeads(projectUUID: projectUUID)[rootStoredKey()])
        #expect(head.manifestID == ids[cadence])
        #expect(head.retention?.v == HydrangeaHeadRetention.version)
        let advertised = head.retention?.retainedRestoreRoots.first {
            $0.manifestID == ids[cadence - 1]
        }
        #expect(advertised?.successorCheckpointManifestID == ids[cadence])

        // The severed segment is pinned on the writer's own page, not on a bare stream key.
        let ledger = try #require(await store.retentionLedger(project: projectUUID))
        let page = try #require(ledger[rootStoredKey()])
        #expect(page.writerDeviceID == "host-A")
        #expect(page.ledger.contains { $0.root.manifestID == ids[cadence - 1] })

        // The classification a GC pass reads off this very key. The fixed K it selects is
        // exercised end to end by `HydrangeaShardStoreTests.projectRootSnapshotUsesFixedRetentionKOfEight`;
        // what this lane owes is that the key it publishes is the one that reaches that rule.
        let policy = HydrangeaGCFullModePolicy(
            fleetSnapshotAt: Date(timeIntervalSince1970: 1_800_000_000),
            rosterDigest: HydrangeaGCFullModePolicy.rosterDigest(for: ["host-A"]),
            applicableDeviceIDs: ["host-A"], localDeviceID: "host-A", projectLifecycle: .active)
        #expect(policy.lifecycle(of: rootStoredKey()) == .projectRootSnapshot)
        #expect(HydrangeaRetention.defaultSnapshotManifestsPerChain == 8)
    }

    // MARK: - GitRunner streaming stdin

    // `runStreamingInput` is what makes the restore above bounded: `index-pack --fix-thin --stdin`
    // is fed chunk-by-chunk, paced by git's own reads, instead of through a staged temp pack. The
    // hazards that path has to survive are exercised here against small utilities rather than git,
    // because a utility can be told to fill a pipe buffer and then refuse to read it, which git
    // never can. No test here uses `/bin/sh`: the shell on hydrangeaOS images implements neither
    // `$!` nor `>&2` for external commands, so a shell-scripted child silently tests nothing.
    // They live in this suite (rather than a GitRunner-only one) because these tests must run on
    // Linux, where the `DispatchIO` drain they replaced used to SIGSEGV.

    private static func scratchDirectory(_ label: String) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// What the producer closure observed, readable from the test while it is still running.
    private actor StreamingProbe {
        private(set) var chunks = 0
        private(set) var writeThrew = false
        func wrote() { chunks += 1 }
        func failed() { writeThrew = true }
    }

    /// PIDs whose full command line mentions `marker`. `pgrep -f` ships on both Linux and Darwin,
    /// and asking it is how the cancellation tests below observe the spawned tree without asking
    /// a shell for `$!` — hydrangeaOS images ship a `/bin/sh` that does not implement it.
    private static func processesMatching(_ marker: String) async -> [pid_t] {
        let runner = GitRunner(executable: "/usr/bin/pgrep")
        // Non-zero (nothing matched) is an ordinary answer here, so `run`, not `checked`.
        guard let result = try? await runner.run(
            ["-f", marker], in: FileManager.default.temporaryDirectory.path, timeout: 30)
        else { return [] }
        return result.stdout.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }

    /// Wait until the producer has landed a chunk and then made no progress across a whole
    /// interval — which is a `write` parked on a pipe the child is not draining. False if that
    /// never happened inside the budget.
    private static func waitForBackpressure(_ probe: StreamingProbe) async -> Bool {
        for _ in 0..<200 {
            let before = await probe.chunks
            try? await Task.sleep(nanoseconds: 100_000_000)
            if before > 0, await probe.chunks == before { return true }
        }
        return false
    }

    /// An empty file for a child to tail forever. Its name carries a run-unique marker, so the
    /// tree feeding on it is findable by command line and reapable if a test bails out early.
    private static func markerFile(in cwd: String) throws -> (marker: String, path: String) {
        let marker = "hydrangea-cancel-\(UUID().uuidString)"
        let path = URL(fileURLWithPath: cwd).appendingPathComponent(marker).path
        guard FileManager.default.createFile(atPath: path, contents: Data()) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return (marker, path)
    }

    /// A stream far larger than the pipe window against a child that echoes every byte onto
    /// *both* of its output pipes. Nothing here fits in a kernel buffer in either direction: if
    /// stdout and stderr were collected after the producer finished rather than drained
    /// concurrently with it, the child would park in `write(2)` on a full output pipe while the
    /// producer parked in `write(2)` on a full stdin, and neither would ever move again. That is
    /// the exact shape of a real restore — `index-pack` reports progress on stderr for the whole
    /// life of the transfer — and it is why both drains are dedicated threads started before the
    /// first chunk. `tee` rather than a shell script: `>&2` is not honoured for external commands
    /// by every `/bin/sh` this suite runs under.
    @Test func aStreamLargerThanThePipeWindowSurvivesFullOutputPipes() async throws {
        let cwd = try Self.scratchDirectory("gitrunner-stream")
        defer { try? FileManager.default.removeItem(atPath: cwd) }

        let chunkBytes = 64 << 10
        let chunkCount = 64  // 4 MiB, ~64× a default 64 KiB pipe window, on each of three pipes.
        let chunk = Data(repeating: 0x5A, count: chunkBytes)

        let runner = GitRunner(executable: "/usr/bin/tee")
        let result = try await runner.runStreamingInput(
            ["/dev/stderr"], in: cwd, timeout: 120
        ) { sink in
            for _ in 0..<chunkCount { try await sink.write(chunk) }
        }

        // Every byte arrived on both pipes, and EOF was sent exactly once: `tee` copies until its
        // stdin closes, so a truncated stream would come back short and a stream never closed
        // would never come back at all.
        #expect(result.ok)
        #expect(result.stdout.utf8.count == chunkBytes * chunkCount)
        #expect(result.stderr.utf8.count == chunkBytes * chunkCount)
        #expect(result.stdout == result.stderr)
    }

    /// Cancelling a restore whose producer is parked on a full pipe must unblock that write,
    /// unwind the writer and both drain threads, reap the child, and surface `CancellationError`.
    /// `tail -f` on a file nobody writes is a leaf that never reads its stdin, so the producer is
    /// provably blocked mid-`write` when the cancel lands. If the writer thread or either drain
    /// thread outlived the call, `task.value` would never return and this would hang rather than
    /// fail — "it returned" *is* the assertion that no thread of ours is still parked.
    @Test func cancellingABackpressuredStreamUnblocksTheProducerAndReapsTheChild() async throws {
        let cwd = try Self.scratchDirectory("gitrunner-cancel")
        defer { try? FileManager.default.removeItem(atPath: cwd) }

        let (marker, markerFile) = try Self.markerFile(in: cwd)
        defer { Task { for pid in await Self.processesMatching(marker) { kill(pid, SIGKILL) } } }

        let runner = GitRunner(executable: "/usr/bin/tail")
        let probe = StreamingProbe()
        let chunk = Data(repeating: 0x11, count: 64 << 10)

        let task = Task {
            try await runner.runStreamingInput(
                ["-f", markerFile], in: cwd, timeout: 600
            ) { sink in
                while true {
                    do { try await sink.write(chunk) } catch {
                        await probe.failed()
                        throw error
                    }
                    await probe.wrote()
                }
            }
        }
        #expect(await Self.waitForBackpressure(probe), "the producer never became backpressured")

        let started = Date()
        task.cancel()
        var thrown: Error?
        do { _ = try await task.value } catch { thrown = error }
        let elapsed = Date().timeIntervalSince(started)

        #expect(thrown is CancellationError)
        #expect(await probe.writeThrew, "the parked write never unblocked")
        // Inside the SIGKILL grace, so the escalation sweep cannot be what ended this.
        #expect(elapsed < 3.0, "cancellation took \(elapsed)s")

        var survivors: [pid_t] = []
        for _ in 0..<200 {
            survivors = await Self.processesMatching(marker)
            if survivors.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(survivors.isEmpty, "\(survivors) survived cancellation")
    }

    /// The producer succeeds and closes stdin. The direct `flock` child exits after its shell
    /// launches a `tail` grandchild that keeps the inherited pipes open; corelibs withholds the
    /// termination handler until that grandchild is reaped, so the successful stream must still
    /// return after the kill grace plus bounded slack rather than waiting forever.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/flock")))
    func aSuccessfulStreamDoesNotWaitForAnOrphanedGrandchild() async throws {
        let cwd = try Self.scratchDirectory("gitrunner-success-orphan")
        defer { try? FileManager.default.removeItem(atPath: cwd) }

        let (marker, markerFile) = try Self.markerFile(in: cwd)
        defer { Task { for pid in await Self.processesMatching(marker) { kill(pid, SIGKILL) } } }

        let runner = GitRunner(executable: "/usr/bin/flock")
        let shellCommand = "/usr/bin/tail -f '\(markerFile)' & exit 0"
        let probe = StreamingProbe()
        let task = Task {
            try await runner.runStreamingInput(
                ["-x", markerFile, "/bin/sh", "-c", shellCommand], in: cwd, timeout: 600
            ) { sink in
                try await sink.write(Data("stream completed\n".utf8))
                await probe.wrote()
            }
        }
        for _ in 0..<100 {
            if !(await Self.processesMatching(marker)).isEmpty { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<100 {
            if await probe.chunks > 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        var grandchildStarted = false
        for _ in 0..<100 {
            if !(await Self.processesMatching("/usr/bin/tail -f \(markerFile)")).isEmpty {
                grandchildStarted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(grandchildStarted, "the grandchild did not inherit the pipes")
        let started = Date()
        var thrown: Error?
        do { _ = try await task.value } catch { thrown = error }
        let elapsed = Date().timeIntervalSince(started)

        #expect(thrown is GitError, "expected the bounded stream timeout")
        #expect(elapsed < 9.0, "the successful stream waited \(elapsed)s for a grandchild")

        // The grandchild outliving the call is the premise here, not a leak — reap it by hand.
        for pid in await Self.processesMatching(marker) { kill(pid, SIGKILL) }
    }

    /// The liveness claim the poll/abort design exists for. `flock <file> <cmd>` runs `cmd` as its
    /// own child and installs no signal handlers, so terminating it leaves a grandchild that
    /// reparents to init still holding every descriptor the runner handed the tree — including
    /// stdin's read end and both output write ends. Nothing in the teardown can reach that
    /// process: this package's sweep stops at the direct child, and even the monorepo's captured
    /// tree was snapshotted before the reparenting. A writer parked in a blocking `write(2)`, or a
    /// drain parked in a blocking `read(2)`, would therefore hang forever. Only the abort
    /// self-pipe that all three threads poll alongside their own descriptor can end this call, so
    /// any finite return time is the proof.
    ///
    /// util-linux only; skipped where `flock` is absent (notably Darwin) rather than faked with a
    /// shell, since `/bin/sh` here implements neither `$!` nor background-job reporting.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/flock")))
    func aGrandchildStillHoldingStdinDoesNotOutliveTheCall() async throws {
        let cwd = try Self.scratchDirectory("gitrunner-orphan")
        defer { try? FileManager.default.removeItem(atPath: cwd) }

        let (marker, markerFile) = try Self.markerFile(in: cwd)
        defer { Task { for pid in await Self.processesMatching(marker) { kill(pid, SIGKILL) } } }

        let runner = GitRunner(executable: "/usr/bin/flock")
        let probe = StreamingProbe()
        let chunk = Data(repeating: 0x22, count: 64 << 10)

        let task = Task {
            try await runner.runStreamingInput(
                ["-x", markerFile, "/usr/bin/tail", "-f", markerFile], in: cwd, timeout: 600
            ) { sink in
                while true {
                    do { try await sink.write(chunk) } catch {
                        await probe.failed()
                        throw error
                    }
                    await probe.wrote()
                }
            }
        }
        #expect(await Self.waitForBackpressure(probe), "the producer never became backpressured")

        let started = Date()
        task.cancel()
        var thrown: Error?
        do { _ = try await task.value } catch { thrown = error }
        let elapsed = Date().timeIntervalSince(started)

        #expect(thrown is CancellationError)
        #expect(await probe.writeThrew, "the parked write never unblocked")
        #expect(elapsed < 10.0, "the call waited \(elapsed)s on a holder it cannot reach")

        // The grandchild outliving the call is the premise here, not a leak — reap it by hand.
        for pid in await Self.processesMatching(marker) { kill(pid, SIGKILL) }
    }
}
