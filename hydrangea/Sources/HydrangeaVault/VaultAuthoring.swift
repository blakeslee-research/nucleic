import Foundation
import HydrangeaProtocol

/// Why `VaultAuthoring` refused to build a record.
package enum VaultAuthoringError: Error, Sendable, Equatable {
    /// (Review fixes 2026-11-13, item 6) The held record is not the one the user confirmed: another replaced it.
    case heldChanged
}

/// Authoring vault records on this device (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.5 W4 step 3).
///
/// V2 has no production author (V2-D4): tests call this, and V4's CLI and V7's Mac UI will, adding local
/// authentication on a Mac. Every record it makes is signed with this device's identity key under the entry domain
/// (the withdrawal stub under the withdrawal domain), and carries a hybrid-clock successor of the clock it replaces, so
/// a new version never orders below its predecessor by clock. Committing and sending is `VaultReplicator`'s
/// (`commitAuthored`, `commitWithdrawal`); this type only builds records.
package struct VaultAuthoring: Sendable {
    package let deviceID: String
    private let sign: @Sendable (Data) throws -> Data
    private let nowMilliseconds: @Sendable () -> Int64

    package init(
        deviceID: String,
        sign: @escaping @Sendable (Data) throws -> Data,
        nowMilliseconds: @escaping @Sendable () -> Int64 = VaultReplicator.wallMilliseconds
    ) {
        self.deviceID = deviceID
        self.sign = sign
        self.nowMilliseconds = nowMilliseconds
    }

    /// A new entry at version 1, with this device's clock, `lineage` now, signed.
    package func create(_ draft: VaultEntry) throws -> VaultEntry {
        var entry = draft
        let now = nowMilliseconds()
        entry.version = 1
        entry.clock = VaultEntryClock(ms: now, counter: 0, deviceID: deviceID)
        entry.lineage = VaultReplicationRecord.date(milliseconds: now)
        entry.history = []
        entry.authoredBy = nil
        return try signed(entry, domain: .entry)
    }

    /// The next version of `current` after `change`: version + 1; a fresh hybrid clock with this device's ID, the
    /// successor of `current`'s clock and of `heldClock` when one is given; when the secret changed, `lineage` set to
    /// now and the previous secret moved into `history` (at most two, none older than 30 days); signed.
    package func newVersion(
        of current: VaultEntry, heldClock: VaultEntryClock? = nil, _ change: (inout VaultEntry) -> Void
    ) throws -> VaultEntry {
        var entry = current
        change(&entry)
        let now = nowMilliseconds()
        entry.version = current.version + 1
        entry.clock = successor(of: [current.clock, heldClock].compactMap { $0 }, now: now)
        if entry.secret != current.secret {
            entry.lineage = VaultReplicationRecord.date(milliseconds: now)
            let replaced = VaultHistoryItem(
                secret: current.secret, lineage: current.lineage,
                replacedAt: VaultReplicationRecord.date(milliseconds: now))
            let cutoff = VaultReplicationRecord.date(milliseconds: now - VaultLocalStore.retentionMilliseconds)
            entry.history = Array(([replaced] + current.history.filter { $0.replacedAt >= cutoff })
                .prefix(VaultHistoryItem.maxCount))
        }
        entry.authoredBy = nil
        return try signed(entry, domain: .entry)
    }

    /// Table L, a Mac's confirm: H re-signed as version `max(A, H).version + 1`, authored by this device with its own
    /// clock (the successor of both). Unless the user confirmed H's `delivery` widening (`confirmingDelivery`), `delivery`
    /// is the meet of A's and H's (review fixes 2026-11-13, item 9): the devices in both, each `autoAccept` the AND, so a
    /// device or `autoAccept` another author added does not ride a confirm of another field, and a device H removed is
    /// not put back. (Item 6) Throws `VaultAuthoringError.heldChanged` when `held` is not the record at `expecting`, the
    /// order the user was shown.
    package func confirmed(
        active: VaultEntry?, held: VaultEntry, expecting: VaultOrder, confirmingDelivery: Bool
    ) throws -> VaultEntry {
        guard VaultOrder(held) == expecting else { throw VaultAuthoringError.heldChanged }
        var entry = held
        let now = nowMilliseconds()
        entry.version = max(active?.version ?? 0, held.version) + 1
        entry.clock = successor(of: [active?.clock, held.clock].compactMap { $0 }, now: now)
        if !confirmingDelivery, let active {
            entry.delivery = Self.deliveryMeet(active.delivery, held.delivery)
        }
        entry.authoredBy = nil
        return try signed(entry, domain: .entry)
    }

    /// The devices in both deliveries, in `a`'s order, each `autoAccept` true only when true in both.
    static func deliveryMeet(_ a: [VaultDelivery], _ b: [VaultDelivery]) -> [VaultDelivery] {
        a.compactMap { mine in
            let theirs = b.filter { $0.deviceID.utf8.elementsEqual(mine.deviceID.utf8) }
            guard !theirs.isEmpty else { return nil }
            return VaultDelivery(deviceID: mine.deviceID, autoAccept: mine.autoAccept && theirs.allSatisfy(\.autoAccept))
        }
    }

    /// The withdrawal of `device` from `current` (§3.3, §6.1.1 item 3): `newVersion` is the next version with the
    /// device removed from `delivery`, signed under the entry domain, for every other holder; `stub` has the same
    /// version and clock, the secret's value emptied under its own field, `username`, `totp` and `history` cleared,
    /// signed under the withdrawal domain, and is sealed only to the removed device.
    package func withdrawal(
        of current: VaultEntry, removing device: String, heldClock: VaultEntryClock? = nil
    ) throws -> (newVersion: VaultEntry, stub: VaultEntry) {
        var next = current
        let now = nowMilliseconds()
        next.version = current.version + 1
        next.clock = successor(of: [current.clock, heldClock].compactMap { $0 }, now: now)
        next.delivery.removeAll { $0.deviceID == device }
        next.authoredBy = nil
        var stub = next
        stub.secret = VaultSecret(field: current.secret.field, value: "")
        stub.username = nil
        stub.totp = nil
        stub.history = []
        return (try signed(next, domain: .entry), try signed(stub, domain: .withdrawal))
    }

    /// A local deletion (row T1): a tombstone for the entry's kind, dated now, from this device.
    package func deletion(of id: UUID) -> CredentialTombstone {
        CredentialTombstone(
            kind: .vaultEntry(id), deletedAt: VaultReplicationRecord.date(milliseconds: nowMilliseconds()),
            originDeviceID: deviceID)
    }

    /// The hybrid-clock successor of every clock in `clocks`: `ms` = max(now, their newest `ms`), the counter advanced
    /// when that millisecond repeats, this device's ID. (Review fixes 2026-11-13, item 3) It rolls over as
    /// `SharedStateClockSource.tick` does: a counter at `SharedStateClock.maxCounter` (or a malformed one above it) moves
    /// to the next millisecond with counter 0, so a stamp at the largest counter cannot make every successor invalid.
    /// It orders after every clock given whatever their devices: the newest by `(ms, counter)` decides, never the
    /// device tiebreak, so a successor never lands below a clock that shares its millisecond and counter.
    package func successor(of clocks: [VaultEntryClock], now: Int64) -> VaultEntryClock {
        guard let newest = clocks.max(by: { ($0.ms, $0.counter) < ($1.ms, $1.counter) }) else {
            return VaultEntryClock(ms: now, counter: 0, deviceID: deviceID)
        }
        if now > newest.ms { return VaultEntryClock(ms: now, counter: 0, deviceID: deviceID) }
        if newest.counter >= 0, newest.counter < SharedStateClock.maxCounter {
            return VaultEntryClock(ms: newest.ms, counter: newest.counter + 1, deviceID: deviceID)
        }
        let (next, overflow) = newest.ms.addingReportingOverflow(1)
        return VaultEntryClock(ms: overflow ? newest.ms : next, counter: 0, deviceID: deviceID)
    }

    private func signed(_ entry: VaultEntry, domain: VaultAuthorship.Domain) throws -> VaultEntry {
        try VaultAuthorship.sign(entry, domain: domain, deviceID: deviceID, with: sign)
    }
}
