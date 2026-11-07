import Foundation
#if canImport(os)
import os
#endif
#if canImport(Darwin)
import Darwin
#endif

/// Milliseconds since this process launched, and the two launch milestones the soak measures.
///
/// Canary 1032 could only bound "install to mesh start" by footprint tags (`durability-install` at
/// +6 s, `node-start` at +29 s) because nothing in subsystem `com.nucleic` said when the mesh
/// started. Each milestone is logged once per process, at notice level and `.public`, with the
/// time since launch:
///
/// - `Hydrangea durability started in <n> ms since launch` (category `durability`)
/// - `mesh started in <n> ms since launch` (category `mesh`)
///
/// "Launch" is the kernel's process start time, not the first line of Swift, so the figure includes
/// dyld and the pre-`main` work the app cannot see for itself.
public final class LaunchClock: @unchecked Sendable {
    public enum Milestone: String, Sendable, CaseIterable {
        case durabilityStarted
        case meshStarted

        public var category: String {
            switch self {
            case .durabilityStarted: "durability"
            case .meshStarted: "mesh"
            }
        }

        public func line(milliseconds: Int) -> String {
            switch self {
            case .durabilityStarted: "Hydrangea durability started in \(milliseconds) ms since launch"
            case .meshStarted: "mesh started in \(milliseconds) ms since launch"
            }
        }
    }

    public static let subsystem = "com.nucleic"

    /// The process-wide clock the app's folds report to.
    public static let shared = LaunchClock()

    /// Writes a `.notice` line to `com.nucleic` / `category` with `.public` privacy. Used for the
    /// durations around launch (`install done in <n> ms`, the `startSyncServer phases` line) so they
    /// land in the same place as the milestones.
    public static func notice(category: String, _ message: String) {
        #if canImport(os)
        Logger(subsystem: subsystem, category: category).notice("\(message, privacy: .public)")
        #endif
    }

    public let launchedAt: Date
    private let emit: @Sendable (_ category: String, _ message: String) -> Void
    private let lock = NSLock()
    private var reported: Set<Milestone> = []

    /// `launchedAt` defaults to the kernel's start time for this process (this instant where the
    /// platform cannot say); `emit` defaults to the unified log.
    public init(
        launchedAt: Date = LaunchClock.processStartDate() ?? Date(),
        emit: @escaping @Sendable (_ category: String, _ message: String) -> Void = {
            LaunchClock.notice(category: $0, $1)
        }
    ) {
        self.launchedAt = launchedAt
        self.emit = emit
    }

    /// Whole milliseconds from launch to `now`, never negative.
    public func milliseconds(at now: Date = Date()) -> Int {
        max(0, Int((now.timeIntervalSince(launchedAt) * 1000).rounded()))
    }

    /// Logs `milestone` the first time it is reported and never again. Returns whether this call
    /// logged it.
    @discardableResult
    public func noteOnce(_ milestone: Milestone, at now: Date = Date()) -> Bool {
        let first = lock.withLock { reported.insert(milestone).inserted }
        guard first else { return false }
        emit(milestone.category, milestone.line(milliseconds: milliseconds(at: now)))
        return true
    }

    /// The kernel's start time for this process, from `kinfo_proc`.
    public static func processStartDate() -> Date? {
        #if canImport(Darwin)
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec)
            + TimeInterval(start.tv_usec) / 1_000_000)
        #else
        return nil
        #endif
    }
}
