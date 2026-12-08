import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaMirror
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

    /// A load that returns after the world moved must not install what it loaded. Here the first
    /// start parks inside the identity load with identity A about to come back; a stop and a new
    /// start (the revision bump an identity reset also makes) mean identity B is what the node
    /// must run as. Before the fix the parked load installed A, cached it, and the generation
    /// committed under it — the deleted identity after a real reset.
    @Test("A parked identity load cannot install a superseded identity")
    func parkedIdentityLoadCannotInstallASupersededIdentity() async throws {
        let identities = IdentityBox(DeviceIdentity())
        let a = identities.current
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        // Only the FIRST load parks: the second start must run all the way to a committed
        // generation while the stale load is still held, so that the stale load resumes last —
        // the ordering in which the old code overwrote the fresh identity.
        let runtime = NodeTestRuntime(
            suspension: .identityLoad,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            identityOverride: { identities.current },
            identityLoadSuspensionLimit: 1)
        let node = runtime.makeNode(enabled: [.lan])

        let staleStart = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        await node.stop()
        let b = DeviceIdentity()
        identities.current = b
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        #expect(provider.value() == b.hostID)

        await runtime.gate.release()
        await staleStart.value

        #expect(provider.value() == b.hostID)
        #expect(provider.value() != a.hostID)
        await node.stop()
    }
}

/// Node-side transcript mirroring (HYDRANGEA_SDK_DESIGN §5.5). Everything here is reachable only
/// through a borrowed `TranscriptMirrorStore`, and the suite's first duty is the inertness claim:
/// with no store injected — the default — no mirror serving tier is composed, the injected
/// transfer mirror source is left exactly as the caller supplied it, and a fetch answers
/// precisely what the host bridge answered, nil included.
@Suite("HydrangeaNode transcript mirroring")
struct HydrangeaNodeMirrorTests {
    private static let mirrored = SessionID(rawValue: "mirror-s1")

    private static func mirrorRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-node-mirror-\(UUID().uuidString)")
    }

    private static func header(_ id: SessionID, epoch: UInt64?) -> SessionHeader {
        SessionHeader(
            sessionID: id, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000), revertEpoch: epoch)
    }

    private static func event(_ id: SessionID, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: id, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(
                TextChunk(messageID: "m\(seq)", text: "hi \(seq)", isPartial: false)))
    }

    /// A store holding seqs 1…3 of `mirrored`, stamped with revert epoch 4.
    private static func mirroredStore(root: URL) async throws -> TranscriptMirrorStore {
        let store = TranscriptMirrorStore(root: root)
        try await store.writeFull(
            mirrored, sourceDeviceID: "peer-a", header: header(mirrored, epoch: 4),
            events: [event(mirrored, 1), event(mirrored, 2), event(mirrored, 3)])
        return store
    }

    @Test("The transfer mirror source withholds a mirror short of the requested prefix")
    func transferMirrorSourceWithholdsAnIncompletePrefix() async throws {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Self.mirroredStore(root: root)
        let source = HydrangeaNodeTransferMirrorSource(store: store)

        let short = await source.completeMirroredTranscript(
            sessionID: Self.mirrored, from: "peer-a", throughSeq: 4)
        let exact = await source.completeMirroredTranscript(
            sessionID: Self.mirrored, from: "peer-a", throughSeq: 3)
        let absent = await source.completeMirroredTranscript(
            sessionID: SessionID(rawValue: "never-mirrored"), from: "peer-a", throughSeq: 1)
        let mirroredURL = await store.url(Self.mirrored)

        #expect(short == nil)
        #expect(exact == mirroredURL)
        #expect(absent == nil)
    }

    // MARK: - Interactive open (§5.5 "prioritize"): the await, and the relay exclusion

}

// MARK: - Retained-restore-roots fleet gate (stage 2a)

/// Pure aggregation, no node and no I/O — these pin the *policy* of the third fleet gate, which is
/// the part a refactor could quietly widen or narrow while the readout still looked plausible.
///
/// The denominator is the thing under test here. It is deliberately not `cryptoFloor`'s, and the
/// difference only shows up on the two rows an allowlist would drop: an offline shard holder and a
/// device whose `kind` this build has never heard of.
@Suite("Hydrangea retained-restore-roots gate")
struct HydrangeaRetainedRestoreRootsGateTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)

    /// One Mac that never advertised the capability blocks the gate and is named, not counted.
    @Test func retainedRestoreRootsBlocksOnAnUnattestedMac() {
        let attestedMac = device("mac-a", kind: .mac, observation: attested())
        let silent = device("mac-b", kind: .mac, observation: nil)
        // Present but never affirmative: still never-seen, not a claim that it cannot.
        let quiet = device("mac-c", kind: .mac, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, observedAt: instant))

        let gate = HydrangeaFleetGateSummary(pairedDevices: [attestedMac, silent, quiet])
            .retainedRestoreRoots
        #expect(gate.applicable == 3)
        #expect(gate.confirmed == 1)
        #expect(gate.unattested == ["mac-b", "mac-c"])
        #expect(gate.regressed.isEmpty)
        #expect(gate.status == .failing)
        #expect(gate.passes == false)
    }

    private func attested() -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, observedAt: instant)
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

/// The Stage-2b `.full` capability, built from a fleet reading and a lifecycle row.
///
/// These pin the *fail-closed* half of the design, which is the half that has no safe default: a
/// policy is a complete claim, and every path that cannot make one has to hand the store nil rather
/// than something partial. A bug here does not look like a crash — it looks like a `.full` pass
/// quietly deleting on a fleet that never proved it could restore what was deleted.
@Suite("Hydrangea full-mode GC authorization")
struct HydrangeaFullModeAuthorizationTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)

    /// A single never-attested Mac is enough. Nothing about "most of the fleet is ready" is a
    /// weaker form of authorization — there is no weaker form.
    @Test func fullModeAuthorizationDeclinesOnAnUnattestedFleet() {
        let authorization = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [
                device("mac-a", kind: .mac, observation: attested()),
                device("mac-b", kind: .mac, observation: nil),
            ],
            localDeviceID: "local-mac",
            row: row(),
            now: instant)

        #expect(authorization.policy == nil)
        #expect(authorization.gate.passes == false)
        // Named, so the diagnostics built from this can say which device to go look at.
        #expect(authorization.gate.unattested == ["mac-b"])
    }

    private func row(
        lifecycle: HydrangeaRetentionProjectInventory.Lifecycle = .active
    ) -> HydrangeaRetentionProjectInventory {
        HydrangeaRetentionProjectInventory(
            projectUUID: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            lifecycle: lifecycle,
            sessions: [])
    }

    private func attested() -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, observedAt: instant)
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

/// A mutable identity a test can swap while a load is parked, read by the harness at call time.
private final class IdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceIdentity
    init(_ value: DeviceIdentity) { self.value = value }
    var current: DeviceIdentity {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

