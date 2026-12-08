import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
@testable import HydrangeaNode

@Suite("Hydrangea durability policy")
struct HydrangeaDurabilityPolicyTests {
    private func settings(
        mode: HydrangeaStorageMode = .optimize,
        diskCapGiB: Int = 2,
        snapshotSeconds: Int = 20,
        revision: UInt64 = 1
    ) throws -> HydrangeaSettingsSnapshot {
        try HydrangeaSettingsSnapshot(
            storageMode: mode,
            diskCapGiB: diskCapGiB,
            snapshotSeconds: snapshotSeconds,
            relayAllowed: true,
            paranoidMode: false,
            revision: revision)
    }

    @MainActor
    @Test("Unknown usage fails closed in optimize mode")
    func unknownUsageFailsClosed() async throws {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-unknown-usage-\(UUID().uuidString)"),
            ownerDeviceID: { "self" },
            usageProvider: { nil },
            volumeFreeProvider: { 100 * 1_073_741_824 })

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(mode: .optimize, diskCapGiB: 2, revision: 9)))

        let advertisement = try #require(await service.currentStorageAdvertisement())
        expectEqual(advertisement.advertisedRemainingBytes, 0)
        #expect(!advertisement.acceptsNewPlacements)
    }

    /// The node's single project mutation fence reaches the service the durability box installs.
    ///
    /// It cannot be observed through `HydrangeaDurabilityRuntime`, which deliberately does not
    /// model project arbitration, so the box asks the runtime for its concrete service and assigns
    /// the factory's fence before anything can produce with it. Without that wire a dispatch
    /// capture has no waiting reader lease to take and refuses with `.ineligible(.fenceUnavailable)`
    /// — materialization would be dead on a real node while every unit test still passed.
    @Test("A node-constructed durability runtime's service carries the node's project fence")
    func nodeInstalledServiceCarriesTheProjectMutationFence() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        // The live factory: exactly what ships, and the only conformer that answers
        // `hydrangeaService` with anything.
        let runtime = NodeTestRuntime(ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()

        let box = await node.durabilityRuntimeBox
        let service = try #require(
            await box.withRuntime { installed in await installed.hydrangeaService } ?? nil)
        let installedFence = await MainActor.run { service.projectMutationFence }
        #expect(await installedFence === node.projectMutationFence)
        await node.stop()
    }
}

