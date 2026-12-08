import Foundation
import Testing

@testable import NucleicCore

/// The generic hang detector: it must alert when a process goes silent with idle CPU, stay quiet
/// while the process is active (or busy-but-CPU-hot), and — once it has alerted — report a
/// self-resolution when the process recovers or exits. Driven by a fake handle whose activity clock
/// and CPU sampler are controlled directly, so the tiny timing windows here are deterministic.
@Suite struct ProcessStallMonitorTests {
    /// A `ProcessHandle` whose `lastActivityNanos` and exit are driven by the test.
    final class FakeHandle: ProcessHandle, @unchecked Sendable {
        let stdoutLines: AsyncThrowingStream<Data, Error>
        let stderrLines: AsyncThrowingStream<Data, Error>
        var processID: Int32 { 0 }

        private let lock = NSLock()
        private var activityNanos = DispatchTime.now().uptimeNanoseconds
        private var exited = false
        private var waiters: [CheckedContinuation<Int32, Never>] = []

        init() {
            stdoutLines = AsyncThrowingStream { _ in }
            stderrLines = AsyncThrowingStream { _ in }
        }

        var lastActivityNanos: UInt64 { lock.withLock { activityNanos } }

        /// Pretend the last output was `nanosAgo` in the past (to exceed the idle threshold).
        func setSilent(forNanos nanosAgo: UInt64) {
            let t = DispatchTime.now().uptimeNanoseconds &- nanosAgo
            lock.withLock { activityNanos = t }
        }

        /// Mark output as just-now (active).
        func bump() {
            let t = DispatchTime.now().uptimeNanoseconds
            lock.withLock { activityNanos = t }
        }

        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}

        func wait() async -> Int32 {
            // Cancellation-aware so the monitor's exit-watcher task completes when the monitor is
            // cancelled, even though this fake process never exits on its own.
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
                    let already = lock.withLock { () -> Bool in
                        if exited { return true }
                        waiters.append(c)
                        return false
                    }
                    if already { c.resume(returning: 0) }
                }
            } onCancel: {
                markExited()
            }
        }

        func markExited() {
            let toWake: [CheckedContinuation<Int32, Never>] = lock.withLock {
                exited = true
                let w = waiters
                waiters.removeAll()
                return w
            }
            for c in toWake { c.resume(returning: 0) }
        }
    }

    /// One-shot signal a callback can fire and a test polls for with a timeout.
    final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire() { lock.withLock { fired = true } }
        var didFire: Bool { lock.withLock { fired } }
    }

    /// Poll (rather than park on a continuation) so a never-fired latch simply times out — no leaked
    /// task can wedge the test the way a task-group awaiting an un-resumable child would.
    private func fires(within nanos: UInt64, _ latch: Latch) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds &+ nanos
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if latch.didFire { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return latch.didFire
    }

    /// Positive wait: returns the moment the latch fires, so the 30 s wall-clock bound only matters
    /// on a real regression. A short fixed window flakes when the suite shares a loaded machine
    /// with others, since the monitor's sampling task can be starved past it.
    private func firesEventually(_ latch: Latch) async -> Bool {
        await fires(within: 30_000_000_000, latch)
    }

    /// Fast config for the tests: sample every 20ms, consider ≥10ms of silence idle, require ~40ms
    /// (2 samples) of sustained near-zero CPU before alerting.
    private var fastConfig: ProcessStallConfig {
        ProcessStallConfig(
            sampleIntervalNanos: 20_000_000, idleThresholdNanos: 10_000_000,
            cpuFractionThreshold: 0.02, lowCPUSustainNanos: 40_000_000)
    }

    @Test func alertsWhenSilentAndIdleCPU() async {
        let handle = FakeHandle()
        handle.setSilent(forNanos: 1_000_000_000)  // 1s of silence — well past the 10ms threshold
        let stalled = Latch()
        let monitor = ProcessStallMonitor(
            handle: handle, config: fastConfig, cpuSampler: nil,
            onStall: { _ in stalled.fire() }, onResolve: { _ in })
        monitor.start()
        defer { monitor.cancel() }
        #expect(await firesEventually(stalled))
    }

    @Test func staysQuietWhileBusyButCPUHot() async {
        let handle = FakeHandle()
        handle.setSilent(forNanos: 1_000_000_000)  // silent…
        let stalled = Latch()
        // …but CPU keeps climbing far faster than the 2% threshold, so it's clearly working.
        let cpu = ManagedAtomicNanos()
        let monitor = ProcessStallMonitor(
            handle: handle, config: fastConfig,
            cpuSampler: { cpu.advance(by: 1_000_000_000) },  // ~a full core each sample
            onStall: { _ in stalled.fire() }, onResolve: { _ in })
        monitor.start()
        defer { monitor.cancel() }
        #expect(await fires(within: 300_000_000, stalled) == false)
    }

    /// Minimal monotonic counter for the CPU sampler.
    final class ManagedAtomicNanos: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0
        func advance(by delta: UInt64) -> UInt64 { lock.withLock { value &+= delta; return value } }
    }
}
