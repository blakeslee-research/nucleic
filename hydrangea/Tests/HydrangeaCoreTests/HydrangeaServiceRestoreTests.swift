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

}
