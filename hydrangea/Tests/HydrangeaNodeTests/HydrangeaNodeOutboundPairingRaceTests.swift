import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode checkpoint-2b outbound pairing gate")
struct HydrangeaNodeOutboundPairingRaceTests {
    @Test("Gate B: restart cancellation wins before the durable pin")
    func cancellationWins() async throws {
        let fixture = try await makeFixture(race: .cancellationWins)
        defer { fixture.events.cancel(); try? FileManager.default.removeItem(at: fixture.directory) }

        let join = Task { try await fixture.node.joinMesh(with: "pair-code") }
        await fixture.runtime.gate.waitUntilReached()

        let restart = Task {
            await fixture.node.restartTransports(TransportSelection(
                enabled: [.tailnet],
                directPathEnabled: true))
        }
        while await fixture.node.committedServer != nil { await Task.yield() }

        #expect(fixture.runtime.snapshot().storeInstanceCount == 1)
        #expect(await fixture.runtime.store(generation: 1).device("race-peer") == nil)
        await fixture.runtime.gate.release()

        do {
            _ = try await join.value
            Issue.record("Cancellation-wins pairing unexpectedly succeeded")
        } catch let error as HydrangeaRemoteRequestError {
            #expect(error == .meshOffline)
        } catch {
            Issue.record("Unexpected cancellation-wins error: \(error)")
        }
        await restart.value
        await fixture.runtime.clientCommitSignal.waitUntilCount(2)

        let snapshot = fixture.runtime.snapshot()
        #expect(snapshot.storeInstanceCount == 2)
        #expect(snapshot.clients[0].pairAttempts == 1)
        #expect(snapshot.clients[0].committedPins.isEmpty)
        #expect(snapshot.clients[1].loadedDeviceIDs.isEmpty)
        #expect(snapshot.clients[1].storeLoadCalls == 1)
        #expect(await fixture.runtime.store(generation: 1).device("race-peer") == nil)
        #expect(await fixture.runtime.store(generation: 2).device("race-peer") == nil)
        #expect(await FilePairedDeviceStore(url: fixture.storeURL).device("race-peer") == nil)
        #expect(await fixture.eventLog.peerSnapshots().allSatisfy { snapshot in
            snapshot.peers.allSatisfy { $0.deviceID != "race-peer" }
        })

        let firstStore = try #require(snapshot.lifecycle.firstIndex(of: "store-constructed:1"))
        let secondStore = try #require(snapshot.lifecycle.firstIndex(of: "store-constructed:2"))
        let oldClientStop = try #require(snapshot.lifecycle.firstIndex(of: "client-stop:1"))
        #expect(firstStore < oldClientStop)
        #expect(oldClientStop < secondStore)

        await fixture.node.stop()
    }

    @Test("Gate B: durable pin wins and the next generation reloads once")
    func commitWins() async throws {
        let fixture = try await makeFixture(race: .commitWins)
        defer { fixture.events.cancel(); try? FileManager.default.removeItem(at: fixture.directory) }

        let join = Task { try await fixture.node.joinMesh(with: "pair-code") }
        await fixture.runtime.gate.waitUntilReached()
        #expect(await fixture.runtime.store(generation: 1).device("race-peer") != nil)

        let restart = Task {
            await fixture.node.restartTransports(TransportSelection(
                enabled: [.tailnet],
                directPathEnabled: true))
        }
        while await fixture.node.committedServer != nil { await Task.yield() }

        #expect(fixture.runtime.snapshot().storeInstanceCount == 1)
        await fixture.runtime.gate.release()

        let completedPeer = try await join.value
        #expect(completedPeer.deviceID == "race-peer")
        await restart.value
        await fixture.runtime.clientCommitSignal.waitUntilCount(2)
        await fixture.eventLog.waitForPeer(deviceID: "race-peer")

        let snapshot = fixture.runtime.snapshot()
        let oldClient = try #require(snapshot.clients.first { $0.generationID == 1 })
        let newClient = try #require(snapshot.clients.first { $0.generationID == 2 })
        #expect(snapshot.storeInstanceCount == 2)
        #expect(oldClient.committedPins == ["race-peer"])
        #expect(oldClient.reconcileCalls == 0)
        #expect(newClient.storeLoadCalls == 1)
        #expect(newClient.loadedDeviceIDs == ["race-peer"])
        #expect(newClient.reconcileCalls == 1)
        #expect(await fixture.runtime.store(generation: 2).all().filter {
            $0.deviceID == "race-peer"
        }.count == 1)
        #expect(await FilePairedDeviceStore(url: fixture.storeURL).all().filter {
            $0.deviceID == "race-peer"
        }.count == 1)

        let snapshots = await fixture.eventLog.peerSnapshots()
        let containingPeer = snapshots.filter { snapshot in
            snapshot.peers.contains { $0.deviceID == "race-peer" }
        }
        #expect(containingPeer.count == 1)
        #expect(containingPeer.first?.generationID == 2)
        #expect(containingPeer.first?.peers.map(\.deviceID) == ["race-peer"])

        let pin = try #require(snapshot.lifecycle.firstIndex(of: "pair-pin:1"))
        let completion = try #require(snapshot.lifecycle.firstIndex(of: "pair-complete:1"))
        let secondStore = try #require(snapshot.lifecycle.firstIndex(of: "store-constructed:2"))
        #expect(pin < completion)
        #expect(completion < secondStore)

        await fixture.node.stop()
    }

    private func makeFixture(race: NodeTestPairingRace) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-node-outbound-pairing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("paired-devices.json")
        let peer = nodeTestDevice(id: "race-peer", label: "Race Peer")
        let runtime = NodeTestRuntime(
            suspension: .outboundPairing,
            pairedStoreURL: storeURL,
            clientOwnership: .nodeOwned,
            pairingRace: race,
            pairingDevice: peer)
        let node = runtime.makeNode(enabled: [.tailnet])
        let eventLog = NodeTestEventLog()
        let events = Task {
            for await event in node.events { await eventLog.record(event) }
        }
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        return Fixture(
            directory: directory,
            storeURL: storeURL,
            runtime: runtime,
            node: node,
            eventLog: eventLog,
            events: events)
    }

    private struct Fixture {
        let directory: URL
        let storeURL: URL
        let runtime: NodeTestRuntime
        let node: HydrangeaNode
        let eventLog: NodeTestEventLog
        let events: Task<Void, Never>
    }
}
