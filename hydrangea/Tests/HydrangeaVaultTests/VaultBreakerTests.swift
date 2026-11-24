import Foundation
import Testing

@testable import HydrangeaVault

// The misfill breaker's three keys (credential vault plan §6.2.3, after table B), as a pure value. The broker-level
// behaviour (a new session still suspended, resumes audited, ending a session not resetting it) is in
// `VaultBrokerTests`.

@Suite("Vault misfill breaker")
struct VaultBreakerTests {
    static let e1 = VaultTestData.uuid(1)
    static let e2 = VaultTestData.uuid(2)
    static let e3 = VaultTestData.uuid(3)
    static let device = "device-1"
    /// A real monotonic stamp (the broker's clock reads about this in its tests): `recordMisfill` has no default for
    /// it, since a trip stamped 0 would expire at once.
    static let stamp: UInt64 = 5_000_000_000

    @Test("The session trips at its third misfill")
    func session() {
        var breaker = VaultBreaker()
        #expect(
            breaker.recordMisfill(
                session: "s", entry: Self.e1, device: Self.device, atMilliseconds: 1, atNanoseconds: Self.stamp
            ).isEmpty)
        #expect(
            breaker.recordMisfill(
                session: "s", entry: Self.e2, device: Self.device, atMilliseconds: 2, atNanoseconds: Self.stamp
            ).isEmpty)
        let trips = breaker.recordMisfill(
            session: "s", entry: Self.e3, device: Self.device, atMilliseconds: 3, atNanoseconds: Self.stamp)
        #expect(trips == [VaultBreaker.Trip(key: .session("s"), count: 3)])
        #expect(breaker.suspension(session: "s", device: Self.device, entry: nil) == .session("s"))
        #expect(breaker.suspension(session: "t", device: Self.device, entry: Self.e1) == nil)
    }

    @Test("The entry trips at its third misfill across sessions; a new session finds it suspended")
    func entry() {
        var breaker = VaultBreaker()
        for (index, session) in ["s1", "s2", "s3"].enumerated() {
            let trips = breaker.recordMisfill(
                session: session, entry: Self.e1, device: Self.device, atMilliseconds: Int64(index),
                atNanoseconds: Self.stamp)
            #expect(trips == (index == 2 ? [VaultBreaker.Trip(key: .entry(Self.e1), count: 3)] : []))
        }
        #expect(breaker.suspension(session: "s4", device: Self.device, entry: Self.e1) == .entry(Self.e1))
        #expect(breaker.suspension(session: "s4", device: Self.device, entry: Self.e2) == nil)
    }

    @Test("The device trips at its sixth misfill across sessions and entries")
    func device() {
        var breaker = VaultBreaker()
        let pairs: [(String, UUID)] = [
            ("s1", Self.e1), ("s1", Self.e2), ("s2", Self.e3), ("s2", Self.e1), ("s3", Self.e2), ("s3", Self.e3),
        ]
        var tripped: [VaultBreaker.Trip] = []
        for (index, (session, entry)) in pairs.enumerated() {
            tripped += breaker.recordMisfill(
                session: session, entry: entry, device: Self.device, atMilliseconds: Int64(index),
                atNanoseconds: Self.stamp)
        }
        #expect(tripped == [VaultBreaker.Trip(key: .device(Self.device), count: 6)])
        #expect(breaker.suspension(session: "s9", device: Self.device, entry: nil) == .device(Self.device))
        #expect(breaker.suspension(session: "s9", device: "device-2", entry: nil) == nil)
    }

    @Test("Misfills older than ten minutes stop counting; a session trip does not expire")
    func window() {
        var breaker = VaultBreaker()
        let window = VaultBreaker.windowMilliseconds
        _ = breaker.recordMisfill(
            session: "s", entry: nil, device: Self.device, atMilliseconds: 0, atNanoseconds: Self.stamp)
        _ = breaker.recordMisfill(
            session: "s", entry: nil, device: Self.device, atMilliseconds: window / 2, atNanoseconds: Self.stamp)
        #expect(
            breaker.recordMisfill(
                session: "s", entry: nil, device: Self.device, atMilliseconds: window + 1, atNanoseconds: Self.stamp
            ).isEmpty, "the first misfill still counted")
        #expect(breaker.count(.session("s"), atMilliseconds: window + 1) == 2)
        let trips = breaker.recordMisfill(
            session: "s", entry: nil, device: Self.device, atMilliseconds: window + 2, atNanoseconds: Self.stamp)
        #expect(trips == [VaultBreaker.Trip(key: .session("s"), count: 3)])
        #expect(breaker.isTripped(.session("s")))
        #expect(breaker.count(.session("s"), atMilliseconds: 10 * window) == 0)
        #expect(breaker.isTripped(.session("s")), "a trip expired")
        let far = 100 * VaultBreaker.tripExpiryNanoseconds
        #expect(breaker.isTripped(.session("s"), atNanoseconds: far), "a session trip expired")
        #expect(breaker.expire(atNanoseconds: far).isEmpty, "a session trip was lifted")
        #expect(breaker.suspension(session: "s", device: Self.device, entry: nil, atNanoseconds: far) == .session("s"))
    }

    @Test("D1: workspaceNotAllowed counts under the session only")
    func sessionOnly() {
        #expect(!VaultBreaker.countsAcrossSessions(.workspaceNotAllowed))
        for code in VaultFillRefusal.allCases where code.isMisfill && code != .workspaceNotAllowed {
            #expect(VaultBreaker.countsAcrossSessions(code), "\(code.rawValue)")
        }
        var breaker = VaultBreaker()
        var trips: [VaultBreaker.Trip] = []
        for (index, session) in ["s1", "s1", "s1", "s2", "s2", "s2"].enumerated() {
            trips += breaker.recordMisfill(
                session: session, entry: Self.e1, device: Self.device, atMilliseconds: Int64(index),
                atNanoseconds: Self.stamp, sessionOnly: true)
        }
        #expect(trips == [VaultBreaker.Trip(key: .session("s1"), count: 3), VaultBreaker.Trip(key: .session("s2"), count: 3)])
        #expect(breaker.count(.entry(Self.e1), atMilliseconds: 6) == 0)
        #expect(breaker.count(.device(Self.device), atMilliseconds: 6) == 0)
        #expect(breaker.suspension(session: "s3", device: Self.device, entry: Self.e1) == nil)
    }

    @Test("D1: an entry or device trip lifts 30 minutes after it tripped, with its count; a session trip stays")
    func expiry() {
        var breaker = VaultBreaker()
        let pairs: [(String, UUID)] = [
            ("s1", Self.e1), ("s1", Self.e1), ("s1", Self.e1), ("s2", Self.e2), ("s3", Self.e3), ("s4", Self.e2),
        ]
        // The trip is stamped on the monotonic clock; the wall clock only counts the window.
        let tripAt: UInt64 = 5_000_000_000
        for (session, entry) in pairs {
            _ = breaker.recordMisfill(
                session: session, entry: entry, device: Self.device, atMilliseconds: 1_000, atNanoseconds: tripAt)
        }
        #expect(breaker.isTripped(.session("s1")))
        #expect(breaker.isTripped(.entry(Self.e1)))
        #expect(breaker.isTripped(.device(Self.device)))
        let expiry = VaultBreaker.tripExpiryNanoseconds
        #expect(expiry == UInt64(VaultBreaker.tripExpiryMilliseconds) * 1_000_000)

        #expect(breaker.expire(atNanoseconds: tripAt + expiry - 1).isEmpty)
        #expect(breaker.suspension(session: "s9", device: Self.device, entry: nil, atNanoseconds: tripAt + expiry - 1)
            == .device(Self.device))
        // Read with the clock, an expired trip is no suspension even before `expire` runs.
        #expect(breaker.suspension(session: "s9", device: Self.device, entry: Self.e1, atNanoseconds: tripAt + expiry)
            == nil)

        let lifted = breaker.expire(atNanoseconds: tripAt + expiry)
        #expect(lifted == [.device(Self.device), .entry(Self.e1)])
        #expect(!breaker.isTripped(.entry(Self.e1)))
        #expect(!breaker.isTripped(.device(Self.device)))
        #expect(breaker.count(.entry(Self.e1), atMilliseconds: 1_000) == 0, "the count survived the lift")
        #expect(breaker.isTripped(.session("s1")), "the session trip was lifted")
        #expect(breaker.expire(atNanoseconds: 10 * expiry).isEmpty, "a key was lifted twice")
    }

    @Test("D1: a trip recorded at a real stamp holds just before the expiry and is lifted at it, never at once")
    func tripAtARealStamp() {
        var breaker = VaultBreaker()
        for index in 0..<3 {
            _ = breaker.recordMisfill(
                session: "s\(index)", entry: Self.e1, device: Self.device, atMilliseconds: Int64(index),
                atNanoseconds: Self.stamp)
        }
        let expiry = VaultBreaker.tripExpiryNanoseconds
        #expect(breaker.isTripped(.entry(Self.e1), atNanoseconds: Self.stamp), "tripped, and lifted at once")
        #expect(breaker.isTripped(.entry(Self.e1), atNanoseconds: Self.stamp + 1))
        #expect(breaker.isTripped(.entry(Self.e1), atNanoseconds: Self.stamp + expiry - 1), "lifted just before the expiry")
        #expect(
            breaker.suspension(session: "s9", device: Self.device, entry: Self.e1, atNanoseconds: Self.stamp + expiry - 1)
                == .entry(Self.e1))
        #expect(breaker.expire(atNanoseconds: Self.stamp).isEmpty, "lifted at once")
        #expect(breaker.expire(atNanoseconds: Self.stamp + expiry - 1).isEmpty)
        #expect(!breaker.isTripped(.entry(Self.e1), atNanoseconds: Self.stamp + expiry), "still tripped at the expiry")
        #expect(breaker.expire(atNanoseconds: Self.stamp + expiry) == [.entry(Self.e1)])
        #expect(!breaker.isTripped(.entry(Self.e1)))
    }

    @Test("D1: the expiry never reads the wall clock: the same monotonic stamp lifts at the same instant, whatever the wall time")
    func expiryIgnoresWallStamps() {
        let tripAt: UInt64 = 7_000_000_000
        let expiry = VaultBreaker.tripExpiryNanoseconds
        // Three misfills of one entry in three sessions trip it; the wall stamps are minutes, years or clock-reset apart.
        for walls in [[1_000, 2_000, 3_000], [1_000_000_000_000, 5, 1_000], [9_000_000_000_000, 9_000_000_000_000, 0]] {
            var breaker = VaultBreaker()
            for (index, wall) in walls.enumerated() {
                _ = breaker.recordMisfill(
                    session: "s\(index)", entry: Self.e1, device: Self.device, atMilliseconds: Int64(wall),
                    atNanoseconds: tripAt)
            }
            #expect(breaker.isTripped(.entry(Self.e1)), "walls \(walls): not tripped")
            #expect(breaker.expire(atNanoseconds: tripAt + expiry - 1).isEmpty, "walls \(walls): lifted early")
            #expect(breaker.expire(atNanoseconds: tripAt + expiry) == [.entry(Self.e1)], "walls \(walls): not lifted")
        }
        // A monotonic reading earlier than the stamp (another boot) never lifts, and never underflows.
        var breaker = VaultBreaker()
        for index in 0..<3 {
            _ = breaker.recordMisfill(
                session: "s\(index)", entry: Self.e1, device: Self.device, atMilliseconds: 0, atNanoseconds: tripAt)
        }
        #expect(breaker.expire(atNanoseconds: tripAt - 1).isEmpty)
        #expect(breaker.isTripped(.entry(Self.e1), atNanoseconds: 0))
    }

    @Test("F5: two denials stop a session's cards; the device's four stop only sessions with a denial of their own")
    func denials() {
        var denials = VaultDenialCounts()
        let device = Self.device
        let now: Int64 = 1_000
        func blocked(_ session: String, at time: Int64? = nil) -> Bool {
            denials.blocks(session: session, device: device, atMilliseconds: time ?? now)
        }
        #expect(!blocked("s1"))
        denials.record(session: "s1", device: device, atMilliseconds: now)
        #expect(!blocked("s1"), "one denial stopped the session's cards")
        denials.record(session: "s1", device: device, atMilliseconds: now)
        #expect(blocked("s1"), "two denials did not")
        #expect(!blocked("s3"), "another session's denials stopped a session with none")

        for _ in 0..<2 { denials.record(session: "s2", device: device, atMilliseconds: now) }
        #expect(denials.count(device: device, atMilliseconds: now) == VaultDenialCounts.perDevice)
        #expect(blocked("s2"))
        #expect(!blocked("s3"), "the device-wide cap stopped a session with no denial of its own")
        #expect(!denials.blocks(session: "s4", device: "other-device", atMilliseconds: now))

        // A session with one denial of its own is under the device's cap once the device has four.
        denials.record(session: "s3", device: device, atMilliseconds: now)
        #expect(denials.count(session: "s3", atMilliseconds: now) == 1)
        #expect(blocked("s3"), "one own denial and four for the device did not stop the cards")
        // On a device with fewer than four, one denial does not.
        denials.record(session: "t1", device: "device-2", atMilliseconds: now)
        #expect(!denials.blocks(session: "t1", device: "device-2", atMilliseconds: now))

        // Once the window has passed, nothing is blocked.
        let later = now + VaultBreaker.windowMilliseconds
        #expect(!blocked("s1", at: later) && !blocked("s2", at: later) && !blocked("s3", at: later))
        #expect(denials.count(session: "s1", atMilliseconds: later) == 0)
    }

    @Test("F5: the device's ceiling, twice its cap, stops the cards of every session, one with no denial of its own too")
    func denialCeiling() {
        let ceiling = VaultDenialCounts.deviceCeiling
        #expect(ceiling == 2 * VaultDenialCounts.perDevice)
        var denials = VaultDenialCounts()
        let device = Self.device
        let now: Int64 = 1_000
        // Fresh sessions, each denied twice (its own cap), one denial at a time: a session that has none of its own is
        // still asked until the device's count reaches the ceiling, and from then on it is not.
        for index in 0..<ceiling {
            denials.record(session: "fresh-\(index / VaultDenialCounts.perSession)", device: device, atMilliseconds: now)
            let total = denials.count(device: device, atMilliseconds: now)
            #expect(total == index + 1)
            #expect(
                denials.blocks(session: "newcomer", device: device, atMilliseconds: now) == (total >= ceiling),
                "the ceiling did not hold exactly at \(ceiling): \(total)")
        }
        #expect(denials.blocks(session: "newcomer", device: device, atMilliseconds: now))
        #expect(!denials.blocks(session: "newcomer", device: "other-device", atMilliseconds: now), "another device")

        // Just inside the window of the last denial it still holds; once the window has moved on it does not.
        #expect(denials.blocks(session: "newcomer", device: device, atMilliseconds: now + VaultBreaker.windowMilliseconds - 1))
        #expect(!denials.blocks(session: "newcomer", device: device, atMilliseconds: now + VaultBreaker.windowMilliseconds))

        // Bounded as before: only what the window holds is kept.
        denials.record(session: "later", device: "later-device", atMilliseconds: now + VaultBreaker.windowMilliseconds)
        #expect(denials.keyCount == 2, "keys with no denial in the window were kept")
    }

    @Test("F5: a key with no denial left in the window is dropped when the next is recorded")
    func denialsAreBounded() {
        var denials = VaultDenialCounts()
        for index in 0..<100 {
            denials.record(session: "session-\(index)", device: "device-\(index)", atMilliseconds: Int64(index))
        }
        #expect(denials.keyCount == 200)
        denials.record(session: "later", device: "later-device", atMilliseconds: VaultBreaker.windowMilliseconds + 1_000)
        #expect(denials.keyCount == 2, "keys with no denial in the window were kept")
    }

    @Test("A tripped key does not trip again; resume clears the trip and the count, and nothing else does")
    func resume() {
        var breaker = VaultBreaker()
        for t in 0..<3 {
            _ = breaker.recordMisfill(
                session: "s", entry: Self.e1, device: Self.device, atMilliseconds: Int64(t), atNanoseconds: Self.stamp)
        }
        #expect(
            breaker.recordMisfill(
                session: "s", entry: Self.e2, device: Self.device, atMilliseconds: 4, atNanoseconds: Self.stamp
            ).isEmpty)
        let resumed = breaker.resume(.session("s"))
        #expect(resumed)
        let resumedAgain = breaker.resume(.session("s"))
        #expect(!resumedAgain, "a second resume reported a trip")
        #expect(breaker.count(.session("s"), atMilliseconds: 5) == 0)
        #expect(breaker.isTripped(.entry(Self.e1)), "resuming the session resumed the entry")
        #expect(breaker.suspension(session: "s", device: Self.device, entry: Self.e1) == .entry(Self.e1))
        let resumedEntry = breaker.resume(.entry(Self.e1))
        #expect(resumedEntry)
        #expect(breaker.suspension(session: "s", device: Self.device, entry: Self.e1) == nil)
    }

    @Test("Without an entry, a misfill counts under the session and the device only")
    func noEntry() {
        var breaker = VaultBreaker()
        _ = breaker.recordMisfill(
            session: "s", entry: nil, device: Self.device, atMilliseconds: 0, atNanoseconds: Self.stamp)
        #expect(breaker.count(.session("s"), atMilliseconds: 0) == 1)
        #expect(breaker.count(.device(Self.device), atMilliseconds: 0) == 1)
        #expect(breaker.count(.entry(Self.e1), atMilliseconds: 0) == 0)
    }

    @Test("Key names and short IDs for the audit and the log")
    func names() {
        #expect(VaultBreaker.Key.session("session-long-id").name == "session")
        #expect(VaultBreaker.Key.session("session-long-id").shortID == "session-")
        #expect(VaultBreaker.Key.entry(Self.e1).name == "entry")
        #expect(VaultBreaker.Key.entry(Self.e1).shortID == String(Self.e1.uuidString.lowercased().prefix(8)))
        #expect(VaultBreaker.Key.device("receiver-mac").shortID == "receiver")
    }
}

@Suite("Vault usage ledger")
struct VaultUsageLedgerTests {
    static let id = VaultTestData.uuid(1)

    @Test("A fill counts at release; in flight runs from reservation to end; earlier reservations go first")
    func ordering() {
        var ledger = VaultUsageLedger()
        let first = ledger.reserve(Self.id)
        let second = ledger.reserve(Self.id)
        #expect(ledger.snapshot(for: first, atMilliseconds: 0) == VaultUsageSnapshot())
        #expect(ledger.snapshot(for: second, atMilliseconds: 0) == VaultUsageSnapshot(inFlight: 1))
        ledger.admit(first)
        #expect(ledger.snapshot(for: second, atMilliseconds: 0)
            == VaultUsageSnapshot(fillsLastHour: 1, fillsLastDay: 1, inFlight: 1), "a pending release did not count")
        ledger.recordRelease(first, atMilliseconds: 10)
        #expect(ledger.snapshot(for: second, atMilliseconds: 10)
            == VaultUsageSnapshot(fillsLastHour: 1, fillsLastDay: 1, inFlight: 1), "a release counted twice")
        ledger.end(first)
        #expect(ledger.snapshot(for: second, atMilliseconds: 10)
            == VaultUsageSnapshot(fillsLastHour: 1, fillsLastDay: 1, inFlight: 0))
        ledger.end(second)
        #expect(ledger.inFlight(Self.id) == 0)
        let later = ledger.reserve(Self.id)
        #expect(ledger.snapshot(for: later, atMilliseconds: 10 + VaultUsageLedger.hourMilliseconds)
            == VaultUsageSnapshot(fillsLastHour: 0, fillsLastDay: 1, inFlight: 0))
    }

    @Test("A refused fill uses no quota")
    func refusedUsesNoQuota() {
        var ledger = VaultUsageLedger()
        let refused = ledger.reserve(Self.id)
        ledger.end(refused)
        let next = ledger.reserve(Self.id)
        #expect(ledger.snapshot(for: next, atMilliseconds: 0) == VaultUsageSnapshot())
    }
}
