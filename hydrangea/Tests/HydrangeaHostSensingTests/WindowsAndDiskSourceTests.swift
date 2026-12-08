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
}

