import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

/// C3 §3.2: the trace lives in a second shard root (`hydrangea-trace/`), and the one disk cap counts
/// both roots. The service's own budget, cap admission and storage snapshot read the sum, project
/// by project, so the main root's holding-ledger allow-list decides what counts.
@MainActor
@Suite("Hydrangea service accounting", .serialized)
struct HydrangeaServiceAccountingTests {
    private let mirrored = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let owned = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!

    private struct Rig {
        let root: URL
        let main: URL
        let traceRoot: URL
        let service: HydrangeaService
        let trace: HydrangeaShardStore

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func rig() throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-service-accounting-\(UUID().uuidString)")
        let main = root.appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: main, ownerDeviceID: { "self" }, volumeFreeProvider: { 10_000_000_000 })
        let traceRoot = HydrangeaSegmentSealing.siblingRoot(of: main, named: "hydrangea-trace")
        let custody = service.custody
        let trace = HydrangeaShardStore(root: traceRoot, keyProvider: { custody.key(for: $0) })
        return Rig(root: root, main: main, traceRoot: traceRoot, service: service, trace: trace)
    }

    private func put(
        _ bytes: Int, into store: HydrangeaShardStore, project: UUID, service: HydrangeaService,
        fill: UInt8
    ) async throws {
        let crypto = HydrangeaCrypto(projectKey: try service.custody.ensureKey(for: project))
        let shard = try crypto.seal(Data(repeating: fill, count: bytes))
        try await store.putShard(
            ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
    }

    private func hold(
        _ reason: HydrangeaHoldingReason, project: UUID, service: HydrangeaService
    ) async throws {
        // An `.unassigned` ledger must say since when, or the ledger's validation refuses it.
        let now = Date()
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: reason,
            unassignedSince: reason == .unassigned ? now : nil, updatedAt: now))
    }

    @Test func combinedUsageSumsBothRootsByProject() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(4_096, into: r.trace, project: mirrored, service: r.service, fill: 2)
        // A project that only has trace bytes is counted too.
        try await put(2_048, into: r.trace, project: owned, service: r.service, fill: 3)
        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()

        // Without a registered root the service sees its own store alone.
        #expect(try await r.service.strictCombinedUsage() == main)

        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }
        let combined = try await r.service.strictCombinedUsage()
        #expect(combined.bytesTotal == main.bytesTotal + trace.bytesTotal)
        #expect(combined.bytesByProject[mirrored] ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
        #expect(combined.bytesByProject[owned] == trace.bytesByProject[owned])

        // An unreadable trace root adds nothing and never fails the main store's read.
        r.service.setAuxiliaryUsage { nil }
        #expect(try await r.service.strictCombinedUsage() == main)
        r.service.setAuxiliaryUsage(nil)
        #expect(try await r.service.strictCombinedUsage() == main)
    }

    // MARK: - 1043: one unmeasured project, and the budget's transitions

    private func policy(cap: UInt64, revision: UInt64) -> HydrangeaServiceStoragePolicy {
        HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 60, revision: revision)
    }

    /// Trace projects share the main project ids, so a replica's trace bytes count against the cap.
    /// A trace root whose walk has not landed answers nil to the auxiliary provider, and the budget
    /// reads that as unknown — it does not count the trace root as zero and advertise capacity the
    /// node does not have. The provider's type is public, so it cannot say *which* trace project is
    /// unmeasured: no exemption is applied to it, and an owner's ledger does not make it known.
    @Test func anUnmeasuredTraceRootBlanksTheBudgetInsteadOfCountingAsZero() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(8_192, into: r.trace, project: mirrored, service: r.service, fill: 2)
        try await hold(.replica, project: mirrored, service: r.service)
        r.trace.setUsageMeasurementDeferred(true)
        await r.trace.setUsageVerificationDelay(.seconds(3600))
        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }

        // The main store is measured, the trace project is not: unknown, advertising nothing.
        await r.service.updatePolicy(policy(cap: 1 << 30, revision: 1))
        let unknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!unknown.acceptsNewPlacements)
        #expect(unknown.advertisedRemainingBytes == 0)
        #expect(r.service.budgetTransitionLines.count == 1)
        #expect(r.service.budgetTransitionLines[0].hasPrefix("budget: usage unknown ("))
        #expect(r.service.budgetTransitionLines[0].contains("trace root usage unavailable"),
                "\(r.service.budgetTransitionLines)")

        // An exempt ledger on the main side does not make the trace root known (the fallback form).
        try await hold(.owner, project: mirrored, service: r.service)
        await r.service.reevaluateBudget()
        let stillUnknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!stillUnknown.acceptsNewPlacements)
        #expect(r.service.budgetTransitionLines.count == 1, "the same unknown state logs no second line")

        // The replica's trace walk lands: known again, and its bytes count with the main store's.
        try await hold(.replica, project: mirrored, service: r.service)
        #expect(await r.trace.verifyRestoredUsage(project: mirrored))
        await r.service.reevaluateBudget()
        let known = try #require(await r.service.currentStorageAdvertisement())
        #expect(known.acceptsNewPlacements)
        #expect(r.service.budgetTransitionLines.count == 2)
        #expect(r.service.budgetTransitionLines[1].hasPrefix("budget: usage known again bytes="))
        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()
        let snapshot = await r.service.storeSnapshot(peers: [])
        #expect(snapshot.bytesCountedAgainstCap ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
    }

}

// MARK: - Volume free cache (canary 1040 hang: CacheDelete XPC on the main thread)
