import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

@MainActor
@Suite(
    "Hydrangea dispatch construction", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaDispatchConstructionTests {
    @Test("Startup copies legacy rows, reconciles, and only then opens the injected store")
    func verifiedStartupOpensInjectedStore() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let record = MeshDispatchRecord(
            id: "startup-copy", projectID: ProjectID(rawValue: "project"), message: "ship it",
            model: "model", effort: "high", auto: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try await fixture.database.enqueueMeshDispatch(record)

        await #expect(throws: StartupGatedMeshDispatchStore.Error.startupIncomplete) {
            _ = try await fixture.store.dispatchStore.queuedMeshDispatches()
        }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect((await node.diagnostics.persistenceStatus(for: .meshDispatch))?.state == .verified)
        #expect(try await fixture.store.dispatchStore.queuedMeshDispatches() == [record])
        #expect(try await fixture.database.queuedMeshDispatches() == [record])
        let parkedAfterUpgrade = MeshDispatchRecord(
            id: "dual-write", projectID: record.projectID, message: "keep rollback safe",
            model: nil, effort: nil, auto: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_001))
        try await fixture.store.dispatchStore.enqueueMeshDispatch(parkedAfterUpgrade)
        #expect(try await fixture.store.dispatchStore.queuedMeshDispatches()
            == [record, parkedAfterUpgrade])
        #expect(try await fixture.database.queuedMeshDispatches() == [record, parkedAfterUpgrade])

        let hydrangeaRoot = URL(fileURLWithPath: fixture.repo.container)
            .appendingPathComponent("carbon/hydrangea", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath:
            hydrangeaRoot.appendingPathComponent("dispatch/queue.json").path))
        #expect(FileManager.default.fileExists(atPath:
            hydrangeaRoot.appendingPathComponent("settings/import-markers.json").path))
    }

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

    @Test("The app's internal construction route validates a full dispatched node")
    func appFullProfileConstructionRunsSharedValidation() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }

        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.configuration.profile == .full)
        #expect(await node.delegates.dispatch != nil)
    }

    @Test("The dispatch card is byte-identical to the legacy v1 card")
    func presenceCardIsByteIdenticalToLegacyCard() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }

        let card = await fixture.store.presenceCard()
        let legacy = try #require(await fixture.store.localRunnerPresence())
        #expect(card == legacy)
        #expect(card.maxConcurrent == nil)
        #expect(card.backends.isEmpty)
        #expect(card.encodedCastPayload() == legacy.encodedCastPayload())
    }

    @Test("Both scheduler timers live in the node")
    func nodeOwnsPresenceAndRebalanceTimers() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])

        fixture.store.publishRunnerPresence()
        await runtime.clock.waitUntilSleeping(1)
        fixture.store.scheduleHydrangeaRebalanceSweep()
        await runtime.clock.waitUntilSleeping(2)

        #expect(await runtime.clock.snapshot().started == 2)
        #expect(await runtime.clock.snapshot().outstanding == 2)
        await node.cancelDispatchScheduling()
    }

    @Test("Node runner-presence events update only the app rendering projection")
    func nodePresenceEventsProjectIntoTheRenderingMirror() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let presence = RunnerPresence(
            hostName: "Peer",
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 2,
            maxConcurrent: nil,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

        await fixture.store.foldHydrangeaNode(event: .runnerPresenceChanged(
            hostID: "peer",
            presence: presence))
        #expect(fixture.store.runnerPresenceByHost["peer"] == presence)

        await fixture.store.foldHydrangeaNode(event: .runnerPresenceRemoved(hostID: "peer"))
        #expect(fixture.store.runnerPresenceByHost["peer"] == nil)
    }
}
