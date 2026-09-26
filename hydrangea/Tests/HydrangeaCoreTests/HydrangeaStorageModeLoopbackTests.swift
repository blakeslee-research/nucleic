import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea optimized-storage loopback", .serialized)
struct HydrangeaStorageModeLoopbackTests {
    private let project = UUID(uuidString: "10BAC000-0000-4000-8000-000000000001")!
    private let largeProject = UUID(uuidString: "10BAC000-0000-4000-8000-000000000002")!
    private let sessionID = "loopback-session"

    private struct FourMembers {
        let mesh: LoopbackMesh
        let a: LoopbackMember
        let b: LoopbackMember
        let c: LoopbackMember
        let d: LoopbackMember
    }

    private func fourMembers(cCap: UInt64 = LoopbackMesh.largeCap) async throws -> FourMembers {
        let mesh = try LoopbackMesh()
        let a = try mesh.addMember("A", role: .optimize)
        let b = try mesh.addMember("B", role: .all, capBytes: nil)
        let c = try mesh.addMember("C", role: .optimize, capBytes: cCap)
        let d = try mesh.addMember("D", role: .optimize, accepts: false)
        await mesh.refreshRosters()
        return FourMembers(mesh: mesh, a: a, b: b, c: c, d: d)
    }

    private func inactiveInventory(
        project: UUID, sessionID: String, now: Date
    ) -> HydrangeaStorageInventorySnapshot {
        HydrangeaStorageInventorySnapshot(
            capturedAt: now, isComplete: true,
            ownedProjectUUIDs: [project], openProjectUUIDs: [],
            sessions: [.init(
                sessionID: sessionID, projectUUID: project, isOpen: false,
                lastActiveAt: now.addingTimeInterval(
                    -HydrangeaEvictionPlanner.recencyWindow - 1))])
    }

    private func moveReplicaFromCToD(
        _ fixture: FourMembers, project: UUID, backfillD: Bool
    ) async throws -> Date {
        let unassignedAt = LoopbackMesh.fixedNow.addingTimeInterval(10_000)
        fixture.mesh.setNow(unassignedAt)
        fixture.mesh.advertise(
            fixture.c, accepts: false, remainingBytes: LoopbackMesh.largeRemaining)
        fixture.mesh.advertise(
            fixture.d, accepts: true, remainingBytes: LoopbackMesh.largeRemaining)
        await fixture.mesh.refreshRosters()
        if backfillD {
            await fixture.d.coordinator.reconcile(
                projectUUID: project, peers: [fixture.b.deviceID, fixture.a.deviceID])
            await fixture.a.coordinator.reconcile(
                projectUUID: project, peers: [fixture.b.deviceID, fixture.d.deviceID])
        }
        return unassignedAt
    }

    @Test("Identical rosters produce identical, order-independent replica sets")
    func deterministicPlacement() async throws {
        let mesh = try LoopbackMesh()
        defer { mesh.cleanup() }
        let a = try mesh.addMember("A", role: .optimize)
        let b = try mesh.addMember("B", role: .all, capBytes: nil)
        let c = try mesh.addMember("C", role: .optimize)

        await mesh.refreshRosters(memberOrder: ["A", "B", "C"])
        let forward = try await [a, b, c].asyncMap { member in
            try #require(await member.policy.replicaSet(
                projectUUID: project, ownerDeviceID: a.deviceID))
        }
        #expect(Set(forward).count == 1)

        await mesh.refreshRosters(memberOrder: ["C", "B", "A"])
        let reverse = try await [a, b, c].asyncMap { member in
            try #require(await member.policy.replicaSet(
                projectUUID: project, ownerDeviceID: a.deviceID))
        }
        #expect(Set(reverse).count == 1)
        #expect(reverse == forward)
        #expect(forward[0] == ["B", "C"])
    }

    @Test("Pinned All Copies pulls; Optimized pulls only when assigned")
    func placementAdmission() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)

        let replicas = try #require(await fixture.a.policy.replicaSet(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID))
        #expect(replicas == [fixture.b.deviceID, fixture.c.deviceID])
        #expect(await fixture.b.policy.holdDecision(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID) == .pinned)
        #expect(await fixture.c.policy.holdDecision(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID) == .replica)
        #expect(await fixture.d.policy.holdDecision(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID) == .notAssigned)
        #expect(await fixture.b.store.heads(projectUUID: project)[made.head.key] == made.head)
        #expect(await fixture.c.store.heads(projectUUID: project)[made.head.key] == made.head)
        #expect(await fixture.d.store.heads(projectUUID: project)[made.head.key] == nil)
        #expect(
            await fixture.d.coordinator.chainsDeclinedNotAssigned()
                == [HydrangeaStoredHeadKey(head: made.head)])
    }

    @Test("Low-water roster change reassigns and preserves the unassigned grace origin")
    func lowWaterReassignment() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: true)

        let replicas = try #require(await fixture.a.policy.replicaSet(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID))
        #expect(replicas == [fixture.b.deviceID, fixture.d.deviceID])
        #expect(await fixture.d.store.heads(projectUUID: project)[made.head.key] == made.head)
        guard case .present(let firstLedger) = await fixture.c.store.holdingLedger(project: project)
        else {
            Issue.record("C did not retain its holding ledger")
            return
        }
        #expect(firstLedger.holdingReason == .unassigned)
        #expect(firstLedger.previousAssignedReason == .replica)
        #expect(firstLedger.unassignedSince == unassignedAt)

        fixture.mesh.setNow(unassignedAt.addingTimeInterval(86_400))
        await fixture.mesh.refreshRosters(memberOrder: ["D", "C", "B", "A"])
        guard case .present(let refreshedLedger) = await fixture.c.store.holdingLedger(
            project: project)
        else {
            Issue.record("C's refreshed ledger disappeared")
            return
        }
        #expect(refreshedLedger.unassignedSince == unassignedAt)
    }

    @Test("Unassigned grace keeps before fourteen days and evicts at the boundary")
    func graceWindow() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        _ = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: true)

        let before = unassignedAt.addingTimeInterval(
            HydrangeaEvictionPlanner.graceInterval - 1)
        let keep = await fixture.mesh.runEvictionPass(
            fixture.c,
            inventory: inactiveInventory(
                project: project, sessionID: sessionID, now: before),
            now: before)
        #expect(keep.evicted == nil)
        #expect(keep.kept.contains { $0.reason == .graceNotElapsed })
        #expect(fixture.c.projectDirectoryExists(project))

        let boundary = unassignedAt.addingTimeInterval(
            HydrangeaEvictionPlanner.graceInterval)
        let evicted = await fixture.mesh.runEvictionPass(
            fixture.c,
            inventory: inactiveInventory(
                project: project, sessionID: sessionID, now: boundary),
            now: boundary)
        #expect(evicted.evicted?.projectUUID == project)
        #expect(!fixture.c.projectDirectoryExists(project))
    }

    /// §7.2 through the whole mesh: the pass that evicts at the grace boundary is the same pass
    /// that must refuse to, once the device's inventory says a live Project row or namespace
    /// binding tenants the project here. Same members, same roster move, same instant.
    @Test("A tenanted project survives the eviction pass that would otherwise collect it")
    func tenancyOutranksTheGraceBoundary() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        _ = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: true)
        let boundary = unassignedAt.addingTimeInterval(HydrangeaEvictionPlanner.graceInterval)
        let base = inactiveInventory(project: project, sessionID: sessionID, now: boundary)
        let tenanted = HydrangeaStorageInventorySnapshot(
            capturedAt: base.capturedAt, isComplete: base.isComplete,
            ownedProjectUUIDs: base.ownedProjectUUIDs,
            openProjectUUIDs: base.openProjectUUIDs, sessions: base.sessions,
            tenantedProjectUUIDs: [project])

        // Cap pressure on top of the elapsed grace, so no other gate is doing the work.
        fixture.c.setCapBytes(1)
        let kept = await fixture.mesh.runEvictionPass(
            fixture.c, inventory: tenanted, now: boundary)
        #expect(kept.evicted == nil)
        #expect(kept.kept.contains { $0.projectUUID == project && $0.reason == .tenanted })
        #expect(fixture.c.projectDirectoryExists(project))
        // The heads it serves are untouched, so the mesh still sees C as a holder.
        #expect(try await fixture.c.store.strictWriterHeads(
            projectUUID: project).isEmpty == false)

        // Remove the tenancy and the very same pass collects it.
        let evicted = await fixture.mesh.runEvictionPass(
            fixture.c, inventory: base, now: boundary)
        #expect(evicted.evicted?.projectUUID == project)
        #expect(!fixture.c.projectDirectoryExists(project))
    }

    @Test("Cap pressure skips grace but never skips live confirmation")
    func capPressureStillRequiresConfirmation() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        _ = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: false)
        fixture.c.setCapBytes(1)
        let beforeGrace = unassignedAt.addingTimeInterval(1)
        let inventory = inactiveInventory(
            project: project, sessionID: sessionID, now: beforeGrace)

        await fixture.mesh.partition(fixture.b)
        let blocked = await fixture.mesh.runEvictionPass(
            fixture.c, inventory: inventory, now: beforeGrace)
        #expect(blocked.evicted == nil)
        #expect(blocked.kept.contains { $0.reason == .confirmationInsufficient })
        #expect(fixture.c.projectDirectoryExists(project))

        await fixture.mesh.rejoin(fixture.b)
        let evicted = await fixture.mesh.runEvictionPass(
            fixture.c, inventory: inventory, now: beforeGrace)
        #expect(evicted.evicted?.projectUUID == project)
        #expect(!fixture.c.projectDirectoryExists(project))
    }

    @Test("Eviction retracts served heads and holder evidence")
    func honestRetraction() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: true)
        let afterGrace = unassignedAt.addingTimeInterval(
            HydrangeaEvictionPlanner.graceInterval)
        let report = await fixture.mesh.runEvictionPass(
            fixture.c,
            inventory: inactiveInventory(
                project: project, sessionID: sessionID, now: afterGrace),
            now: afterGrace)
        #expect(report.evicted?.projectUUID == project)

        let served = await fixture.mesh.fetchHeads(
            from: fixture.a.deviceID, peer: fixture.c.deviceID,
            projectUUID: project)
        #expect(served == [])
        let holders = await fixture.a.coordinator.confirmedHolders(
            projectUUID: project, heads: [made.head.key: made.head],
            among: [fixture.c.deviceID])
        #expect(holders.isEmpty)
    }

    @Test("Partition drops stale claims and rejoin restores a full snapshot")
    func partitionAndRejoin() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        #expect((await fixture.a.coordinator.peerHeadState())[
            fixture.b.deviceID]?[made.head.key] == made.head)

        await fixture.mesh.partition(fixture.b)
        let disconnected = await fixture.a.coordinator.confirmedHolders(
            projectUUID: project, heads: [made.head.key: made.head],
            among: [fixture.b.deviceID])
        #expect(disconnected.isEmpty)
        await fixture.a.coordinator.replacePeerProjectHeads(
            [], peer: fixture.b.deviceID, projectUUID: project,
            observedAt: LoopbackMesh.fixedNow)
        #expect((await fixture.a.coordinator.peerHeadState())[
            fixture.b.deviceID]?[made.head.key] == nil)

        await fixture.mesh.rejoin(fixture.b)
        await fixture.a.coordinator.reconcile(
            projectUUID: project, peers: [fixture.b.deviceID])
        #expect((await fixture.a.coordinator.peerHeadState())[
            fixture.b.deviceID]?[made.head.key] == made.head)
    }

    @Test("Disk-cap admission defers without writes and retries after a cap increase")
    func diskCapAdmission() async throws {
        let fixture = try await fourMembers(cCap: 1)
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID,
            bytes: 128 * 1024)
        try await fixture.mesh.gossip(project: project)

        #expect(
            await fixture.c.coordinator.chainsAwaitingDiskBudget()[
                HydrangeaStoredHeadKey(head: made.head)] != nil)
        #expect(await fixture.c.store.heads(projectUUID: project)[made.head.key] == nil)
        #expect(await fixture.c.store.manifestBlob(
            id: made.manifestID, projectUUID: project) == nil)
        for shardID in made.shardIDs {
            #expect(await fixture.c.store.shard(id: shardID, projectUUID: project) == nil)
        }
        #expect(await fixture.c.store.outstandingReservedBytes() == 0)
        #expect(!fixture.c.projectDirectoryExists(project))

        fixture.c.setCapBytes(LoopbackMesh.largeCap)
        try await fixture.mesh.gossip(project: project)
        #expect(await fixture.c.coordinator.chainsAwaitingDiskBudget().isEmpty)
        #expect(await fixture.c.store.heads(projectUUID: project)[made.head.key] == made.head)
        #expect(await fixture.c.store.outstandingReservedBytes() == 0)
    }

    @Test("Switching to All Copies pulls declined chains without waiting for a reconcile")
    func allCopiesTakesEffectImmediately() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        #expect(await fixture.d.store.heads(projectUUID: project)[made.head.key] == nil)
        #expect(
            await fixture.d.coordinator.chainsDeclinedNotAssigned()
                == [HydrangeaStoredHeadKey(head: made.head)])

        fixture.d.setRole(.all)
        fixture.d.setCapBytes(nil)
        await fixture.mesh.refreshRosters()
        #expect(await fixture.d.policy.holdDecision(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID) == .pinned)
        // What the service's settings-change refresh runs: no new push, no peer round trip.
        await fixture.d.coordinator.reofferObservedHeads()

        #expect(await fixture.d.store.heads(projectUUID: project)[made.head.key] == made.head)
        for shardID in made.shardIDs {
            #expect(await fixture.d.store.shard(id: shardID, projectUUID: project) != nil)
        }
        #expect(await fixture.d.coordinator.chainsDeclinedNotAssigned().isEmpty)
        guard case .present(let ledger) = await fixture.d.store.holdingLedger(project: project)
        else {
            Issue.record("expected the admitted chain to write a holding ledger")
            return
        }
        #expect(ledger.holdingReason == .pinned)
    }

    @Test("Raising the disk cap re-offers the deferred chain without a new push")
    func capIncreaseTakesEffectImmediately() async throws {
        let fixture = try await fourMembers(cCap: 1)
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID,
            bytes: 128 * 1024)
        try await fixture.mesh.gossip(project: project)
        #expect(
            await fixture.c.coordinator.chainsAwaitingDiskBudget()[
                HydrangeaStoredHeadKey(head: made.head)] != nil)

        fixture.c.setCapBytes(LoopbackMesh.largeCap)
        await fixture.c.coordinator.reofferObservedHeads()

        #expect(await fixture.c.coordinator.chainsAwaitingDiskBudget().isEmpty)
        #expect(await fixture.c.store.heads(projectUUID: project)[made.head.key] == made.head)
        #expect(await fixture.c.store.outstandingReservedBytes() == 0)
    }

    @Test("Restore back-fill clears eviction marker; oversized relay waits for direct")
    func restoreBackfillAndRelayGate() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: true)
        let afterGrace = unassignedAt.addingTimeInterval(
            HydrangeaEvictionPlanner.graceInterval)
        let report = await fixture.mesh.runEvictionPass(
            fixture.c,
            inventory: inactiveInventory(
                project: project, sessionID: sessionID, now: afterGrace),
            now: afterGrace)
        #expect(report.evicted?.projectUUID == project)
        #expect(await fixture.c.store.locallyEvictedProjects() == [project])

        let restored = try await fixture.c.coordinator.prepareRestore(
            projectUUID: project, sessionID: sessionID, manifestID: nil,
            candidates: [fixture.a.deviceID], progress: { _ in })
        #expect(restored == .ready(manifestID: made.manifestID))
        #expect(await fixture.c.store.heads(projectUUID: project)[made.head.key] == made.head)
        try await fixture.c.store.markBackfilled(
            project: project, at: afterGrace.addingTimeInterval(1))
        #expect(await fixture.c.store.locallyEvictedProjects() == [])

        let large = try await fixture.mesh.produce(
            owner: fixture.a, project: largeProject, sessionID: sessionID,
            bytes: 4 * 1024 * 1024 + 1)
        fixture.mesh.setTransportClass(from: fixture.c, to: fixture.a, .relay)
        let deferred = try await fixture.c.coordinator.prepareRestore(
            projectUUID: largeProject, sessionID: sessionID, manifestID: nil,
            candidates: [fixture.a.deviceID], progress: { _ in })
        guard case .needsDirectLink(let requirement) = deferred else {
            Issue.record("expected relay-only restore to require a direct link")
            return
        }
        #expect(requirement.streams == [large.head.key])
        #expect(
            requirement.largestDeferredPayloadBytes
                > HydrangeaSyncCoordinator.defaultRelayPayloadLimit)
        #expect(await fixture.c.store.heads(
            projectUUID: largeProject)[large.head.key] == nil)
    }

    @Test("Durability falls after eviction until the replacement replica holds")
    func noFalseDurability() async throws {
        let fixture = try await fourMembers()
        defer { fixture.mesh.cleanup() }
        let made = try await fixture.mesh.produce(
            owner: fixture.a, project: project, sessionID: sessionID, bytes: 64)
        try await fixture.mesh.gossip(project: project)
        let unassignedAt = try await moveReplicaFromCToD(
            fixture, project: project, backfillD: false)
        let afterGrace = unassignedAt.addingTimeInterval(
            HydrangeaEvictionPlanner.graceInterval)
        let report = await fixture.mesh.runEvictionPass(
            fixture.c,
            inventory: inactiveInventory(
                project: project, sessionID: sessionID, now: afterGrace),
            now: afterGrace)
        #expect(report.evicted?.projectUUID == project)

        let replicas = try #require(await fixture.a.policy.replicaSet(
            projectUUID: project, ownerDeviceID: fixture.a.deviceID))
        #expect(replicas == [fixture.b.deviceID, fixture.d.deviceID])
        #expect(
            await fixture.a.coordinator.durability(of: made.head, replicaSet: replicas)
                == .reducedRedundancy(reason: "one replica holds it"))

        try await fixture.mesh.gossip(project: project)
        #expect(await fixture.d.store.heads(projectUUID: project)[made.head.key] == made.head)
        #expect(
            await fixture.a.coordinator.durability(of: made.head, replicaSet: replicas)
                == .protected(holders: 3))
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        result.reserveCapacity(count)
        for element in self {
            result.append(try await transform(element))
        }
        return result
    }
}
