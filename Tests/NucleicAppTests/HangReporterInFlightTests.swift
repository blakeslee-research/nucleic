import Foundation
import Testing
@testable import NucleicApp

/// A hang detected while a sampler is still running is the same stall: it must not start a second
/// `sample` or spend a second slot of the hourly budget (two reports two seconds apart, Canary 1042).
@Suite("Hang reporter in-flight guard")
struct HangReporterInFlightTests {
    /// A stand-in sampler: counts launches and ends only when told to.
    private final class StubSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var _launches = 0
        private var finishers: [@Sendable (Int32) -> Void] = []

        var launches: Int { lock.withLock { _launches } }

        func launch(file: URL, finished: @escaping @Sendable (Int32) -> Void) throws {
            lock.withLock {
                _launches += 1
                finishers.append(finished)
            }
        }

        /// Ends the oldest running sampler as a failed one (no report file to annotate).
        func finishOne() {
            let finish: (@Sendable (Int32) -> Void)? = lock.withLock {
                finishers.isEmpty ? nil : finishers.removeFirst()
            }
            finish?(1)
        }
    }

    @Test("Detections while a sampler runs launch one report and spend one budget slot")
    func detectionsWhileRunningShareOneReport() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hang-inflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = StubSampler()
        let reporter = MainThreadHangReporter(
            launchSampler: { file, finished in try stub.launch(file: file, finished: finished) },
            reportsDirectory: dir)

        // Six detections while the first sampler runs: one launch.
        for _ in 0..<6 { reporter.queue.sync { reporter.captureHang(silentFor: 1.2) } }
        #expect(stub.launches == 1)

        // It ends; the next detection starts a new report.
        stub.finishOne()
        reporter.queue.sync {}
        reporter.queue.sync { reporter.captureHang(silentFor: 1.2) }
        #expect(stub.launches == 2)

        // The budget allows three an hour: the six detections above cost one slot, so exactly one
        // more fits, and the one after it is refused.
        stub.finishOne()
        reporter.queue.sync {}
        reporter.queue.sync { reporter.captureHang(silentFor: 1.2) }
        #expect(stub.launches == 3)
        stub.finishOne()
        reporter.queue.sync {}
        reporter.queue.sync { reporter.captureHang(silentFor: 1.2) }
        #expect(stub.launches == 3)
    }
}
