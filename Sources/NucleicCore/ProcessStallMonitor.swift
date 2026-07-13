import Foundation

/// Thresholds for ``ProcessStallMonitor``. A sample is "stalled" when the process has produced no
/// output for `idleThreshold` **and** (when CPU is samplable) is burning less than
/// `cpuFractionThreshold` of one core. Alert only after `consecutiveStalledSamples` such samples in
/// a row, so a brief quiet stretch mid-command doesn't trip it. Defaults aim at ~90–105s of genuine
/// silence + near-zero CPU before the user is bothered.
public struct ProcessStallConfig: Sendable {
    public var sampleIntervalNanos: UInt64
    public var idleThresholdNanos: UInt64
    /// Fraction of a single core (0…1). 0.02 ≈ 2% — high enough to ignore a mostly-idle process
    /// that still ticks (a poll loop), low enough that a genuinely working command clears it.
    public var cpuFractionThreshold: Double
    public var consecutiveStalledSamples: Int

    public init(
        sampleIntervalNanos: UInt64 = 5 * 1_000_000_000,
        idleThresholdNanos: UInt64 = 90 * 1_000_000_000,
        cpuFractionThreshold: Double = 0.02,
        consecutiveStalledSamples: Int = 3
    ) {
        self.sampleIntervalNanos = sampleIntervalNanos
        self.idleThresholdNanos = idleThresholdNanos
        self.cpuFractionThreshold = cpuFractionThreshold
        self.consecutiveStalledSamples = consecutiveStalledSamples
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
        var streak = 0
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

            let stalled = idleNanos >= config.idleThresholdNanos && lowCPU
            if stalled {
                streak += 1
                if streak >= config.consecutiveStalledSamples {
                    let fire = lock.withLock { () -> Bool in
                        guard !finished, !alerted else { return false }
                        alerted = true
                        return true
                    }
                    if fire { await onStall(Int(idleNanos / 1_000_000_000)) }
                }
            } else {
                streak = 0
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
