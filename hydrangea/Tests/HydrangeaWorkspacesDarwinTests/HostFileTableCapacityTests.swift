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
    private struct Boom: Error {}

    private static func sample(
        systemOpen: Int = 50_000, systemMax: Int = 245_760,
        processOpen: Int = 200, processLimit: Int = 10_240
    ) -> HostFileTableCapacity.Sample {
        .init(systemOpen: systemOpen, systemMax: systemMax, processOpen: processOpen, processLimit: processLimit)
    }

    @Test("a comfortable system and process margin passes")
    func comfortableMarginPasses() throws {
        try HostFileTableCapacity.checkDialCapacity(sampler: { Self.sample() })
        // Exactly at both floors is still allowed: the refusal is strictly "under" the margin.
        try HostFileTableCapacity.checkDialCapacity(sampler: {
            Self.sample(
                systemOpen: 245_760 - HostFileTableCapacity.minimumSystemMargin,
                processOpen: 10_240 - HostFileTableCapacity.minimumProcessMargin)
        })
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

    @Test("one file under the system floor throws; the floor itself does not")
    func systemBoundary() throws {
        let max = 245_760
        let floor = HostFileTableCapacity.minimumSystemMargin
        try HostFileTableCapacity.checkDialCapacity(sampler: { Self.sample(systemOpen: max - floor) })
        #expect(throws: HostFileTableExhausted.self) {
            try HostFileTableCapacity.checkDialCapacity(sampler: { Self.sample(systemOpen: max - floor + 1) })
        }
    }

    @Test("a thin process margin throws, even with a roomy system table")
    func thinProcessMarginThrows() {
        let thin = Self.sample(processOpen: 9_800, processLimit: 10_240)  // 440 free
        do {
            try HostFileTableCapacity.checkDialCapacity(sampler: { thin })
            Issue.record("expected HostFileTableExhausted")
        } catch let error as HostFileTableExhausted {
            #expect(error.scope == .process)
            #expect(error.processOpen == 9_800)
            #expect(error.processLimit == 10_240)
            #expect(error.processMargin == 440)
            #expect(error.isRetryable)
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test("one descriptor under the process floor throws; the floor itself does not")
    func processBoundary() throws {
        let limit = 10_240
        let floor = HostFileTableCapacity.minimumProcessMargin
        try HostFileTableCapacity.checkDialCapacity(sampler: { Self.sample(processOpen: limit - floor, processLimit: limit) })
        #expect(throws: HostFileTableExhausted.self) {
            try HostFileTableCapacity.checkDialCapacity(
                sampler: { Self.sample(processOpen: limit - floor + 1, processLimit: limit) })
        }
    }

    @Test("when both budgets are thin the system table is reported (it is the one that crashed the app)")
    func systemReportedFirst() {
        let both = Self.sample(systemOpen: 245_000, processOpen: 10_000, processLimit: 10_240)
        #expect {
            try HostFileTableCapacity.evaluate(both)
        } throws: { error in
            (error as? HostFileTableExhausted)?.scope == .system
        }
    }

    @Test("a sampler failure fails open: the dial is allowed and the sampler was consulted")
    func samplerFailureFailsOpen() throws {
        var calls = 0
        try HostFileTableCapacity.checkDialCapacity(sampler: {
            calls += 1
            throw HostFileTableCapacity.SampleFailure("sysctl hiccup", errno: 12)
        })
        #expect(calls == 1)
        // Any error type, not just the probe's own, fails open.
        try HostFileTableCapacity.checkDialCapacity(sampler: { throw Boom() })
    }

    @Test("the live sample is sane on this host and the live check passes on a healthy machine")
    func liveSampleIsSane() throws {
        let live = try HostFileTableCapacity.liveSample()
        #expect(live.systemMax > 0)
        #expect(live.systemOpen > 0 && live.systemOpen <= live.systemMax)
        // The test process holds at least stdin/stdout/stderr, and stays under its own ceiling.
        #expect(live.processOpen >= 3)
        #expect(live.processLimit >= live.processOpen)
    }
}
#endif
