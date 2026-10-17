import Foundation
import HydrangeaHostSensing
import HydrangeaProtocol

/// This Mac's own condition as the Hydrangea node last reported it (`.hostConditionChanged`), for
/// the synchronous reads the UI makes in a view body: "is this a laptop", "is it on AC".
///
/// The node owns the reading (docs/AGENT_EVACUATION.md R2, R3); this is only the app's mirror of it.
/// Before the node's first report (a view drawn before the mesh service starts, or a build with no
/// node) a read falls back to one synchronous probe of the same sensing code, so the answer is the
/// same either way.
public final class HydrangeaLocalHostCondition: @unchecked Sendable {
    public static let shared = HydrangeaLocalHostCondition()

    private let lock = NSLock()
    private var reported: HydrangeaHostCondition?
    private var probed: (condition: HydrangeaHostCondition, at: Date)?
    /// How long a one-shot probe answers before it is taken again, while no node is reporting.
    private static let probeLifetime: TimeInterval = 5

    init() {}

    /// Called with each `.hostConditionChanged` the node emits.
    public func update(_ condition: HydrangeaHostCondition) {
        lock.withLock { reported = condition }
    }

    /// Forgets what the node reported (a node being torn down, a test).
    public func reset() {
        lock.withLock {
            reported = nil
            probed = nil
        }
    }

    /// The node's latest report, else a one-shot probe, retaken every few seconds until the node
    /// reports.
    public var current: HydrangeaHostCondition {
        let now = Date()
        let cached: HydrangeaHostCondition? = lock.withLock {
            if let reported { return reported }
            if let probed, now.timeIntervalSince(probed.at) < Self.probeLifetime {
                return probed.condition
            }
            return nil
        }
        if let cached { return cached }
        let probe = Self.probe()
        return lock.withLock {
            if let reported { return reported }
            probed = (probe, now)
            return probe
        }
    }

    /// An internal battery is present: a laptop.
    public var hasBattery: Bool { current.batteryPercent != nil }

    /// Running on wall power. A desktop, which has no battery to run on, always is; a host whose
    /// source cannot tell reads as on power, as the Energy Aware mode did before this existed.
    public var onACPower: Bool {
        let condition = current
        guard condition.batteryPercent != nil else { return true }
        return condition.power != .battery && condition.power != .ups
    }

    /// One synchronous reading from the platform sensing code, taken without a running node.
    static func probe() -> HydrangeaHostCondition {
        #if canImport(IOKit)
        return DarwinHostConditionSource.currentReading(
            dataRoot: FileManager.default.temporaryDirectory)
        #else
        return .unknown
        #endif
    }

    /// Whether this is a desktop that never leaves (a Mac mini, Studio or Pro): no battery and no
    /// lid. The app sets `Configuration.alwaysOnHint` from it, so presence says `alwaysOn`
    /// (AGENT_EVACUATION R8).
    static func isDesktop(_ condition: HydrangeaHostCondition) -> Bool {
        condition.lid == .none && condition.batteryPercent == nil && condition.power != .battery
    }
}
