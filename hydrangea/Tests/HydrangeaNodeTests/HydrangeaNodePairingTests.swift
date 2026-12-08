import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode pairing lifecycle")
struct HydrangeaNodePairingTests {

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
        let currentBridge = runtime.bridge(generation: 2)
        // A bridge from the old generation cannot resolve a current request, even with its ID.
        await oldBridge.respondToMacPairing(
            deviceID: freshDevice.deviceID,
            requestID: freshRequest.requestID,
            approve: true)
        // Legacy phones have no request ID and fail closed. A delayed answer for the prior
        // attempt also cannot resolve a newer attempt by the same device.
        await currentBridge.respondToMacPairing(
            deviceID: freshDevice.deviceID,
            requestID: nil,
            approve: true)
        await currentBridge.respondToMacPairing(
            deviceID: freshDevice.deviceID,
            requestID: oldRequest.requestID,
            approve: true)

        #expect(await node.pendingInboundPairing?.request.requestID == freshRequest.requestID)
        #expect(await generationTwoStore.recordedUpserts() == 0)
        #expect(await runtime.store(generation: 1).recordedUpserts() == 0)

        await currentBridge.respondToMacPairing(
            deviceID: freshDevice.deviceID,
            requestID: freshRequest.requestID,
            approve: true)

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

// MARK: - Fleet gate aggregation (SDK design §7.1.1, §7.4)

// MARK: - T3: the phone path, the user's answer and leaving the mesh (tenancy plan §7.1, T-B)

@Suite("HydrangeaNode T3 pairing answers and leave", .serialized)
struct HydrangeaNodeGuestPairingTests {
    /// Starts a pending ask on the node through the committed server's real adapter, as
    /// `ConnectionHandler.helloWelcome` does for a first pairing, and returns it once the host's
    /// delegate holds it.
    private static func pendingAsk(
        runtime: NodeTestRuntime, node: HydrangeaNode, deviceID: String, kind: PeerKind,
        requestedGrants: [DeviceGrant] = []
    ) async throws -> (Task<InboundPairingDecision, Never>, HydrangeaInboundPairingRequest) {
        _ = try await node.openPairingWindow()
        let before = await runtime.delegate.requests().count
        let bridge = runtime.bridge(generation: 1)
        let device = nodeTestDevice(id: deviceID)
        let ask = Task {
            await bridge.decideInboundPairing(InboundPairingAsk(
                deviceID: deviceID, label: deviceID, staticPublicKey: device.staticPublicKey,
                kind: kind, requestedGrants: requestedGrants))
        }
        #expect(await nodeTestEventually { await runtime.delegate.requests().count > before })
        let request = try #require(await runtime.delegate.requests().last)
        return (ask, request)
    }

    @Test("A phone's answer to a headless, iphone or grant-requesting joiner is ignored (G7)")
    func phoneAnswerToNonMacJoinerIsIgnored() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let bridge = runtime.bridge(generation: 1)

        let joiners: [(String, PeerKind, [DeviceGrant])] = [
            ("headless-joiner-01", .headless, []),
            ("grantmac-joiner-01", .mac, [.meshView]),
            ("iphone-joiner-0001", .iphone, []),
        ]
        for (id, kind, grants) in joiners {
            let (ask, request) = try await Self.pendingAsk(
                runtime: runtime, node: node, deviceID: id, kind: kind, requestedGrants: grants)
            // The phone path: `ClientMsg.respondMacPair` reaches the adapter with the joiner's ID.
            await bridge.respondToMacPairing(
                deviceID: id, requestID: request.requestID, approve: true)
            // Still pending: only the Mac's own answer resolves it.
            #expect(await node.pendingInboundPairing?.request.requestID == request.requestID)
            let suffix = grants.isEmpty ? "" : " and requests grants"
            #expect(await node.diagnostics.logSnapshot().map(\.message).contains(
                "pairing: phone answer for \(id.prefix(8)) ignored: "
                    + "joiner declares \(kind.rawValue)\(suffix)"))
            await node.respondToInboundPairing(HydrangeaInboundPairingResponse(
                requestID: request.requestID, approved: false))
            #expect(await ask.value == .declined)
            #expect(await node.diagnostics.logSnapshot().map(\.message).contains(
                "pairing: \(id.prefix(8)) answered: declined"))
        }
        await node.stop()
    }

    @Test("leaveMesh tombstones Macs and guests, keeps phones and member headless pins (G16)")
    func leaveMeshTombstonesGuestsToo() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let granter = DeviceIdentity()
        let mac = nodeTestDevice(id: "a-member-mac-0001")
        let headlessGuest = try SDKGuestFixture.guestPin(
            id: "b-guest-headless-1", kind: .headless, grants: [.meshView], granter: granter)
        let macGuest = try SDKGuestFixture.guestPin(
            id: "c-guest-mac-00001", kind: .mac, grants: [.meshDispatch], granter: granter)
        var memberHeadless = nodeTestDevice(id: "d-member-headless")
        memberHeadless.kind = .headless
        var phone = nodeTestDevice(id: "e-phone-000000001")
        phone.kind = .iphone
        phone.capabilities = .none
        let store = runtime.store(generation: 1)
        for pin in [mac, headlessGuest, macGuest, memberHeadless, phone] { await store.upsert(pin) }

        let left = await node.leaveMesh()

        #expect(left == [mac.deviceID, headlessGuest.deviceID, macGuest.deviceID])
        for gone in [mac, headlessGuest, macGuest] {
            #expect(await store.isTombstoned(gone.deviceID))
            #expect(await store.device(gone.deviceID) == nil)
        }
        #expect(await store.device(memberHeadless.deviceID) != nil)
        #expect(await store.device(phone.deviceID) != nil)
        #expect(Set(await node.pairedDevices().map(\.deviceID))
            == [memberHeadless.deviceID, phone.deviceID])
        #expect(await node.diagnostics.logSnapshot().map(\.message).contains(
            "mesh: leaving the mesh tombstoned 2 guest(s)"))
        await node.stop()
    }
}
