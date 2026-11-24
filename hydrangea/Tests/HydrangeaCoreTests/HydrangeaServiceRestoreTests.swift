import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea service restore", .serialized, .localGitTransport)
struct HydrangeaServiceRestoreTests {
    private let projectUUID = UUID(uuidString: "A3146BA8-C5CA-4028-B298-87993C2F40E2")!
    private let sessionID = "restore-session"
    private let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0) }))

    private struct Fixture {
        let root: URL
        let git = GitRunner()
        var sourceRepo: String { root.appendingPathComponent("source").path }
        var sourceWorktree: String { root.appendingPathComponent("source-worktree").path }
        var receiverRepo: String { root.appendingPathComponent("receiver").path }
        var restoredWorktree: String { root.appendingPathComponent("restored-worktree").path }
        var ownerStoreRoot: URL { root.appendingPathComponent("owner-store") }
        var receiverStoreRoot: URL { root.appendingPathComponent("receiver-store") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func write(_ name: String, _ contents: String, in directory: String) throws {
            try Data(contents.utf8).write(
                to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-service-restore-\(UUID().uuidString)")
        let fixture = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: fixture.sourceRepo), withIntermediateDirectories: true)
        try await fixture.sh(["init", "-b", "main"], in: fixture.sourceRepo)
        try await fixture.sh(["config", "user.name", "Fixture"], in: fixture.sourceRepo)
        try await fixture.sh(["config", "user.email", "fixture@test.local"], in: fixture.sourceRepo)
        try await fixture.sh(["config", "commit.gpgsign", "false"], in: fixture.sourceRepo)
        try fixture.write("README.md", "base\n", in: fixture.sourceRepo)
        try await fixture.sh(["add", "-A"], in: fixture.sourceRepo)
        try await fixture.sh(["commit", "--allow-empty", "-m", "base"], in: fixture.sourceRepo)
        try await fixture.sh(
            ["worktree", "add", fixture.sourceWorktree, "-b", "nucleic/restore", "main"],
            in: fixture.sourceRepo)
        try fixture.write("work.txt", "restored bytes\n", in: fixture.sourceWorktree)
        try await fixture.sh(
            ["clone", "--quiet", "--single-branch", "--branch", "main",
             fixture.sourceRepo, fixture.receiverRepo],
            in: root.path)
        return fixture
    }

    private func populatedOwner(
        _ fixture: Fixture
    ) async throws -> (store: HydrangeaShardStore, manifestID: String) {
        let key = self.key
        let store = HydrangeaShardStore(
            root: fixture.ownerStoreRoot, keyProvider: { _ in key })
        let snapshotter = HydrangeaSnapshotter(
            git: fixture.git, store: store, keyProvider: { _ in key })
        let baseSHA = try await fixture.sh(["rev-parse", "main"], in: fixture.sourceRepo)
        _ = try await snapshotter.snapshotHistory(
            project: HydrangeaManifest.ProjectRef(uuid: projectUUID), sessionID: sessionID,
            repoPath: fixture.sourceWorktree, ref: "refs/heads/nucleic/restore",
            baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "owner", ownerGeneration: 1)
        let context = HydrangeaSnapshotter.SessionContext(
            sessionID: sessionID, worktreePath: fixture.sourceWorktree,
            branch: "nucleic/restore", baseSHA: baseSHA,
            project: .init(uuid: projectUUID), ownerDeviceID: "owner",
            ownerGeneration: 1)
        guard case .snapshotted(let manifestID) =
            try await snapshotter.snapshotWorktree(context)
        else {
            throw HydrangeaRestoreError.noSnapshotForSession(sessionID)
        }
        return (store, manifestID)
    }

    private func transport(
        serving store: HydrangeaShardStore,
        transportClass: HydrangeaSyncCoordinator.TransportClass = .direct
    ) -> HydrangeaSyncCoordinator.PeerTransport {
        HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { peer, projectUUID in
                guard peer == "owner", let projectUUID else { return nil }
                return Array(await store.heads(projectUUID: projectUUID).values)
            },
            fetchManifests: { peer, projectUUID, ids in
                guard peer == "owner" else { return [:] }
                var blobs: [String: Data] = [:]
                for id in ids {
                    blobs[id] = await store.manifestBlob(id: id, projectUUID: projectUUID)
                }
                return blobs
            },
            fetchShards: { peer, projectUUID, ids in
                guard peer == "owner" else { return [:] }
                var blobs: [String: Data] = [:]
                for id in ids {
                    blobs[id] = await store.shard(id: id, projectUUID: projectUUID)
                }
                return blobs
            },
            transportClass: { _ in transportClass })
    }

    @MainActor
    private func service(
        root: URL, git: GitRunner = GitRunner(),
        key: HydrangeaCrypto.ProjectKey?
    ) -> HydrangeaService {
        HydrangeaService.unsafeUnlatchedForTesting(
            root: root, git: git, recover: { _ in key },
            ownerDeviceID: { "receiver" })
    }

    @MainActor
    @Test func missingCoordinatorThrowsTypedOfflineError() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(root: root, key: key)

        await #expect(throws: HydrangeaServiceError.offline) {
            try await service.fetchCopies(
                projectUUID: projectUUID, candidates: [], progress: { _ in })
        }
    }

    @MainActor
    @Test func missingKeyFailsWithoutMinting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-keyless-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(root: root, key: nil)
        service.activateReplication(transport: .init(
            fetchHeads: { _, _ in [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))

        await #expect(throws: HydrangeaBackfillError.keyMissing(projectUUID)) {
            try await service.restoreWorktree(
                projectRepoPath: root.path, projectUUID: projectUUID,
                sessionID: sessionID, at: root.appendingPathComponent("worktree").path,
                candidates: [], progress: { _ in })
        }
        #expect(service.custody.key(for: projectUUID) == nil)
        #expect(!FileManager.default.fileExists(
            atPath: root.appendingPathComponent("keys/\(projectUUID.uuidString).key").path))
    }

    @MainActor
    @Test func relayDeferralRemainsStructured() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-direct-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = self.key
        let ownerStore = HydrangeaShardStore(
            root: root.appendingPathComponent("owner"), keyProvider: { _ in key })
        let crypto = HydrangeaCrypto(projectKey: key)
        let refs = try await HydrangeaPayload.shard(
            Data(repeating: 0x5A, count: 4 * 1024 * 1024 + 1),
            projectUUID: projectUUID, crypto: crypto, store: ownerStore)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .worktreeSnapshot,
            sessionID: sessionID, branch: "nucleic/restore",
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: 1,
            branchTipSHA: "tip", worktreeTreeSHA: "tree", payloadKind: .gitPack,
            shards: refs, createdAtMs: 1)
        let sealed = try manifest.sealed(with: crypto)
        try await ownerStore.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: projectUUID)
        try await ownerStore.advanceHead(manifest.head(manifestID: sealed.id))

        let service = service(root: root.appendingPathComponent("receiver"), key: key)
        service.activateReplication(
            transport: transport(serving: ownerStore, transportClass: .relay))
        let outcome = try await service.restoreWorktree(
            projectRepoPath: root.path, projectUUID: projectUUID, sessionID: sessionID,
            at: root.appendingPathComponent("restored").path,
            candidates: ["owner"], progress: { _ in })
        guard case .needsDirectLink(let requirement) = outcome else {
            Issue.record("relay-only large restore did not preserve needsDirectLink")
            return
        }
        #expect(requirement.streams.contains(manifest.head(manifestID: sealed.id).key))
        #expect(requirement.largestDeferredPayloadBytes > 4 * 1024 * 1024)
    }

    @MainActor
    @Test func fetchClearsLocallyEvictedMarkerAfterBackfill() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try await populatedOwner(fixture)
        let service = service(root: fixture.receiverStoreRoot, key: key)
        service.activateReplication(transport: transport(serving: owner.store))
        #expect(try await service.fetchCopies(
            projectUUID: projectUUID, candidates: ["owner"], progress: { _ in }) == .current)

        let digest = try await service.store.headsDigest(project: projectUUID)
        guard case .prepared(let pending) = await service.store.prepareEviction(
            project: projectUUID, expectedHeadsDigest: digest)
        else {
            Issue.record("expected project eviction preparation")
            return
        }
        _ = try await service.store.commitEviction(pending)
        #expect(await service.store.locallyEvictedProjects() == [projectUUID])

        #expect(try await service.fetchCopies(
            projectUUID: projectUUID, candidates: ["owner"], progress: { _ in }) == .current)
        #expect(await service.store.locallyEvictedProjects() == [])
    }

    @MainActor
    @Test func oneLeaseSpansBackfillAndRealGitMaterialization() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try await populatedOwner(fixture)
        let marker = fixture.root.appendingPathComponent("materializer-entered")
        let release = fixture.root.appendingPathComponent("materializer-release")
        let wrapper = fixture.root.appendingPathComponent("git-wrapper")
        let script = """
            #!/bin/sh
            saw_worktree=
            saw_add=
            for arg in "$@"; do
              [ "$arg" = "worktree" ] && saw_worktree=1
              [ "$arg" = "add" ] && saw_add=1
            done
            if [ -n "$saw_worktree" ] && [ -n "$saw_add" ]; then
              : > "\(marker.path)"
              while [ ! -e "\(release.path)" ]; do sleep 0.01; done
            fi
            exec git "$@"
            """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let service = service(
            root: fixture.receiverStoreRoot,
            git: GitRunner(executable: wrapper.path), key: key)
        service.activateReplication(transport: transport(serving: owner.store))

        let restore = Task {
            try await service.restoreWorktree(
                projectRepoPath: fixture.receiverRepo, projectUUID: projectUUID,
                sessionID: sessionID, at: fixture.restoredWorktree,
                candidates: ["owner"], progress: { _ in })
        }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let gc = await service.collectGarbage(
            projectUUID: projectUUID, mode: HydrangeaGCMode.reportOnly, now: Date())
        #expect(gc.outcome == HydrangeaGCOutcome.skippedBusy)
        try Data().write(to: release)

        guard case .restored(let restored) = try await restore.value else {
            Issue.record("service did not materialize the restored worktree")
            return
        }
        #expect(restored.worktreePath == fixture.restoredWorktree)
        #expect(try String(contentsOf: URL(
            fileURLWithPath: fixture.restoredWorktree
        ).appendingPathComponent("work.txt"), encoding: .utf8) == "restored bytes\n")
    }
}
