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

    // MARK: - Dormant local-ABI spelling migrations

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

    // MARK: - History chain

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

    // MARK: - Session fence generation (AGENT_RESUSCITATION §4.3)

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

    // MARK: - Restore guards

    // MARK: - Archive-time retirement (§7.3 rule 6 / §7.4)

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

    // MARK: - Remote back-fill before materialization

    // MARK: - Segmented self-contained project history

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

    private func packBytes(
        _ manifest: HydrangeaManifest, store: HydrangeaShardStore
    ) async throws -> Data {
        try await HydrangeaPayload.assemble(
            manifest.shards, projectUUID: projectUUID,
            crypto: HydrangeaCrypto(projectKey: key), store: store)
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

    // MARK: - Streaming stdin: the idle deadline and shard-granular cancellation

    // MARK: - The project root checkout (nil-session worktreeSnapshot)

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

    // MARK: - GitRunner streaming stdin

    // `runStreamingInput` is what makes the restore above bounded: `index-pack --fix-thin --stdin`
    // is fed chunk-by-chunk, paced by git's own reads, instead of through a staged temp pack. The
    // hazards that path has to survive are exercised here against small utilities rather than git,
    // because a utility can be told to fill a pipe buffer and then refuse to read it, which git
    // never can. No test here uses `/bin/sh`: the shell on hydrangeaOS images implements neither
    // `$!` nor `>&2` for external commands, so a shell-scripted child silently tests nothing.
    // They live in this suite (rather than a GitRunner-only one) because these tests must run on
    // Linux, where the `DispatchIO` drain they replaced used to SIGSEGV.

}
