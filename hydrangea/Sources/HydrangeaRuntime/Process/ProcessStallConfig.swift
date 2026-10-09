import Foundation

/// Thresholds for the host's process stall detector. Two independent conditions must both hold
/// before the user is bothered: the process has produced no output for at least `idleThreshold`,
/// **and** (when the pid is host-samplable) it has been *resource-quiet* — burning less than
/// `cpuFractionThreshold` of one core **and** moving less than `ioByteThreshold` of disk I/O per
/// sample — continuously for at least `lowCPUSustainNanos`. The idle threshold is the "no output"
/// timer; the resource-sustain window is a confirmation guard so a command that goes quiet on
/// stdout but is still busy — whether CPU-bound (a compile) or I/O-bound (a registry push
/// streaming blobs at near-zero CPU) — never trips it. Defaults aim at 300s of genuine silence
/// with ≥60s of near-zero CPU *and* I/O.
public struct ProcessStallConfig: Sendable {
    public var sampleIntervalNanos: UInt64
    public var idleThresholdNanos: UInt64
    /// Fraction of a single core (0…1). 0.02 ≈ 2% — high enough to ignore a mostly-idle process
    /// that still ticks (a poll loop), low enough that a genuinely working command clears it.
    public var cpuFractionThreshold: Double
    /// Disk-I/O bytes (read + written) per sample interval below which the process tree counts as
    /// I/O-quiet. A command moving real data at near-zero CPU — an image push reading blobs from a
    /// content store, a slow copy — clears this and is spared, which CPU alone cannot do. When the
    /// pid isn't I/O-samplable (guest/VM handles) this signal is simply absent.
    public var ioByteThreshold: UInt64
    /// The process must stay resource-quiet (under both `cpuFractionThreshold` and `ioByteThreshold`)
    /// continuously for at least this long before an alert fires. A single busy sample — CPU *or*
    /// I/O — resets the window. When the pid isn't host-samplable (guest/VM handles) this is trivially
    /// satisfied and detection falls back to output-idle alone.
    public var lowCPUSustainNanos: UInt64

    public init(
        sampleIntervalNanos: UInt64 = 5 * 1_000_000_000,
        idleThresholdNanos: UInt64 = 300 * 1_000_000_000,
        cpuFractionThreshold: Double = 0.02,
        ioByteThreshold: UInt64 = 64 * 1024,
        lowCPUSustainNanos: UInt64 = 60 * 1_000_000_000
    ) {
        self.sampleIntervalNanos = sampleIntervalNanos
        self.idleThresholdNanos = idleThresholdNanos
        self.cpuFractionThreshold = cpuFractionThreshold
        self.ioByteThreshold = ioByteThreshold
        self.lowCPUSustainNanos = lowCPUSustainNanos
    }

    public static let `default` = ProcessStallConfig()
}
