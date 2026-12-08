import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea optimized-storage loopback", .serialized)
struct HydrangeaStorageModeLoopbackTests {
    private let project = UUID(uuidString: "10BAC000-0000-4000-8000-000000000001")!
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
