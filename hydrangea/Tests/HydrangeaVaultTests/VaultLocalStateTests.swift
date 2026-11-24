import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Device-local vault state: key names, value formats, round trips, purge, and the
// recently-deleted copies of V2-D10 (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.4 W2).

private typealias F = VaultArrivalFixture

@Suite("vault local state")
struct VaultLocalStateTests {
    let id = VaultArrivalFixture.entryID
    let day: Int64 = 86_400_000

    func record(_ version: UInt64, ms: Int64 = 0, _ edit: (inout VaultEntry) -> Void = { _ in }) throws -> VaultStoredRecord {
        let entry = try F.signed(
            F.entry(version: version, author: F.macAuthor, msOffset: ms, delivery: F.standardDelivery(author: F.macAuthor), edit),
            by: F.macAuthor)
        return try F.stored(entry, at: F.receiverMac)
    }

    func parked(_ record: VaultStoredRecord, at: Int64, expires: Bool = true) -> VaultParkedRecord {
        VaultParkedRecord(
            canonicalBytes: record.canonicalBytes, fromDeviceID: "mac-author", atMilliseconds: at,
            expiresAtMilliseconds: expires ? at + VaultLocalStore.retentionMilliseconds : nil, fields: [])
    }

    // MARK: Keys

    @Test("key names")
    func keys() {
        let uuid = "0b5e3c2a-7d41-4f6e-9a10-000000000100"
        #expect(VaultLocalStateKey.prefix == "hydrangea.vault.local.")
        #expect(VaultLocalStateKey.held(id) == "hydrangea.vault.local.held." + uuid)
        #expect(VaultLocalStateKey.floor(id) == "hydrangea.vault.local.floor." + uuid)
        #expect(VaultLocalStateKey.dismissed(id) == "hydrangea.vault.local.dismissed." + uuid)
        #expect(VaultLocalStateKey.conflict(id) == "hydrangea.vault.local.conflict." + uuid)
        #expect(VaultLocalStateKey.lease(id) == "hydrangea.vault.local.lease." + uuid)
        #expect(VaultLocalStateKey.deletedPrefix(id) == "hydrangea.vault.local.deleted." + uuid + ".")
        #expect(VaultLocalStateKey.withdrawal(id, device: "receiver-daemon") == "hydrangea.vault.local.withdrawal." + uuid + ".receiver-daemon")
        #expect(VaultLocalStateKey.auditHead == "hydrangea.vault.local.audit.head")
        // The first 16 bytes of SHA-256, as 32 lowercase hex characters (FIPS 180-2 vectors).
        #expect(VaultLocalStateKey.deleted(id, canonicalBytes: Data()) == VaultLocalStateKey.deletedPrefix(id) + "e3b0c44298fc1c149afbf4c8996fb924")
        #expect(VaultLocalStateKey.deleted(id, canonicalBytes: Data("abc".utf8)) == VaultLocalStateKey.deletedPrefix(id) + "ba7816bf8f01cfea414140de5dae2223")
        // No local key collides with V1's entry accounts.
        #expect(!VaultLocalStateKey.held(id).hasPrefix(VaultStorage.entryAccountPrefix))
    }

    // MARK: Round trips

    @Test("putActive stores the received bytes exactly, under V1's entry account and service")
    func putActiveExactBytes() throws {
        let backing = VaultCountingSecretStore()
        let store = VaultLocalStore(store: backing)
        var withUnknown = F.entry(version: 1, author: F.macAuthor, delivery: F.standardDelivery(author: F.macAuthor))
        withUnknown.unknownFields["fixtureFuture"] = .unsigned(9_007_199_254_740_993)
        let arrival = try F.arrival(try F.signed(withUnknown, by: F.macAuthor), to: F.receiverMac)
        let record = VaultStoredRecord(entry: arrival.entry, canonicalBytes: arrival.canonicalBytes)
        try store.putActive(record)
        let account = VaultStorage.account(for: id)
        #expect(backing.raw(account: account) == arrival.canonicalBytes)
        #expect(backing.service(of: account) == .some(VaultStorage.service))
        #expect(try store.view(id).active?.canonicalBytes == arrival.canonicalBytes)
        // V1's store reads it.
        guard case .present(let entry) = VaultEntryStore(store: backing).get(id) else {
            Issue.record("V1's store cannot read the active item")
            return
        }
        #expect(entry.authoredBy == arrival.entry.authoredBy)
    }

    @Test("putActive refuses bytes that are not a record of that id")
    func putActiveRefusesForeignBytes() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let good = try record(1)
        let mislabelled = VaultStoredRecord(entry: try record(1, { $0.id = VaultTestData.uuid(5) }).entry, canonicalBytes: good.canonicalBytes)
        #expect(throws: VaultLocalStateError.self) { try store.putActive(mislabelled) }
        let garbage = VaultStoredRecord(entry: good.entry, canonicalBytes: Data("{}".utf8))
        #expect(throws: VaultLocalStateError.self) { try store.putActive(garbage) }
    }

    @Test("held, floor, dismissed, conflict and lease round-trip through ProtocolJSON")
    func roundTrips() throws {
        let backing = VaultCountingSecretStore()
        let store = VaultLocalStore(store: backing)
        let a = try record(2, ms: 2000)
        let h = try record(3, ms: 3000) { $0.grant.mode = .standing }
        let sibling = try record(2, ms: 1000) { $0.grant.mode = .disabled }
        let floor = VaultFloor(order: VaultOrder(version: 1, clock: a.entry.clock), reason: .withdrawn, atMilliseconds: 5)
        let dismissed = VaultFloor(order: h.order, reason: .dismissed, atMilliseconds: 6)
        try store.putActive(a)
        try store.putHeld(VaultParkedRecord(canonicalBytes: h.canonicalBytes, fromDeviceID: "daemon-author", atMilliseconds: 7, expiresAtMilliseconds: nil, fields: ["grantMode"]), for: id)
        try store.putFloor(floor, for: id)
        try store.putDismissed(dismissed, for: id)
        try store.putConflict(parked(sibling, at: 8), for: id)

        let view = try store.view(id)
        #expect(view.active == a)
        #expect(view.held == h)
        #expect(view.floor == floor)
        #expect(view.dismissed == dismissed)
        #expect(view.sibling == sibling)

        // Every value is the ProtocolJSON encoding of its type.
        let heldBytes = try #require(backing.raw(account: VaultLocalStateKey.held(id)))
        let decoded = try ProtocolJSON.decode(VaultParkedRecord.self, from: heldBytes)
        #expect(decoded.canonicalBytes == h.canonicalBytes)
        #expect(decoded.fields == ["grantMode"])
        #expect(decoded.expiresAtMilliseconds == nil)
        #expect(try ProtocolJSON.decode(VaultFloor.self, from: try #require(backing.raw(account: VaultLocalStateKey.floor(id)))) == floor)

        // The conflict item is the sibling only while A keeps its version.
        try store.removeConflict(id)
        try store.putConflict(parked(try record(1), at: 8), for: id)
        #expect(try store.view(id).sibling == nil)

        try store.removeHeld(id)
        try store.removeActive(id)
        let after = try store.view(id)
        #expect(after.active == nil)
        #expect(after.held == nil)
        #expect(after.floor == floor)

        let renewal = VaultLeaseRenewal(version: 2, expiresAt: VaultTestData.date(800_000_000), renewedBy: "relay-mac")
        try store.writeItem(VaultLocalStateKey.lease(id), try ProtocolJSON.encode(renewal))
        #expect(try store.lease(for: id) == renewal)
        #expect(try store.lease(for: VaultTestData.uuid(999)) == nil)
    }

    @Test("entryIDs lists ids with an active or a held record")
    func entryIDs() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        try store.putActive(try record(1))
        let other = VaultTestData.uuid(200)
        let heldOther = try F.stored(
            try F.signed(F.entry(id: other, version: 1, author: F.macAuthor, delivery: F.standardDelivery(author: F.macAuthor)), by: F.macAuthor),
            at: F.receiverMac)
        try store.putHeld(parked(heldOther, at: 1, expires: false), for: other)
        try store.putFloor(VaultFloor(order: heldOther.order, reason: .deleted, atMilliseconds: 1), for: VaultTestData.uuid(300))
        #expect(try store.entryIDs() == [id, other].sorted { $0.uuidString.lowercased() < $1.uuidString.lowercased() })
    }

    @Test("a store failure or an undecodable item throws; it is never read as empty")
    func failures() throws {
        let backing = VaultCountingSecretStore()
        let store = VaultLocalStore(store: backing)
        backing.seed(account: VaultLocalStateKey.floor(id), data: Data("not json".utf8))
        #expect(throws: VaultLocalStateError.undecodable(account: VaultLocalStateKey.floor(id))) { try store.view(id) }
        backing.seed(account: VaultLocalStateKey.floor(id), data: try ProtocolJSON.encode(VaultFloor(order: VaultOrder(version: 1, clock: VaultEntryClock(ms: 0, deviceID: "x")), reason: .deleted, atMilliseconds: 0)))
        backing.seed(account: VaultStorage.account(for: id), data: Data("{}".utf8))
        #expect(throws: VaultLocalStateError.undecodable(account: VaultStorage.account(for: id))) { try store.view(id) }
        backing.failReads = true
        #expect(throws: VaultLocalStateError.self) { try store.view(id) }
        backing.failReads = false
        backing.failLists = true
        #expect(throws: VaultLocalStateError.self) { try store.entryIDs() }
        #expect(throws: VaultLocalStateError.self) { try store.purgeExpired(nowMilliseconds: 0) }
        backing.failLists = false
        backing.failWrites = true
        #expect(throws: VaultLocalStateError.storeFailed(account: VaultLocalStateKey.held(id))) {
            try store.putHeld(parked(try record(1), at: 0), for: id)
        }
    }

    // MARK: Purge

    @Test("purge removes conflict and deleted items at 30 days, never floors, and keeps A's sibling")
    func purge() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let t0: Int64 = 1_000_000
        let a = try record(2, ms: 2000)
        try store.putActive(a)
        try store.putConflict(parked(try record(1), at: t0), for: id)
        #expect(try store.putDeleted(parked(try record(1, { $0.label = "old copy" }), at: t0), for: id))
        try store.putFloor(VaultFloor(order: a.order, reason: .deleted, atMilliseconds: t0), for: id)
        let expiry = t0 + VaultLocalStore.retentionMilliseconds
        #expect(try store.purgeExpired(nowMilliseconds: expiry - 1) == 0)
        #expect(try store.purgeExpired(nowMilliseconds: expiry) == 2)
        let view = try store.view(id)
        #expect(view.floor != nil)
        #expect(try store.readItem(VaultLocalStateKey.conflict(id)) == nil)
        #expect(try store.deleted(id, nowMilliseconds: 0).isEmpty)

        // A conflict item holding A's version is A's sibling: kept past its expiry.
        let sibling = try record(2, ms: 1000) { $0.grant.mode = .disabled }
        try store.putConflict(parked(sibling, at: t0), for: id)
        #expect(try store.purgeExpired(nowMilliseconds: expiry + day) == 0)
        #expect(try store.view(id).sibling == sibling)
        // Once A moves on it is an ordinary conflict item and goes.
        try store.putActive(try record(3, ms: 3000))
        #expect(try store.purgeExpired(nowMilliseconds: expiry + day) == 1)
    }

    // MARK: Recently-deleted copies (V2-D10)

    @Test("two different records kept for one entry both survive")
    func twoCopies() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let a1 = try record(1)
        let a2 = try record(2, ms: 1000) { $0.secret = .password("second") }
        #expect(try store.putDeleted(parked(a1, at: 10), for: id))
        #expect(try store.putDeleted(parked(a2, at: 20), for: id))
        let copies = try store.deleted(id, nowMilliseconds: 30)
        #expect(copies.map(\.canonicalBytes) == [a1.canonicalBytes, a2.canonicalBytes])
        #expect(try store.readItem(VaultLocalStateKey.deleted(id, canonicalBytes: a1.canonicalBytes)) != nil)
    }

    @Test("the same bytes kept twice keep their first expiry")
    func sameBytesTwice() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let a1 = try record(1)
        #expect(try store.putDeleted(parked(a1, at: 10), for: id))
        #expect(try store.putDeleted(parked(a1, at: 10 + day), for: id))
        let copies = try store.deleted(id, nowMilliseconds: 11)
        #expect(copies.count == 1)
        #expect(copies.first?.expiresAtMilliseconds == 10 + VaultLocalStore.retentionMilliseconds)
    }

    @Test("a ninth unexpired copy is refused while the first eight stay; purge removes each at 30 days")
    func capAtEight() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        var records: [VaultStoredRecord] = []
        for n in 1...9 {
            records.append(try record(UInt64(n), ms: Int64(n) * 1000) { $0.secret = .password("secret-\(n)") })
        }
        for (index, record) in records.prefix(8).enumerated() {
            #expect(try store.putDeleted(parked(record, at: Int64(index) * day), for: id))
        }
        let ninthAt = 7 * day + 1
        #expect(try store.putDeleted(parked(records[8], at: ninthAt), for: id) == false)
        let kept = try store.deleted(id, nowMilliseconds: ninthAt)
        #expect(kept.map(\.canonicalBytes) == records.prefix(8).map(\.canonicalBytes))
        #expect(VaultLocalStore.maxDeletedPerEntry == 8)

        // The first copy expires at 30 days; then a new one fits.
        let firstExpiry = VaultLocalStore.retentionMilliseconds
        #expect(try store.purgeExpired(nowMilliseconds: firstExpiry - 1) == 0)
        #expect(try store.purgeExpired(nowMilliseconds: firstExpiry) == 1)
        #expect(try store.putDeleted(parked(records[8], at: firstExpiry), for: id))
        // Each later copy goes on its own day.
        for index in 1..<8 {
            #expect(try store.purgeExpired(nowMilliseconds: firstExpiry + Int64(index) * day) == 1)
        }
        #expect(try store.deleted(id, nowMilliseconds: firstExpiry + 7 * day).map(\.canonicalBytes) == [records[8].canonicalBytes])
    }

    @Test("an expired copy does not count toward the cap")
    func expiredDoesNotCount() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        for n in 1...8 {
            let r = try record(UInt64(n), ms: Int64(n) * 1000) { $0.secret = .password("s-\(n)") }
            #expect(try store.putDeleted(parked(r, at: 0), for: id))
        }
        let later = try record(9, ms: 9000)
        #expect(try store.putDeleted(parked(later, at: VaultLocalStore.retentionMilliseconds), for: id))
    }

    // MARK: Review fixes of 2026-11-13

    @Test("Item 12: a copy kept again after it expired but before the purge gets a new expiry, not 'already kept'")
    func rekeptExpiredCopyGetsNewExpiry() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let a1 = try record(1)
        #expect(try store.putDeleted(parked(a1, at: 0), for: id))
        let later = VaultLocalStore.retentionMilliseconds + day
        #expect(try store.putDeleted(parked(a1, at: later), for: id))
        // The purge an hour later leaves it: its expiry is now 30 days after `later`.
        #expect(try store.purgeExpired(nowMilliseconds: later + 3_600_000) == 0)
        let copies = try store.deleted(id, nowMilliseconds: later + 3_600_000)
        #expect(copies.first?.expiresAtMilliseconds == later + VaultLocalStore.retentionMilliseconds)
    }

    @Test("Item 2: the kept narrowing round-trips policy only, joins the view, and is removed")
    func narrowingRoundTrip() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        try store.putActive(try record(2, ms: 2000))
        #expect(VaultLocalStateKey.narrowing(id) == "hydrangea.vault.local.narrowing.0b5e3c2a-7d41-4f6e-9a10-000000000100")
        let sibling = try record(2, ms: 1000) { $0.grant.mode = .disabled }
        let policy = VaultEffectivePolicy.foldNarrowing(nil, sibling.entry)
        try store.putNarrowing(policy, atMilliseconds: 5)
        let view = try store.view(id)
        #expect(view.narrowing?.grant.mode == .disabled)
        #expect(view.narrowing?.secret.value == "")
        #expect(view.narrowing?.username == nil)
        // The stored bytes carry no secret, username or label.
        let raw = try #require(try store.readItem(VaultLocalStateKey.narrowing(id)))
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.contains("arrival-password-1") && !text.contains("arrival-user") && !text.contains("Arrival fixture"))
        try store.removeNarrowing(id)
        #expect(try store.view(id).narrowing == nil)
    }

    @Test("Item 12: the purge removes expired withdrawal stubs and the empty items an earlier build left")
    func purgeRemovesWithdrawalStubs() throws {
        let backing = VaultCountingSecretStore()
        let store = VaultLocalStore(store: backing)
        let stub = try record(3)
        let live = VaultLocalStateKey.withdrawal(id, device: "receiver-daemon")
        let expired = VaultLocalStateKey.withdrawal(VaultTestData.uuid(101), device: "receiver-mac")
        let legacy = VaultLocalStateKey.withdrawal(VaultTestData.uuid(102), device: "receiver-guest")
        try store.writeItem(live, try ProtocolJSON.encode(parked(stub, at: 10 * day)))
        try store.writeItem(expired, try ProtocolJSON.encode(parked(stub, at: 0)))
        backing.seed(account: legacy, data: Data())
        #expect(try store.withdrawalEntryIDs(device: "receiver-daemon") == [id])
        #expect(try store.withdrawalEntryIDs(device: "receiver") == [])
        #expect(try store.purgeExpired(nowMilliseconds: VaultLocalStore.retentionMilliseconds) == 2)
        #expect(backing.raw(account: live) != nil)
        #expect(backing.raw(account: expired) == nil)
        #expect(backing.raw(account: legacy) == nil)
        try store.removeWithdrawal(id, device: "receiver-daemon")
        #expect(backing.raw(account: live) == nil)
    }

    @Test("parked records print no bytes")
    func redaction() throws {
        let p = parked(try record(1), at: 1)
        let text = "\(p) \(String(reflecting: p))"
        #expect(!text.contains("arrival-password-1"))
        var dumped = ""
        dump(p, to: &dumped)
        #expect(!dumped.contains("arrival-password-1"))
    }
}
