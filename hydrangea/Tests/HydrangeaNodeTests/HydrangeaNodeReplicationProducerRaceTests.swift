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

    /// A chat started on a peer arrives as a presence emission; it must reach the app while an
    /// earlier emission's replication reconcile is still waiting on a peer's heads. Replication
    /// runs only the newest roster and never re-runs for a change that touches sessions alone.
    @Test("P5: presence publishes past a stuck reconcile, which runs only the newest roster")
    func presenceIsNotHeldBehindAStuckReplicationReconcile() async throws {
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            suspension: .hydrangeaHeadFetch,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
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
        let client = runtime.client(generation: 1)
        client.emitPresence([presencePeer("peer-a")])
        await client.hydrangeaHeadFetchSignal.waitUntilCount()

        // The reconcile for peer-a is parked in its heads fetch. A new chat on peer-a still
        // reaches the app.
        client.emitPresence([presencePeer("peer-a", sessions: [presenceSession("new-chat")])])
        #expect(await eventually {
            await events.peerSnapshots().last?.peers.first?.sessions.map(\.sessionID)
                == [SessionID(rawValue: "new-chat")]
        })

        // Two roster changes queue behind the stuck fetch; only the newer one is reconciled.
        let diagnosticsBefore = await clientDiagnosticsCount(events)
        client.emitPresence([presencePeer("peer-a"), presencePeer("peer-b")])
        client.emitPresence([
            presencePeer("peer-a"), presencePeer("peer-b"), presencePeer("peer-c"),
        ])
        #expect(await eventually {
            await events.snapshot().contains {
                guard case .clientDiagnosticsChanged(let diagnostics) = $0 else { return false }
                return diagnostics.peerCount == 3
            }
        })
        #expect(await clientDiagnosticsCount(events) > diagnosticsBefore)
        // The client's empty start-up presence may or may not have reconciled before peer-a's
        // arrived; either way peer-a's is the one in flight.
        let blocked = await durability.snapshot().reconciles
        #expect(blocked.last == ["peer-a"])
        await runtime.gate.release()
        await durability.reconcileEntered.waitUntilCount(blocked.count + 1)
        #expect(await Array(durability.snapshot().reconciles.dropFirst(blocked.count))
            == [["peer-a", "peer-b", "peer-c"]])

        // A session-only change is published without a reconcile; the next roster change is.
        let diagnosticsBeforeSessionChange = await clientDiagnosticsCount(events)
        client.emitPresence([
            presencePeer("peer-a", sessions: [presenceSession("new-chat", lastSeq: 2)]),
            presencePeer("peer-b"), presencePeer("peer-c"),
        ])
        #expect(await eventually {
            await clientDiagnosticsCount(events) > diagnosticsBeforeSessionChange
        })
        client.emitPresence([
            presencePeer("peer-a"), presencePeer("peer-b"),
            presencePeer("peer-c", connected: false),
        ])
        await durability.reconcileEntered.waitUntilCount(blocked.count + 2)
        #expect(await Array(durability.snapshot().reconciles.dropFirst(blocked.count))
            == [["peer-a", "peer-b", "peer-c"], ["peer-a", "peer-b"]])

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
        // The GC run is detached from the pass and reads the clock itself: both finish before the
        // clock moves on.
        await clock.waitUntilSleeping(duration: .seconds(10))
        await node.garbageCollectionState.task?.value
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
        await clock.waitUntilSleeping(duration: .seconds(10))
        await node.garbageCollectionState.task?.value

        date.set(firstDue.addingTimeInterval(HydrangeaNode.garbageCollectionInterval - 1))
        await releaseProducerTurn(clock)
        await durability.tickEntered.waitUntilCount(4)
        await clock.waitUntilSleeping(duration: .seconds(10))
        await node.garbageCollectionState.task?.value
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

    @Test("GC cadence: a busy project is retried once its backoff runs out, not on the next turn")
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
        let firstDue = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID))
        date.set(firstDue)

        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(1)
        // The skip was an attempt: neither the very next turn nor one a second short of the first
        // backoff finds the project due.
        let backoff = HydrangeaNode.garbageCollectionRetryDelay(busySkips: 1)
        for offset in [0, backoff - 1] {
            await clock.waitUntilSleeping(duration: .seconds(10))
            await node.garbageCollectionState.task?.value
            date.set(firstDue.addingTimeInterval(offset))
            await releaseProducerTurn(clock)
            await clock.waitUntilSleeping(duration: .seconds(10))
            await node.garbageCollectionState.task?.value
            #expect(await durability.garbageCollectionCalls().count == 1)
        }
        date.set(firstDue.addingTimeInterval(backoff))
        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(2)
        while await node.diagnostics.garbageCollectionSnapshot().projects.first?.outcome
            != .reportOnly
        {
            await Task.yield()
        }

        #expect(await durability.garbageCollectionCalls().map(\.now)
            == [firstDue, firstDue.addingTimeInterval(backoff)])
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
        let firstDue = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID))
        date.set(firstDue)

        // The busy skip backs `first` off, so the next turn goes to `second`; `first` is retried
        // once its backoff has run out, and skipped busy again.
        for count in 1...2 {
            await releaseProducerTurn(clock)
            await durability.garbageCollectionOutcomeRecorded.waitUntilCount(count)
        }
        await clock.waitUntilSleeping(duration: .seconds(10))
        await node.garbageCollectionState.task?.value
        date.set(firstDue.addingTimeInterval(HydrangeaNode.garbageCollectionRetryDelay(busySkips: 1)))
        await releaseProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(3)
        await clock.waitUntilSleeping(duration: .seconds(10))
        await node.garbageCollectionState.task?.value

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

    // MARK: - Project mutation fence (global project-then-session order)

    /// The two locks are disjoint in time, so a held project writer costs exactly one project's
    /// *content*. The session half runs unfenced — every capturable session, the ones living in the
    /// fenced project included — and only that project's root/history production is skipped, while
    /// every other project's content is still produced in the same pass. The session under a
    /// transfer is excluded by the *session* authority, never by the fence.
    @Test("PF1: a held project writer omits only that project's content from the pass")
    func heldProjectWriterOmitsOnlyItsOwnProjectFromTheCadencePass() async throws {
        let heldUUID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-0000000000AA")!
        let openUUID = UUID(uuidString: "BBBBBBBB-0000-0000-0000-0000000000BB")!
        let heldProject = projectFenceProject(heldUUID, name: "fenced")
        let openProject = projectFenceProject(openUUID, name: "open")
        let heldSession = projectFenceSession("held-session", project: heldProject)
        let openSession = projectFenceSession("open-session", project: openProject)
        let movingSession = projectFenceSession("moving-session", project: openProject)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        // Staged out of canonical order: the pass sorts the inventory by project uuid before it
        // walks anything, so both halves see one stable order however the app enumerates.
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [openSession, movingSession, heldSession],
            projects: [openProject, heldProject])
        let base = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let durability = await MainActor.run {
            NodeTestProjectTickRuntime(base: base)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        await nodeTestHoldTransferWriter(
            node.transferClaimAuthority, sessionID: "moving-session")

        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: heldUUID, reason: "integrate")
        await releaseProducerTurn(clock)
        await base.tickEntered.waitUntilCount()
        // The project loop walks the fenced project first (canonical order) and skips it, so one
        // project tick means both projects have had their turn.
        await durability.projectTickEntered.waitUntilCount()

        var state = await base.snapshot()
        // The session half carries the pass's whole live inventory — it is what session identity is
        // canonicalized against and what the dispatch barrier measures — never narrowed by a fence
        // that has nothing to say about sessions.
        #expect(state.tickProjects == [[heldProject, openProject]])
        // `held-session` keeps ticking although its own project's writer is held; only the session
        // the transfer claimed is out.
        #expect(state.tickSessions == [[openSession, heldSession]])
        // The fenced project's content is the single casualty.
        #expect(await durability.projectTickLog() == [openUUID])

        await node.projectMutationFence.releaseWriter(writer)
        await releaseProducerTurn(clock)
        await base.tickEntered.waitUntilCount(2)
        await durability.projectTickEntered.waitUntilCount(3)

        state = await base.snapshot()
        #expect(state.tickProjects.last == [heldProject, openProject])
        // The session claim outlives the project writer, so `moving-session` stays out even now.
        #expect(state.tickSessions.last == [openSession, heldSession])
        #expect(await durability.projectTickLog() == [openUUID, heldUUID, openUUID])

        await node.stop()
    }

    /// Order, observed from inside a pass: parked in `capturableSessions()`, the session half is
    /// demonstrably running under no project lease at all — a writer for the pass's only project is
    /// granted on the spot instead of queuing, which it could not be had the pass still taken one
    /// batch reader up front. The fence is consulted only afterwards, one project at a time, so the
    /// writer that just took the project costs the pass that project's content and nothing else.
    @Test("PF2: the session half runs under no project lease, and content is fenced after it")
    func sessionHalfRunsUnfencedAndProjectContentIsFencedAfterIt() async throws {
        let openUUID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-0000000000CC")!
        let openProject = projectFenceProject(openUUID, name: "open")
        let openSession = projectFenceSession("open-session", project: openProject)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let sessionGate = NodeTestSuspensionGate()
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [openSession], projects: [openProject], sessionGate: sessionGate)
        let base = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let durability = await MainActor.run {
            NodeTestProjectTickRuntime(base: base)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))

        await releaseProducerTurn(clock)
        await sessionGate.waitUntilReached()
        // Granted, not queued: nothing holds a reader on this project while the session half runs.
        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: openUUID, reason: "integrate")
        #expect(writer.projectUUID == openUUID)
        #expect(await node.projectMutationFence.hasPendingWriter(projectUUID: openUUID) == false)

        await sessionGate.release()
        await base.tickEntered.waitUntilCount()
        // The session is captured anyway — a transfer's project writer must not stop the project's
        // other chats from being snapshotted for the duration of the move.
        #expect(await base.snapshot().tickSessions == [[openSession]])
        #expect(await base.snapshot().tickProjects == [[openProject]])
        // The producer parks on its next sleep only once the project loop has run, so an empty log
        // here is the loop's verdict rather than a race with it.
        await clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await durability.projectTickLog().isEmpty)

        await node.projectMutationFence.releaseWriter(writer)
        await clock.releaseOne(duration: .seconds(10))
        await durability.projectTickEntered.waitUntilCount()
        // One entry, from the second pass: the fenced pass really did contribute none.
        #expect(await durability.projectTickLog() == [openUUID])

        await node.stop()
    }

    /// Turn-boundary capture takes the same nonblocking reader as the cadence pass: it skips a
    /// project under a writer rather than parking the user's turn behind an integration, leaves
    /// the project next door alone, and captures normally once the writer is gone.
    @Test("PF3: turn-boundary capture skips a project under a writer")
    func turnBoundaryCaptureSkipsAProjectUnderAWriter() async throws {
        let heldUUID = UUID(uuidString: "DDDDDDDD-0000-0000-0000-0000000000DD")!
        let openUUID = UUID(uuidString: "EEEEEEEE-0000-0000-0000-0000000000EE")!
        let heldProject = projectFenceProject(heldUUID, name: "fenced")
        let openProject = projectFenceProject(openUUID, name: "open")
        let heldSession = projectFenceSession("held-session", project: heldProject)
        let openSession = projectFenceSession("open-session", project: openProject)
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [heldSession, openSession], projects: [heldProject, openProject])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()

        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: heldUUID, reason: "integrate")
        await node.captureDurabilitySession("held-session")
        #expect(await durability.snapshot().tickSessions.isEmpty)

        await node.captureDurabilitySession("open-session")
        #expect(await durability.snapshot().tickSessions == [[openSession]])

        await node.projectMutationFence.releaseWriter(writer)
        await node.captureDurabilitySession("held-session")
        #expect(await durability.snapshot().tickSessions == [[openSession], [heldSession]])

        await node.stop()
    }

    /// Retire resolves its project from the retention inventory — the batch that still names an
    /// archived session — and takes the same nonblocking reader, so it defers while a writer holds
    /// the project and lands once that writer releases. A session no inventory row names keeps its
    /// pre-fence behaviour and retires unfenced: retire only deletes this device's own hidden
    /// anchor refs, so refusing would strand them permanently rather than deferring them.
    @Test("PF4: retire defers under a project writer and runs once it releases")
    func retireDefersUnderAProjectWriterAndRunsOnceItReleases() async throws {
        let heldUUID = UUID(uuidString: "FFFFFFFF-0000-0000-0000-0000000000FF")!
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: heldUUID, lifecycle: .active, sessions: [
                .init(sessionID: "archived-session", lifecycle: .archived)
            ])
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()

        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: heldUUID, reason: "integrate")
        await node.retireDurabilitySession("archived-session", repoPath: "/tmp/fenced")
        #expect(await durability.retireCalls().isEmpty)

        await node.retireDurabilitySession("unattributable-session", repoPath: "/tmp/fenced")
        #expect(await durability.retireCalls().map(\.sessionID) == ["unattributable-session"])

        await node.projectMutationFence.releaseWriter(writer)
        await node.retireDurabilitySession("archived-session", repoPath: "/tmp/fenced")
        #expect(await durability.retireCalls().map(\.sessionID)
            == ["unattributable-session", "archived-session"])

        await node.stop()
    }

    /// The lease is per project and lives exactly as long as that project's turn, so a writer that
    /// queues while project A is being produced is granted when A's turn ends — not when the pass
    /// ends. Asserted from inside project B's turn: the grant lands while the pass is still
    /// running, which one batch reader spanning the whole pass could never do.
    @Test("PF5: a writer queued on one project is granted at that project's turn boundary")
    func writerQueuedOnOneProjectIsGrantedAtThatProjectsTurnBoundary() async throws {
        let firstUUID = UUID(uuidString: "11111111-0000-0000-0000-000000000011")!
        let secondUUID = UUID(uuidString: "22222222-0000-0000-0000-000000000022")!
        let firstProject = projectFenceProject(firstUUID, name: "first")
        let secondProject = projectFenceProject(secondUUID, name: "second")
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let firstGate = NodeTestSuspensionGate()
        let secondGate = NodeTestSuspensionGate()
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [], projects: [secondProject, firstProject])
        let base = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let durability = await MainActor.run {
            NodeTestProjectTickRuntime(
                base: base,
                projectTickGates: [firstUUID: firstGate, secondUUID: secondGate])
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await releaseProducerTurn(clock)
        // Parked inside the first project's turn, holding that project's reader and nothing else.
        await firstGate.waitUntilReached()

        let queuedWriter = Task {
            try await node.projectMutationFence.acquireWriter(
                projectUUID: firstUUID, reason: "integrate")
        }
        #expect(await waitUntilProjectWriterQueued(
            node.projectMutationFence, projectUUID: firstUUID))

        await firstGate.release()
        // The pass is not over — it is parked inside the *second* project's turn …
        await secondGate.waitUntilReached()
        // … and the first project's writer is already holding the project.
        let granted = try await queuedWriter.value
        #expect(granted.projectUUID == firstUUID)
        #expect(await durability.projectTickLog() == [firstUUID, secondUUID])

        await node.projectMutationFence.releaseWriter(granted)
        await secondGate.release()
        await node.stop()
    }

    /// A transfer holds its project's writer for the whole move — that is what makes "never
    /// root-capture mid-transfer" true — and it costs the project's content, not its chats. The
    /// moving session is excluded one lock in, by the per-session claim the transfer already holds;
    /// its siblings in the same project keep being captured throughout.
    @Test("PF6: a moving session's sibling keeps ticking while the transfer holds the writer")
    func movingSessionSiblingKeepsTickingUnderTheTransfersProjectWriter() async throws {
        let projectUUID = UUID(uuidString: "33333333-0000-0000-0000-000000000033")!
        let project = projectFenceProject(projectUUID, name: "moving")
        let movingSession = projectFenceSession("moving-session", project: project)
        let siblingSession = projectFenceSession("sibling-session", project: project)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [movingSession, siblingSession], projects: [project])
        let base = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let durability = await MainActor.run {
            NodeTestProjectTickRuntime(base: base)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        // Both halves of what a live transfer holds: the session claim and the project writer.
        await nodeTestHoldTransferWriter(
            node.transferClaimAuthority, sessionID: "moving-session")
        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: projectUUID, reason: "transfer")

        await releaseProducerTurn(clock)
        await base.tickEntered.waitUntilCount()

        #expect(await base.snapshot().tickSessions == [[siblingSession]])
        await clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await durability.projectTickLog().isEmpty)

        await node.projectMutationFence.releaseWriter(writer)
        await clock.releaseOne(duration: .seconds(10))
        await durability.projectTickEntered.waitUntilCount()
        // Content resumes once the move is done; the moving session stays out while its claim does.
        #expect(await durability.projectTickLog() == [projectUUID])
        #expect(await base.snapshot().tickSessions.last == [siblingSession])

        await node.stop()
    }
}

/// Two projects that differ only in identity, so a fence assertion cannot pass by accident.
private func projectFenceProject(_ uuid: UUID, name: String) -> HydrangeaService.ProjectInput {
    HydrangeaService.ProjectInput(
        uuid: uuid,
        displayName: name,
        rootPath: "/tmp/\(name)",
        defaultBranch: "main")
}

private func projectFenceSession(
    _ sessionID: String, project: HydrangeaService.ProjectInput
) -> HydrangeaService.SessionInput {
    HydrangeaService.SessionInput(
        sessionID: sessionID,
        worktreePath: "\(project.rootPath)/\(sessionID)",
        branch: "agent/\(sessionID)",
        baseSHA: "base",
        project: project)
}

/// The per-project half of a pass, made observable.
///
/// `tickProject` is defaulted to nothing on the runtime protocol, so the shared node double
/// inherits it and the producer's project loop leaves no trace — which is exactly the granularity
/// these fence tests are about. This forwards every other requirement to that shared double, so
/// `snapshot()`, `tickEntered` and every existing assertion keep meaning what they meant, and adds
/// the two things the loop needs: which projects were asked to produce content, in order, and a
/// per-project gate that parks the pass *inside* one project's turn, while that project's reader
/// lease — and only that project's — is held.
///
/// `tickSessions` is deliberately not implemented here: inheriting its default routes the session
/// half through `tick`, which is where the shared double already records.
@MainActor
private final class NodeTestProjectTickRuntime: HydrangeaDurabilityRuntime, @unchecked Sendable {
    let base: NodeTestDurabilityRuntime
    let projectTickEntered = NodeTestCounterSignal()
    private let projectTickGates: [UUID: NodeTestSuspensionGate]
    private var projectTicks: [UUID] = []

    init(
        base: NodeTestDurabilityRuntime,
        projectTickGates: [UUID: NodeTestSuspensionGate] = [:]
    ) {
        self.base = base
        self.projectTickGates = projectTickGates
    }

    /// The projects this pass produced content for, in the order it asked. A project the fence
    /// refused never appears.
    func projectTickLog() -> [UUID] { projectTicks }

    func tickProject(_ project: HydrangeaService.ProjectInput, now: Date) async {
        _ = now
        projectTicks.append(project.uuid)
        await projectTickEntered.record()
        if let gate = projectTickGates[project.uuid] { await gate.wait() }
    }

    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)? {
        get { base.onHeadAdvanced }
        set { base.onHeadAdvanced = newValue }
    }
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)? {
        get { base.onLockLedgerAdvanced }
        set { base.onLockLedgerAdvanced = newValue }
    }
    var advertisementDidChange: (@Sendable (HydrangeaStorageAdvertisement) async -> Void)? {
        get { base.advertisementDidChange }
        set { base.advertisementDidChange = newValue }
    }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async {
        await base.tick(sessions: sessions, projects: projects, now: now)
    }
    func tickSession(_ session: HydrangeaService.SessionInput) async {
        await base.tickSession(session)
    }
    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        await base.updatePolicy(policy)
    }
    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        await base.replacePlacementRoster(roster)
    }
    func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement? {
        await base.currentStorageAdvertisement()
    }
    func storagePolicy() async -> HydrangeaStoragePolicy { await base.storagePolicy() }
    func updatePeerConnections(_ connections: [String: Bool]) async {
        await base.updatePeerConnections(connections)
    }
    func retireSession(_ sessionID: String, repoPath: String) async {
        await base.retireSession(sessionID, repoPath: repoPath)
    }
    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        try await base.fetchCopies(
            projectUUID: projectUUID, candidates: candidates, progress: progress)
    }
    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        try await base.restoreWorktree(
            projectRepoPath: projectRepoPath, projectUUID: projectUUID, sessionID: sessionID,
            at: worktreePath, manifestID: manifestID, candidates: candidates, progress: progress)
    }
    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        base.activateReplication(transport: transport)
    }
    func deactivateReplication() { base.deactivateReplication() }
    func reconcile(peers: [String]) async { await base.reconcile(peers: peers) }
    func observePeerHead(
        _ head: HydrangeaHead, from deviceID: String, candidates: [String]
    ) async {
        await base.observePeerHead(head, from: deviceID, candidates: candidates)
    }
    func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead] {
        await base.headsSnapshot(projectUUID: projectUUID)
    }
    func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.manifestBlob(id: id, projectUUID: projectUUID)
    }
    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.shardBlob(id: id, projectUUID: projectUUID)
    }
    func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord,
        project: HydrangeaService.ProjectInput,
        sessionDeviceID: String?
    ) async {
        await base.appendLockEvent(record, project: project, sessionDeviceID: sessionDeviceID)
    }
    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        await base.remoteLockAuthority(projectUUID: projectUUID, localDeviceID: localDeviceID)
    }
    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await base.lockFenceSatisfied(heads, projectRoots: projectRoots)
    }
    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        await base.produceSessionHistoryNow(session)
    }
    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        await base.produceBaseHistoryNow(project, branch: branch)
    }
    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        await base.lockFold(projectUUID: projectUUID)
    }
    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        await base.storeSnapshot(peers: peers)
    }
    func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport {
        await base.collectGarbage(
            projectUUID: projectUUID, mode: mode, now: now, fullModePolicy: fullModePolicy)
    }
    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?, connectedPeers: Set<String>,
        now: Date, inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        await base.runStorageEvictionPass(
            inventory: inventory, connectedPeers: connectedPeers, now: now, inspectAll: inspectAll)
    }
    func reconcileHoldingLedgers(now: Date) async {
        await base.reconcileHoldingLedgers(now: now)
    }
    func recoverPendingEvictions() async -> [UUID] { await base.recoverPendingEvictions() }
    func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int) {
        await base.evictionRecoveryCounts()
    }
    func locallyEvictedProjects() async -> Set<UUID>? { await base.locallyEvictedProjects() }
    func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission {
        await base.captureAdmission(projectUUID: projectUUID)
    }
    func reevaluateBudget() async { await base.reevaluateBudget() }
    func knownStoreProjects() async -> [UUID] { await base.knownStoreProjects() }
    func evictStoreProject(_ projectUUID: UUID) async {
        await base.evictStoreProject(projectUUID)
    }
}

/// The deterministic seam: writer preference closes the project the moment the writer queues, so
/// this reports the queued-but-not-yet-granted state a race assertion needs.
private func waitUntilProjectWriterQueued(
    _ fence: HydrangeaProjectMutationFence, projectUUID: UUID
) async -> Bool {
    for _ in 0..<1_000 {
        if await fence.hasPendingWriter(projectUUID: projectUUID) { return true }
        await Task.yield()
    }
    return await fence.hasPendingWriter(projectUUID: projectUUID)
}

private func presencePeer(
    _ deviceID: String, connected: Bool = true, sessions: [WireSessionSummary] = []
) -> PeerClient.PeerPresence {
    PeerClient.PeerPresence(
        deviceID: deviceID,
        label: deviceID,
        connected: connected,
        transport: connected ? .lan : nil,
        sessions: sessions)
}

private func presenceSession(_ id: String, lastSeq: UInt64 = 1) -> WireSessionSummary {
    WireSessionSummary(
        sessionID: SessionID(rawValue: id), projectID: "project", projectName: "Project",
        backend: .claudeCode, status: .running, title: id, branch: "nucleic/\(id)",
        lastSeq: lastSeq, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
}

private func clientDiagnosticsCount(_ events: NodeTestEventLog) async -> Int {
    await events.snapshot().filter {
        guard case .clientDiagnosticsChanged = $0 else { return false }
        return true
    }.count
}

/// Bounded so a regression fails the test instead of hanging it.
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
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

// MARK: - Retained roots through the producer's transport

extension HydrangeaNodeReplicationProducerRaceTests {
    /// The coordinator completes a bounded head through `PeerTransport.fetchRetainedRoots`; the
    /// producer must wire it to the client (and through the trace split's main transport), or a
    /// fresh device's first restore of a large lane fails until a background page-in lands.
    @Test func theProducersTransportFetchesRetainedRootsThroughThePeerClient() async throws {
        let projectUUID = UUID()
        let head = nodeTestHead(projectUUID: projectUUID, snapshotSeq: 1)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, emittedHead: head)
        }
        let factory = NodeTestDurabilityFactoryProbe(runtime: durability)
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        var transport: HydrangeaSyncCoordinator.PeerTransport?
        for _ in 0..<500 {
            transport = await MainActor.run { durability.activeReplicationTransport() }
            if transport != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let active = try #require(transport)

        let known = [
            HydrangeaRetainedRestoreRoot(
                manifestID: "known-root", ownerGeneration: 1, snapshotSeq: 1,
                successorCheckpointManifestID: head.manifestID),
        ]
        let fetched = await active.fetchRetainedRoots("holder-mac", head, known)

        #expect(fetched?.map(\.manifestID) == ["known-root", "runtime-root"])
        let calls = runtime.client(generation: 1).retainedRootsFetches
        #expect(calls.count == 1)
        #expect(calls.first?.peer == "holder-mac")
        #expect(calls.first?.manifestID == head.manifestID)
        #expect(calls.first?.known == 1)
        await node.stop()
    }
}
