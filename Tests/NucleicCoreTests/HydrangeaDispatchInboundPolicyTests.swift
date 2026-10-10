import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import NucleicCore

@MainActor
@Suite(
    "Hydrangea inbound dispatch policy", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaDispatchInboundPolicyTests {
    @Test("Phone start bypasses dispatch acceptance, ledger, and feed")
    func phoneStartNeverBecomesDispatch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        UserDefaults.standard.set(false, forKey: MeshDispatchSettings.acceptsKey)
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }

        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database,
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts", isDirectory: true),
            now: now
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect((await node.diagnostics.persistenceStatus(for: .meshDispatch))?.state == .verified)
        let project = try #require(await store.addProject(
            name: "phone-direct",
            rootPath: repo.root,
            defaultBranch: "main"))

        // requestID == nil is the phone/remote-control arm. acceptsDispatch is false, but this
        // start must still succeed and retain the host-control arm's throwing failure contract.
        try await store.startChat(StartChatRequest(
            projectID: project.id,
            message: "start directly from phone"))
        #expect(await store.sessionSummaries().count == 1)
        #expect(store.recentDispatches.isEmpty)

        let tips = try await database.castTips()
        #expect(!tips.contains { $0.channel == MeshCastChannel.activity })

        do {
            try await store.startChat(StartChatRequest(
                projectID: ProjectID(rawValue: "missing-project"),
                message: "must throw"))
            Issue.record("An unknown phone project must throw")
        } catch let error as WireError {
            #expect(error.code == .unknownSession)
        }
        #expect(store.recentDispatches.isEmpty)
    }
}
