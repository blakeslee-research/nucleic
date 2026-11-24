import Foundation
import HydrangeaMesh
import HydrangeaProtocol

// Device-local vault state (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.2 Storage, §6.1.3,
// §6.1.4 W2): the held record, the floor, the dismissed marker, the conflict item, recently-deleted
// copies, lease renewals and the audit head, each one `hydrangea.vault.local.*` item under service
// `VaultStorage.service`, never replicated. Every value is the `ProtocolJSON` encoding of its type.
// The active record stays V1's `hydrangea.vault.entry.<uuid>` item, holding the received bytes.
//
// A store failure is reported as a failure, never as absent or empty, as V1's entry store does.

// MARK: - Keys

package enum VaultLocalStateKey {
    package static let prefix = "hydrangea.vault.local."

    /// prefix + "held." + lowercase uuid.
    package static func held(_ id: UUID) -> String { prefix + "held." + text(id) }
    /// prefix + "floor." + uuid.
    package static func floor(_ id: UUID) -> String { prefix + "floor." + text(id) }
    /// prefix + "dismissed." + uuid.
    package static func dismissed(_ id: UUID) -> String { prefix + "dismissed." + text(id) }
    /// prefix + "conflict." + uuid.
    package static func conflict(_ id: UUID) -> String { prefix + "conflict." + text(id) }

    /// (V2-D10) One kept copy: prefix + "deleted." + uuid + "." + the first 16 bytes of
    /// SHA-256(canonicalBytes) as 32 lowercase hex characters. One item per distinct record.
    package static func deleted(_ id: UUID, canonicalBytes: Data) -> String {
        deletedPrefix(id) + digest(canonicalBytes)
    }

    /// (V2-D10) prefix + "deleted." + uuid + ".", the prefix every kept copy of the entry is
    /// listed under.
    package static func deletedPrefix(_ id: UUID) -> String { prefix + "deleted." + text(id) + "." }

    /// prefix + "lease." + uuid.
    package static func lease(_ id: UUID) -> String { prefix + "lease." + text(id) }

    /// The author's kept withdrawal stub: prefix + "withdrawal." + uuid + "." + the removed
    /// device's ID.
    package static func withdrawal(_ id: UUID, device: String) -> String {
        prefix + "withdrawal." + text(id) + "." + device
    }

    /// (Review fixes 2026-11-13, item 2) The entry's kept narrowing: prefix + "narrowing." + uuid. The policy of
    /// every record that left the meet while narrower in some field than what replaced it (an evicted sibling, a
    /// replaced or dismissed held record), met into one unsigned entry. It joins the meet until a record at least as
    /// narrow in every field becomes A, or the user confirms or authors on this device. Never sent, never expires.
    package static func narrowing(_ id: UUID) -> String { prefix + "narrowing." + text(id) }

    /// (V3, X4) An executor admitted on this device: prefix + "executor." + the executor ID. The value is the
    /// record's fingerprint. IDs are lowercase UUIDs (the registry refuses any other), so no ID can name another's item.
    package static func executor(_ id: String) -> String { prefix + "executor." + id }

    /// (V3, X5) An executor revoked on this device: prefix + "executor.revoked." + the executor ID. Never admitted again.
    package static func executorRevoked(_ id: String) -> String { prefix + "executor.revoked." + id }

    package static let auditHead = "hydrangea.vault.local.audit.head"

    static let heldPrefix = prefix + "held."
    static let conflictPrefix = prefix + "conflict."
    static let deletedAllPrefix = prefix + "deleted."
    static let withdrawalPrefix = prefix + "withdrawal."

    private static func text(_ id: UUID) -> String { id.uuidString.lowercased() }

    /// The first 16 bytes of SHA-256 as 32 lowercase hex characters. `DeviceIdentity.hostID`
    /// is the full SHA-256 in lowercase hex of any bytes; this module links no hash library of
    /// its own.
    static func digest(_ bytes: Data) -> String {
        String(DeviceIdentity.hostID(ofStaticKey: bytes).prefix(32))
    }
}

// MARK: - Values

/// An order below or at which arrivals are ignored (a floor), or a dismissed held record's order.
/// Never expires.
package struct VaultFloor: Sendable, Codable, Equatable {
    package enum Reason: String, Sendable, Codable {
        case withdrawn, deleted, dismissed
    }

    package var order: VaultOrder
    package var reason: Reason
    package var atMilliseconds: Int64

    package init(order: VaultOrder, reason: Reason, atMilliseconds: Int64) {
        self.order = order
        self.reason = reason
        self.atMilliseconds = atMilliseconds
    }
}

/// Held, conflict and recently-deleted items. Its descriptions are redacted like `VaultEntry`'s.
package struct VaultParkedRecord: Sendable, Codable, Equatable {
    /// The record's bytes exactly as received.
    package var canonicalBytes: Data
    package var fromDeviceID: String
    package var atMilliseconds: Int64
    /// Conflict and deleted: at + 30 days; held: nil.
    package var expiresAtMilliseconds: Int64?
    /// `VaultPolicyField` raw values, sorted.
    package var fields: [String]
    /// (V3, table P3 of §6.2.3) Held items only: why the record is held, `VaultHeldReason` raw values in table P3's
    /// order. Local state only, never sent. nil (an item V2 wrote, and every conflict, deleted or narrowing item) reads
    /// as `[]`; left out of the encoding when nil, so V2's items keep their bytes.
    package var heldFor: [String]?
    /// (V3, rule E; review fix R2 of 2026-11-14) Held items only: `true` when the record's author was a trusted Mac
    /// (rule K: `memberMac`) as this device pinned it when the record was held. Local state only, never sent. Never
    /// `false`: nil (every other author, an item written before this field, and every conflict, deleted or narrowing
    /// item) is left out of the encoding, so those items keep their bytes. Without it, a held record lends its content
    /// only while that content does not rotate against the active record in force now.
    package var heldFromTrustedMac: Bool?
    /// (V2-D10; review fix of 2026-11-14) Recently-deleted copies only: `true` when the copy is of a HELD record, a
    /// record authored by a device the hold exists to distrust, that a write displaced. `VaultLocalStore.putDeleted`
    /// keeps at most `maxHeldDerivedPerEntry` such copies per entry and evicts the oldest of them first, so a stream
    /// of held rotations can never fill the slots a person's own previous records need. Local state only, never
    /// sent. Never `false`: nil (a copy of an active record or of a Mac's own record, and every copy written before
    /// this field existed) is left out of the encoding, so those items keep their bytes and read as not held-derived.
    package var fromHeld: Bool?

    package init(
        canonicalBytes: Data, fromDeviceID: String, atMilliseconds: Int64,
        expiresAtMilliseconds: Int64?, fields: [String], heldFor: [String]? = nil,
        heldFromTrustedMac: Bool? = nil, fromHeld: Bool? = nil
    ) {
        self.canonicalBytes = canonicalBytes
        self.fromDeviceID = fromDeviceID
        self.atMilliseconds = atMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.fields = fields
        self.heldFor = heldFor
        self.heldFromTrustedMac = heldFromTrustedMac
        self.fromHeld = fromHeld
    }

    /// Whether this is a recently-deleted copy of a held record (`fromHeld`); nil reads as not.
    var isHeldDerived: Bool { fromHeld == true }

    /// Whether the item is past its expiry at `nowMilliseconds` (never, without one).
    func isExpired(at nowMilliseconds: Int64) -> Bool {
        guard let expiresAtMilliseconds else { return false }
        return expiresAtMilliseconds <= nowMilliseconds
    }
}

extension VaultParkedRecord: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    package var description: String {
        "VaultParkedRecord(\(canonicalBytes.count) bytes, at: \(atMilliseconds))"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(
            self, children: ["bytes": canonicalBytes.count, "at": atMilliseconds],
            displayStyle: .struct)
    }
}

/// A local lease renewal for one version of an entry (V2-D1; V4's transport writes it).
package struct VaultLeaseRenewal: Sendable, Codable, Equatable {
    package var version: UInt64
    package var expiresAt: Date
    package var renewedBy: String

    package init(version: UInt64, expiresAt: Date, renewedBy: String) {
        self.version = version
        self.expiresAt = expiresAt
        self.renewedBy = renewedBy
    }
}

package enum VaultLocalStateError: Error, Sendable, Equatable {
    case storeFailed(account: String)
    case undecodable(account: String)
}

// MARK: - Store

/// The vault's local state over a secret store. No cache: every call goes to the store.
package struct VaultLocalStore: Sendable {
    package static let retentionMilliseconds: Int64 = 30 * 86_400_000
    /// (V2-D10) At most this many unexpired recently-deleted copies per entry; the oldest win.
    package static let maxDeletedPerEntry = 8
    /// (Review fix of 2026-11-14) At most this many unexpired copies of HELD records (`VaultParkedRecord.fromHeld`)
    /// per entry; a third evicts the oldest of them.
    package static let maxHeldDerivedPerEntry = 2

    private let store: any EnumerableSecretStore

    package init(store: any EnumerableSecretStore) {
        self.store = store
    }

    /// A, H, F, Dm and the sibling of one entry. Throws when an item cannot be read or decoded,
    /// so a caller never mistakes an unreadable state for an empty one.
    package func view(_ id: UUID) throws(VaultLocalStateError) -> VaultLocalView {
        let active = try record(at: VaultStorage.account(for: id), id: id)
        var held: VaultStoredRecord? = nil
        if let parked = try parkedItem(VaultLocalStateKey.held(id)) {
            held = try record(parked.canonicalBytes, account: VaultLocalStateKey.held(id), id: id)
        }
        let floor = try decodedItem(VaultFloor.self, VaultLocalStateKey.floor(id))
        let dismissed = try decodedItem(VaultFloor.self, VaultLocalStateKey.dismissed(id))
        var sibling: VaultStoredRecord? = nil
        if let active, let parked = try parkedItem(VaultLocalStateKey.conflict(id)) {
            let conflict = try record(
                parked.canonicalBytes, account: VaultLocalStateKey.conflict(id), id: id)
            if conflict.entry.version == active.entry.version { sibling = conflict }
        }
        var narrowing: VaultEntry? = nil
        if let parked = try parkedItem(VaultLocalStateKey.narrowing(id)) {
            narrowing = try record(
                parked.canonicalBytes, account: VaultLocalStateKey.narrowing(id), id: id
            ).entry
        }
        return VaultLocalView(
            active: active, held: held, floor: floor, dismissed: dismissed, sibling: sibling,
            narrowing: narrowing)
    }

    /// The ids with an active or a held record, sorted by their lowercase text.
    package func entryIDs() throws(VaultLocalStateError) -> [UUID] {
        var ids = Set<UUID>()
        for account in try accounts(VaultStorage.entryAccountPrefix) {
            if let id = VaultStorage.entryID(fromAccount: account) { ids.insert(id) }
        }
        for account in try accounts(VaultLocalStateKey.heldPrefix) {
            let suffix = String(account.dropFirst(VaultLocalStateKey.heldPrefix.count))
            if let id = VaultStorage.parseLowercaseUUID(suffix) { ids.insert(id) }
        }
        return ids.sorted { $0.uuidString.lowercased() < $1.uuidString.lowercased() }
    }

    /// Writes the record's received bytes, unchanged, as the entry's active item. Refuses
    /// (`undecodable`) bytes that do not decode to an entry with this id, so nothing but a record
    /// the classifier accepted can sit there.
    package func putActive(_ record: VaultStoredRecord) throws(VaultLocalStateError) {
        let account = VaultStorage.account(for: record.entry.id)
        _ = try self.record(record.canonicalBytes, account: account, id: record.entry.id)
        try writeItem(account, record.canonicalBytes)
    }

    package func removeActive(_ id: UUID) throws(VaultLocalStateError) {
        try removeItem(VaultStorage.account(for: id))
    }

    package func putHeld(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError) {
        try putEncoded(parked, VaultLocalStateKey.held(id))
    }

    package func removeHeld(_ id: UUID) throws(VaultLocalStateError) {
        try removeItem(VaultLocalStateKey.held(id))
    }

    package func putFloor(_ floor: VaultFloor, for id: UUID) throws(VaultLocalStateError) {
        try putEncoded(floor, VaultLocalStateKey.floor(id))
    }

    package func putDismissed(_ marker: VaultFloor, for id: UUID) throws(VaultLocalStateError) {
        try putEncoded(marker, VaultLocalStateKey.dismissed(id))
    }

    package func putConflict(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError) {
        try putEncoded(parked, VaultLocalStateKey.conflict(id))
    }

    package func removeConflict(_ id: UUID) throws(VaultLocalStateError) {
        try removeItem(VaultLocalStateKey.conflict(id))
    }

    /// (Review fixes 2026-11-13, item 2) Writes the entry's kept narrowing (`VaultLocalStateKey.narrowing`): the
    /// unsigned policy entry's canonical encoding, never validated (a meet may leave an empty list).
    package func putNarrowing(
        _ policy: VaultEntry, atMilliseconds: Int64
    ) throws(VaultLocalStateError) {
        let account = VaultLocalStateKey.narrowing(policy.id)
        let bytes: Data
        do throws(VaultEntryEncodingError) {
            bytes = try VaultEntryCodec.encodeCanonical(policy)
        } catch {
            throw .storeFailed(account: account)
        }
        try putEncoded(
            VaultParkedRecord(
                canonicalBytes: bytes, fromDeviceID: "", atMilliseconds: atMilliseconds,
                expiresAtMilliseconds: nil, fields: []),
            account)
    }

    package func removeNarrowing(_ id: UUID) throws(VaultLocalStateError) {
        try removeItem(VaultLocalStateKey.narrowing(id))
    }

    /// What `keepDeleted` did: whether the copy is now kept, how many held-derived copies it evicted to make room, and
    /// (review fix of 2026-11-14) how many evictions it tried and could not do: the copy is kept all the same, and
    /// the unexpired copies may exceed the cap by those until a later keep removes them.
    package struct DeletedKeep: Sendable, Equatable {
        package var kept: Bool
        package var evicted: Int
        package var evictionsFailed: Int = 0
    }

    /// (V2-D10) Keeps one copy at `deleted(id, canonicalBytes: parked.canonicalBytes)`. true when
    /// kept or already kept and unexpired (the first expiry stands); false, writing and evicting
    /// nothing, when no room can be made (below). (Review fixes 2026-11-13, item 12) A copy of the same bytes
    /// that has expired but not yet been purged is not "already kept": it is written again with the
    /// new expiry (within the cap), so a re-kept copy cannot vanish at the next purge.
    ///
    /// (Review fix of 2026-11-14) A copy of a HELD record (`parked.fromHeld`) is authored by a device the hold
    /// distrusts, so such copies are capped and are the only ones ever evicted:
    /// - At most `maxHeldDerivedPerEntry` (2) unexpired held-derived copies per entry; a third evicts the OLDEST
    ///   held-derived copy (ties by account name), so the newest two stay.
    /// - A copy that is not held-derived (an active record, or a Mac's own) is never refused because of held-derived
    ///   copies: with `maxDeletedPerEntry` taken, the oldest held-derived copy makes room.
    /// - Among copies that are not held-derived the rule is unchanged: with `maxDeletedPerEntry` taken and none of
    ///   them held-derived, a new copy is refused; the oldest is never evicted. A held-derived copy never evicts a
    ///   copy that is not held-derived either: with the slots all taken by those, it is refused.
    /// - Same bytes already kept and unexpired: true, the stored copy and its first expiry stand. The one change: a
    ///   copy that is not held-derived arriving for bytes kept as held-derived clears the tag (the record has since
    ///   been an active record, and its copy is now one a person needs), so it can no longer be evicted.
    ///
    /// Returns true when kept or already kept; false when refused (nothing written, nothing evicted). A failed
    /// eviction after the copy was written does not throw (`DeletedKeep.evictionsFailed`); a failed write does.
    @discardableResult
    package func putDeleted(
        _ parked: VaultParkedRecord, for id: UUID
    ) throws(VaultLocalStateError) -> Bool {
        try keepDeleted(parked, for: id).kept
    }

    /// `putDeleted`, also reporting how many held-derived copies it evicted, so the caller can log it.
    package func keepDeleted(
        _ parked: VaultParkedRecord, for id: UUID
    ) throws(VaultLocalStateError) -> DeletedKeep {
        let account = VaultLocalStateKey.deleted(id, canonicalBytes: parked.canonicalBytes)
        if let existing = try parkedItem(account), !existing.isExpired(at: parked.atMilliseconds) {
            if existing.isHeldDerived, !parked.isHeldDerived {
                var cleared = existing
                cleared.fromHeld = nil
                try putEncoded(cleared, account)
            }
            return DeletedKeep(kept: true, evicted: 0)
        }
        let others = try deletedItems(id).filter {
            $0.account != account && !$0.parked.isExpired(at: parked.atMilliseconds)
        }
        let heldDerived = others.filter { $0.parked.isHeldDerived }.sorted {
            ($0.parked.atMilliseconds, $0.account) < ($1.parked.atMilliseconds, $1.account)
        }
        // How many held-derived copies must go for the new one to fit: below the total cap, and for a held-derived
        // copy also below the held-derived cap.
        var evictions = max(0, others.count - (Self.maxDeletedPerEntry - 1))
        if parked.isHeldDerived {
            evictions = max(evictions, heldDerived.count - (Self.maxHeldDerivedPerEntry - 1))
        }
        guard evictions <= heldDerived.count else { return DeletedKeep(kept: false, evicted: 0) }
        // The new copy lands first: a store failure then loses nothing. A failed WRITE throws, with nothing evicted.
        try putEncoded(parked, account)
        // (Review fix of 2026-11-14) Once the copy is stored, a failed eviction does not undo or fail the keep: the
        // copy is stored, and the caller must not abandon the rest of its writes (or fail a commit or a deletion)
        // because one old copy cannot be removed, nor may that copy block every later rotation of the entry. The
        // count of unexpired copies may then exceed the cap by the ones left; the next keep tries them again (they
        // are the oldest held-derived copies, so they come first).
        var evicted = 0
        var failed = 0
        for item in heldDerived.prefix(evictions) {
            do throws(VaultLocalStateError) {
                try removeItem(item.account)
                evicted += 1
            } catch {
                failed += 1
            }
        }
        return DeletedKeep(kept: true, evicted: evicted, evictionsFailed: failed)
    }

    /// (Review fixes 2026-11-13, item 12) Removes the author's kept withdrawal stub for `device`.
    package func removeWithdrawal(_ id: UUID, device: String) throws(VaultLocalStateError) {
        try removeItem(VaultLocalStateKey.withdrawal(id, device: device))
    }

    /// (Review fixes 2026-11-13, item 12) The entries for which a withdrawal stub is kept for `device`.
    package func withdrawalEntryIDs(device: String) throws(VaultLocalStateError) -> [UUID] {
        var ids: [UUID] = []
        for account in try accounts(VaultLocalStateKey.withdrawalPrefix) {
            guard let parts = Self.withdrawalParts(account), parts.device.utf8.elementsEqual(device.utf8)
            else { continue }
            ids.append(parts.id)
        }
        return ids
    }

    /// `prefix + "withdrawal." + uuid + "." + device` split into its id and device; nil otherwise.
    static func withdrawalParts(_ account: String) -> (id: UUID, device: String)? {
        let suffix = Array(account.utf8.dropFirst(VaultLocalStateKey.withdrawalPrefix.utf8.count))
        // 36 characters of lowercase uuid, a dot, then the device ID (not empty).
        guard suffix.count > 37, suffix[36] == UInt8(ascii: ".") else { return nil }
        guard let id = VaultStorage.parseLowercaseUUID(String(decoding: suffix[0..<36], as: UTF8.self))
        else { return nil }
        return (id, String(decoding: suffix[37...], as: UTF8.self))
    }

    /// (V2-D10) The entry's unexpired kept copies, oldest first (ties by account name).
    package func deleted(
        _ id: UUID, nowMilliseconds: Int64
    ) throws(VaultLocalStateError) -> [VaultParkedRecord] {
        try deletedItems(id)
            .filter { !$0.parked.isExpired(at: nowMilliseconds) }
            .sorted {
                ($0.parked.atMilliseconds, $0.account) < ($1.parked.atMilliseconds, $1.account)
            }
            .map { $0.parked }
    }

    package func lease(for id: UUID) throws(VaultLocalStateError) -> VaultLeaseRenewal? {
        try decodedItem(VaultLeaseRenewal.self, VaultLocalStateKey.lease(id))
    }

    /// Removes conflict, deleted and withdrawal-stub items past `expiresAtMilliseconds`; returns how many. A
    /// conflict item holding a record with A's version is A's sibling and is kept whatever its
    /// expiry (§6.1.3, the note under table O). An item that does not decode is left in place.
    package func purgeExpired(nowMilliseconds: Int64) throws(VaultLocalStateError) -> Int {
        var removed = 0
        for account in try accounts(VaultLocalStateKey.conflictPrefix) {
            let suffix = String(account.dropFirst(VaultLocalStateKey.conflictPrefix.count))
            guard let id = VaultStorage.parseLowercaseUUID(suffix),
                let parked = try? parkedItem(account), parked.isExpired(at: nowMilliseconds)
            else { continue }
            if let currentVersion = try activeVersion(id),
                let conflict = try? VaultEntryCodec.decode(parked.canonicalBytes),
                conflict.version == currentVersion
            {
                continue
            }
            try removeItem(account)
            removed += 1
        }
        for account in try accounts(VaultLocalStateKey.deletedAllPrefix) {
            guard let parked = try? parkedItem(account), parked.isExpired(at: nowMilliseconds)
            else { continue }
            try removeItem(account)
            removed += 1
        }
        // (Review fixes 2026-11-13, item 12) Withdrawal stubs past their 30 days, and the empty items an earlier
        // build wrote in place of an expired stub.
        for account in try accounts(VaultLocalStateKey.withdrawalPrefix) {
            guard let data = try readItem(account) else { continue }
            if !data.isEmpty {
                guard let parked = try? ProtocolJSON.decode(VaultParkedRecord.self, from: data),
                    parked.isExpired(at: nowMilliseconds)
                else { continue }
            }
            try removeItem(account)
            removed += 1
        }
        return removed
    }

    /// The raw bytes of one item under `VaultStorage.service`; nil when absent.
    package func readItem(_ account: String) throws(VaultLocalStateError) -> Data? {
        switch store.readSecret(service: VaultStorage.service, account: account) {
        case .absent: return nil
        case .present(let data): return data
        case .failure: throw .storeFailed(account: account)
        }
    }

    package func writeItem(_ account: String, _ data: Data) throws(VaultLocalStateError) {
        if case .failure = store.writeSecret(service: VaultStorage.service, account: account, data: data) {
            throw .storeFailed(account: account)
        }
    }

    // MARK: Helpers

    private func removeItem(_ account: String) throws(VaultLocalStateError) {
        if case .failure = store.removeSecret(service: VaultStorage.service, account: account) {
            throw .storeFailed(account: account)
        }
    }

    private func accounts(_ prefix: String) throws(VaultLocalStateError) -> [String] {
        switch store.listAccounts(service: VaultStorage.service, accountPrefix: prefix) {
        case .success(let accounts): return accounts
        case .failure: throw .storeFailed(account: prefix)
        }
    }

    private func putEncoded<T: Encodable>(_ value: T, _ account: String) throws(VaultLocalStateError) {
        let data: Data
        do {
            data = try ProtocolJSON.encode(value)
        } catch {
            throw .storeFailed(account: account)
        }
        try writeItem(account, data)
    }

    private func decodedItem<T: Decodable>(
        _ type: T.Type, _ account: String
    ) throws(VaultLocalStateError) -> T? {
        guard let data = try readItem(account) else { return nil }
        do {
            return try ProtocolJSON.decode(type, from: data)
        } catch {
            throw .undecodable(account: account)
        }
    }

    private func parkedItem(_ account: String) throws(VaultLocalStateError) -> VaultParkedRecord? {
        try decodedItem(VaultParkedRecord.self, account)
    }

    /// The record stored at `account` (the active item), or nil when absent.
    private func record(at account: String, id: UUID) throws(VaultLocalStateError) -> VaultStoredRecord? {
        guard let data = try readItem(account) else { return nil }
        return try record(data, account: account, id: id)
    }

    /// Decodes stored record bytes, which must name `id`. The bytes are kept as they are.
    private func record(
        _ bytes: Data, account: String, id: UUID
    ) throws(VaultLocalStateError) -> VaultStoredRecord {
        let entry: VaultEntry
        do throws(VaultEntryDecodingError) {
            entry = try VaultEntryCodec.decode(bytes)
        } catch {
            throw .undecodable(account: account)
        }
        guard entry.id == id else { throw .undecodable(account: account) }
        return VaultStoredRecord(entry: entry, canonicalBytes: bytes)
    }

    private func activeVersion(_ id: UUID) throws(VaultLocalStateError) -> UInt64? {
        guard let data = try readItem(VaultStorage.account(for: id)) else { return nil }
        return try? VaultEntryCodec.decode(data).version
    }

    private func deletedItems(
        _ id: UUID
    ) throws(VaultLocalStateError) -> [(account: String, parked: VaultParkedRecord)] {
        var items: [(account: String, parked: VaultParkedRecord)] = []
        for account in try accounts(VaultLocalStateKey.deletedPrefix(id)) {
            guard let parked = try parkedItem(account) else { continue }
            items.append((account, parked))
        }
        return items
    }
}
