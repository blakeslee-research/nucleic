import Foundation

// The broker's usage ledger (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.2.3, the paragraph after table B;
// table B, B8): the counts `VaultGrantEvaluator` steps 7 and 8 read (`VaultUsageSnapshot`).
//
// - A fill is counted at release (B10), so a refused fill uses no quota.
// - `inFlight` is held from B4 to the receipt by a reservation.
// - Concurrent fills are ordered by when they reserved: a fill sees the reservations made before its own as in flight,
//   and the earlier reservations that already passed B8 as fills about to be counted, so of two fills racing for the
//   last unit of `concurrent` or `perHour` the earlier one wins and the later one refuses (`busy`, `rateLimited`),
//   never both and never neither.
//
// Pure value; the broker owns one and passes the wall clock in. In memory: a restart of the host clears it, as the
// breaker.

package struct VaultUsageLedger: Sendable, Equatable {
    package static let hourMilliseconds: Int64 = 3_600_000
    package static let dayMilliseconds: Int64 = 86_400_000

    /// One fill between B4 and its receipt.
    package struct Reservation: Sendable, Hashable {
        package let sequence: UInt64
        package let entryID: UUID
    }

    private struct Held: Equatable {
        var entryID: UUID
        /// Passed B8: about to release, so it counts toward the rates of later reservations.
        var admitted: Bool
    }

    private var releases: [UUID: [Int64]] = [:]
    private var held: [UInt64: Held] = [:]
    private var nextSequence: UInt64 = 1

    package init() {}

    /// B4: a fill of `entryID` begins.
    package mutating func reserve(_ entryID: UUID) -> Reservation {
        let reservation = Reservation(sequence: nextSequence, entryID: entryID)
        nextSequence += 1
        held[reservation.sequence] = Held(entryID: entryID, admitted: false)
        return reservation
    }

    /// What B8 evaluates for `reservation`: releases of its entry in the last hour and day, plus earlier reservations of
    /// that entry that passed B8 and have not released yet; in flight, the earlier reservations of that entry still
    /// held. The reservation itself is never counted.
    package func snapshot(for reservation: Reservation, atMilliseconds now: Int64) -> VaultUsageSnapshot {
        let times = releases[reservation.entryID] ?? []
        let earlier = held.filter { $0.key < reservation.sequence && $0.value.entryID == reservation.entryID }
        let pending = earlier.values.filter(\.admitted).count
        return VaultUsageSnapshot(
            fillsLastHour: times.filter { $0 > now - Self.hourMilliseconds }.count + pending,
            fillsLastDay: times.filter { $0 > now - Self.dayMilliseconds }.count + pending,
            inFlight: earlier.count)
    }

    /// The reservation passed B8.
    package mutating func admit(_ reservation: Reservation) {
        held[reservation.sequence]?.admitted = true
    }

    /// B10: the fill is released (sealed and sent). Counted from now, whatever its receipt says.
    package mutating func recordRelease(_ reservation: Reservation, atMilliseconds now: Int64) {
        var times = (releases[reservation.entryID] ?? []).filter { $0 > now - Self.dayMilliseconds }
        times.append(now)
        releases[reservation.entryID] = times
        held[reservation.sequence]?.admitted = false
    }

    /// The fill ended (refused, or its receipt arrived): it is no longer in flight.
    package mutating func end(_ reservation: Reservation) {
        held[reservation.sequence] = nil
    }

    /// Fills of `entryID` in flight now (every reservation held).
    package func inFlight(_ entryID: UUID) -> Int {
        held.values.filter { $0.entryID == entryID }.count
    }
}
