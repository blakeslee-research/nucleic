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

}
