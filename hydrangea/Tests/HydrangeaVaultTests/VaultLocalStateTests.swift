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

    // MARK: Recently-deleted copies (V2-D10)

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

    // MARK: Review fixes of 2026-11-13

}
