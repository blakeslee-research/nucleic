import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode server lifecycle")
struct HydrangeaNodeServerTests {
    @Test("A: superseded starts abandon the old generation", arguments: NodeTestSuspension.allCases)
    func supersededStart(suspension: NodeTestSuspension) async {
        let oldMethods: Set<ListenerTransport> = suspension == .tailnetLogin ? [.tailnet] : [.lan]
        let newMethods: Set<ListenerTransport> = suspension == .tailnetLogin ? [.lan] : [.tailnet]
        let runtime = NodeTestRuntime(suspension: suspension)
        let node = runtime.makeNode(enabled: oldMethods)

        let oldStart = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        await node.stop()
        await node.restartTransports(NodeTestRuntime.selection(newMethods))
        await node.start()
        await runtime.gate.release()
        await oldStart.value

        #expect(await nodeTestEventually {
            await node.diagnostics.serverSnapshot().state == .running
        })
        let diagnostics = await node.diagnostics.serverSnapshot()
        let snapshot = runtime.snapshot()
        let abandoned = snapshot.listeners.filter { $0.generation == 1 }
        let committed = snapshot.listeners.filter { $0.generation == 2 }

        #expect(snapshot.hosts.count == 2)
        #expect(snapshot.committedGenerationIDs == [2])
        #expect(snapshot.listeners.filter(\.isLive).count == 1)
        #expect(abandoned.count == 1)
        #expect(abandoned.allSatisfy { !$0.isLive && $0.stopCalls == 1 })
        #expect(committed.count == 1)
        #expect(committed.allSatisfy {
            $0.isLive && $0.startCalls == 1 && $0.stopCalls == 0
                && newMethods.contains($0.transport)
        })
        #expect(snapshot.hosts[1].startCalls == 1)
        #expect(snapshot.hosts[1].stopCalls == 0)
        if suspension == .hostStart {
            #expect(snapshot.hosts[0].startCalls == 1)
            #expect(snapshot.hosts[0].stopCalls == 1)
        } else {
            #expect(snapshot.hosts[0].startCalls == 0)
            #expect(snapshot.hosts[0].stopCalls == 0)
            #expect(snapshot.tailnetStopCalls == 1)
        }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.enabledTransports == newMethods)
        #expect(diagnostics.activeTransports == newMethods)
        #expect(diagnostics.lastError == nil)

        await node.stop()
    }

    @Test("B: one failed child preserves a running healthy listener")
    func partialListenerFailure() async {
        let runtime = NodeTestRuntime(listenerModes: [.tailnet: .fails("login refused")])
        let node = runtime.makeNode(enabled: [.lan, .tailnet])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let listeners = runtime.snapshot().listeners
        let failedRow = diagnostics.transportRows.first { $0.transport == .tailnet }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.activeTransports == [.lan])
        #expect(diagnostics.lastError == nil)
        #expect(failedRow?.state == .unavailable)
        #expect(failedRow?.message == "Tailscale: login refused")
        #expect(listeners.filter(\.isLive).map(\.transport) == [.lan])
        #expect(listeners.first { $0.transport == .tailnet }?.startCalls == 1)

        await node.stop()
    }

    @Test("B: total listener failure preserves every row and commits nothing")
    func totalListenerFailure() async {
        let runtime = NodeTestRuntime(listenerModes: [
            .lan: .fails("port unavailable"),
            .tailnet: .fails("login refused"),
        ])
        let node = runtime.makeNode(enabled: [.lan, .tailnet])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let snapshot = runtime.snapshot()
        let rows = Dictionary(uniqueKeysWithValues: diagnostics.transportRows.map {
            ($0.transport, $0)
        })
        #expect(diagnostics.state == .off)
        #expect(diagnostics.activeTransports.isEmpty)
        #expect(diagnostics.lastError?.code == .noViableListener)
        #expect(rows[.lan]?.state == .unavailable)
        #expect(rows[.lan]?.message == "LAN: port unavailable")
        #expect(rows[.tailnet]?.state == .unavailable)
        #expect(rows[.tailnet]?.message == "Tailscale: login refused")
        #expect(snapshot.committedGenerationIDs.isEmpty)
        #expect(snapshot.listeners.allSatisfy { !$0.isLive && $0.stopCalls == 1 })

        await node.stop()
    }

    @Test("B: a retrying relay is viable but degraded")
    func retryingRelayIsDegraded() async {
        let runtime = NodeTestRuntime(
            relayInitialFailure: "Relay: dial failed Retrying…")
        let node = runtime.makeNode(enabled: [.relay])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let relay = diagnostics.transportRows.first { $0.transport == .relay }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.lastError == nil)
        #expect(diagnostics.activeTransports.isEmpty)
        #expect(relay?.state == .degraded)
        #expect(relay?.message?.contains("Retrying") == true)
        #expect(runtime.snapshot().committedGenerationIDs == [1])

        await node.stop()
    }

    @Test("Committed teardown lets the real SyncHost stop every listener once")
    func realSyncHostOwnsCommittedListenerStop() async {
        let runtime = NodeTestRealSyncHostRuntime()
        let node = runtime.makeNode()

        await node.start()

        let running = await node.diagnostics.serverSnapshot()
        let started = runtime.snapshot()
        #expect(running.state == .running)
        #expect(started.commitCalls == 1)
        #expect(started.lanStartCalls == 1)
        #expect(started.relayStartCalls == 1)
        #expect(started.supplementalStartCalls == 1)

        await node.stop()

        let stopped = runtime.snapshot()
        #expect(stopped.lanStopCalls == 1)
        #expect(stopped.relayStopCalls == 1)
        #expect(stopped.supplementalStopCalls == 1)
        #expect(stopped.relaySocketCloseCalls == 1)
    }
}
