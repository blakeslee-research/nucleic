import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaHostSensing

@Suite struct HostDiskProbeTests {
    private static let gib: Int64 = 1024 * 1024 * 1024

    @Test func lessThanTwoGiBFreeIsCritical() {
        #expect(HostDiskProbe.isCriticallyLow(freeBytes: 1 * Self.gib, totalBytes: 100 * Self.gib))
        #expect(!HostDiskProbe.isCriticallyLow(freeBytes: 3 * Self.gib, totalBytes: 100 * Self.gib))
    }

    @Test func onABigVolumeOnePercentIsTheThreshold() {
        // 1 % of 1 TiB is about 10.2 GiB, above the 2 GiB floor.
        let total = 1024 * Self.gib
        #expect(HostDiskProbe.isCriticallyLow(freeBytes: 10 * Self.gib, totalBytes: total))
        #expect(!HostDiskProbe.isCriticallyLow(freeBytes: 11 * Self.gib, totalBytes: total))
    }

    @Test func unknownCapacityIsNeverCritical() {
        #expect(!HostDiskProbe.isCriticallyLow(freeBytes: nil, totalBytes: nil))
        #expect(HostDiskProbe.isCriticallyLow(freeBytes: Self.gib, totalBytes: nil))
    }

    @Test func aMissingDataRootProbesItsNearestExistingParent() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-\(UUID().uuidString)/deeper")
        let (free, total) = HostDiskProbe.capacity(at: missing)
        #expect(free != nil)
        #expect(total != nil)
    }
}

@Suite struct WindowsHostConditionSourceTests {
    private static let stamp = Date(timeIntervalSinceReferenceDate: 777)

    private func source(dataRoot: URL? = nil) -> WindowsHostConditionSource {
        WindowsHostConditionSource(
            dataRoot: dataRoot,
            clock: HydrangeaHostSensingClock(now: { Self.stamp }, sleep: { _ in }))
    }

    @Test func aBrokerPushReachesSubscribersStampedWithTheClock() async throws {
        let source = source()
        var iterator = source.conditions().makeAsyncIterator()
        #expect(await iterator.next() == .unknown)

        let pushed = HydrangeaHostCondition(
            power: .battery, batteryPercent: 22, minutesRemaining: 40, lid: .closed,
            pendingTransition: HydrangeaHostTransition(
                kind: .sleep, deadline: Date(timeIntervalSinceReferenceDate: 9_000)),
            observedAt: Date(timeIntervalSinceReferenceDate: 1))
        let body = try ProtocolJSON.encode(pushed)
        #expect(try source.ingest(body))

        let next = await iterator.next()
        #expect(next == pushed)
        #expect(next?.observedAt == Self.stamp)
        #expect(await source.currentCondition() == pushed)
    }

    @Test func aRepeatedPushIsNotAChange() throws {
        let source = source()
        let body = try ProtocolJSON.encode(HydrangeaHostCondition(power: .ac))
        #expect(try source.ingest(body))
        #expect(try !source.ingest(body))
    }

    @Test func aPartialEventFromAnOlderBrokerDecodesToDefaults() async throws {
        let source = source()
        #expect(try source.ingest(Data(#"{"power":"battery","batteryPercent":9}"#.utf8)))
        let condition = HydrangeaHostCondition(power: .battery, batteryPercent: 9)
        #expect(await source.currentCondition() == condition)
    }

    @Test func anUndecodableBodyThrowsAndChangesNothing() async throws {
        let source = source()
        #expect(throws: WindowsHostConditionSource.IngestError.undecodable) {
            try source.ingest(Data("not json".utf8))
        }
        #expect(await source.currentCondition() == .unknown)
    }

    @Test func theEventNameIsTheBrokers() {
        #expect(hydrangeaWindowsHostConditionEventName == "host.condition")
    }
}

