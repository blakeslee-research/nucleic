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
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: reason, updatedAt: Date()))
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

    @Test func traceBytesOfAMirroredProjectCountAgainstTheCapAndAnOwnersDoNot() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(1_024, into: r.service.store, project: owned, service: r.service, fill: 1)
        try await put(8_192, into: r.trace, project: mirrored, service: r.service, fill: 2)
        try await put(8_192, into: r.trace, project: owned, service: r.service, fill: 3)
        try await hold(.replica, project: mirrored, service: r.service)
        try await hold(.owner, project: owned, service: r.service)
        await r.service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 6_000, snapshotSeconds: 60, revision: 1))

        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()
        let mainOnly = await r.service.storeSnapshot(peers: [])
        #expect(mainOnly.bytesUsed == main.bytesTotal)
        #expect(mainOnly.bytesCountedAgainstCap == main.bytesByProject[mirrored])
        #expect(!mainOnly.overCap)

        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }
        await r.service.reevaluateBudget()
        let both = await r.service.storeSnapshot(peers: [])
        #expect(both.bytesUsed == main.bytesTotal + trace.bytesTotal)
        // The mirrored project counts in both roots; the owner's trace bytes are exempt.
        #expect(both.bytesCountedAgainstCap ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
        #expect(both.bytesCountedAgainstCap > 6_000)
        #expect(both.overCap)
    }
}
