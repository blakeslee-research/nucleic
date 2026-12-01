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

/// Pure aggregation over paired-device rows — no node, no I/O. These pin the *policy* decisions
/// in `HydrangeaFleetGateSummary`, which are the part a later refactor could silently widen or
/// narrow without any test noticing, because the readout would still look plausible.
@Suite("Hydrangea fleet gate")
struct HydrangeaFleetGateSummaryTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)

    /// A phone is a full mesh participant but holds no sealed shards and links no Hydrangea
    /// crypto, so it belongs in the decode gate's denominator and not the crypto floor's.
    /// Counting it in both would make the floor unpassable for as long as any phone stays paired
    /// (§7.1.1's harm — an un-openable shard — cannot befall a device that stores none).
    @Test func fleetGateExcludesPhonesFromCryptoFloorButNotFromDecode() {
        let mac = device("mac", kind: .mac, observation: PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, observedAt: instant))
        let phone = device("phone", kind: .iphone, observation: PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: false,
            maxDecodableWireDialect: 2, observedAt: instant))

        let gate = HydrangeaFleetGateSummary(pairedDevices: [mac, phone])
        #expect(gate.cryptoFloor.applicable == 1)
        #expect(gate.cryptoFloor.unattested.isEmpty)
        #expect(gate.cryptoFloor.passes)
        #expect(gate.decodeGate.applicable == 2)
        #expect(gate.decodeGate.confirmed == 2)
        #expect(gate.decodeGate.passes)
    }

    /// Confirmed-then-stopped is a rollback, and reads differently from never-confirmed: the
    /// device is known to have had the opener, so the fix is a re-update rather than a first
    /// contact. Folding the two together would hide a fleet moving backwards.
    @Test func fleetGateReportsRegressedDevicesSeparately() {
        let regressed = device("mac-rolled-back", kind: .mac, observation: PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: false,
            maxDecodableWireDialect: 1, observedAt: instant.addingTimeInterval(60)))
        let gate = HydrangeaFleetGateSummary(pairedDevices: [regressed])

        // Sticky: it still counts as confirmed for the gate…
        #expect(gate.cryptoFloor.confirmed == 1)
        #expect(gate.cryptoFloor.unattested.isEmpty)
        // …and is simultaneously flagged, which is the whole point of keeping both fields.
        #expect(gate.cryptoFloor.regressed == ["mac-rolled-back"])
        // Sticky-confirmed keeps it out of `unattested`, so `passes` has to consult `regressed`
        // itself or a fleet visibly rolling backwards reads as ready — the one reading that would
        // let an owner raise the floor onto a device that cannot open a v2 blob today.
        #expect(gate.cryptoFloor.passes == false)
        #expect(gate.cryptoFloor.status == .failing)
        // The decode gate keeps no sticky history, so the live ceiling governs there.
        #expect(gate.decodeGate.unattested == ["mac-rolled-back"])
        #expect(gate.decodeGate.regressed.isEmpty)
    }

    /// A host with nothing paired has proven nothing. Guarding on `applicable > 0` is what keeps
    /// an empty mesh from reading as "ready" — the vacuous-truth failure mode of `allSatisfy`.
    @Test func fleetGatePassesOnlyWhenEveryApplicableDeviceConfirmed() {
        #expect(HydrangeaFleetGateSummary(pairedDevices: []).cryptoFloor.passes == false)

        let confirmed = PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, observedAt: instant)
        let one = device("a", kind: .mac, observation: confirmed)
        let other = device("b", kind: .mac, observation: confirmed)
        #expect(HydrangeaFleetGateSummary(pairedDevices: [one, other]).cryptoFloor.passes)

        let holdout = device("c", kind: .mac, observation: nil)
        let partial = HydrangeaFleetGateSummary(pairedDevices: [one, other, holdout])
        #expect(partial.cryptoFloor.passes == false)
        // Coverage, not a bare boolean: the readout names who is missing (§3.1).
        #expect(partial.cryptoFloor.unattested == ["c"])
        #expect(partial.cryptoFloor.confirmed == 2)
        #expect(partial.cryptoFloor.applicable == 3)
        #expect(partial.cryptoFloor.oldestConfirmation == instant)
    }

    /// §7.6 measures the floor per release channel, because a fleet-wide count hides exactly the
    /// case that matters: one slow channel pinned to an old build while the rest have moved on.
    @Test func fleetGateGroupsByReleaseChannel() {
        let stale = device("release-mac", kind: .mac, observation: PeerWireObservation(
            maxDecodableWireDialect: 1, channel: .release, observedAt: instant))
        let fresh = device("canary-mac", kind: .mac, observation: PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, channel: .canary, observedAt: instant))

        let gate = HydrangeaFleetGateSummary(pairedDevices: [stale, fresh])
        // Sorted by raw value, so the encoding is stable across runs and processes.
        #expect(gate.byChannel.map(\.channel) == [.canary, .release])
        #expect(gate.byChannel.first { $0.channel == .canary }?.cryptoFloor.passes == true)
        #expect(gate.byChannel.first { $0.channel == .release }?.cryptoFloor.passes == false)
        // Fleet-wide, the same facts read as not-ready — which is the honest answer.
        #expect(gate.cryptoFloor.passes == false)
        #expect(gate.unknownChannel == 0)
    }

    /// A phone-only channel has no crypto floor to clear — it stores no sealed shards — so its
    /// per-channel gate must read as *not applicable* rather than as a standing failure nobody
    /// can act on. `passes` answers a two-state question and is obliged to say `false` on an empty
    /// denominator; `status` is what the per-channel readout consults, and it is the whole
    /// difference between "nothing to prove here" and "proven not ready".
    @Test func perChannelCryptoFloorReadsNotApplicableWhenNoDeviceHoldsShards() {
        let phone = device("beta-phone", kind: .iphone, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, channel: .beta, observedAt: instant))
        let gate = HydrangeaFleetGateSummary(pairedDevices: [phone])

        let beta = gate.byChannel.first { $0.channel == .beta }
        #expect(beta?.cryptoFloor.applicable == 0)
        #expect(beta?.cryptoFloor.status == .notApplicable)
        // The decode gate *does* apply to a phone — it is a full wire participant — and clears.
        #expect(beta?.decodeGate.status == .passing)
        // Fleet-wide the top-level reading is unchanged and still `false`: an owner must never
        // read an empty denominator as permission to raise the floor (§7.1.1).
        #expect(gate.cryptoFloor.passes == false)
        #expect(gate.cryptoFloor.status == .notApplicable)
    }

    /// **The guard against a silent drop, and against a silent embedder omission.**
    /// `replacingNodeCapabilities` rebuilds a `WireCapabilities` by re-listing every field
    /// positionally, so omitting the fleet-gate fields there compiles cleanly and zeroes the
    /// advertisement on the entire node path — the path whose readout gates the crypto floor.
    /// Nothing else would catch it: the bit is advertised, never acted on, so a `false` looks
    /// exactly like a peer that hasn't updated.
    @Test func nodeCapabilityOverlayForcesSealedV2Advertisement() {
        // A non-nil posture on the receiver, so an overlay that drops it is visible below. `nil`
        // here would let the bug this pins — an omitted argument silently *retracting* a live
        // advertisement — read as a pass.
        let posture = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 4_096,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: false)
        let advertised = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [],
            hydrangeaStorage: posture,
            canStartChatOnRequestingDevice: true,
            canOpenSealedV2: true, maxDecodableWireDialect: HydrangeaWireDialect.v2.rawValue)
        let overlaid = advertised.replacingNodeCapabilities(
            directPathEnabled: true, transferEnabled: true)
        // Omitting `hydrangeaStorage` means "leave it alone", not "advertise nothing" — the
        // overlay's job is the transport flags, and a caller that says nothing about storage must
        // not retract a posture the durability runtime is actively publishing.
        #expect(overlaid.hydrangeaStorage == advertised.hydrangeaStorage)
        #expect(overlaid.canStartChatOnRequestingDevice)
        #expect(overlaid.canOpenSealedV2)
        #expect(overlaid.maxDecodableWireDialect == HydrangeaWireDialect.v2.rawValue)

        // An embedder that never sets the bit is still advertised as opening v2, because this
        // module links `HydrangeaCore` and the claim is about *our* binary, not their policy.
        // Forgetting the literal must not flap a capable host into the gate's `regressed` list.
        let silent = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], hydrangeaStorage: posture)
        #expect(silent.canOpenSealedV2 == false)  // the memberwise default stays honest-false…
        let forced = silent.replacingNodeCapabilities(
            directPathEnabled: true, transferEnabled: true)
        #expect(forced.canOpenSealedV2)  // …and the node path is the only thing that makes it true.
        #expect(forced.hydrangeaStorage == silent.hydrangeaStorage)
        // The transfer-only overlay routes through the same rebuild, so it forces it identically —
        // a second door into the same advertisement is a second place for it to drift.
        #expect(silent.replacingTransferEnabled(true).canOpenSealedV2)
        #expect(silent.replacingTransferEnabled(true).hydrangeaStorage == silent.hydrangeaStorage)
        #expect(advertised.replacingTransferEnabled(true).hydrangeaStorage == posture)
        // And an overlay that *does* speak still gets the last word, including a retraction.
        #expect(
            advertised.replacingTransferEnabled(true, hydrangeaStorage: .replaced(nil))
                .hydrangeaStorage == nil)
        // The decode ceiling genuinely *is* the embedder's, and stays a pass-through.
        #expect(forced.maxDecodableWireDialect == silent.maxDecodableWireDialect)

        // The retained-root capability is forced by the same overlay for the same reason, and its
        // omission is *worse* than the sealed-v2 one: a host that honors pinned restore roots but
        // advertises "retains nothing" invites a peer to collect exactly the manifests an
        // older-generation restore needs, and there is no undo. Pinned on both doors.
        #expect(overlaid.canRestoreHydrangeaRetainedRootsV1)
        #expect(silent.canRestoreHydrangeaRetainedRootsV1 == false)  // honest-false default…
        #expect(forced.canRestoreHydrangeaRetainedRootsV1)  // …true only on the node path.
        #expect(silent.replacingTransferEnabled(true).canRestoreHydrangeaRetainedRootsV1)
    }

    /// `canShareState` (Track S): omitted on the wire when false, round-trips when true, and the
    /// node overlay sets it from `shareStateServed` on both doors without disturbing other bits.
    @Test func canShareStateRoundTripsAndOverlays() throws {
        let base = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])
        #expect(base.canShareState == false)
        let off = try ProtocolJSON.encodeToString(base)
        #expect(!off.contains("canShareState"))
        #expect(try ProtocolJSON.decode(WireCapabilities.self, fromString: off).canShareState == false)

        let on = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canShareState: true)
        let onJSON = try ProtocolJSON.encodeToString(on)
        #expect(onJSON.contains("canShareState"))
        #expect(try ProtocolJSON.decode(WireCapabilities.self, fromString: onJSON).canShareState)

        let served = base.replacingNodeCapabilities(
            directPathEnabled: true, transferEnabled: true, shareStateServed: true)
        #expect(served.canShareState)
        #expect(served.canModifyToolInput)
        #expect(base.replacingNodeCapabilities(
            directPathEnabled: true, transferEnabled: true).canShareState == false)
        #expect(base.replacingTransferEnabled(true, shareStateServed: true).canShareState)
        #expect(base.replacingTransferEnabled(true).canShareState == false)
    }

    private func device(
        _ id: String, kind: PeerKind, observation: PeerWireObservation?
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: id, label: id, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: kind, capabilities: .hostAndAgents,
            wireObservation: observation)
    }
}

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

    @Test("A phone's answer to a plain mac joiner resolves it as a member")
    func phoneAnswerToPlainMacJoinerApproves() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let (ask, request) = try await Self.pendingAsk(
            runtime: runtime, node: node, deviceID: "plainmac-joiner-01", kind: .mac)
        await runtime.bridge(generation: 1).respondToMacPairing(
            deviceID: "plainmac-joiner-01", requestID: request.requestID, approve: true)
        #expect(await ask.value == .member)
        #expect(await node.pendingInboundPairing == nil)
        await node.stop()
    }

    @Test("The Mac's own answer logs G6 with the declared kind and the rights")
    func macAnswerLogsWhatWasDeclared() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let (ask, request) = try await Self.pendingAsk(
            runtime: runtime, node: node, deviceID: "guestdmn-joiner-01", kind: .headless,
            requestedGrants: [.meshView])
        await node.respondToInboundPairing(HydrangeaInboundPairingResponse(
            requestID: request.requestID, approved: true, trust: .guest,
            guestTerms: GuestGrantTerms(grants: [.meshView], projects: ["project.r1", "project.r2"])))
        guard case .guest(let grant) = await ask.value else {
            Issue.record("expected a guest decision")
            await node.stop()
            return
        }
        #expect(grant.revision == 1)
        #expect(await node.diagnostics.logSnapshot().map(\.message).contains(
            "pairing: guestdmn answered as guest (declared headless; mesh.view; projects 2)"))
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
