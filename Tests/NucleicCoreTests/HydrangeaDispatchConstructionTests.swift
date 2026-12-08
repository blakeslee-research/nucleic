import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode
@testable import NucleicCore

@MainActor
@Suite(
    "Hydrangea dispatch construction", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaDispatchConstructionTests {

    @Test("An unreadable primary queue fails closed and does not serve")
    func unreadablePrimaryFailsClosed() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dispatchDirectory = URL(fileURLWithPath: repo.container)
            .appendingPathComponent("carbon/hydrangea/dispatch", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dispatchDirectory, withIntermediateDirectories: true)
        try Data("not a queue".utf8).write(
            to: dispatchDirectory.appendingPathComponent("queue.json"), options: .atomic)
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database,
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in
            ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(
            .serverPrerequisites) == false)
        #expect((await node.diagnostics.persistenceStatus(for: .meshDispatch))?.state == .failed)
        await #expect(throws: StartupGatedMeshDispatchStore.Error.startupIncomplete) {
            _ = try await store.dispatchStore.queuedMeshDispatches()
        }
        await store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        #expect((await node.diagnostics.serverSnapshot()).state == .off)
        #expect((await node.diagnostics.durabilitySnapshot()).state == .off)
    }

    /// A queued dispatch is rebuilt from the *current* descriptor on every drain — this proves that
    /// rebuild never regresses to the raw, credential-bearing `git remote get-url origin` the
    /// materialize/clone fallback would otherwise hand a peer host.
    @Test("A queued dispatch carries the sanitized clone URL, never the raw credentialed origin")
    func queuedDispatchCarriesSanitizedCloneURL() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try #require(
            await fixture.store.addProject(
                name: "Credentialed origin", rootPath: fixture.repo.root, defaultBranch: "main"))
        _ = try await fixture.repo.run(
            ["remote", "add", "origin", "https://user:s3cr3t@example.com/sentinel/repo.git"])

        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let record = MeshDispatchRecord(
            id: "sanitized-clone-url", projectID: project.id, message: "ship it",
            model: nil, effort: nil, auto: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try await fixture.store.dispatchStore.enqueueMeshDispatch(record)

        let contexts = await fixture.store.nodeQueuedDispatchContexts()
        let chat = try #require(contexts.first(where: { $0.recordID == record.id })?.chat)
        #expect(chat.cloneURL == "https://example.com/sentinel/repo.git")
        #expect(chat.cloneURL == chat.project.cloneURL)
        #expect(chat.cloneURL?.contains("s3cr3t") != true)
        #expect(chat.cloneURL?.contains("user") != true)
    }

}
