import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

/// The durable mesh-dispatch queue (mesh dispatch): a chat asked to run on the mesh with no
/// eligible runner is parked and retried, and cleaned up when its project goes away. Driven
/// with the dispatching host opting *out* of accepting dispatches itself (so "here" isn't a
/// candidate) and no peers — the realistic "nowhere to place it now" state.
@MainActor
@Suite("Mesh dispatch queue", .serialized, .isolatedContainerSettings)
struct MeshDispatchQueueTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { _ in
            ScriptedBackend { e, _ in
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    @Test func parksWhenNoRunnerAndClearsOnProjectDelete() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // The dispatching host opts out of accepting dispatches, so it isn't its own candidate.
        MeshDispatchSettings.acceptsDispatch = false
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }
        let store = makeStore(repo: repo)
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        // No peers + local opted out ⇒ nowhere to place it ⇒ durably queued (nil landing).
        let landing = await store.dispatchChatToMesh(project: project, message: "run the suite")
        #expect(landing == nil)
        #expect(store.queuedMeshDispatchCount == 1)

        // A retry with still no runner leaves it queued.
        await store.retryQueuedMeshDispatches()
        #expect(store.queuedMeshDispatchCount == 1)

        // Deleting the project drops its parked dispatch.
        await store.deleteProject(project.id)
        #expect(store.queuedMeshDispatchCount == 0)
    }

    @Test func landsLocallyWhenTheHostAcceptsDispatch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // Default (accepts) ⇒ "here" is a valid placement; a local project always lands, never queues.
        UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey)
        let store = makeStore(repo: repo)
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let landing = await store.dispatchChatToMesh(project: project, message: "go here")
        // It landed (here, since there are no peers) and nothing was queued.
        let sessionID = try #require(landing?.sessionID)
        #expect(await store.liveSnapshot(sessionID) != nil)
        #expect(store.queuedMeshDispatchCount == 0)
    }
}
