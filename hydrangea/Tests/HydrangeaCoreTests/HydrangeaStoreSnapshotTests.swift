import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@MainActor
@Suite("Hydrangea store snapshot", .serialized)
struct HydrangeaStoreSnapshotTests {
    private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let third = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-store-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func service(at root: URL) -> HydrangeaService {
        HydrangeaService.unsafeUnlatchedForTesting(
            root: root,
            ownerDeviceID: { "self" },
            volumeFreeProvider: { 10_000_000_000 })
    }

    private func head(
        project: UUID, stream: HydrangeaStreamKind, sessionID: String? = nil,
        manifestID: String, sequence: UInt64
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: project, stream: stream, sessionID: sessionID),
            manifestID: manifestID,
            ownerGeneration: 1,
            snapshotSeq: sequence)
    }

    private func configureReplicaSet(
        _ service: HydrangeaService, projects: [UUID], peers: [String]
    ) async {
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .all, capBytes: nil, snapshotSeconds: 60, revision: 1))
        await service.replacePlacementRoster(HydrangeaPlacementRosterSnapshot(
            members: peers.map {
                HydrangeaPlacementPeerAdvertisement(
                    deviceID: $0,
                    canMirrorHydrangea: true,
                    allCopies: false,
                    alwaysOn: false,
                    acceptsNewPlacements: true,
                    advertisedRemainingBytes: 1_000_000_000)
            }))
        let policy = await service.storagePolicy()
        for project in projects {
            await policy.noteVerifiedOwner(projectUUID: project, ownerDeviceID: "self")
        }
    }

    @Test func aggregatesWorstHeadAndCountsOnlyPeersHoldingEveryHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let history = head(
            project: first, stream: .history, sessionID: "s1",
            manifestID: "history-2", sequence: 2)
        let worktree = head(
            project: first, stream: .worktreeSnapshot, sessionID: "s1",
            manifestID: "worktree-2", sequence: 2)
        try await service.store.advanceHead(history)
        try await service.store.advanceHead(worktree)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: first, holdingReason: .owner, updatedAt: Date()))
        await configureReplicaSet(service, projects: [first], peers: ["peer-a", "peer-b"])
        service.activateReplication(transport: .init(
            fetchHeads: { _, _ in [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let coordinator = try #require(service.coordinator)
        await coordinator.replacePeerProjectHeads(
            [history, worktree], peer: "peer-a", projectUUID: first, observedAt: Date())
        await coordinator.replacePeerProjectHeads(
            [
                history,
                head(
                    project: first, stream: .worktreeSnapshot, sessionID: "s1",
                    manifestID: "worktree-1", sequence: 1),
            ],
            peer: "peer-b", projectUUID: first, observedAt: Date())

        let snapshot = await service.storeSnapshot(peers: ["peer-b", "peer-a", "peer-a"])
        let project = try #require(snapshot.projects.first)
        #expect(project.holderCount == 2)
        #expect(project.durability == .reducedRedundancy(reason: "one replica holds it"))
        #expect(project.holdingReason == .owner)
        #expect(snapshot.peers.map(\.deviceID) == ["peer-a", "peer-a", "peer-b"])

        await coordinator.replacePeerProjectHeads(
            [history, worktree], peer: "peer-b", projectUUID: first, observedAt: Date())
        let protected = await service.storeSnapshot(peers: ["peer-a", "peer-b"])
        #expect(protected.projects.first?.holderCount == 3)
        #expect(protected.projects.first?.durability == .protected(holders: 3))
    }

    @Test func diskCapOverridesHeadStatusAndDeclinedProjectsAreSorted() async throws {
        let snapshot = try await diskCapSnapshot(ownerDeviceID: "peer-owner")
        #expect(snapshot.declinedForCap == [first, second])
        #expect(snapshot.projects.map(\.uuid) == [first, second])
        #expect(snapshot.projects.allSatisfy {
            $0.durability == .notProtected(reason: "disk cap")
        })
    }

    /// §Capacity: the byte cap governs what this device accepts *from peers*. Refusing our own
    /// project's chain would strand data that has nowhere else to live, so an owner decision skips
    /// capacity admission entirely.
    @Test func ownIngestIsExemptFromTheDiskCap() async throws {
        let snapshot = try await diskCapSnapshot(ownerDeviceID: "self")
        #expect(snapshot.declinedForCap.isEmpty)
        #expect(snapshot.projects.map(\.uuid) == [first, second])
        #expect(snapshot.projects.allSatisfy {
            $0.durability != .notProtected(reason: "disk cap")
        })
    }

    /// The cap only bites once this device is a *placement-eligible* member: a full Optimized
    /// device advertises `acceptsNewPlacements == false`, drops out of every replica set and
    /// declines as unassigned instead. The deferral path this drives is the other case — we accept
    /// placements, so the chain is ours to take, but the bytes in flight have already claimed the
    /// budget.
    private func diskCapSnapshot(ownerDeviceID: String) async throws -> HydrangeaStoreSnapshot {
        let cap = HydrangeaStorageBudget.highWaterBytes
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root,
            ownerDeviceID: { "self" },
            usageProvider: { (total: 0, counted: 0) },
            volumeFreeProvider: { 10_000_000_000 })
        var remoteHeads: [UUID: HydrangeaHead] = [:]
        var blobs: [String: Data] = [:]
        for project in [second, first] {
            let key = try service.custody.ensureKey(for: project)
            let crypto = HydrangeaCrypto(projectKey: key)
            let localManifest = HydrangeaManifest(
                project: .init(uuid: project),
                stream: .history,
                ownerDeviceID: ownerDeviceID,
                ownerGeneration: 1,
                snapshotSeq: 1,
                payloadKind: .gitPack,
                shards: [],
                createdAtMs: 1)
            let localSealed = try localManifest.sealed(with: crypto)
            try await service.store.putManifest(
                ciphertext: localSealed.ciphertext,
                expectedID: localSealed.id,
                projectUUID: project)
            try await service.store.advanceHead(localManifest.head(manifestID: localSealed.id))
            let manifest = HydrangeaManifest(
                project: .init(uuid: project),
                stream: .history,
                ownerDeviceID: ownerDeviceID,
                ownerGeneration: 1,
                snapshotSeq: 2,
                parentManifest: localSealed.id,
                payloadKind: .gitPack,
                shards: [],
                createdAtMs: 2)
            let sealed = try manifest.sealed(with: crypto)
            remoteHeads[project] = manifest.head(manifestID: sealed.id)
            blobs[sealed.id] = sealed.ciphertext
        }
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 60, revision: 1))
        await service.replacePlacementRoster(HydrangeaPlacementRosterSnapshot(members: []))
        // Every byte of the cap is already reserved by chains in flight, so admission has nothing
        // left to hand out — without the owner exemption even our own chain would defer here.
        _ = await service.store.reserve(bytes: cap, capBytes: nil, countedBytes: 0)
        let servedBlobs = blobs
        service.activateReplication(transport: .init(
            fetchHeads: { _, _ in nil },
            fetchManifests: { _, _, ids in
                Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                    servedBlobs[id].map { (id, $0) }
                })
            },
            fetchShards: { _, _, _ in [:] }))
        for project in [second, first] {
            await service.observePeerHead(
                remoteHeads[project]!, from: "peer-\(project.uuidString)", candidates: [])
        }

        return await service.storeSnapshot(peers: [])
    }

    @Test func graceDeadlinesPreviewAndEvictionHistoryAreDeterministic() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: second,
            holdingReason: .unassigned,
            unassignedSince: now,
            updatedAt: now))
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: first,
            holdingReason: .unassigned,
            unassignedSince: now.addingTimeInterval(-60),
            updatedAt: now))
        let unreadableProject = root.appendingPathComponent(third.uuidString)
        try FileManager.default.createDirectory(
            at: unreadableProject, withIntermediateDirectories: true)
        try Data("broken".utf8).write(
            to: unreadableProject.appendingPathComponent("holding-ledger.json"))
        let older = HydrangeaEvictionRecord(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000000")!,
            projectUUID: first,
            preparedAt: now,
            completedAt: now.addingTimeInterval(1),
            bytesBefore: 10,
            bytesFreed: 10,
            state: .completed,
            backfilledAt: nil)
        let newer = HydrangeaEvictionRecord(
            id: UUID(uuidString: "20000000-0000-0000-0000-000000000000")!,
            projectUUID: second,
            preparedAt: now,
            completedAt: now.addingTimeInterval(2),
            bytesBefore: 20,
            bytesFreed: 20,
            state: .completed,
            backfilledAt: nil)
        let prepared = HydrangeaEvictionRecord(
            id: UUID(uuidString: "30000000-0000-0000-0000-000000000000")!,
            projectUUID: first,
            preparedAt: now.addingTimeInterval(3),
            completedAt: nil,
            bytesBefore: 30,
            bytesFreed: nil,
            state: .prepared,
            backfilledAt: nil)
        try JSONEncoder().encode(HydrangeaEvictionHistory(
            v: HydrangeaEvictionHistory.version,
            records: [older, prepared, newer]))
            .write(to: root.appendingPathComponent("eviction-history.json"))

        let snapshot = await service.storeSnapshot(peers: [])
        let grace = HydrangeaEvictionPlanner.graceInterval
        #expect(snapshot.projects.first { $0.uuid == first }?.graceDeadline
            == now.addingTimeInterval(-60 + grace))
        #expect(snapshot.evictionPreview.map(\.projectUUID) == [first, second])
        #expect(snapshot.lastEvictions.map(\.id) == [newer.id, older.id])
        #expect(snapshot.unreadableLedgerCount == 1)
    }

    /// §Capacity: only *mirrored* bytes count against the Optimized cap, and "mirrored" is an
    /// allow-list rather than "anything that is not owner". Counting an absent or `.unknown`
    /// ledger let a legacy directory — or one transient read failure — inflate usage past the cap,
    /// and being over cap is itself an eviction trigger.
    @Test func onlyMirroredLedgersCountAgainstTheCap() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let unknownLedger = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let noLedger = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        let holdings: [(UUID, HydrangeaHoldingReason?)] = [
            (first, .owner), (second, .replica), (third, .unassigned),
            (unknownLedger, .unknown), (noLedger, nil),
        ]
        for (project, reason) in holdings {
            let crypto = HydrangeaCrypto(projectKey: try service.custody.ensureKey(for: project))
            let shard = try crypto.seal(Data(repeating: 7, count: 1024))
            try await service.store.putShard(
                ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
            guard let reason else { continue }
            let now = Date()
            try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
                projectUUID: project,
                holdingReason: reason,
                unassignedSince: reason == .unassigned ? now : nil,
                updatedAt: now))
        }
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 4096, snapshotSeconds: 60, revision: 1))

        let usage = try #require(try? await service.store.strictTotalUsage())
        let snapshot = await service.storeSnapshot(peers: [])
        let mirrored = (usage.bytesByProject[second] ?? 0) + (usage.bytesByProject[third] ?? 0)
        #expect(mirrored > 0)
        #expect(snapshot.bytesUsed == usage.bytesTotal)
        #expect(snapshot.bytesCountedAgainstCap == mirrored)
        // All five shards together exceed the 4 KiB cap; the two that count do not, so the
        // allow-list is the difference between "over cap" and not.
        #expect(usage.bytesTotal > 4096)
        #expect(!snapshot.overCap)
    }

    /// §Capacity: disk pressure is a *measured* signal. `.all` holds everything by definition and
    /// is never under it, and an unmeasurable volume is not pressure — a nil free size folds to an
    /// effective remainder of zero, which read as permanent pressure and made every owner-held
    /// project on that volume an eviction candidate.
    @Test func diskPressureNeedsTheOptimizedRoleAndAMeasuredVolume() {
        let mib: UInt64 = 1_048_576
        func budget(role: HydrangeaStorageRole, freeMiB: UInt64?) -> HydrangeaStorageBudgetSnapshot {
            HydrangeaStorageBudget.evaluate(
                role: role,
                capBytes: 2_048 * mib,
                bytesUsedTotal: 0,
                bytesCountedAgainstCap: 0,
                volumeFreeBytes: freeMiB.map { $0 * mib },
                previouslyAccepting: nil)
        }
        #expect(HydrangeaService.diskPressure(
            role: .optimize, budget: budget(role: .optimize, freeMiB: 255)))
        #expect(!HydrangeaService.diskPressure(
            role: .optimize, budget: budget(role: .optimize, freeMiB: 256)))
        #expect(!HydrangeaService.diskPressure(
            role: .optimize, budget: budget(role: .optimize, freeMiB: nil)))
        #expect(!HydrangeaService.diskPressure(
            role: .all, budget: budget(role: .all, freeMiB: 0)))
        #expect(!HydrangeaService.diskPressure(role: .optimize, budget: nil))
    }

    /// An eviction history we cannot read is not an empty one: the capture gate reads it to learn
    /// which projects were locally evicted, so the snapshot has to say the answer is unavailable
    /// rather than silently reporting "no evictions".
    @Test func unreadableEvictionHistoryIsReportedRatherThanReadAsEmpty() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let clean = await service.storeSnapshot(peers: [])
        #expect(!clean.evictionHistoryUnreadable)

        try Data("not-json".utf8).write(
            to: root.appendingPathComponent("eviction-history.json"))
        let snapshot = await service.storeSnapshot(peers: [])
        #expect(snapshot.evictionHistoryUnreadable)
        #expect(snapshot.lastEvictions.isEmpty)
    }

    @Test func oldSnapshotJSONDecodesWithAdditiveDefaults() throws {
        let json = #"{"blocked":[],"peers":[],"projects":[{"heads":[],"usage":{"bytes":4,"manifestCount":2,"quarantinedCount":3,"shardCount":1},"uuid":"00000000-0000-0000-0000-000000000001"}]}"#
        let decoded = try JSONDecoder().decode(
            HydrangeaStoreSnapshot.self, from: Data(json.utf8))
        let project = try #require(decoded.projects.first)
        #expect(project.holdingReason == .unknown)
        #expect(project.holderCount == 1)
        #expect(project.durability == .notProtected(reason: "unknown"))
        #expect(project.graceDeadline == nil)
        #expect(!project.declinedNotAssigned)
        #expect(!project.awaitingDirectLink)
        #expect(decoded.role == nil)
        #expect(decoded.bytesUsed == 0)
        #expect(decoded.bytesCountedAgainstCap == 0)
        expectEqual(decoded.capBytes, nil)
        #expect(!decoded.overCap)
        #expect(decoded.acceptsNewPlacements == nil)
        #expect(decoded.declinedForCap.isEmpty)
        #expect(decoded.lastEvictions.isEmpty)
        #expect(decoded.evictionPreview.isEmpty)
        #expect(decoded.unreadableLedgerCount == 0)
    }

    // MARK: - Off-main assembly

    /// Records, from wherever assembly runs, whether that was the main thread.
    private final class ThreadProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Bool] = []
        func record() { lock.withLock { seen.append(Thread.isMainThread) } }
        var observations: [Bool] { lock.withLock { seen } }
    }

    private func populatedService(at root: URL) async throws -> HydrangeaService {
        let service = service(at: root)
        let history = head(
            project: first, stream: .history, sessionID: "s1", manifestID: "history-2", sequence: 2)
        let worktree = head(
            project: first, stream: .worktreeSnapshot, sessionID: "s1",
            manifestID: "worktree-2", sequence: 2)
        try await service.store.advanceHead(history)
        try await service.store.advanceHead(worktree)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: first, holdingReason: .owner, updatedAt: Date()))
        await configureReplicaSet(service, projects: [first], peers: ["peer-a", "peer-b"])
        service.activateReplication(transport: .init(
            fetchHeads: { _, _ in [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let coordinator = try #require(service.coordinator)
        await coordinator.replacePeerProjectHeads(
            [history, worktree], peer: "peer-a", projectUUID: first, observedAt: Date())
        await coordinator.replacePeerProjectHeads(
            [history], peer: "peer-b", projectUUID: first, observedAt: Date())
        return service
    }

    /// `Thread.isMainThread` is unavailable from asynchronous contexts, so the flag is read through
    /// this synchronous, nonisolated helper and the async test calls it.
    nonisolated private func onMainThreadNow() -> Bool { Thread.isMainThread }

    /// The viewer polls this every 2 s; the walk over heads and ledgers must not run on the main
    /// thread. The probe fires first thing in assembly, so it sees the executor assembly runs on.
    @Test func assemblyRunsOffTheMainThread() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await populatedService(at: root)
        let probe = ThreadProbe()
        service.storeSnapshotAssemblyObserver = { probe.record() }
        // The test itself is main-actor; whether that is the process's main thread depends on the
        // runtime, so the claim is relative: assembly is never where the caller is when the
        // caller is on the main thread.
        let callerIsMain = onMainThreadNow()

        let snapshot = await service.storeSnapshot(peers: ["peer-a", "peer-b"])

        #expect(probe.observations.count == 1)
        if callerIsMain { #expect(probe.observations == [false]) }
        #expect(snapshot.projects.count == 1)
    }

    /// Splitting capture from assembly changed nothing in what is reported: the service's own
    /// snapshot equals one assembled directly from the captured inputs, and still holds the
    /// content the per-peer arithmetic is supposed to give.
    @Test func offMainAssemblyMatchesAssemblingFromTheCapturedInputs() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await populatedService(at: root)
        let peers = ["peer-b", "peer-a"]

        let viaService = await service.storeSnapshot(peers: peers)
        let direct = await HydrangeaService.assembleStoreSnapshot(
            service.storeSnapshotInputs(), peers: peers)

        #expect(viaService == direct)
        let project = try #require(viaService.projects.first)
        #expect(project.holderCount == 2)
        #expect(project.durability == .reducedRedundancy(reason: "one replica holds it"))
        #expect(viaService.peers.map(\.deviceID) == ["peer-a", "peer-b"])
        #expect(viaService.peers.map(\.caughtUp) == [2, 1])
        #expect(viaService.peers.map(\.behind) == [0, 1])
        #expect(viaService.role == .all)
    }

    /// The inputs are a value captured at one instant: a policy change after capture is not seen
    /// by an assembly already holding the inputs, and the next capture sees it.
    @Test func capturedInputsAreAnInstantNotALiveView() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await populatedService(at: root)
        let inputs = service.storeSnapshotInputs()

        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1 << 30, snapshotSeconds: 60, revision: 2))

        let stale = await HydrangeaService.assembleStoreSnapshot(inputs, peers: [])
        let fresh = await service.storeSnapshot(peers: [])
        #expect(stale.role == .all)
        #expect(fresh.role == .optimize)
    }

    // MARK: - Routine decline log throttle

    @Test func routineDeclineLogAdmitsOncePerKeyPerHourAndCountsWhatItSuppressed() {
        var throttle = HydrangeaService.HydrangeaRoutineLogThrottle(interval: 3600)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        #expect(throttle.admit(key: "s1", now: t0) == 0)
        #expect(throttle.admit(key: "s1", now: t0.addingTimeInterval(1)) == nil)
        #expect(throttle.admit(key: "s1", now: t0.addingTimeInterval(1_800)) == nil)
        // Another session is its own key.
        #expect(throttle.admit(key: "s2", now: t0.addingTimeInterval(1_800)) == 0)
        // An hour on, the line comes back and says how many it stood in for.
        #expect(throttle.admit(key: "s1", now: t0.addingTimeInterval(3_600)) == 2)
        #expect(throttle.admit(key: "s1", now: t0.addingTimeInterval(3_601)) == nil)
        #expect(throttle.admit(key: "s1", now: t0.addingTimeInterval(7_200)) == 1)
    }

    @Test func belowMinimumIsTheOnlyRoutineDecline() {
        typealias Decline = HydrangeaSnapshotter.HistoryCompactionDecline
        #expect(Decline.belowMinimum(supersededBytes: 1).isRoutine)
        #expect(Decline.belowMinimum(supersededBytes: 1).isNoteworthy)
        let others: [Decline] = [
            .noOwnedHead, .alreadyDeclined, .inFlight, .retired, .notProjectedHead, .noTip,
            .foreignLink, .unwalkable, .noNegatives(supersededBytes: 1),
            .insufficientSavings(freedBytes: 1, addedBytes: 1),
            .estimated(expectedMaxNetBytes: 1, chainBytes: 1), .deferred,
        ]
        #expect(others.allSatisfy { !$0.isRoutine })
        // An estimate is noteworthy (a decision about the chain); a held-off pass is not (it is
        // judged again), like a repeat.
        #expect(Decline.estimated(expectedMaxNetBytes: 1, chainBytes: 1).isNoteworthy)
        #expect(!Decline.deferred.isNoteworthy)
        #expect(Decline.estimated(expectedMaxNetBytes: 7, chainBytes: 9).description
            == "estimated expectedMaxNet=7 chain=9")
        #expect(Decline.deferred.description == "deferred")
    }
}
