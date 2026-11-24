import Foundation

// The misfill breaker (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Circuit breaker", §6.2.3 table B and the
// paragraph after it, §6.2.6 L3-8).
//
// A misfill (`VaultFillRefusal.isMisfill`: `workspaceNotAllowed`, the origin, app and field codes, and the receipt
// outcomes `elementChanged` and `watchTripped`) is a signal about the model, so it is counted under three keys at once,
// in a 10-minute window, and the first key to reach its limit trips:
// - the session (3): that session refuses `vaultSuspended` until `resume(.session(_))`;
// - the entry (3, across sessions): that entry refuses `vaultSuspended` on this broker until `resume(.entry(_))` or
//   until 30 minutes have passed since it tripped;
// - the requesting device (6, across sessions and entries): every fill for that device refuses until
//   `resume(.device(_))` or until 30 minutes have passed since it tripped. In V3 the requester is always the broker's
//   own device.
// So an agent that can start sessions does not get a fresh breaker with each one: the entry and device counts follow
// it into the new session.
//
// Owner decision of 2026-11-14 (suspension is scoped and expires):
// - `workspaceNotAllowed` counts under the session only (`countsAcrossSessions`). An agent aiming outside its own
//   session must not be able to switch a login or the device off for every other session by doing it; its own session
//   still trips after three.
// - An entry or device trip lifts by itself `tripExpiryNanoseconds` (30 minutes) after it tripped
//   (`expire(atNanoseconds:)`, which the broker runs before it reads a suspension and audits as `breakerResumed` with
//   reason `expired`). A session trip never expires: it needs a host's resume. The expiry is measured on the broker's
//   MONOTONIC clock, never the wall clock: a clock set back must not lengthen a suspension, and one set forward must
//   not lift it early. The window of the counts (`windowMilliseconds`) stays on the wall clock, as the audit's time does.
//
// What else resets it: a host's `resume` of that key (V4's and V7's callers; no agent tool reaches it), which clears
// both the trip and the key's count; and a restart of the broker (the counts live in memory). A session ending does not
// reset it: a later lease under the same session ID finds the session still suspended. Misfills older than the window
// stop counting.
//
// Pure value: the broker owns one and passes the clocks in. `VaultDenialCounts` (below) is the same for approval
// denials (finding F5).

package struct VaultBreaker: Sendable, Equatable {
    package enum Key: Hashable, Sendable {
        case session(String)
        case entry(UUID)
        case device(String)

        /// `session`, `entry` or `device`: the `key:` value of a breaker event and the word in L3-8.
        package var name: String {
            switch self {
            case .session: "session"
            case .entry: "entry"
            case .device: "device"
            }
        }

        /// The key's ID, first 8 characters (an entry ID lowercase), for L3-8.
        package var shortID: String {
            switch self {
            case .session(let id): String(id.prefix(8))
            case .entry(let id): String(id.uuidString.lowercased().prefix(8))
            case .device(let id): String(id.prefix(8))
            }
        }

        package var limit: Int {
            switch self {
            case .session: VaultBreaker.sessionLimit
            case .entry: VaultBreaker.entryLimit
            case .device: VaultBreaker.deviceLimit
            }
        }

        /// The full ID, for a stable sort only (never printed).
        fileprivate var sortID: String {
            switch self {
            case .session(let id): id
            case .entry(let id): id.uuidString.lowercased()
            case .device(let id): id
            }
        }
    }

    /// A key that tripped on this misfill, with the count that tripped it.
    package struct Trip: Sendable, Equatable {
        package var key: Key
        package var count: Int
    }

    package static let windowMilliseconds: Int64 = 600_000
    package static let sessionLimit = 3
    package static let entryLimit = 3
    package static let deviceLimit = 6
    /// An entry or device trip lifts by itself this long after it tripped (owner decision of 2026-11-14: 30 minutes).
    package static let tripExpiryMilliseconds: Int64 = 1_800_000
    /// The same span on the monotonic clock, which is the one the expiry is measured on.
    package static let tripExpiryNanoseconds: UInt64 = UInt64(tripExpiryMilliseconds) * 1_000_000

    /// Whether a misfill of `code` counts under the entry and device keys as well as the session's:
    /// `workspaceNotAllowed` counts under the session only (owner decision of 2026-11-14).
    package static func countsAcrossSessions(_ code: VaultFillRefusal) -> Bool {
        code != .workspaceNotAllowed
    }

    private var misfills: [Key: [Int64]] = [:]
    /// Each tripped key and when it tripped, on the broker's monotonic clock (nanoseconds): the expiry never reads the
    /// wall clock.
    private var tripped: [Key: UInt64] = [:]

    package init() {}

    /// Counts one misfill under its keys at `atMilliseconds` (the wall clock: the window of the counts): the session's
    /// always; the entry's (when there is one: an operator handoff without a handle names none) and the device's unless
    /// `sessionOnly`. Returns the keys that tripped on it, in the order session, entry, device; each is stamped with
    /// `atNanoseconds`, the broker's monotonic clock, which its expiry is measured on. A key already tripped keeps
    /// counting but does not trip again. The broker passes `sessionOnly: !countsAcrossSessions(code)`. A test of the
    /// There is no default for `atNanoseconds`: a trip stamped 0 would expire at once, so every caller says what the
    /// stamp is (a test of the counts alone passes any fixed value).
    package mutating func recordMisfill(
        session: String, entry: UUID?, device: String, atMilliseconds now: Int64, atNanoseconds nanoseconds: UInt64,
        sessionOnly: Bool = false
    ) -> [Trip] {
        var trips: [Trip] = []
        var keys = [Key.session(session)]
        if !sessionOnly {
            if let entry { keys.append(.entry(entry)) }
            keys.append(.device(device))
        }
        for key in keys {
            var times = (misfills[key] ?? []).filter { $0 > now - Self.windowMilliseconds }
            times.append(now)
            misfills[key] = times
            if times.count >= key.limit, tripped[key] == nil {
                tripped[key] = nanoseconds
                trips.append(Trip(key: key, count: times.count))
            }
        }
        return trips
    }

    /// Lifts every entry and device trip that tripped `tripExpiryNanoseconds` or more before `now` (the broker's
    /// monotonic clock), with its count, and returns the keys lifted (a `breakerResumed` event with reason `expired` is
    /// due for each), sorted by name then ID. A session trip is never lifted here.
    package mutating func expire(atNanoseconds now: UInt64) -> [Key] {
        var lifted: [Key] = []
        for (key, at) in tripped where Self.expires(key) && Self.elapsed(from: at, to: now) >= Self.tripExpiryNanoseconds {
            lifted.append(key)
        }
        lifted.sort { $0.name != $1.name ? $0.name < $1.name : $0.sortID < $1.sortID }
        for key in lifted {
            tripped[key] = nil
            misfills[key] = nil
        }
        return lifted
    }

    /// The first suspended key among those given (session, then device, then entry when known); nil when none is. With
    /// `atNanoseconds` (the broker's monotonic clock), an entry or device trip that has expired by then is not a
    /// suspension, whether or not `expire(atNanoseconds:)` has run yet.
    package func suspension(session: String, device: String, entry: UUID?, atNanoseconds now: UInt64? = nil) -> Key? {
        if isTripped(.session(session), atNanoseconds: now) { return .session(session) }
        if isTripped(.device(device), atNanoseconds: now) { return .device(device) }
        if let entry, isTripped(.entry(entry), atNanoseconds: now) { return .entry(entry) }
        return nil
    }

    /// Whether `key` is tripped; with `atNanoseconds`, an expired entry or device trip is not.
    package func isTripped(_ key: Key, atNanoseconds now: UInt64? = nil) -> Bool {
        guard let at = tripped[key] else { return false }
        guard let now, Self.expires(key) else { return true }
        return Self.elapsed(from: at, to: now) < Self.tripExpiryNanoseconds
    }

    /// Misfills counted under `key` in the window ending at `now`.
    package func count(_ key: Key, atMilliseconds now: Int64) -> Int {
        (misfills[key] ?? []).filter { $0 > now - Self.windowMilliseconds }.count
    }

    /// Clears `key`'s trip and its count. True when it was tripped (so a `breakerResumed` event is due).
    @discardableResult
    package mutating func resume(_ key: Key) -> Bool {
        misfills[key] = nil
        return tripped.removeValue(forKey: key) != nil
    }

    /// Entry and device trips expire; session trips do not.
    private static func expires(_ key: Key) -> Bool {
        if case .session = key { return false }
        return true
    }

    /// Nanoseconds from `start` to `now`; zero if the clock reads earlier (never negative).
    private static func elapsed(from start: UInt64, to now: UInt64) -> UInt64 {
        now >= start ? now - start : 0
    }
}

// MARK: - Approval denials

/// Finding F5 and the owner decision of 2026-11-14 on the device-wide cap: how many approvals a person denied (deny,
/// cancel or timeout) in the breaker window, per session and per requesting device, which decide whether a card is
/// raised at all.
///
/// Three levels, each over the same window:
/// - Per session: a session with `perSession` denials in the window gets no card.
/// - Per device, for sessions with a denial of their own: the device's count (`perDevice`, across its sessions) stops
///   the cards of a session that itself had at least one denial in the window. Every session of a host is the same
///   requesting device, so a cap that applied to all of them would let two sessions with two denials each switch the
///   cards off for every other session for ten minutes: a session with none is still asked at this level.
/// - Ceiling, for every session: when the device's count reaches `deviceCeiling` (twice `perDevice`) no session of the
///   device is given a card, including one with no denial of its own, until the window has moved on. It is what stops an
///   agent that uses a fresh session for each request (two denied cards per session, never a denial of its own at
///   the time it is asked) from asking without end.
///
/// Times are the broker's wall clock in milliseconds, as for the breaker's counts. A key with no denial left in the
/// window is dropped when the next denial is recorded, so the table holds only what the window holds.
package struct VaultDenialCounts: Sendable, Equatable {
    package static let perSession = 2
    package static let perDevice = 4
    package static let deviceCeiling = 2 * perDevice

    private var sessions: [String: [Int64]] = [:]
    private var devices: [String: [Int64]] = [:]

    package init() {}

    package mutating func record(session: String, device: String, atMilliseconds now: Int64) {
        prune(atMilliseconds: now)
        sessions[session, default: []].append(now)
        devices[device, default: []].append(now)
    }

    package func count(session: String, atMilliseconds now: Int64) -> Int {
        Self.recent(sessions[session], atMilliseconds: now)
    }

    package func count(device: String, atMilliseconds now: Int64) -> Int {
        Self.recent(devices[device], atMilliseconds: now)
    }

    /// Whether no card is raised for `session` (on `device`) now.
    package func blocks(session: String, device: String, atMilliseconds now: Int64) -> Bool {
        let own = count(session: session, atMilliseconds: now)
        if own >= Self.perSession { return true }
        let onDevice = count(device: device, atMilliseconds: now)
        if onDevice >= Self.deviceCeiling { return true }
        return own >= 1 && onDevice >= Self.perDevice
    }

    /// The number of keys held (sessions and devices), for tests of the bound.
    package var keyCount: Int { sessions.count + devices.count }

    private mutating func prune(atMilliseconds now: Int64) {
        sessions = sessions.compactMapValues { Self.pruned($0, atMilliseconds: now) }
        devices = devices.compactMapValues { Self.pruned($0, atMilliseconds: now) }
    }

    private static func pruned(_ times: [Int64], atMilliseconds now: Int64) -> [Int64]? {
        let kept = times.filter { $0 > now - VaultBreaker.windowMilliseconds }
        return kept.isEmpty ? nil : kept
    }

    private static func recent(_ times: [Int64]?, atMilliseconds now: Int64) -> Int {
        (times ?? []).filter { $0 > now - VaultBreaker.windowMilliseconds }.count
    }
}
