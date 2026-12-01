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
        runtime.installOverride()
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

    @Test("A requester-targeted start publishes only a sanitized origin and refuses local paths")
    func startChatOnRequestingDeviceSanitizesOrRefusesTheOrigin() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try #require(
            await fixture.store.addProject(
                name: "Here origin", rootPath: fixture.repo.root, defaultBranch: "main"))
        _ = try await fixture.repo.run([
            "remote", "add", "origin",
            "https://exported-user:exported-secret@example.com/here/repo.git",
        ])

        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        defer { Task { await fixture.store.stopSyncServer() } }
        let client = try #require(runtime.clientRuntime())
        let requester = "requesting-mac"
        fixture.store.setMeshPeersForTesting([PeerClient.PeerPresence(
            deviceID: requester, label: "Requesting Mac", connected: true,
            canStartChatDirect: true)])
        // The start arrives on a pinned connection: the requester is a member Mac in the store
        // the server consults (the server runs, so that store is what the sender rule reads).
        let pairedStore = try #require(fixture.store.syncPairedStore)
        await pairedStore.upsert(PairedDevice(
            deviceID: requester, label: "Requesting Mac", staticPublicKey: Data(),
            pairedAt: Date(timeIntervalSince1970: 1), kind: .mac))
        client.autoAnswerProjectCreated { requestID in
            WireProjectCreated(
                requestID: requestID, projectID: ProjectID(rawValue: "requester-project"),
                name: "Here origin")
        }
        client.autoAnswerChat { requestID in
            WireChatStarted(
                requestID: requestID, sessionID: SessionID(rawValue: "requester-session"))
        }

        let started = await fixture.store.startChatDirect(
            StartChatRequest(
                projectID: project.id, message: "run here", startOnRequestingDevice: true),
            requestID: "here-sanitized", from: requester)
        #expect(started.error == nil)
        let published = try #require(client.recordedCreateProjectRequests().first?.gitURL)
        #expect(published == "https://example.com/here/repo.git")
        #expect(!published.contains("exported-user"))
        #expect(!published.contains("exported-secret"))

        _ = try await fixture.repo.run(
            ["remote", "set-url", "origin", fixture.repo.root])
        let refused = await fixture.store.startChatDirect(
            StartChatRequest(
                projectID: project.id, message: "still here", startOnRequestingDevice: true),
            requestID: "here-local-refusal", from: requester)
        // No clone route, and this requester can't rebuild the project from shards either.
        #expect(refused.error
            == "The requesting Mac can't rebuild projects from Hydrangea right now, and this "
                + "repository has no git remote to clone.")
        #expect(client.recordedCreateProjectRequests().count == 1)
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
