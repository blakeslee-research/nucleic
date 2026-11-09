import Foundation

/// How often the background compaction sweep runs (canary 1036).
///
/// Canary 1036 ran 163 sweeps in four hours (36 to 50 an hour), every one `compacted=0
/// freedBytes=0`: the first 1,383 were first-time judgements (1,291 under the size floor, 76
/// estimated, 15 real passes that netted nothing), the next 1,045 sessions were `skipped`, and
/// from then on each pass walked the same candidates to the same answer. The chains were not
/// compactable; the sweep simply had no reason to keep waking up once it had looked at everything.
///
/// So the sweep paces itself: a pass that **compacted nothing and learned nothing new** doubles
/// the wait before the next one (1 -> 2 -> 4 ... capped at an hour), and the wait returns to a
/// minute as soon as something compacts, a pass has new information (a chain judged at this head
/// for the first time, a retirement, a session never looked at), or a chat is newly archived (a
/// session settled: archived chains are the only ones the sweep re-cuts, and they stop growing).
///
/// A value type with no clock of its own: every call takes the time, so the schedule is a unit
/// test (see `HydrangeaCompactionLedgerTests`).
public struct HydrangeaCompactionSweepPolicy: Sendable, Equatable {
    /// The interval between passes while there is work: the auto-archive loop's own tick.
    public static let baseIntervalSeconds: TimeInterval = 60
    /// The longest wait between passes.
    public static let maxIntervalSeconds: TimeInterval = 3600

    /// What changed about the interval, with the line the sweep logs for it.
    public struct Change: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// Doubled after `idleSweeps` consecutive sweeps that did nothing.
            case backoff(idleSweeps: Int)
            /// Back to the base interval; `why` names what brought it back.
            case reset(why: String)
        }

        public var kind: Kind
        /// The interval now in force, in whole minutes.
        public var minutes: Int

        /// `compaction sweep: backoff <n> min (nothing compacted in <k> sweeps)`, or
        /// `compaction sweep: backoff reset to 1 min (<why>)`.
        public var line: String {
            switch kind {
            case .backoff(let idle):
                "compaction sweep: backoff \(minutes) min (nothing compacted in \(idle) sweeps)"
            case .reset(let why):
                "compaction sweep: backoff reset to \(minutes) min (\(why))"
            }
        }
    }

    /// The wait in force.
    public private(set) var intervalSeconds: TimeInterval = HydrangeaCompactionSweepPolicy.baseIntervalSeconds
    /// Consecutive sweeps that compacted nothing and learned nothing.
    public private(set) var idleSweeps = 0
    /// When the next pass is due; nil until a pass has run.
    public private(set) var nextSweepAt: Date?
    /// Archived chats the last check saw, to notice a newly settled one.
    public private(set) var lastArchivedCount: Int?

    public init() {}

    /// Whether the wait has elapsed. Always true at the base interval (the caller's own tick is
    /// that interval), and a clock that went backwards by more than the longest wait cannot hold a
    /// pass off for good.
    public func isDue(at now: Date) -> Bool {
        guard intervalSeconds > Self.baseIntervalSeconds, let next = nextSweepAt else { return true }
        return now >= next || next.timeIntervalSince(now) > Self.maxIntervalSeconds
    }

    /// Record a pass that began at `startedAt`. `compacted` is the chains it re-cut; `newWork` is
    /// what else it learned or did (judgements that were new information, retirements, sessions
    /// looked at for the first time). Nothing of either is an idle pass and doubles the wait.
    /// Returns the change to log, nil when the interval did not move.
    @discardableResult
    public mutating func noteSweep(startedAt: Date, compacted: Int, newWork: Int) -> Change? {
        defer { nextSweepAt = startedAt.addingTimeInterval(intervalSeconds) }
        if compacted > 0 || newWork > 0 {
            return resetInterval(why: compacted > 0 ? "compacted \(compacted)" : "new work")
        }
        idleSweeps += 1
        let doubled = min(intervalSeconds * 2, Self.maxIntervalSeconds)
        guard doubled != intervalSeconds else { return nil }
        intervalSeconds = doubled
        return Change(kind: .backoff(idleSweeps: idleSweeps), minutes: Int(doubled / 60))
    }

    /// Note how many chats are archived now. More than last time is a newly settled session, a new
    /// candidate: the wait returns to the base interval so it is looked at at once. Returns the
    /// change to log, nil when nothing was backed off or the count did not grow.
    @discardableResult
    public mutating func noteArchivedCount(_ count: Int) -> Change? {
        defer { lastArchivedCount = count }
        guard let last = lastArchivedCount, count > last else { return nil }
        return resetInterval(why: "new candidate")
    }

    private mutating func resetInterval(why: String) -> Change? {
        let wasBackedOff = intervalSeconds > Self.baseIntervalSeconds
        intervalSeconds = Self.baseIntervalSeconds
        idleSweeps = 0
        nextSweepAt = nil
        return wasBackedOff ? Change(kind: .reset(why: why), minutes: 1) : nil
    }
}
