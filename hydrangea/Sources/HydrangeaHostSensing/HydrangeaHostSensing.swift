import Foundation
import HydrangeaProtocol

// The platform sources behind `HydrangeaHostConditionSource` (docs/AGENT_EVACUATION.md R2, R3;
// hydrangea/docs/HYDRANGEA_EVACUATION_B1_PLAN.md §1.3). The host builds one with
// `HydrangeaHostSensing.makeDefaultSource` and hands it to the node as `Delegates.hostConditions`;
// the node never reads the OS itself.
//
// One file per platform, each reading raw state only. A source filters nothing: it drops a reading
// equal to the one before it (the pushed source's equality) and leaves hysteresis to the pure
// functions in `HydrangeaHostConditionAssessment`, so every platform decides the same way.
//
//   Darwin/   IOKit power sources, clamshell and system power; ProcessInfo thermal and Low Power
//             Mode; NWPathMonitor network cost.
//   Linux/    sysfs power supplies and thermal zones, procfs ACPI lid; polled.
//   Windows/  conditions the broker pushes (`host.condition`).

/// The time the sources read and sleep on: the node's clock in production, a manual one in a test.
public struct HydrangeaHostSensingClock: Sendable {
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(
        now: @escaping @Sendable () -> Date,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    public static let continuous = HydrangeaHostSensingClock(
        now: Date.init,
        sleep: { try await Task.sleep(for: $0) })
}

public enum HydrangeaHostSensing {
    /// How often a polled source (Linux sysfs, the Windows fallback) re-reads.
    public static let pollInterval: Duration = .seconds(30)

    /// The source for the platform this build runs on. `dataRoot` is the node's data volume, whose
    /// free space feeds `diskCriticallyLow`.
    ///
    /// On a platform with no sensing code (iOS, which never evacuates, R18) this is the static
    /// `.unknown` source.
    public static func makeDefaultSource(
        dataRoot: URL, clock: HydrangeaHostSensingClock = .continuous
    ) -> any HydrangeaHostConditionSource {
        #if canImport(IOKit)
        return DarwinHostConditionSource(dataRoot: dataRoot, clock: clock)
        #elseif os(Linux)
        return LinuxHostConditionSource(dataRoot: dataRoot, clock: clock)
        #elseif os(Windows)
        return WindowsHostConditionSource(dataRoot: dataRoot, clock: clock)
        #else
        return HydrangeaStaticHostConditionSource(.unknown)
        #endif
    }
}

/// A source that re-reads on a timer. The first reading happens at construction, so the first
/// value a subscriber sees is a real one rather than `.unknown`.
///
/// The timer starts with the first subscription and runs until `stop()` or deinit. A source nobody
/// subscribes to never wakes.
public final class HydrangeaPolledHostConditionSource: HydrangeaHostConditionSource,
    @unchecked Sendable
{
    private let interval: Duration
    private let clock: HydrangeaHostSensingClock
    private let read: @Sendable (Date) -> HydrangeaHostCondition
    private let pushed: HydrangeaPushedHostConditionSource
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public init(
        interval: Duration, clock: HydrangeaHostSensingClock,
        read: @escaping @Sendable (Date) -> HydrangeaHostCondition
    ) {
        self.interval = interval
        self.clock = clock
        self.read = read
        pushed = HydrangeaPushedHostConditionSource(read(clock.now()))
    }

    deinit { task?.cancel() }

    /// Reads now, publishes a change to subscribers, and returns the reading. What a test calls to
    /// force a read.
    @discardableResult
    public func refresh() -> HydrangeaHostCondition {
        let condition = read(clock.now())
        pushed.update(condition)
        return condition
    }

    public func currentCondition() async -> HydrangeaHostCondition {
        refresh()
    }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> {
        startPolling()
        return pushed.conditions()
    }

    public func stop() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
        pushed.finish()
    }

    private func startPolling() {
        lock.withLock {
            guard task == nil else { return }
            let interval = interval
            let clock = clock
            task = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await clock.sleep(interval) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    refresh()
                }
            }
        }
    }
}

/// A source that can read the host right now, without waiting for a change or awaiting anything:
/// what a host calls before the node's first reading (the app's desktop-versus-laptop decision,
/// a composer glyph). The Darwin and Linux sources are; the Windows adapter, which only hears the
/// broker, is not.
public protocol HydrangeaRereadableHostConditionSource: HydrangeaHostConditionSource {
    /// Reads now, publishes a change to subscribers and returns the reading.
    @discardableResult func refresh() -> HydrangeaHostCondition
}
