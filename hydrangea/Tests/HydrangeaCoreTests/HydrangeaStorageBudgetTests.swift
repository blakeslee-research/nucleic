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

    @Test func advertisedCapacityRoundsDownToWholeBuckets() {
        let snapshot = evaluate(capMiB: 900, freeMiB: 900)
        #expect(snapshot.effectiveRemainingBytes == 900 * Self.mib)
        #expect(snapshot.advertisedRemainingBytes == 768 * Self.mib)
    }

    @Test func hysteresisUsesLowWaterWhileAlreadyAccepting() {
        #expect(!evaluate(freeMiB: 255, previouslyAccepting: true).acceptsNewPlacements)
        #expect(evaluate(freeMiB: 256, previouslyAccepting: true).acceptsNewPlacements)
    }

    @Test func hysteresisUsesHighWaterWhenClosedOrUninitialized() {
        #expect(!evaluate(freeMiB: 511, previouslyAccepting: false).acceptsNewPlacements)
        #expect(evaluate(freeMiB: 512, previouslyAccepting: false).acceptsNewPlacements)
        #expect(!evaluate(freeMiB: 511, previouslyAccepting: nil).acceptsNewPlacements)
        #expect(evaluate(freeMiB: 512, previouslyAccepting: nil).acceptsNewPlacements)
    }

    @Test func capRemainingClampsAtZero() {
        let atCap = evaluate(capMiB: 512, countedMiB: 512, freeMiB: 2_048)
        #expect(atCap.effectiveRemainingBytes == 0)
        #expect(!atCap.overCap)

        let beyondCap = evaluate(capMiB: 512, countedMiB: 513, freeMiB: 2_048)
        #expect(beyondCap.effectiveRemainingBytes == 0)
        #expect(beyondCap.overCap)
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

    @Test func allCopiesIgnoresCapAndUsesDiskFreeSpace() {
        let snapshot = evaluate(
            role: .all,
            capMiB: nil,
            countedMiB: 9_999,
            freeMiB: 700,
            previouslyAccepting: false)
        expectEqual(snapshot.capBytes, nil)
        #expect(snapshot.effectiveRemainingBytes == 700 * Self.mib)
        #expect(snapshot.advertisedRemainingBytes == 512 * Self.mib)
        #expect(snapshot.acceptsNewPlacements)
        #expect(!snapshot.overCap)
    }

    @Test func overCapIsReportedIndependentlyOfTotalBytes() {
        let snapshot = evaluate(capMiB: 400, usedMiB: 10_000, countedMiB: 401)
        #expect(snapshot.bytesUsedTotal == 10_000 * Self.mib)
        #expect(snapshot.bytesCountedAgainstCap == 401 * Self.mib)
        #expect(snapshot.overCap)
    }
}
