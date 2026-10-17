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
        func setHolder(_ path: String, _ holder: String) { holders[path] = holder }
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

    @Test("the first edit takes the lock, a further one refreshes it, and nothing is asked twice")
    func takeAndRefresh() async {
        let authority = Authority()
        let clock = Clock()
        let locks = make(authority, clock)
        let first = await locks.authorize(["a.txt", "b.txt"])
        #expect(first.allowed == ["a.txt", "b.txt"] && first.parked.isEmpty)
        clock.advance(30)
        let second = await locks.authorize(["a.txt"])
        #expect(second.allowed == ["a.txt"])
        #expect(await authority.asked == [["a.txt", "b.txt"]])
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

    @Test("a parked path is asked for again, and handed back to the capture once granted")
    func parkedPathsRetry() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let clock = Clock()
        let locks = make(authority, clock)
        _ = await locks.authorize(["a.txt"])
        clock.advance(1)
        #expect(await locks.tick(fence: 0, fenceApplied: { _ in true }).isEmpty)
        await authority.setBlocked([])
        clock.advance(2)
        let granted = await locks.tick(fence: 0, fenceApplied: { _ in true })
        #expect(granted == ["a.txt"])
        let status = await locks.status
        #expect(status.held == ["a.txt"] && status.parked.isEmpty)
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

    @Test("a follower that never acks cannot hold a lock forever")
    func gateTimesOut() async {
        let authority = Authority()
        let clock = Clock()
        let locks = make(authority, clock, configuration: .init(idle: 10, gateTimeout: 30))
        _ = await locks.authorize(["a.txt"])
        clock.advance(11)
        _ = await locks.tick(fence: 3, fenceApplied: { _ in false })
        clock.advance(29)
        _ = await locks.tick(fence: 3, fenceApplied: { _ in false })
        #expect(await authority.releases.isEmpty)
        clock.advance(2)
        _ = await locks.tick(fence: 3, fenceApplied: { _ in false })
        #expect(await authority.releases == [["a.txt"]])
        #expect(await locks.gateTimeouts == 1)
    }

    @Test("an edit while the hold is ending calls the release off")
    func editDuringReleaseKeepsTheHold() async {
        let authority = Authority()
        let clock = Clock()
        let locks = make(authority, clock, configuration: .init(idle: 10, gateTimeout: 30))
        _ = await locks.authorize(["a.txt"])
        clock.advance(11)
        _ = await locks.tick(fence: 3, fenceApplied: { _ in false })
        let again = await locks.authorize(["a.txt"])
        #expect(again.allowed == ["a.txt"])
        #expect(await locks.status.releasing.isEmpty)
        clock.advance(5)
        _ = await locks.tick(fence: 3, fenceApplied: { _ in true })
        #expect(await authority.releases.isEmpty)
    }

    @Test("when the lane is gone every hold goes back at once")
    func releaseAll() async {
        let authority = Authority()
        let locks = make(authority, Clock())
        _ = await locks.authorize(["b.txt", "a.txt"])
        await locks.releaseAll()
        #expect(await authority.releases == [["a.txt", "b.txt"]])
        let status = await locks.status
        #expect(status.held.isEmpty && status.parked.isEmpty)
    }

    // MARK: - Parked edits (the operator surface)

    @Test("a parked edit reports its first parking, each ask and the holder; a grant clears it and its aside copy")
    func parkedEditsReportTheirState() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        await authority.setHolder("a.txt", "Studio")
        let clock = Clock()
        let copies = ParkRecorder()
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.now() }, park: { _ in },
            unpark: { await copies.record($0) })
        let first = clock.now()
        _ = await locks.authorize(["a.txt"])
        #expect(await locks.parkedEdits() == [
            .init(path: "a.txt", since: first, lastAsked: first, holder: "Studio")])

        // Each retry moves lastAsked and refreshes the holder; `since` stays.
        clock.advance(3)
        await authority.setHolder("a.txt", "Laptop")
        _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
        let asked = clock.now()
        #expect(await locks.parkedEdits() == [
            .init(path: "a.txt", since: first, lastAsked: asked, holder: "Laptop")])
        #expect(await copies.batches.isEmpty)

        // The holder lets go: granted on the next ask, the parking and its aside copy are gone.
        await authority.setBlocked([])
        clock.advance(3)
        let granted = await locks.tick(fence: 0, fenceApplied: { _ in true })
        #expect(granted == ["a.txt"])
        #expect(await locks.parkedEdits().isEmpty)
        #expect(await copies.batches == [["a.txt"]])
    }

    @Test("an edit granted on a fresh authorize also drops its aside copy; one never parked drops nothing")
    func grantOnAuthorizeDropsTheAsideCopy() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let clock = Clock()
        let copies = ParkRecorder()
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.now() }, unpark: { await copies.record($0) })
        _ = await locks.authorize(["a.txt"])
        await authority.setBlocked([])
        _ = await locks.authorize(["a.txt", "b.txt"])
        #expect(await copies.batches == [["a.txt"]])
        #expect(await locks.parkedEdits().isEmpty)
    }

    @Test("an unavailable authority parks with no holder named")
    func unavailableNamesNoHolder() async {
        let authority = Authority()
        await authority.setOffline(true)
        await authority.setHolder("a.txt", "Studio")
        let locks = make(authority, Clock())
        _ = await locks.authorize(["a.txt"])
        #expect(await locks.parkedEdits().map(\.holder) == [nil])
    }

    @Test("retryNow asks at once, inside the retry interval")
    func retryNowAsksImmediately() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let clock = Clock()
        let locks = make(authority, clock)
        _ = await locks.authorize(["a.txt"])
        clock.advance(3)
        _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
        let before = await authority.asked.count
        // Inside the 2 s interval a plain tick asks nothing.
        _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
        #expect(await authority.asked.count == before)
        await authority.setBlocked([])
        let granted = await locks.retryNow(fence: 0, fenceApplied: { _ in true })
        #expect(granted == ["a.txt"])
        #expect(await authority.asked.count == before + 1)
    }

    @Test("discard takes the path out of the parked set and removes its aside copy, once")
    func discardDropsTheParking() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt", "b.txt"])
        let copies = ParkRecorder()
        let clock = Clock()
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.now() }, unpark: { await copies.record($0) })
        _ = await locks.authorize(["a.txt", "b.txt"])
        #expect(await locks.isParked("a.txt"))
        #expect(await locks.discard("a.txt"))
        #expect(await !locks.isParked("a.txt"))
        #expect(await !locks.discard("a.txt"))
        #expect(await copies.batches == [["a.txt"]])
        #expect(await locks.parkedEdits().map(\.path) == ["b.txt"])
        #expect(await locks.status.parked == ["b.txt"])
    }

    actor ParkRecorder {
        private(set) var batches: [Set<String>] = []
        func record(_ paths: Set<String>) { batches.append(paths) }
    }
}
