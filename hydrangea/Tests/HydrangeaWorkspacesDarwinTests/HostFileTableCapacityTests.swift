// The host file-table probe in front of every host-initiated vsock dial (vendored containerization
// patch #23). Virtualization traps the whole process when it cannot create a socket pair, so the
// dial is refused with a retryable error while the table is nearly full — and the probe must never
// block dials when it merely fails to read.
#if os(macOS)
import Containerization
import Foundation
import Testing

@Suite("Host file-table capacity probe (VZ vsock trap guard)")
struct HostFileTableCapacityTests {
    private static func sample(
        systemOpen: Int = 50_000, systemMax: Int = 245_760,
        processOpen: Int = 200, processLimit: Int = 10_240
    ) -> HostFileTableCapacity.Sample {
        .init(systemOpen: systemOpen, systemMax: systemMax, processOpen: processOpen, processLimit: processLimit)
    }

    @Test("a thin system margin throws the measured numbers")
    func thinSystemMarginThrows() {
        let thin = Self.sample(systemOpen: 244_963)  // the 2026-10-25 20:25:49 reading: 797 free
        do {
            try HostFileTableCapacity.checkDialCapacity(sampler: { thin })
            Issue.record("expected HostFileTableExhausted")
        } catch let error as HostFileTableExhausted {
            #expect(error.scope == .system)
            #expect(error.systemOpen == 244_963)
            #expect(error.systemMax == 245_760)
            #expect(error.systemMargin == 797)
            #expect(error.isRetryable)
            #expect(error.description.contains("244963"))
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

}
#endif
