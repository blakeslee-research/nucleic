import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaContinuity
@testable import HydrangeaNode

/// The durability-port seam behind Settings → Disk Space → "Clean Up".
///
/// The hourly collector iterates `retentionInventory()`, which is built from the projects the app
/// still knows about — so a project the user *deleted* has a shard directory no collector will ever
/// visit, and `HydrangeaShardStore.evict(project:)` had no production caller at all. That store is
/// the reason this seam exists, and these tests pin the three properties that make handing it to
/// the UI safe: it goes through the same admission gate as every other owner-stamping operation, it
/// refuses to act on an empty keep-set, and it cannot ask for a `.full` collection.
@Suite("Hydrangea manual reclamation port")
struct HydrangeaManualReclamationPortTests {
    /// A box with `runtime` installed and production accepted — the state the port needs before it
    /// will do anything.
    private func makeAdmittedBox(
        _ runtime: NodeTestDurabilityRuntime, provider: HydrangeaOwnerDeviceIDProvider
    ) async throws -> HydrangeaDurabilityRuntimeBox {
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: HydrangeaDurabilityRuntimeFactory { _, _, _ in runtime },
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-reclaim-\(UUID().uuidString)"),
            escrow: HydrangeaDurabilityEscrowSeam(
                prepareProjectKeyServiceMigration: nil, escrow: nil, recover: nil),
            ownerDeviceID: provider)
        await box.startProducing()
        return box
    }

    @Test("Evicts only the project stores no live or archived project claims")
    func evictsOrphanStoresAndKeepsClaimedOnes() async throws {
        let live = UUID(), archived = UUID(), deleted = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        await MainActor.run { runtime.storeProjects = [live, archived, deleted] }
        let port = HydrangeaNodeDurabilityPort(
            runtimeBox: try await makeAdmittedBox(runtime, provider: provider))

        // The keep-set the app passes is active *plus* archived projects: archiving a project
        // doesn't discard its history, so an archived project's store must survive.
        let evicted = await port.evictOrphanProjectStores(keeping: [live, archived])

        #expect(evicted == [deleted])
        #expect(await runtime.recordedStoreEvictions() == [deleted])
        #expect(await runtime.knownStoreProjects() == [live, archived])
    }

    /// An empty keep-set means the app failed to read its own project list — which on disk looks
    /// exactly like "this Mac has no projects", and would take every store with it. Refuse.
    @Test("An empty keep-set evicts nothing rather than everything")
    func emptyKeepSetIsRefused() async throws {
        let orphan = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        await MainActor.run { runtime.storeProjects = [orphan] }
        let port = HydrangeaNodeDurabilityPort(
            runtimeBox: try await makeAdmittedBox(runtime, provider: provider))

        #expect(await port.evictOrphanProjectStores(keeping: []).isEmpty)
        #expect(await runtime.knownStoreProjects() == [orphan])
    }

    /// Both operations ride `withProducingRuntime`, so a box that isn't accepting production —
    /// the node stopping, an unresolved owner identity — turns the whole pass into a no-op instead
    /// of stamping ownership no one authorized.
    @Test("Neither operation runs while production is closed")
    func admissionGateBlocksBothOperations() async throws {
        let orphan = UUID(), kept = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        await MainActor.run { runtime.storeProjects = [orphan, kept] }
        let box = try await makeAdmittedBox(runtime, provider: provider)
        await box.beginStoppingProduction()
        let port = HydrangeaNodeDurabilityPort(runtimeBox: box)

        #expect(await port.evictOrphanProjectStores(keeping: [kept]).isEmpty)
        #expect(await port.collectGarbageNow(projectUUID: kept, now: .distantPast) == nil)
        #expect(await runtime.knownStoreProjects() == [orphan, kept])
        #expect(await runtime.garbageCollectionCalls().isEmpty)
    }

    /// The UI can reach this seam, so it must not be able to reach `.full` K-pruning through it —
    /// that mode is gated on a fleet attestation only the producer can supply, and the port takes
    /// no mode parameter at all.
    @Test("Manual collection runs the shipping mode, never full")
    func manualCollectionUsesShippingModeOnly() async throws {
        let projectUUID = UUID()
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let port = HydrangeaNodeDurabilityPort(
            runtimeBox: try await makeAdmittedBox(runtime, provider: provider))

        let report = try #require(
            await port.collectGarbageNow(projectUUID: projectUUID, now: stamp))

        #expect(report.projectUUID == projectUUID)
        #expect(report.mode == HydrangeaGarbageCollectionActivation.shippingMode)
        #expect(report.mode != .full)
        let calls = await runtime.garbageCollectionCalls()
        #expect(calls.map(\.mode) == [HydrangeaGarbageCollectionActivation.shippingMode])
        #expect(calls.map(\.now) == [stamp])
    }
}
