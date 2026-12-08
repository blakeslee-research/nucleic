import Testing

@testable import HydrangeaCore

@Suite("Hydrangea storage budget")
struct HydrangeaStorageBudgetTests {
    private static let mib: UInt64 = 1_048_576

    private func evaluate(
        role: HydrangeaStorageRole = .optimize,
        capMiB: UInt64? = 2_048,
        usedMiB: UInt64 = 0,
        countedMiB: UInt64 = 0,
        freeMiB: UInt64? = 2_048,
        previouslyAccepting: Bool? = nil
    ) -> HydrangeaStorageBudgetSnapshot {
        HydrangeaStorageBudget.evaluate(
            role: role,
            capBytes: capMiB.map { $0 * Self.mib },
            bytesUsedTotal: usedMiB * Self.mib,
            bytesCountedAgainstCap: countedMiB * Self.mib,
            volumeFreeBytes: freeMiB.map { $0 * Self.mib },
            previouslyAccepting: previouslyAccepting)
    }

    @Test func diskFreeSpaceIsTheEffectiveLowerBound() {
        let snapshot = evaluate(capMiB: 2_048, countedMiB: 1_000, freeMiB: 300)
        #expect(snapshot.effectiveRemainingBytes == 300 * Self.mib)
        #expect(snapshot.advertisedRemainingBytes == 256 * Self.mib)
    }

    @Test func unknownDiskSpaceFailsClosedForOptimizedRole() {
        let snapshot = evaluate(freeMiB: nil, previouslyAccepting: true)
        #expect(snapshot.effectiveRemainingBytes == 0)
        #expect(snapshot.advertisedRemainingBytes == 0)
        #expect(!snapshot.acceptsNewPlacements)
    }

}
