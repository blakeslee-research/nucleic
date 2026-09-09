import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

@Suite("HydrangeaNode checkpoint-2c replication producer gate")
struct HydrangeaNodeReplicationProducerRaceTests {
    @Test func projectKeyMigrationPreparationIsScheduledOncePerRuntimeInstall() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let order = ProjectKeyMigrationPreparationProbe()
        let factory = HydrangeaDurabilityRuntimeFactory { _, _, _ in
            order.record("factory")
            return durability
        }
        let escrow = HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: { order.record("prepare") },
            escrow: nil,
            recover: nil)
        let box = HydrangeaDurabilityRuntimeBox()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-runtime-\(UUID().uuidString)")

        try await box.installIfNeeded(
            factory: factory, root: root, escrow: escrow, ownerDeviceID: provider)
        try await box.installIfNeeded(
            factory: factory, root: root, escrow: escrow, ownerDeviceID: provider)

        #expect(order.snapshot() == ["prepare", "factory"])
    }

    @Test("P1: lifecycle keeps one producer, observer, and replication owner")
    func lifecycleMaintainsSingleProducerObserverAndReplicationOwner() async throws {
        let projectUUID = UUID()
        let head = nodeTestHead(projectUUID: projectUUID, snapshotSeq: 1)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, emittedHead: head)
        }
        let factory = NodeTestDurabilityFactoryProbe(runtime: durability)
        let delegate = NodeTestHostDelegate()
        let hostBridge = NodeTestHostBridge(
            base: HydrangeaHostDelegateBridge(delegate: delegate))
        let runtime = NodeTestRuntime(
            suspension: .identityLoad,
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            hostBridge: hostBridge,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])

        let start = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        // The identity is the first thing a generation resolves (the 0.8.1 (996) fix): while it
        // is parked, no durability runtime has been made, nothing sleeps on the clock, and
        // nothing ticks. Before the fix the producer was already running here, gating each pass
        // on the unresolved provider instead.
        #expect(factory.makeCount() == 0)
        #expect(await durability.snapshot().ticks == 0)
        #expect(provider.value() == nil)

        await runtime.gate.release()
        await start.value
        await runtime.clientCommitSignal.waitUntilCount()
        let installedOwner = try #require(provider.value())
        await clock.waitUntilSleeping(duration: .seconds(10))
        await clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()

        var durabilityState = await durability.snapshot()
        #expect(factory.makeCount() == 1)
        #expect(durabilityState.ticks == 1)
        #expect(durabilityState.tickOwnerDeviceIDs == [installedOwner])
        #expect(durabilityState.activations == 1)
        #expect(durabilityState.maximumActiveReplicationTransports == 1)
        #expect(runtime.client(generation: 1).snapshot().headObserverInstallCalls == 1)

        let adapter = runtime.bridge(generation: 1)
        #expect(await adapter.hydrangeaHeads(projectUUID: projectUUID) == [head])
        #expect(await adapter.hydrangeaManifestBlob(
            id: head.manifestID, projectUUID: projectUUID) == Data("node-manifest".utf8))
        #expect(await adapter.hydrangeaShardBlob(
            id: "shard-1", projectUUID: projectUUID) == Data("node-shard".utf8))
        // Phase 3: the lock trio is answered by the node's own authority and never reaches the
        // displaced host-bridge implementation — the same branch the manifests and shards above
        // already take. `remote-session` is absent from the (empty) lock-context batch, so it is
        // remote by absence and the acquire is authorized; the paths land in the engine the
        // HARNESS injected, which is the borrow made visible.
        let session = SessionID(rawValue: "remote-session")
        let lockRequest = HydrangeaLockRequest(
            requestID: "wrong-project",
            projectUUID: projectUUID,
            domainRef: "main",
            sessionID: session.rawValue,
            paths: ["Sources"])
        #expect(await adapter.hydrangeaLockWouldBlock(
            lockRequest, from: "wrong-device") == false)
        #expect(await adapter.hydrangeaLockAcquire(
            lockRequest, from: "wrong-device") == .granted)
        #expect(await runtime.lockEngine.heldPaths(session) == ["Sources"])
        #expect(await adapter.hydrangeaLockRelease(
            lockRequest, from: "wrong-device"))
        #expect(await runtime.lockEngine.heldPaths(session).isEmpty)

        let served = await durability.snapshot()
        let forwarded = hostBridge.snapshot()
        #expect(served.headsServed == 1)
        #expect(served.manifestsServed == 1)
        #expect(served.shardsServed == 1)
        #expect(forwarded.heads == 0)
        #expect(forwarded.manifests == 0)
        #expect(forwarded.shards == 0)
        #expect(forwarded.lockWouldBlock == 0)
        #expect(forwarded.lockAcquire == 0)
        #expect(forwarded.lockRelease == 0)

        let producerGeneration = await node.diagnostics.durabilitySnapshot()
            .producerGenerationID
        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        await runtime.clientCommitSignal.waitUntilCount(2)
        durabilityState = await durability.snapshot()
        #expect(factory.makeCount() == 1)
        #expect(durabilityState.activations == 2)
        #expect(durabilityState.deactivations == 1)
        #expect(durabilityState.maximumActiveReplicationTransports == 1)
        #expect(runtime.client(generation: 2).snapshot().headObserverInstallCalls == 1)
        #expect(await node.diagnostics.durabilitySnapshot().producerGenerationID
            == producerGeneration)

        await node.stop()
        durabilityState = await durability.snapshot()
        #expect(durabilityState.deactivations == 2)
        #expect(await node.diagnostics.durabilitySnapshot().state == .off)
        #expect(runtime.snapshot().listeners.allSatisfy { $0.stopCalls == 1 })

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount(3)
        #expect(factory.makeCount() == 1)
        #expect(await durability.snapshot().activations == 3)
        #expect(await durability.snapshot().maximumActiveReplicationTransports == 1)
        await node.stop()
        #expect(await durability.snapshot().deactivations == 3)
        #expect(runtime.snapshot().listeners.allSatisfy { $0.stopCalls == 1 })
    }

    @Test("P2: suspended tick rebinds its announcement and reconcile to the new client")
    func suspendedProducerTickRebindsAnnouncementAndReconcileToNewClient() async throws {
        let projectUUID = UUID()
        let head = nodeTestHead(projectUUID: projectUUID, snapshotSeq: 2)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let tickGate = NodeTestSuspensionGate()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                tickGate: tickGate,
                emittedHead: head)
        }
        let factory = NodeTestDurabilityFactoryProbe(runtime: durability)
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])
        let events = NodeTestEventLog()
        let eventTask = Task {
            for await event in node.events { await events.record(event) }
        }
        defer { eventTask.cancel() }

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        await clock.waitUntilSleeping(2)
        await clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()

        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        await runtime.clientCommitSignal.waitUntilCount(2)
        await tickGate.release()
        await events.waitForDurabilityHeads(1)

        #expect(await durability.snapshot().ticks == 1)
        #expect(await durability.snapshot().headCallbacks == 1)
        #expect(runtime.nodeBroadcastCount(generation: 1) == 0)
        #expect(runtime.nodeBroadcastCount(generation: 2) == 1)

        runtime.client(generation: 2).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "new-generation-peer",
                label: "New generation",
                connected: true,
                transport: .lan),
        ])
        await runtime.client(generation: 2).hydrangeaHeadFetchSignal.waitUntilCount()
        #expect(runtime.client(generation: 1).snapshot().hydrangeaHeadFetchCalls == 0)
        #expect(runtime.client(generation: 2).snapshot().hydrangeaHeadFetchCalls == 1)
        #expect(await durability.snapshot().reconciles.last == ["new-generation-peer"])

        await node.stop()
    }

    @Test("P3: stop drains retired head work and local tick consumes one safe batch")
    func stopDrainsRetiredHeadWorkAndLocalTickConsumesCompleteSafeBatch() async throws {
        let projectUUID = UUID()
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID,
            displayName: "Test Project",
            rootPath: "/tmp/project",
            defaultBranch: "main")
        let session = HydrangeaService.SessionInput(
            sessionID: "safe-session",
            worktreePath: "/tmp/project/worktree",
            branch: "agent/safe-session",
            baseSHA: "base",
            project: project)
        let head = nodeTestHead(projectUUID: projectUUID, snapshotSeq: 3)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let observeGate = NodeTestSuspensionGate()
        let baseGate = NodeTestSuspensionGate()
        let dataSource = NodeTestDurabilityDataSource()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                observeGate: observeGate,
                baseProduceGate: baseGate,
                emittedHead: head)
        }
        let factory = NodeTestDurabilityFactoryProbe(runtime: durability)
        let runtime = NodeTestRuntime(
            suspension: .hydrangeaHeadFetch,
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])
        let events = NodeTestEventLog()
        let eventTask = Task {
            for await event in node.events { await events.record(event) }
        }
        defer { eventTask.cancel() }

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "suspended-fetch-peer",
                label: "Suspended fetch",
                connected: true,
                transport: .lan),
        ])
        await runtime.client(generation: 1).hydrangeaHeadFetchSignal.waitUntilCount()
        let observer = Task {
            await runtime.client(generation: 1).emitHydrangeaHead(
                head, from: "observer-peer")
        }
        await durability.observeEntered.waitUntilCount()
        let port = Task {
            await node.durabilityPort.produceBaseHistoryNow(
                project, branch: "main")
        }
        await durability.baseProduceEntered.waitUntilCount()

        let stopped = NodeTestCompletionProbe()
        let stop = Task {
            await node.stop()
            await stopped.record()
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.count() == 0)
        await baseGate.release()
        _ = await port.value
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.count() == 0)
        await observeGate.release()
        await observer.value
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.count() == 0)
        await runtime.gate.release()
        await stop.value
        #expect(await stopped.count() == 1)
        #expect(await events.recordedDurabilityHeadCount() == 0)
        #expect(runtime.nodeBroadcastCount(generation: 1) == 0)

        await dataSource.stage(sessions: [session], projects: [project])
        let startedBeforeLocal = await clock.snapshot().started
        await node.restartTransports(NodeTestRuntime.selection([]))
        await node.start()
        await clock.waitUntilSleeping(startedBeforeLocal + 1)
        await clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()
        await events.waitForDurabilityHeads(1)

        var durabilityState = await durability.snapshot()
        #expect(durabilityState.tickSessions == [[session]])
        #expect(durabilityState.tickProjects == [[project]])
        #expect(await dataSource.snapshot() == .init(sessionCalls: 1, projectCalls: 1))
        #expect(await events.recordedDurabilityHeadCount() == 1)
        let localHostCount = runtime.snapshot().hosts.count
        #expect(runtime.nodeBroadcastCount(generation: localHostCount) == 0)

        await node.restartTransports(NodeTestRuntime.selection([.lan]))
        await runtime.clientCommitSignal.waitUntilCount(2)
        let committedHost = runtime.snapshot().hosts.count
        #expect(runtime.nodeBroadcastCount(generation: committedHost) == 1)
        #expect(await events.recordedDurabilityHeadCount() == 1)

        let firstOwner = try #require(provider.value())
        let startedBeforeBlockedTick = await clock.snapshot().started
        provider.invalidate()
        await clock.releaseOne(duration: .seconds(10))
        await clock.waitUntilSleeping(startedBeforeBlockedTick + 1)
        #expect(await durability.snapshot().ticks == 1)
        provider.install("replacement-device")
        await clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount(2)

        durabilityState = await durability.snapshot()
        #expect(factory.makeCount() == 1)
        #expect(durabilityState.tickOwnerDeviceIDs == [firstOwner, "replacement-device"])
        #expect(durabilityState.maximumConcurrentProducingOperations == 1)

        await node.stop()
    }

    @Test("GC cadence: delayed jittered start, one due project per turn, hourly retry")
    func garbageCollectionCadenceIsFairAndPerProject() async throws {
        let first = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let second = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let date = NodeTestDateProbe(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: second, lifecycle: .archived, sessions: [
                .init(sessionID: "archived", lifecycle: .archived)
            ]),
            .init(projectUUID: first, lifecycle: .active, sessions: []),
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            garbageCollectionMode: .orphanOnly,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        let firstDue = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID))

        date.set(firstDue.addingTimeInterval(-1))
        await releaseProducerTurn(clock)
        await durability.tickEntered.waitUntilCount(1)
        #expect(await durability.garbageCollectionCalls().isEmpty)

        date.set(firstDue)
        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(1)
        while await node.diagnostics.garbageCollectionSnapshot().projects.count != 1 {
            await Task.yield()
        }
        #expect(await durability.garbageCollectionCalls().map(\.projectUUID) == [first])

        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(2)
        while await node.diagnostics.garbageCollectionSnapshot().projects.count != 2 {
            await Task.yield()
        }
        #expect(await durability.garbageCollectionCalls().map(\.projectUUID) == [first, second])

        date.set(firstDue.addingTimeInterval(HydrangeaNode.garbageCollectionInterval - 1))
        await releaseProducerTurn(clock)
        await durability.tickEntered.waitUntilCount(4)
        #expect(await durability.garbageCollectionCalls().count == 2)

        date.set(firstDue.addingTimeInterval(HydrangeaNode.garbageCollectionInterval))
        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(3)
        while await node.diagnostics.garbageCollectionSnapshot().lastAttemptAt
            != firstDue.addingTimeInterval(HydrangeaNode.garbageCollectionInterval)
        {
            await Task.yield()
        }
        #expect(await durability.garbageCollectionCalls().map(\.projectUUID) == [first, second, first])
        let diagnostics = await node.diagnostics.garbageCollectionSnapshot()
        #expect(diagnostics.mode == .orphanOnly)
        #expect(diagnostics.projects.map(\.projectUUID) == [first, second])
        await node.stop()
    }

    @Test("GC cadence: busy projects retry on the next producer turn")
    func garbageCollectionBusySkipRetriesLater() async throws {
        let projectUUID = UUID()
        let date = NodeTestDateProbe(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: projectUUID, lifecycle: .active, sessions: [])
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                garbageCollectionOutcomes: [.skippedBusy, .reportOnly])
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        date.set(Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID)))

        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(1)
        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(2)
        while await node.diagnostics.garbageCollectionSnapshot().projects.first?.outcome
            != .reportOnly
        {
            await Task.yield()
        }

        #expect(await durability.garbageCollectionCalls().count == 2)
        #expect(await node.diagnostics.garbageCollectionSnapshot().projects.first?.outcome
            == .reportOnly)
        await node.stop()
    }

    @Test("GC cadence: a perpetually busy project cannot starve later due projects")
    func garbageCollectionBusySkipRotatesToTheNextDueProject() async throws {
        let first = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let second = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let date = NodeTestDateProbe(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: second, lifecycle: .active, sessions: []),
            .init(projectUUID: first, lifecycle: .active, sessions: []),
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                garbageCollectionOutcomes: [.skippedBusy, .reportOnly, .skippedBusy])
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        date.set(Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID)))

        for count in 1...3 {
            await releaseProducerTurn(clock)
            await durability.garbageCollectionOutcomeRecorded.waitUntilCount(count)
        }
        await clock.waitUntilSleeping(duration: .seconds(10))

        #expect(await durability.garbageCollectionCalls().map(\.projectUUID)
            == [first, second, first])
        #expect(await durability.recordedGarbageCollectionReports().map(\.outcome)
            == [.skippedBusy, .reportOnly, .skippedBusy])
        #expect(await node.diagnostics.garbageCollectionSnapshot().projects.map(\.projectUUID)
            == [first, second])
        await node.stop()
    }

    @Test("GC lifecycle: stop drains an admitted pass and cancels new attempts")
    func garbageCollectionStopDrainsAdmittedPass() async throws {
        let projectUUID = UUID()
        let date = NodeTestDateProbe(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = NodeTestClockProbe()
        let gate = NodeTestSuspensionGate()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: projectUUID, lifecycle: .active, sessions: [])
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                garbageCollectionGate: gate)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        date.set(Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID)))
        await clock.waitUntilSleeping(duration: .seconds(10))
        await clock.releaseOne(duration: .seconds(10))
        await durability.garbageCollectionEntered.waitUntilCount()

        let stopped = NodeTestCompletionProbe()
        let stop = Task {
            await node.stop()
            await stopped.record()
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.count() == 0)
        await gate.release()
        await stop.value
        #expect(await stopped.count() == 1)
        #expect(await durability.garbageCollectionCalls().count == 1)
    }

    // MARK: - Archive-time retirement (§7.4)

    /// The archive seam takes the same producing gate a capture does — so ref deletion is
    /// drained by `stop` rather than outliving `stopSyncServer` — and forwards the app-supplied
    /// `repoPath` verbatim, because a retired session is exactly the one `capturableSessions()`
    /// no longer reports.
    @Test("P4: retire routes through the producing gate with the caller's path")
    func retireRoutesThroughTheProducingGateWithTheAppSuppliedPath() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()

        await node.retireDurabilitySession("archived-1", repoPath: "/tmp/project/worktree")
        await node.retireDurabilitySession("archived-2", repoPath: "/tmp/project")

        #expect(await durability.retireCalls() == [
            .init(sessionID: "archived-1", repoPath: "/tmp/project/worktree"),
            .init(sessionID: "archived-2", repoPath: "/tmp/project"),
        ])
        // It went through the *producing* gate, so it is enrolled in the same drain a tick is.
        #expect(await durability.snapshot().maximumConcurrentProducingOperations == 1)
        #expect(await durability.snapshot().ticks == 0)  // and it is not a capture

        await node.stop()
    }

    /// A session move holds the transfer writer; the capture lease is refused, so the retire
    /// skips rather than blocking the archive behind a transfer. Safe only because the
    /// archived-worktree sweep re-attempts it later — asserted at the app layer.
    @Test("P4: retire skips while a transfer writer holds the session")
    func retireIsSkippedWhileATransferWriterHoldsTheSession() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()

        await nodeTestHoldTransferWriter(
            node.transferClaimAuthority, sessionID: "moving-session")

        await node.retireDurabilitySession("moving-session", repoPath: "/tmp/project")
        #expect(await durability.retireCalls().isEmpty)

        // An unrelated session in the same node is unaffected.
        await node.retireDurabilitySession("other-session", repoPath: "/tmp/project")
        #expect(await durability.retireCalls().map(\.sessionID) == ["other-session"])

        await node.stop()
    }

    /// Once production stops accepting, the retire is dropped rather than queued — and, being a
    /// producing operation, it can no longer be started after `stop` has drained.
    @Test("P4: retire is dropped once production stops accepting")
    func retireIsDroppedOnceProductionStopsAccepting() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await node.retireDurabilitySession("before-stop", repoPath: "/tmp/project")
        await node.stop()

        await node.retireDurabilitySession("after-stop", repoPath: "/tmp/project")

        #expect(await durability.retireCalls().map(\.sessionID) == ["before-stop"])
    }
}

private func releaseProducerTurn(_ clock: NodeTestClockProbe) async {
    await clock.waitUntilSleeping(duration: .seconds(10))
    await clock.releaseOne(duration: .seconds(10))
}

private final class NodeTestDateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: Date) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

private func nodeTestHead(projectUUID: UUID, snapshotSeq: UInt64) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "manifest-\(snapshotSeq)",
        ownerGeneration: 1,
        snapshotSeq: snapshotSeq)
}

private final class ProjectKeyMigrationPreparationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func record(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
