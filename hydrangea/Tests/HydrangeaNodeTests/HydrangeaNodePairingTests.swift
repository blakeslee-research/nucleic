import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode pairing lifecycle")
struct HydrangeaNodePairingTests {
    @Test("leaveMesh returns only tombstones completed before generation supersession")
    func leaveMeshReturnsCompletedTombstoneSubset() async {
        let runtime = NodeTestRuntime(suspension: .leaveMeshTombstone)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.store(generation: 1).upsert(nodeTestDevice(id: "mac-a"))
        await runtime.store(generation: 1).upsert(nodeTestDevice(id: "mac-b"))

        let leave = Task { await node.leaveMesh() }
        await runtime.gate.waitUntilReached()
        await node.restartTransports(NodeTestRuntime.selection([.tailnet]))
        await runtime.gate.release()

        #expect(await leave.value == ["mac-a"])
        #expect(await runtime.store(generation: 1).tombstones().map(\.deviceID) == ["mac-a"])
        await node.stop()
    }

    @Test("C: pairing responses and stores are generation-scoped across restart")
    func pairingAcrossRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-node-pairing-\(UUID().uuidString)")
        let storeURL = directory.appendingPathComponent("paired-devices.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let seeded = nodeTestDevice(id: "seeded-device", label: "Already Paired")
        let initialStore = FilePairedDeviceStore(url: storeURL)
        await initialStore.upsert(seeded)

        let runtime = NodeTestRuntime(pairedStoreURL: storeURL)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let oldWindow = try await node.openPairingWindow()

        let abandonedDevice = nodeTestDevice(id: "abandoned-device", label: "Old Request")
        let oldConfirmation = Task {
            await runtime.simulatePairing(generation: 1, device: abandonedDevice)
        }
        #expect(await nodeTestEventually {
            await runtime.delegate.requests().count == 1
        })
        let oldRequest = try #require(await runtime.delegate.requests().first)
        let oldBridge = runtime.bridge(generation: 1)

        await node.stop()

        #expect(await oldConfirmation.value == false)
        let stoppedDiagnostics = await node.diagnostics.serverSnapshot()
        #expect(stoppedDiagnostics.state == .off)
        #expect(stoppedDiagnostics.pairingWindow == nil)
        #expect(stoppedDiagnostics.pairingWindow?.id != oldWindow.id)
        #expect(await runtime.store(generation: 1).recordedUpserts() == 0)

        let reseeded = nodeTestDevice(
            id: "between-generations",
            label: "Written While Stopped",
            pairedAt: Date(timeIntervalSince1970: 1_704_164_646))
        let outOfProcessStore = FilePairedDeviceStore(url: storeURL)
        await outOfProcessStore.upsert(reseeded)

        await node.start()

        let generationTwoStore = runtime.store(generation: 2)
        let reloadedIDs = Set(await generationTwoStore.all().map(\.deviceID))
        #expect(runtime.snapshot().storeInstanceCount == 2)
        #expect(reloadedIDs == ["seeded-device", "between-generations"])
        #expect(Set(await node.pairedDevices().map(\.deviceID)) == reloadedIDs)

        _ = try await node.openPairingWindow()
        let freshDevice = nodeTestDevice(
            id: "fresh-device",
            label: "Fresh Request",
            pairedAt: Date(timeIntervalSince1970: 1_704_164_647))
        let freshConfirmation = Task {
            await runtime.simulatePairing(generation: 2, device: freshDevice)
        }
        #expect(await nodeTestEventually {
            await runtime.delegate.requests().count == 2
        })
        let freshRequest = try #require(await runtime.delegate.requests().last)

        await node.respondToInboundPairing(HydrangeaInboundPairingResponse(
            requestID: oldRequest.requestID,
            approved: true))
        await oldBridge.respondToMacPairing(
            deviceID: freshDevice.deviceID,
            approve: true)

        #expect(await node.pendingInboundPairing?.request.requestID == freshRequest.requestID)
        #expect(await generationTwoStore.recordedUpserts() == 0)
        #expect(await runtime.store(generation: 1).recordedUpserts() == 0)

        await node.respondToInboundPairing(HydrangeaInboundPairingResponse(
            requestID: freshRequest.requestID,
            approved: true))

        #expect(await freshConfirmation.value == true)
        #expect(await generationTwoStore.recordedUpserts() == 1)
        let durableDevices = await FilePairedDeviceStore(url: storeURL).all()
        #expect(durableDevices.filter { $0.deviceID == freshDevice.deviceID }.count == 1)
        #expect(durableDevices.allSatisfy { $0.deviceID != abandonedDevice.deviceID })
        #expect(Set(await node.pairedDevices().map(\.deviceID)) == [
            "seeded-device", "between-generations", "fresh-device",
        ])
        #expect(await runtime.delegate.closures() == [
            NodeTestHostDelegate.Closure(
                requestID: oldRequest.requestID,
                reason: .serverStopped),
            NodeTestHostDelegate.Closure(
                requestID: freshRequest.requestID,
                reason: .approved),
        ])

        await node.stop()
    }
}
