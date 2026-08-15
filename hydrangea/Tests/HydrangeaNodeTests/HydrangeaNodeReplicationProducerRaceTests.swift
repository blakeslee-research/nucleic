import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

@Suite("HydrangeaNode checkpoint-2c replication producer gate")
struct HydrangeaNodeReplicationProducerRaceTests {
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
        let compatibility = NodeTestCompatibilityBridge(
            base: HydrangeaHostDelegateBridge(delegate: delegate))
        let runtime = NodeTestRuntime(
            suspension: .identityLoad,
            clientOwnership: .nodeOwned,
            durabilityOwnership: .nodeOwned,
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            compatibilityBridge: compatibility,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])

        let start = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        await clock.waitUntilSleeping()
        await clock.releaseOne(duration: .seconds(10))
        await clock.waitUntilSleeping(2)
        #expect(await durability.snapshot().ticks == 0)
        #expect(provider.value() == nil)

        await runtime.gate.release()
        await start.value
        await runtime.clientCommitSignal.waitUntilCount()
        let installedOwner = try #require(provider.value())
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
        // Phase 3: under `.nodeOwned` durability the lock trio is answered by the node's own
        // authority and never reaches the displaced compatibility implementation — the same
        // branch the manifests and shards above already take. `remote-session` is absent from the
        // (empty) lock-context batch, so it is remote by absence and the acquire is authorized;
        // the paths land in the engine the HARNESS injected, which is the borrow made visible.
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
        await adapter.hydrangeaLockRelease(lockRequest, from: "wrong-device")
        #expect(await runtime.lockEngine.heldPaths(session).isEmpty)

        let served = await durability.snapshot()
        let forwarded = compatibility.snapshot()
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
            clientOwnership: .nodeOwned,
            durabilityOwnership: .nodeOwned,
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
            clientOwnership: .nodeOwned,
            durabilityOwnership: .nodeOwned,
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
            await node.durabilityCompatibilityPort.produceBaseHistoryNow(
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

    // The other half of P1's inversion, and the reason the inversion is safe to make: with the
    // selector left at its shipped default the very same trio still lands on the displaced
    // compatibility implementation, byte-for-byte. P1 asserts `forwarded == 0` because the route
    // moved; this asserts `forwarded == 1` because the OLD route did not change underneath it.
    // Losing this test would make P1 unfalsifiable — a trio that forwarded nowhere at all would
    // satisfy it just as well.
    @Test("P4: compatibility durability keeps the lock trio on the displaced adapter")
    func compatibilityDurabilityKeepsLockTrioOnDisplacedAdapter() async throws {
        let delegate = NodeTestHostDelegate()
        let compatibility = NodeTestCompatibilityBridge(
            base: HydrangeaHostDelegateBridge(delegate: delegate))
        let runtime = NodeTestRuntime(
            durabilityOwnership: .compatibilityHook,
            compatibilityBridge: compatibility)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()

        let adapter = runtime.bridge(generation: 1)
        let session = SessionID(rawValue: "remote-session")
        let lockRequest = HydrangeaLockRequest(
            requestID: "wrong-project",
            projectUUID: UUID(),
            domainRef: "main",
            sessionID: session.rawValue,
            paths: ["Sources"])
        _ = await adapter.hydrangeaLockWouldBlock(lockRequest, from: "wrong-device")
        _ = await adapter.hydrangeaLockAcquire(lockRequest, from: "wrong-device")
        await adapter.hydrangeaLockRelease(lockRequest, from: "wrong-device")

        let forwarded = compatibility.snapshot()
        #expect(forwarded.lockWouldBlock == 1)
        #expect(forwarded.lockAcquire == 1)
        #expect(forwarded.lockRelease == 1)
        // No authority was ever constructed on this route, so the borrowed engine is untouched:
        // the node did not quietly arbitrate alongside the app.
        #expect(await runtime.lockEngine.heldPaths(session).isEmpty)

        await node.stop()
    }
}

private func nodeTestHead(projectUUID: UUID, snapshotSeq: UInt64) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "manifest-\(snapshotSeq)",
        ownerGeneration: 1,
        snapshotSeq: snapshotSeq)
}
