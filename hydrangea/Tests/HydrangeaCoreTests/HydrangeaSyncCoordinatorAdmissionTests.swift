import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea sync admission", .serialized)
struct HydrangeaSyncCoordinatorAdmissionTests {
    private let projectUUID = UUID(uuidString: "AD001700-CAFE-4BEE-8000-000000000001")!
    private let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0) }))

    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    private final class Probe: @unchecked Sendable {
        enum AdmissionMode: Sendable {
            case admit
            case deferForCap(required: UInt64, available: UInt64)
        }

        private let lock = NSLock()
        private var manifests: [String: Data] = [:]
        private var shards: [String: Data] = [:]
        private var decisionValue: HydrangeaHoldDecision = .pinned
        private var admissionValue: AdmissionMode = .admit
        private var relayPeers = Set<String>()
        private var manifestRequestsValue = 0
        private var shardRequestsValue = 0
        private var plansValue: [HydrangeaIncomingChainPlan] = []
        private var ownersValue: [String] = []
        private var ledgerResult: (HydrangeaHoldDecision, Bool, Bool, Bool)?
        private var ledgerFailing = false
        private var keyHeldValue = true
        private var expected: (String?, String?, HydrangeaStreamKey?) = (nil, nil, nil)

        func addManifest(_ id: String, _ blob: Data) {
            lock.withLock { manifests[id] = blob }
        }

        func addShard(_ id: String, _ blob: Data) {
            lock.withLock { shards[id] = blob }
        }

        func fetchManifests(_ ids: [String]) -> [String: Data] {
            lock.withLock {
                manifestRequestsValue += 1
                return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                    manifests[id].map { (id, $0) }
                })
            }
        }

        func fetchShards(_ ids: [String]) -> [String: Data] {
            lock.withLock {
                shardRequestsValue += 1
                return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                    shards[id].map { (id, $0) }
                })
            }
        }

        func setDecision(_ decision: HydrangeaHoldDecision) {
            lock.withLock { decisionValue = decision }
        }

        func decision(owner: String) -> HydrangeaHoldDecision {
            lock.withLock {
                ownersValue.append(owner)
                return decisionValue
            }
        }

        func setAdmission(_ admission: AdmissionMode) {
            lock.withLock { admissionValue = admission }
        }

        func admission(_ plan: HydrangeaIncomingChainPlan) -> AdmissionMode {
            lock.withLock {
                plansValue.append(plan)
                return admissionValue
            }
        }

        func setRelay(_ peer: String) {
            lock.withLock { _ = relayPeers.insert(peer) }
        }

        func transportClass(_ peer: String) -> HydrangeaSyncCoordinator.TransportClass {
            lock.withLock { relayPeers.contains(peer) ? .relay : .direct }
        }

        func expectLedger(manifest: String?, shard: String?, key: HydrangeaStreamKey?) {
            lock.withLock { expected = (manifest, shard, key) }
        }

        func ledgerExpectation() -> (String?, String?, HydrangeaStreamKey?) {
            lock.withLock { expected }
        }

        func recordLedger(_ decision: HydrangeaHoldDecision, _ manifest: Bool, _ shard: Bool,
                          _ headAbsent: Bool) {
            lock.withLock { ledgerResult = (decision, manifest, shard, headAbsent) }
        }

        func failLedgerWrites(_ failing: Bool) {
            lock.withLock { ledgerFailing = failing }
        }

        func ledgerWriteShouldFail() -> Bool {
            lock.withLock { ledgerFailing }
        }

        func setKeyHeld(_ held: Bool) {
            lock.withLock { keyHeldValue = held }
        }

        var keyHeld: Bool { lock.withLock { keyHeldValue } }

        func resetRequests() {
            lock.withLock {
                manifestRequestsValue = 0
                shardRequestsValue = 0
            }
        }

        var manifestRequests: Int { lock.withLock { manifestRequestsValue } }
        var shardRequests: Int { lock.withLock { shardRequestsValue } }
        var plans: [HydrangeaIncomingChainPlan] { lock.withLock { plansValue } }
        var owners: [String] { lock.withLock { ownersValue } }
        var ledger: (HydrangeaHoldDecision, Bool, Bool, Bool)? {
            lock.withLock { ledgerResult }
        }
    }

    private struct Fixture {
        let head: HydrangeaHead
        let manifestID: String
        let manifestBlob: Data
        let shardID: String?
        let shardBlob: Data?
    }

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-admission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func fixture(
        probe: Probe, sequence: UInt64 = 1, parent: String? = nil,
        owner: String = "verified-owner", payload: Data? = Data("payload".utf8),
        serveShard: Bool = true
    ) throws -> Fixture {
        let shard = try payload.map { try crypto.seal($0) }
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "session",
            ownerDeviceID: owner, ownerGeneration: 1, snapshotSeq: sequence,
            parentManifest: parent, payloadKind: .gitPack,
            shards: shard.map {
                [.init(id: $0.id, byteCount: UInt64($0.ciphertext.count))]
            } ?? [], createdAtMs: sequence)
        let sealed = try manifest.sealed(with: crypto)
        probe.addManifest(sealed.id, sealed.ciphertext)
        if serveShard, let shard { probe.addShard(shard.id, shard.ciphertext) }
        return Fixture(
            head: manifest.head(manifestID: sealed.id), manifestID: sealed.id,
            manifestBlob: sealed.ciphertext, shardID: shard?.id, shardBlob: shard?.ciphertext)
    }

    private func makeCoordinator(
        root: URL, probe: Probe, relayPayloadLimit: UInt64 = UInt64.max,
        servedHeads: [HydrangeaHead] = [], maxConcurrentChains: Int = 3
    ) -> (HydrangeaShardStore, HydrangeaSyncCoordinator) {
        let store = HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { _, _ in servedHeads.isEmpty ? nil : servedHeads },
            fetchManifests: { _, _, ids in probe.fetchManifests(ids) },
            fetchShards: { _, _, ids in probe.fetchShards(ids) },
            transportClass: { peer in probe.transportClass(peer) })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in probe.keyHeld ? key : nil },
            transport: transport, maxConcurrentChains: maxConcurrentChains,
            relayPayloadLimit: relayPayloadLimit,
            holdDecision: { _, owner in probe.decision(owner: owner) },
            capacityAdmission: { plan in
                switch probe.admission(plan) {
                case .admit:
                    switch await store.reserve(
                        bytes: plan.additionalBytes, capBytes: nil, countedBytes: 0)
                    {
                    case .admitted(let reservation): return .admitted(reservation)
                    case .deferredDiskCap(let required, let available):
                        return .deferredDiskCap(
                            requiredBytes: required, availableBytes: available)
                    }
                case .deferForCap(let required, let available):
                    return .deferredDiskCap(requiredBytes: required, availableBytes: available)
                }
            },
            ledgerWriter: { projectUUID, decision, now in
                let expected = probe.ledgerExpectation()
                let hasManifest = if let id = expected.0 {
                    await store.manifestBlob(id: id, projectUUID: projectUUID) != nil
                } else { true }
                let hasShard = if let id = expected.1 {
                    await store.shard(id: id, projectUUID: projectUUID) != nil
                } else { true }
                let headAbsent = if let key = expected.2 {
                    await store.heads(projectUUID: projectUUID)[key] == nil
                } else { true }
                probe.recordLedger(decision, hasManifest, hasShard, headAbsent)
                if probe.ledgerWriteShouldFail() {
                    throw HydrangeaStoreError.io("ledger write failed")
                }
                let reason: HydrangeaHoldingReason = switch decision {
                case .owner: .owner
                case .pinned: .pinned
                case .replica: .replica
                case .notAssigned: .unassigned
                case .unknown: .unknown
                }
                try? await store.writeHoldingLedger(
                    HydrangeaHoldingLedger(
                        projectUUID: projectUUID, holdingReason: reason,
                        lastAcceptedHeadAt: now, updatedAt: now))
            })
        return (store, coordinator)
    }

    @Test func ownerPreflightUsesManifestAndCachesPlacementDeclines() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.notAssigned)
        let made = try fixture(probe: probe, owner: "manifest-owner")
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "sender-device")

        #expect(probe.manifestRequests == 1)
        #expect(probe.shardRequests == 0)
        #expect(probe.owners == ["manifest-owner"])
        #expect(
            await coordinator.chainsDeclinedNotAssigned()
                == [HydrangeaStoredHeadKey(head: made.head)])
        #expect(await store.manifestBlob(
            id: made.manifestID, projectUUID: projectUUID) == nil)

        probe.resetRequests()
        await coordinator.observeHeadAdvanced(made.head, from: "different-sender")
        #expect(probe.manifestRequests == 0)
        #expect(probe.shardRequests == 0)
    }

    @Test func unknownPlacementFailsClosedWithoutAnUnassignedClassification() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.unknown)
        let made = try fixture(probe: probe)
        let (_, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "peer")
        #expect(await coordinator.chainsDeclinedNotAssigned().isEmpty)

        probe.resetRequests()
        await coordinator.observeHeadAdvanced(made.head, from: "peer")
        #expect(probe.manifestRequests == 0)
        #expect(probe.shardRequests == 0)
        #expect(await coordinator.chainsDeclinedNotAssigned().isEmpty)
    }

    @Test func relayPrecedesCapacityAndCapDeferralPrecedesPersistence() async throws {
        let relayRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: relayRoot) }
        let relayProbe = Probe()
        relayProbe.setRelay("relay")
        let relayMade = try fixture(
            probe: relayProbe, payload: Data(repeating: 7, count: 64))
        let (relayStore, relayCoordinator) = makeCoordinator(
            root: relayRoot, probe: relayProbe, relayPayloadLimit: 1)

        await relayCoordinator.observeHeadAdvanced(relayMade.head, from: "relay")
        #expect(relayProbe.plans.isEmpty)
        #expect(relayProbe.shardRequests == 0)
        #expect(
            await relayCoordinator.chainsAwaitingDirectLink()
                == [HydrangeaStoredHeadKey(head: relayMade.head)])
        #expect(await relayStore.manifestBlob(
            id: relayMade.manifestID, projectUUID: projectUUID) == nil)

        let capRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: capRoot) }
        let capProbe = Probe()
        capProbe.setAdmission(.deferForCap(required: 777, available: 12))
        let capMade = try fixture(probe: capProbe)
        let (capStore, capCoordinator) = makeCoordinator(root: capRoot, probe: capProbe)

        await capCoordinator.observeHeadAdvanced(capMade.head, from: "direct")
        let plan = try #require(capProbe.plans.last)
        let shardID = try #require(capMade.shardID)
        let shardBlob = try #require(capMade.shardBlob)
        #expect(plan.ownerDeviceID == "verified-owner")
        #expect(plan.manifestIDs == [capMade.manifestID])
        #expect(plan.shardIDs == [shardID])
        #expect(
            plan.additionalBytes
                == UInt64(capMade.manifestBlob.count) + UInt64(shardBlob.count) + 4_096)
        let deferral = try #require(
            await capCoordinator.chainsAwaitingDiskBudget()[HydrangeaStoredHeadKey(head: capMade.head)])
        #expect(deferral.target == capMade.head)
        #expect(deferral.requiredBytes == 777)
        #expect(deferral.availableBytes == 12)
        #expect(
            await capCoordinator.durability(of: capMade.head, replicaSet: ["replica"])
                == .notProtected(reason: "disk cap"))
        #expect(await capStore.manifestBlob(
            id: capMade.manifestID, projectUUID: projectUUID) == nil)
        #expect(await capStore.shard(id: shardID, projectUUID: projectUUID) == nil)
        #expect(await capStore.heads(projectUUID: projectUUID)[capMade.head.key] == nil)
    }

    @Test func admittedChainPersistsLedgerThenHeadAndCommitsReservation() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.replica)
        let made = try fixture(probe: probe)
        probe.expectLedger(manifest: made.manifestID, shard: made.shardID, key: made.head.key)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "direct")

        let ledgerEvent = try #require(probe.ledger)
        #expect(ledgerEvent.0 == .replica)
        #expect(ledgerEvent.1)
        #expect(ledgerEvent.2)
        #expect(ledgerEvent.3)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == made.head)
        #expect(await store.outstandingReservedBytes() == 0)
        guard case .present(let ledger) = await store.holdingLedger(project: projectUUID) else {
            Issue.record("expected a holding ledger")
            return
        }
        #expect(ledger.holdingReason == .replica)
    }

    /// §Capacity: the ledger write is what turns landed bytes into *counted* bytes — the allow-list
    /// only counts a project whose holding ledger is present and says pinned/replica/unassigned.
    /// Advancing the head anyway when that write fails grew the store by a whole chain the cap
    /// could never see: storage no accounting knew about, on the one device that is supposed to be
    /// respecting a cap. So the write gates the advance. A failure leaves our head where it was,
    /// releases the reservation rather than shadowing the budget with it, and records the chain as
    /// deferred — and because the head never moved, the ordinary reconcile finds the chain still
    /// behind and repeats admit → write → advance with no special retry path.
    @Test func aFailedLedgerWriteDefersTheChainInsteadOfAdvancingUncountedBytes() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.replica)
        probe.failLedgerWrites(true)
        let made = try fixture(probe: probe)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "direct")

        #expect(
            await coordinator.chainsDeferredLedgerWrite()
                == [HydrangeaStoredHeadKey(head: made.head)])
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == nil)
        #expect(await store.outstandingReservedBytes() == 0)
        if case .present = await store.holdingLedger(project: projectUUID) {
            Issue.record("a failed ledger write must not leave a holding ledger behind")
        }

        probe.failLedgerWrites(false)
        await coordinator.observeHeadAdvanced(made.head, from: "direct")

        #expect(await coordinator.chainsDeferredLedgerWrite().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == made.head)
        #expect(await store.outstandingReservedBytes() == 0)
        guard case .present(let retried) = await store.holdingLedger(project: projectUUID) else {
            Issue.record("expected the retry to write the holding ledger")
            return
        }
        #expect(retried.holdingReason == .replica)
    }

    @Test func reservationReleasesOnFailureAndRetryClearsCapDeferral() async throws {
        let failureRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: failureRoot) }
        let failureProbe = Probe()
        let failureMade = try fixture(probe: failureProbe, serveShard: false)
        let (failureStore, failureCoordinator) = makeCoordinator(
            root: failureRoot, probe: failureProbe)

        await failureCoordinator.observeHeadAdvanced(failureMade.head, from: "direct")
        #expect(await failureStore.outstandingReservedBytes() == 0)
        #expect(await failureStore.heads(
            projectUUID: projectUUID)[failureMade.head.key] == nil)
        #expect(await failureStore.manifestBlob(
            id: failureMade.manifestID, projectUUID: projectUUID) != nil)
        if case .absent = await failureStore.holdingLedger(project: projectUUID) {
        } else {
            Issue.record("ledger must not be written when a shard is unavailable")
        }

        let retryRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: retryRoot) }
        let retryProbe = Probe()
        retryProbe.setAdmission(.deferForCap(required: 99, available: 0))
        let retryMade = try fixture(probe: retryProbe)
        let (retryStore, retryCoordinator) = makeCoordinator(
            root: retryRoot, probe: retryProbe)

        await retryCoordinator.observeHeadAdvanced(retryMade.head, from: "direct")
        #expect(
            await retryCoordinator.chainsAwaitingDiskBudget()[
                HydrangeaStoredHeadKey(head: retryMade.head)] != nil)

        retryProbe.setAdmission(.admit)
        await retryCoordinator.observeHeadAdvanced(retryMade.head, from: "direct")
        #expect(await retryCoordinator.chainsAwaitingDiskBudget().isEmpty)
        #expect(await retryCoordinator.chainsDeclinedNotAssigned().isEmpty)
        #expect(await retryCoordinator.chainsDeferredBulk().isEmpty)
        #expect(await retryStore.heads(
            projectUUID: projectUUID)[retryMade.head.key] == retryMade.head)
        #expect(await retryStore.outstandingReservedBytes() == 0)
    }

    @Test func steadyStatePreflightDefersChainsBeyondManifestBound() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        var parent: String?
        var newest: Fixture?
        for sequence in UInt64(1)...UInt64(4_097) {
            let made = try fixture(
                probe: probe, sequence: sequence, parent: parent, payload: nil)
            parent = made.manifestID
            newest = made
        }
        let target = try #require(newest)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(target.head, from: "direct")

        #expect(
            await coordinator.chainsDeferredBulk()
                == [HydrangeaStoredHeadKey(head: target.head)])
        #expect(probe.plans.isEmpty)
        #expect(probe.manifestRequests == 4_096)
        #expect(await store.manifestBlob(
            id: target.manifestID, projectUUID: projectUUID) == nil)
        #expect(await store.heads(projectUUID: projectUUID)[target.head.key] == nil)
    }

    @Test func pinnedMemberBackfillsDeferredBulkChainButReplicaDoesNot() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.replica)
        var parent: String?
        var newest: Fixture?
        for sequence in UInt64(1)...UInt64(4_097) {
            let made = try fixture(
                probe: probe, sequence: sequence, parent: parent, payload: nil)
            parent = made.manifestID
            newest = made
        }
        let target = try #require(newest)
        let storedKey = HydrangeaStoredHeadKey(head: target.head)
        let (store, coordinator) = makeCoordinator(
            root: root, probe: probe, servedHeads: [target.head])

        await coordinator.observeHeadAdvanced(target.head, from: "direct")
        #expect(await coordinator.chainsDeferredBulk() == [storedKey])

        // An Optimized replica's bulk chain bypasses capacity admission if back-filled, so it
        // stays deferred for an explicit Fetch Copies.
        probe.resetRequests()
        #expect(await coordinator.backfillDeferredBulkChains(candidates: ["direct"]).isEmpty)
        #expect(await coordinator.chainsDeferredBulk() == [storedKey])
        #expect(probe.manifestRequests == 0)
        #expect(await store.heads(projectUUID: projectUUID)[target.head.key] == nil)

        // Flipping the member to All Copies makes the same deferred chain its to hold.
        probe.setDecision(.pinned)
        #expect(
            await coordinator.backfillDeferredBulkChains(candidates: ["direct"])
                == [projectUUID])
        #expect(await coordinator.chainsDeferredBulk().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[target.head.key] == target.head)
        #expect(probe.ledger?.0 == .pinned)
    }

    @Test func notAssignedBulkChainMovesToDeclinedInsteadOfBackfilling() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.replica)
        var parent: String?
        var newest: Fixture?
        for sequence in UInt64(1)...UInt64(4_097) {
            let made = try fixture(
                probe: probe, sequence: sequence, parent: parent, payload: nil)
            parent = made.manifestID
            newest = made
        }
        let target = try #require(newest)
        let storedKey = HydrangeaStoredHeadKey(head: target.head)
        let (store, coordinator) = makeCoordinator(
            root: root, probe: probe, servedHeads: [target.head])
        await coordinator.observeHeadAdvanced(target.head, from: "direct")
        #expect(await coordinator.chainsDeferredBulk() == [storedKey])

        probe.setDecision(.notAssigned)
        #expect(await coordinator.backfillDeferredBulkChains(candidates: ["direct"]).isEmpty)
        #expect(await coordinator.chainsDeferredBulk().isEmpty)
        #expect(await coordinator.chainsDeclinedNotAssigned() == [storedKey])
        #expect(await store.heads(projectUUID: projectUUID)[target.head.key] == nil)
    }

    @Test func keylessChainIsTrackedAndReofferedOnceTheKeyArrives() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setKeyHeld(false)
        let made = try fixture(probe: probe)
        let storedKey = HydrangeaStoredHeadKey(head: made.head)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "direct")
        #expect(await coordinator.chainsAwaitingProjectKey() == [storedKey])
        #expect(probe.manifestRequests == 0)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == nil)

        probe.setKeyHeld(true)
        await coordinator.reofferObservedHeads()
        #expect(await coordinator.chainsAwaitingProjectKey().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == made.head)
    }

    @Test func reofferAdmitsChainsDeclinedBeforeAPolicyChange() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.notAssigned)
        let made = try fixture(probe: probe)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "direct")
        #expect(
            await coordinator.chainsDeclinedNotAssigned()
                == [HydrangeaStoredHeadKey(head: made.head)])

        // No new push and no reconcile: the retained observation alone carries the chain once
        // the local policy says to hold it.
        probe.setDecision(.pinned)
        await coordinator.reofferObservedHeads()
        #expect(await coordinator.chainsDeclinedNotAssigned().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == made.head)

        // A disconnected peer's retained report is not a holder to pull from.
        let later = try fixture(probe: probe, sequence: 2, parent: made.manifestID)
        await coordinator.observeHeadAdvanced(later.head, from: "offline")
        await coordinator.markPeerDisconnected("offline")
        #expect(await coordinator.connectedPeers() == ["direct"])
    }

    @Test func chainsBeyondTheConcurrencyCapQueueInsteadOfDropping() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        let first = try fixture(probe: probe)
        let second = try fixture(probe: probe, sequence: 2, parent: first.manifestID)
        let third = try fixture(probe: probe, sequence: 3, parent: second.manifestID)
        let (store, coordinator) = makeCoordinator(
            root: root, probe: probe, maxConcurrentChains: 1)

        await withTaskGroup(of: Void.self) { group in
            for made in [first, second, third] {
                group.addTask {
                    await coordinator.observeHeadAdvanced(made.head, from: "direct")
                }
            }
        }

        #expect(await coordinator.chainsQueued().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[third.head.key] == third.head)
    }

    /// §Capacity: the byte cap governs what this device holds *for other devices*. Our own
    /// project's chain has nowhere else to live, so an owner decision skips admission entirely —
    /// and clears a deferral an earlier non-owner decision left behind.
    @Test func ownerDecisionSkipsCapacityAdmissionAndClearsAnEarlierDeferral() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        probe.setDecision(.replica)
        probe.setAdmission(.deferForCap(required: 999, available: 0))
        let made = try fixture(probe: probe)
        let (store, coordinator) = makeCoordinator(root: root, probe: probe)

        await coordinator.observeHeadAdvanced(made.head, from: "direct")
        #expect(
            await coordinator.chainsAwaitingDiskBudget()[HydrangeaStoredHeadKey(head: made.head)]
                != nil)
        #expect(probe.plans.count == 1)

        probe.setDecision(.owner)
        await coordinator.observeHeadAdvanced(made.head, from: "direct")

        #expect(probe.plans.count == 1)
        #expect(await coordinator.chainsAwaitingDiskBudget().isEmpty)
        #expect(await store.heads(projectUUID: projectUUID)[made.head.key] == made.head)
        #expect(await store.outstandingReservedBytes() == 0)
        #expect(
            await coordinator.durability(of: made.head, replicaSet: ["replica"])
                != .notProtected(reason: "disk cap"))
    }

    /// §Eviction: an incremental walk stops at the honest local head, so 4,096 manifests is a
    /// generous bound. A post-eviction walk has no local head and must reproduce the project's
    /// entire history — under the incremental bound a longer chain was permanently unreachable,
    /// so an evicted project could never come back.
    @Test func postEvictionWalkExceedsTheIncrementalManifestBound() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        var parent: String?
        var newest: Fixture?
        for sequence in UInt64(1)...UInt64(4_200) {
            let made = try fixture(
                probe: probe, sequence: sequence, parent: parent, payload: nil)
            parent = made.manifestID
            newest = made
        }
        let target = try #require(newest)
        let (store, coordinator) = makeCoordinator(
            root: root, probe: probe, servedHeads: [target.head])

        let preparation = try await coordinator.ensureProjectCurrent(
            projectUUID: projectUUID, candidates: ["direct"], progress: { _ in })

        guard case .ready(let manifestID) = preparation else {
            Issue.record("post-eviction back-fill did not complete: \(preparation)")
            return
        }
        #expect(manifestID == target.manifestID)
        #expect(await store.heads(projectUUID: projectUUID)[target.head.key] == target.head)
    }
}
