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

    private func install(
        _ runtime: NodeTestDurabilityRuntime,
        in box: HydrangeaDurabilityRuntimeBox,
        provider: HydrangeaOwnerDeviceIDProvider
    ) async throws {
        try await box.installIfNeeded(
            factory: HydrangeaDurabilityRuntimeFactory { _, _, _ in runtime },
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-policy-\(UUID().uuidString)"),
            escrow: .none,
            ownerDeviceID: provider)
    }

    @Test("Settings project to bytes, role, and optional cap")
    func policyProjectsSettings() throws {
        let optimize = HydrangeaDurabilityPolicy(try settings(diskCapGiB: 3, revision: 7))
        #expect(optimize.storageMode == .optimize)
        #expect(optimize.diskCapBytes == 3 * 1_073_741_824)
        #expect(optimize.snapshotSeconds == 20)
        #expect(optimize.revision == 7)
        #expect(optimize.role == .optimize)
        #expect(optimize.capBytes == 3 * 1_073_741_824)

        let all = HydrangeaDurabilityPolicy(try settings(mode: .all, diskCapGiB: 64))
        #expect(all.role == .all)
        #expect(all.diskCapBytes == 64 * 1_073_741_824)
        #expect(all.capBytes == nil)
    }

    @Test("Runtime box ignores policy revisions older than its cache")
    func boxPolicyRevisionIsMonotonic() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let box = HydrangeaDurabilityRuntimeBox()
        try await install(runtime, in: box, provider: provider)
        let revisionTwo = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 30, revision: 2))
        let revisionOne = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 10, revision: 1))
        let revisionThree = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 45, revision: 3))

        await box.updatePolicy(revisionTwo)
        await box.updatePolicy(revisionOne)
        await box.updatePolicy(revisionThree)

        #expect(await runtime.recordedPolicyUpdates() == [revisionTwo, revisionThree])
    }

    @Test("Policy and roster cached before install are applied before exposure")
    func cachedConfigurationIsAppliedOnInstall() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let box = HydrangeaDurabilityRuntimeBox()
        let policy = HydrangeaDurabilityPolicy(try settings(revision: 4))
        let roster = HydrangeaPlacementRosterSnapshot(members: [
            HydrangeaPlacementPeerAdvertisement(
                deviceID: "peer-a", canMirrorHydrangea: true, allCopies: false, alwaysOn: false,
                acceptsNewPlacements: true, advertisedRemainingBytes: 1_073_741_824)
        ])

        await box.updatePolicy(policy)
        await box.replacePlacementRoster(roster)
        #expect(await box.withRuntime { _ in true } == nil)

        try await install(runtime, in: box, provider: provider)

        #expect(await runtime.recordedPolicyUpdates() == [policy])
        #expect(await runtime.recordedPlacementRosters() == [roster])
        #expect(await box.withRuntime { _ in true } == true)
    }

    @Test("A policy update lands while production is stopping and draining")
    func liveUpdateBypassesProducingAdmission() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let tickGate = NodeTestSuspensionGate()
        let runtime = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, tickGate: tickGate)
        }
        let box = HydrangeaDurabilityRuntimeBox()
        try await install(runtime, in: box, provider: provider)
        await box.startProducing()
        let tick = Task {
            await box.withProducingRuntime { runtime in
                await runtime.tick(sessions: [], projects: [], now: .distantPast)
            }
        }
        await runtime.tickEntered.waitUntilCount()
        await box.beginStoppingProduction()
        let policy = HydrangeaDurabilityPolicy(try settings(revision: 5))

        await box.updatePolicy(policy)

        #expect(await runtime.recordedPolicyUpdates() == [policy])
        await tickGate.release()
        _ = await tick.value
        await box.drainProducingOperations()
    }

    @MainActor
    @Test("Typed policy updates retain settings-driven cadence reconfiguration")
    func typedPolicyUpdatesCadence() async throws {
        let service = HydrangeaService(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-policy-service-\(UUID().uuidString)"),
            ownerDeviceID: { "self" })

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(snapshotSeconds: 45, revision: 6)))

        #expect(service.snapshotInterval == 45)
    }

    @MainActor
    @Test("Advertisement is absent before policy and populated afterward")
    func advertisementRequiresPolicy() async throws {
        let service = HydrangeaService(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-advertisement-\(UUID().uuidString)"),
            ownerDeviceID: { "self" },
            selfAlwaysOn: true,
            usageProvider: { (total: 512, counted: 256) },
            volumeFreeProvider: { 3 * 1_073_741_824 })
        #expect(await service.currentStorageAdvertisement() == nil)

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(diskCapGiB: 2, revision: 8)))

        let advertisement = try #require(await service.currentStorageAdvertisement())
        #expect(advertisement.role == .optimize)
        #expect(advertisement.advertisedRemainingBytes == 1_879_048_192)
        #expect(advertisement.acceptsNewPlacements)
        #expect(advertisement.alwaysOn)
    }

    @MainActor
    @Test("Unknown usage fails closed in optimize mode")
    func unknownUsageFailsClosed() async throws {
        let service = HydrangeaService(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-unknown-usage-\(UUID().uuidString)"),
            ownerDeviceID: { "self" },
            usageProvider: { nil },
            volumeFreeProvider: { 100 * 1_073_741_824 })

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(mode: .optimize, diskCapGiB: 2, revision: 9)))

        let advertisement = try #require(await service.currentStorageAdvertisement())
        #expect(advertisement.advertisedRemainingBytes == 0)
        #expect(!advertisement.acceptsNewPlacements)
    }

    /// §Capacity, production shape: no `usageProvider` at all. The service measures the store it
    /// already owns, and applies the counted-against-cap allow-list to what it measures.
    ///
    /// Provider-only accounting is what made this necessary. The live factory passed no provider,
    /// so usage read as nil on every Optimized Mac — and `evaluate` folds a nil into an effective
    /// remainder of zero, which advertises no budget, declines every placement, and can never see
    /// cap pressure. The two advertisements below differ by exactly one 256 MiB bucket, which is
    /// only possible if the mirrored bytes were both *measured* and *counted*.
    @MainActor
    @Test("A service with no usage provider measures its own store")
    func serviceWithoutUsageProviderMeasuresItsOwnStore() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-measured-usage-\(UUID().uuidString)")
        let service = HydrangeaService(
            root: root,
            ownerDeviceID: { "self" },
            volumeFreeProvider: { 100 * 1_073_741_824 })
        let mirrored = UUID(uuidString: "D1B5F3A0-0000-4000-8000-000000000001")!
        let blob = Data(repeating: 7, count: 4_096)
        try await service.store.putShard(
            ciphertext: blob, expectedID: HydrangeaCrypto.blobID(blob), projectUUID: mirrored)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: mirrored, holdingReason: .replica, updatedAt: Date()))

        let cap: UInt64 = 2 * 1_073_741_824
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 20, revision: 1))

        let mirroring = try #require(await service.currentStorageAdvertisement())
        #expect(mirroring.acceptsNewPlacements)
        // 2 GiB minus the mirrored bytes, floored to the bucket: seven buckets, not eight.
        #expect(mirroring.advertisedRemainingBytes == 7 * HydrangeaStorageBudget.bucketBytes)

        // The same bytes, now held as owner: measured all the same, but outside the cap's
        // allow-list, so the eighth bucket comes back.
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: mirrored, holdingReason: .owner, updatedAt: Date()))
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 20, revision: 2))

        let owning = try #require(await service.currentStorageAdvertisement())
        #expect(owning.acceptsNewPlacements)
        #expect(owning.advertisedRemainingBytes == 8 * HydrangeaStorageBudget.bucketBytes)
    }

    /// §7.3.1 reporting. A prepared eviction crash recovery could neither restore nor finalize
    /// still has its serving gate on, so the install-time outcome is kept rather than discarded —
    /// the box holds it for the diagnostics snapshot the producer publishes.
    @Test("Install-time eviction recovery counts are kept for diagnostics")
    func installKeepsEvictionRecoveryCounts() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        await MainActor.run { runtime.evictionRecoveryCountsValue = (recovered: 2, unresolved: 1) }
        let box = HydrangeaDurabilityRuntimeBox()

        try await install(runtime, in: box, provider: provider)

        let counts = await box.evictionRecoveryCounts()
        #expect(counts.recovered == 2)
        #expect(counts.unresolved == 1)
    }
}
