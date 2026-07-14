import Foundation

/// Thresholds for ``ProcessStallMonitor``. Two independent conditions must both hold before the user
/// is bothered: the process has produced no output for at least `idleThreshold`, **and** (when CPU is
/// samplable) it has been burning less than `cpuFractionThreshold` of one core continuously for at
/// least `lowCPUSustainNanos`. The idle threshold is the "no output" timer; the CPU-sustain window is
/// a confirmation guard so a command that goes quiet on stdout but is still busy (or that briefly
/// dips) never trips it. Defaults aim at 300s of genuine silence with ≥60s of near-zero CPU.
public struct ProcessStallConfig: Sendable {
    public var sampleIntervalNanos: UInt64
    public var idleThresholdNanos: UInt64
    /// Fraction of a single core (0…1). 0.02 ≈ 2% — high enough to ignore a mostly-idle process
    /// that still ticks (a poll loop), low enough that a genuinely working command clears it.
    public var cpuFractionThreshold: Double
    /// The process must stay under `cpuFractionThreshold` continuously for at least this long before
    /// an alert fires. A single sample over the threshold resets the window. When the pid isn't
    /// CPU-samplable (guest/VM handles) this is trivially satisfied and detection falls back to
    /// output-idle alone.
    public var lowCPUSustainNanos: UInt64

    public init(
        sampleIntervalNanos: UInt64 = 5 * 1_000_000_000,
        idleThresholdNanos: UInt64 = 300 * 1_000_000_000,
        cpuFractionThreshold: Double = 0.02,
        lowCPUSustainNanos: UInt64 = 60 * 1_000_000_000
    ) {
        self.sampleIntervalNanos = sampleIntervalNanos
        self.idleThresholdNanos = idleThresholdNanos
        self.cpuFractionThreshold = cpuFractionThreshold
        self.lowCPUSustainNanos = lowCPUSustainNanos
    }

    public static let `default` = ProcessStallConfig()
}

/// Why a raised stall alert cleared on its own (as opposed to the user killing/dismissing it).
public enum StallResolution: String, Sendable {
    /// Output (or CPU) picked back up — it wasn't actually wedged.
    case resumed
    /// The process exited before the user acted.
    case exited
}

/// Watches one already-launched process for a hang and reports it, without ever touching it: the
/// caller decides what to do (surface an alert, offer a kill). It samples on a fixed interval until
/// the process exits, combining two signals — time since last output (``ProcessHandle/lastActivityNanos``)
/// and, when the pid is host-samplable, CPU burned since the last sample. `onStall` fires at most
/// once per stalled stretch; if the process recovers it fires `onResolve(.resumed)` and re-arms, and
/// on exit it fires `onResolve(.exited)` — but only if it had alerted, so a healthy command that
/// simply finishes reports nothing.
///
/// `@unchecked Sendable`: all mutable state is guarded by `lock`; the two driver tasks (sampling loop
/// + exit watcher) coordinate their one-shot conclusion through it.
public final class ProcessStallMonitor: @unchecked Sendable {
    private let handle: any ProcessHandle
    private let config: ProcessStallConfig
    /// Cumulative CPU-nanos sampler for the process tree, or `nil` when the pid isn't host-samplable
    /// (guest/VM handles) — then detection uses output-idle alone.
    private let cpuSampler: (@Sendable () -> UInt64)?
    private let onStall: @Sendable (Int) async -> Void
    private let onResolve: @Sendable (StallResolution) async -> Void

    private let lock = NSLock()
    private var loopTask: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?
    private var finished = false
    private var alerted = false

    public init(
        handle: any ProcessHandle,
        config: ProcessStallConfig = .default,
        cpuSampler: (@Sendable () -> UInt64)? = nil,
        onStall: @escaping @Sendable (_ idleSeconds: Int) async -> Void,
        onResolve: @escaping @Sendable (StallResolution) async -> Void
    ) {
        self.handle = handle
        self.config = config
        self.cpuSampler = cpuSampler
        self.onStall = onStall
        self.onResolve = onResolve
    }

    /// Begin sampling. Idempotent-safe to call once. The monitor stops itself when the process exits.
    public func start() {
        loopTask = Task { [weak self] in await self?.runLoop() }
        exitTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.handle.wait()
            await self.conclude(.exited)
        }
    }

    /// Stop watching now (the caller resolved the alert its own way — killed or dismissed it). Any
    /// pending self-resolution is suppressed.
    public func cancel() {
        lock.lock()
        finished = true
        let loop = loopTask
        let exit = exitTask
        lock.unlock()
        loop?.cancel()
        exit?.cancel()
    }

    private func runLoop() async {
        // How many consecutive under-threshold CPU samples make up the sustain window. At least one,
        // so a sub-interval sustain setting still requires a real sample.
        let lowCPUSamplesNeeded = max(
            1, Int(config.lowCPUSustainNanos / max(1, config.sampleIntervalNanos)))
        var lowCPUStreak = 0
        var lastCPU: UInt64? = cpuSampler?()
        while true {
            try? await Task.sleep(nanoseconds: config.sampleIntervalNanos)
            if lock.withLock({ finished }) || Task.isCancelled { return }

            let idleNanos = DispatchTime.now().uptimeNanoseconds &- handle.lastActivityNanos
            var lowCPU = true
            if let cpuSampler {
                let now = cpuSampler()
                let delta = now >= (lastCPU ?? now) ? now &- (lastCPU ?? now) : 0
                lastCPU = now
                let fraction = Double(delta) / Double(config.sampleIntervalNanos)
                lowCPU = fraction < config.cpuFractionThreshold
            }
            // A single busy sample resets the CPU-sustain window, so we only alert once CPU has been
            // near-zero continuously long enough. Idle is monotonic in real output, so its own
            // threshold needs no such streak.
            lowCPUStreak = lowCPU ? lowCPUStreak + 1 : 0

            let stalled = idleNanos >= config.idleThresholdNanos
                && lowCPUStreak >= lowCPUSamplesNeeded
            if stalled {
                let fire = lock.withLock { () -> Bool in
                    guard !finished, !alerted else { return false }
                    alerted = true
                    return true
                }
                if fire { await onStall(Int(idleNanos / 1_000_000_000)) }
            } else {
                let recovered = lock.withLock { () -> Bool in
                    guard alerted else { return false }
                    alerted = false
                    return true
                }
                if recovered { await onResolve(.resumed) }
            }
        }
    }

    /// The process exited: stop the loop and, if an alert was live, report it cleared.
    private func conclude(_ resolution: StallResolution) async {
        let wasAlerted = lock.withLock { () -> Bool? in
            if finished { return nil }
            finished = true
            let a = alerted
            alerted = false
            return a
        }
        guard let wasAlerted else { return }
        loopTask?.cancel()
        if wasAlerted { await onResolve(resolution) }
    }
}
