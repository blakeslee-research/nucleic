import Foundation
import Testing

@testable import HydrangeaConvergence

/// Phase 4 (B5 L1): the implicit device-user lock table, over a fake authority and a clock the
/// test moves.
@Suite("Implicit path locks", .serialized)
struct ImplicitPathLocksTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    actor Authority: ImplicitLockPort {
        var blocked: Set<String> = []
        var offline = false
        private(set) var held: Set<String> = []
        private(set) var releases: [[String]] = []
        private(set) var asked: [[String]] = []

        func setBlocked(_ paths: Set<String>) { blocked = paths }
        func setOffline(_ value: Bool) { offline = value }
        private var holders: [String: String] = [:]
        func holder(of path: String) async -> String? { holders[path] }

        func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
            asked.append(paths)
            var out: [String: ImplicitLockOutcome] = [:]
            for path in paths {
                if offline { out[path] = .unavailable }
                else if blocked.contains(path) { out[path] = .denied }
                else { held.insert(path); out[path] = .granted }
            }
            return out
        }

        func release(paths: [String]) async {
            releases.append(paths)
            held.subtract(paths)
        }
    }

    private func make(
        _ authority: Authority, _ clock: Clock,
        configuration: ImplicitPathLocks.Configuration = .init(),
        parked: @escaping @Sendable (Set<String>) async -> Void = { _ in }
    ) -> ImplicitPathLocks {
        ImplicitPathLocks(
            port: authority, now: { clock.now() }, configuration: configuration, park: parked)
    }

    @Test("a lock held elsewhere parks the edit once, and the park callback sees it once")
    func conflictingEditIsParked() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let clock = Clock()
        let seen = ParkRecorder()
        let locks = make(authority, clock, parked: { await seen.record($0) })
        let result = await locks.authorize(["a.txt", "b.txt"])
        #expect(result.allowed == ["b.txt"] && result.parked == ["a.txt"])
        _ = await locks.authorize(["a.txt"])
        #expect(await seen.batches == [["a.txt"]])
        let status = await locks.status
        #expect(status.held == ["b.txt"] && status.parked == ["a.txt"])
    }

    @Test("with no authority answering an edit is parked, never streamed on an ungranted lock")
    func unreachableAuthorityFailsClosed() async {
        let authority = Authority()
        await authority.setOffline(true)
        let locks = make(authority, Clock())
        let result = await locks.authorize(["a.txt"])
        #expect(result.allowed.isEmpty && result.parked == ["a.txt"])
        #expect(await locks.status.unavailable == 1)
    }

    @Test("a hold with no edit for a minute releases, and only after the followers applied its fence")
    func idleReleaseWaitsForTheFence() async {
        let authority = Authority()
        let clock = Clock()
        let locks = make(authority, clock)
        _ = await locks.authorize(["a.txt"])
        clock.advance(59)
        _ = await locks.tick(fence: 4, fenceApplied: { _ in true })
        #expect(await authority.releases.isEmpty)

        clock.advance(2)
        // Followers have not acked op 4: the hold is ending, but the lock is still the authority's
        // to keep, so nobody else can edit a copy that lacks this edit.
        _ = await locks.tick(fence: 4, fenceApplied: { $0 < 4 })
        #expect(await authority.releases.isEmpty)
        #expect(await locks.status.releasing == ["a.txt"])
        clock.advance(5)
        _ = await locks.tick(fence: 9, fenceApplied: { $0 < 4 })
        #expect(await authority.releases.isEmpty)

        // The fence is the op the hold ended at, not the lane's later tip.
        _ = await locks.tick(fence: 9, fenceApplied: { $0 <= 4 })
        #expect(await authority.releases == [["a.txt"]])
        #expect(await locks.status.held.isEmpty)
    }

    // MARK: - Parked edits (the operator surface)

    actor ParkRecorder {
        private(set) var batches: [Set<String>] = []
        func record(_ paths: Set<String>) { batches.append(paths) }
    }
}
