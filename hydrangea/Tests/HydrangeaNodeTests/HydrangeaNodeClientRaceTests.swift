import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode checkpoint-2b client gate")
struct HydrangeaNodeClientRaceTests {
    @Test(
        "Gate A: superseded client start cannot publish or leak presence",
        arguments: [
            NodeTestSuspension.clientHandlerInstallation,
            NodeTestSuspension.clientStart,
        ])
    func supersededClientStart(suspension: NodeTestSuspension) async throws {
        let runtime = NodeTestRuntime(
            suspension: suspension,
            clientOwnership: .nodeOwned)
        let node = runtime.makeNode(enabled: [.lan])
        let eventLog = NodeTestEventLog()
        let eventTask = Task {
            for await event in node.events { await eventLog.record(event) }
        }
        defer { eventTask.cancel() }

        let oldStart = Task { await node.start() }
        await runtime.gate.waitUntilReached()

        let stop = Task { await node.stop() }
        while await node.desiredRunning { await Task.yield() }
        await node.restartTransports(TransportSelection(
            enabled: [.lan],
            directPathEnabled: true))
        await node.start()

        #expect(runtime.snapshot().storeInstanceCount == 1)
        await runtime.gate.release()
        await oldStart.value
        await stop.value
        await runtime.clientCommitSignal.waitUntilCount()

        let committed = await runtime.snapshotWithNodeState()
        let oldClient = try #require(committed.clients.first { $0.generationID == 1 })
        let newClient = try #require(committed.clients.first { $0.generationID == 2 })
        let oldBrowser = try #require(committed.discoveries.first { $0.generationID == 1 })

        #expect(committed.committedClientGenerationIDs == [2])
        #expect(oldClient.published == false)
        #expect(oldClient.stopCalls == 1)
        #expect(oldBrowser.stopCalls == 1)
        #expect(newClient.installedHandlers == Set(NodeTestClientHandler.allCases))
        #expect(newClient.handlersAtStart == Set(NodeTestClientHandler.allCases))
        #expect(newClient.handlerInstallationEntries == NodeTestClientHandler.allCases.count)
        #expect(newClient.handlerInstallationCompletions == NodeTestClientHandler.allCases.count)
        #expect(newClient.startCalls == 1)
        #expect(newClient.published)
        #expect(newClient.localAddressUpdates.isEmpty == false)
        #expect(committed.clients.filter(\.isLive).map(\.generationID) == [2])
        #expect(committed.outstandingChatWaiters == 0)
        #expect(committed.outstandingProjectWaiters == 0)

        let clientStopIndex = try #require(
            committed.lifecycle.firstIndex(of: "client-stop:1"))
        let hostStopIndex = try #require(
            committed.lifecycle.firstIndex(of: "host-stop:1"))
        let newClientStartIndex = try #require(
            committed.lifecycle.firstIndex(of: "client-start:2"))
        let newClientPublishIndex = try #require(
            committed.lifecycle.firstIndex(of: "client-published:2"))
        #expect(clientStopIndex < hostStopIndex)
        #expect(newClientStartIndex < newClientPublishIndex)

        let peerEventsBefore = await eventLog.peerSnapshots().count
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "retired-peer",
                label: "Retired",
                connected: true),
        ])
        runtime.client(generation: 2).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "live-peer",
                label: "Live",
                connected: true),
        ])
        await eventLog.waitForPeerSnapshots(peerEventsBefore + 1)

        let peerEvents = await eventLog.peerSnapshots()
        #expect(peerEvents.dropFirst(peerEventsBefore).count == 1)
        #expect(peerEvents.last?.generationID == 2)
        #expect(peerEvents.last?.peers.map(\.deviceID) == ["live-peer"])
        #expect(peerEvents.allSatisfy { snapshot in
            snapshot.peers.allSatisfy { $0.deviceID != "retired-peer" }
        })

        await node.stop()
        let stopped = runtime.snapshot()
        #expect(stopped.clients.first { $0.generationID == 2 }?.stopCalls == 1)
        #expect(stopped.discoveries.first { $0.generationID == 2 }?.stopCalls == 1)
        #expect(stopped.pathMonitors.first { $0.generationID == 2 }?.stopCalls == 1)
    }
}
