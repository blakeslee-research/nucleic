import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// `VaultReplicationRecord`: the millisecond conversion, sealing, and table R of
// hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.3, with the adversarial inputs a sender
// controls (dates that are not numbers or out of range, versions at the caps, sizes, kinds).

private typealias F = VaultArrivalFixture

@Suite("vault replication record")
struct VaultReplicationRecordTests {
    let author = F.macAuthor
    let receiver = F.receiverDaemon

    func entry(_ edit: (inout VaultEntry) -> Void = { _ in }) throws -> VaultEntry {
        try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author), edit), by: author)
    }

    /// Seals arbitrary plaintext as `entry`'s record.
    func sealRaw(_ plaintext: Data, as entry: VaultEntry) throws -> SealedCredentialRecord {
        try VaultReplicationRecord.seal(canonicalBytes: plaintext, of: entry, to: receiver.sealingKey)
    }

    func check(_ record: SealedCredentialRecord, nowMS: Int64 = F.nowMS) throws -> Result<VaultArrival, VaultArrivalRefusal> {
        VaultReplicationRecord.check(record, plaintext: try F.open(record, at: receiver), nowMS: nowMS)
    }

    func refusal(_ result: Result<VaultArrival, VaultArrivalRefusal>) -> VaultArrivalRefusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    /// The same record with the clear fields replaced (the box, bound only to the kind, still opens).
    func redated(_ record: SealedCredentialRecord, updatedAt: Date? = nil, lineage: Date?? = .none) -> SealedCredentialRecord {
        let newLineage: Date?
        switch lineage {
        case .none: newLineage = record.lineage
        case .some(let value): newLineage = value
        }
        return SealedCredentialRecord(
            kind: record.kind, updatedAt: updatedAt ?? record.updatedAt, box: record.box, lineage: newLineage)
    }

    // MARK: Milliseconds

    @Test("milliseconds rounds to the nearest and fails, never traps, on what does not convert")
    func milliseconds() {
        #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSince1970: 1.0004)) == 1000)
        #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSince1970: 1.0006)) == 1001)
        #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSince1970: -1.0006)) == -1001)
        #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSince1970: 0)) == 0)
        for value in [Double.nan, .infinity, -.infinity, 1e300, -1e300, 9.3e15, -9.3e15] {
            #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSince1970: value)) == nil)
        }
        #expect(VaultReplicationRecord.milliseconds(Date(timeIntervalSinceReferenceDate: .nan)) == nil)
        for ms: Int64 in [0, 1, -1, F.baseMS, 253_402_300_799_999] {
            #expect(VaultReplicationRecord.milliseconds(VaultReplicationRecord.date(milliseconds: ms)) == ms)
        }
        // Int64's extremes become dates without trapping.
        _ = VaultReplicationRecord.date(milliseconds: .max)
        _ = VaultReplicationRecord.date(milliseconds: .min)
    }

    // MARK: Order

    @Test("order is version first, then the clock (ms, counter, device)")
    func order() throws {
        let clock = VaultEntryClock(ms: 5, counter: 0, deviceID: "b")
        #expect(VaultOrder(version: 2, clock: VaultEntryClock(ms: 0, deviceID: "a")) > VaultOrder(version: 1, clock: clock))
        #expect(VaultOrder(version: 1, clock: VaultEntryClock(ms: 6, deviceID: "a")) > VaultOrder(version: 1, clock: clock))
        #expect(VaultOrder(version: 1, clock: VaultEntryClock(ms: 5, counter: 1, deviceID: "a")) > VaultOrder(version: 1, clock: clock))
        #expect(VaultOrder(version: 1, clock: VaultEntryClock(ms: 5, counter: 0, deviceID: "c")) > VaultOrder(version: 1, clock: clock))
        #expect(VaultOrder(version: 1, clock: clock) == VaultOrder(version: 1, clock: clock))
        let order = VaultOrder(version: 7, clock: clock)
        #expect(try ProtocolJSON.decode(VaultOrder.self, from: try ProtocolJSON.encode(order)) == order)
        #expect(VaultOrder(try entry()) == VaultOrder(version: 1, clock: try entry().clock))
    }

    // MARK: Seal

    @Test("seal: kind, updatedAt, lineage and the box round-trip to the exact canonical bytes")
    func sealRoundTrip() throws {
        let signed = try entry()
        let record = try F.seal(signed, to: receiver)
        #expect(record.kind == CredentialKind.vaultEntry(signed.id))
        #expect(record.kind.rawValue == "vault-entry/" + signed.id.uuidString.lowercased())
        #expect(VaultReplicationRecord.milliseconds(record.updatedAt) == signed.clock.ms)
        #expect(record.lineage.flatMap(VaultReplicationRecord.milliseconds) == VaultReplicationRecord.milliseconds(signed.lineage))
        #expect(record.additionalData == Data(record.kind.rawValue.utf8))
        let plaintext = try F.open(record, at: receiver)
        #expect(plaintext == vaultCanonical(signed))
        guard case .success(let arrival) = try check(record) else {
            Issue.record("a well-formed record was refused")
            return
        }
        // Kept exactly as received.
        #expect(arrival.canonicalBytes == plaintext)
        #expect(arrival.entry.authoredBy == signed.authoredBy)
        #expect(arrival.order == VaultOrder(signed))
    }

    @Test("seal: a wrong key or a wrong AAD does not open")
    func sealWrongKeyOrAAD() throws {
        let record = try F.seal(try entry(), to: receiver)
        #expect(throws: (any Error).self) { try F.open(record, at: F.receiverMac) }
        let otherKind = CredentialKind.vaultEntry(VaultTestData.uuid(999))
        #expect(throws: (any Error).self) {
            try record.box.open(with: receiver.identity.staticKey, additionalData: Data(otherKind.rawValue.utf8))
        }
        // A record relabelled with another kind fails to open under that kind's AAD.
        let relabelled = SealedCredentialRecord(
            kind: otherKind, updatedAt: record.updatedAt, box: record.box, lineage: record.lineage)
        #expect(throws: (any Error).self) { try F.open(relabelled, at: receiver) }
        // A malformed recipient key is refused at sealing.
        #expect(throws: (any Error).self) {
            try VaultReplicationRecord.seal(try entry(), to: Data(repeating: 1, count: 31))
        }
    }

    // MARK: Table R

    @Test("R1: plaintext over 64 KiB is refused before parsing")
    func oversize() throws {
        let signed = try entry()
        let atCap = Data(repeating: UInt8(ascii: " "), count: VaultReplicationRecord.maxPlaintextBytes)
        #expect(refusal(try check(try sealRaw(atCap, as: signed))) == .undecodable)
        let over = Data(repeating: UInt8(ascii: " "), count: VaultReplicationRecord.maxPlaintextBytes + 1)
        #expect(refusal(try check(try sealRaw(over, as: signed))) == .oversize)
        // A real record over the cap (a huge label) too.
        let huge = try entry { $0.label = String(repeating: "x", count: 70_000) }
        #expect(refusal(try F.checked(huge, to: receiver)) == .oversize)
    }

    @Test("R2: plaintext that does not decode is refused", arguments: [
        "", "not json", "[]", "{}", "{\"id\":1}", "null",
    ])
    func undecodable(_ text: String) throws {
        #expect(refusal(try check(try sealRaw(Data(text.utf8), as: try entry()))) == .undecodable)
    }

    @Test("R3: bytes that are not the canonical encoding are refused")
    func nonCanonical() throws {
        let signed = try entry()
        let canonical = vaultCanonical(signed)
        let text = String(decoding: canonical, as: UTF8.self)
        // Whitespace, a trailing newline, an unknown nested key (decode drops it), escaped slashes.
        let variants = [
            " " + text,
            text + "\n",
            text.replacingOccurrences(of: "\"grant\":{", with: "\"grant\":{\"aFutureNestedKey\":1,"),
            text.replacingOccurrences(of: "\"grant\":{", with: "\"grant\":{ "),
        ]
        for variant in variants {
            #expect(variant != text)
            #expect(refusal(try check(try sealRaw(Data(variant.utf8), as: signed))) == .nonCanonical)
        }
        // Keys out of order.
        var object = vaultJSONObject(canonical)
        object["label"] = .string("Arrival fixture")
        let reordered = vaultJSONData(object)
        if reordered != canonical {
            #expect(refusal(try check(try sealRaw(reordered, as: signed))) == .nonCanonical)
        }
    }

    @Test("R4: a decoded id that is not the kind's is refused, and a malformed kind too")
    func kindMismatch() throws {
        let signed = try entry()
        let other = CredentialKind.vaultEntry(VaultTestData.uuid(999))
        let plaintext = vaultCanonical(signed)
        for kind in [other, CredentialKind(rawValue: "vault-entry/" + signed.id.uuidString.uppercased())] {
            let box = try SealedCredentialBox.seal(
                plaintext, to: receiver.sealingKey, additionalData: Data(kind.rawValue.utf8))
            let record = SealedCredentialRecord(
                kind: kind, updatedAt: VaultReplicationRecord.date(milliseconds: signed.clock.ms), box: box,
                lineage: signed.lineage)
            #expect(refusal(try check(record)) == .kindMismatch)
        }
    }

    @Test("R5: a redated updatedAt is refused, including dates that do not convert")
    func redatedRecord() throws {
        let signed = try entry()
        let record = try F.seal(signed, to: receiver)
        let ms = signed.clock.ms
        for bad in [
            VaultReplicationRecord.date(milliseconds: ms + 1), VaultReplicationRecord.date(milliseconds: ms - 1),
            Date(timeIntervalSinceReferenceDate: .nan), Date(timeIntervalSinceReferenceDate: .infinity),
            Date(timeIntervalSinceReferenceDate: -.infinity), Date(timeIntervalSinceReferenceDate: 1e300),
            .distantFuture, .distantPast,
        ] {
            #expect(refusal(try check(redated(record, updatedAt: bad))) == .redated)
        }
        // A sub-millisecond difference rounds to the same millisecond: not a redate.
        let jitter = VaultReplicationRecord.date(milliseconds: ms).addingTimeInterval(0.0004)
        #expect(refusal(try check(redated(record, updatedAt: jitter))) == nil)
    }

    @Test("R6: a missing, unconvertible or different lineage is refused")
    func lineage() throws {
        let signed = try entry()
        let record = try F.seal(signed, to: receiver)
        #expect(refusal(try check(redated(record, lineage: .some(nil)))) == .lineageMismatch)
        for bad in [
            Date(timeIntervalSinceReferenceDate: .nan), Date(timeIntervalSinceReferenceDate: .infinity),
            signed.lineage.addingTimeInterval(0.002), Date(timeIntervalSinceReferenceDate: 1e300),
        ] {
            #expect(refusal(try check(redated(record, lineage: .some(bad)))) == .lineageMismatch)
        }
        // An entry whose own lineage is not a number refuses even when the clear lineage matches.
        let nanLineage = try entry { $0.lineage = Date(timeIntervalSinceReferenceDate: .nan) }
        #expect(refusal(try F.checked(nanLineage, to: receiver)) == .lineageMismatch)
    }

    @Test("R7: a clock more than a day ahead, negative, or with a counter out of range is refused")
    func clockBounds() throws {
        let ahead = try entry { $0.clock.ms = F.nowMS + SharedStateClock.maxSkewMS + 1 }
        #expect(refusal(try F.checked(ahead, to: receiver)) == .clockOutOfBounds)
        let atSkew = try entry { $0.clock.ms = F.nowMS + SharedStateClock.maxSkewMS }
        #expect(refusal(try F.checked(atSkew, to: receiver)) == nil)
        let negative = try entry { $0.clock.ms = -1 }
        #expect(refusal(try F.checked(negative, to: receiver)) == .clockOutOfBounds)
        let counter = try entry { $0.clock.counter = SharedStateClock.maxCounter + 1 }
        #expect(refusal(try F.checked(counter, to: receiver)) == .clockOutOfBounds)
        let negativeCounter = try entry { $0.clock.counter = -1 }
        #expect(refusal(try F.checked(negativeCounter, to: receiver)) == .clockOutOfBounds)
        // A clock at Int64.max, with a receiver clock at Int64.max, traps nowhere: the bound does
        // not overflow, and the clear `updatedAt` (2^63 ms as a Double) does not convert back, so
        // the record is refused as redated.
        let far = try entry { $0.clock.ms = Int64.max }
        #expect(refusal(try F.checked(far, to: receiver, nowMS: .max)) == .redated)
    }

    @Test("R7a: version 0 and versions above 2^53 are refused; 2^53 is accepted")
    func versionCaps() throws {
        for version: UInt64 in [0, VaultReplicationRecord.maxVersion + 1, UInt64.max - 1, UInt64.max] {
            let bad = try entry { $0.version = version }
            #expect(refusal(try F.checked(bad, to: receiver)) == .versionOutOfRange)
        }
        for version: UInt64 in [1, VaultReplicationRecord.maxVersion] {
            #expect(refusal(try F.checked(try entry { $0.version = version }, to: receiver)) == nil)
        }
    }

    @Test("check runs no signature or validation: an unsigned or invalid record passes table R")
    func noSignatureOrValidation() throws {
        let unsigned = F.entry(version: 1, author: author, delivery: []) { $0.bindings = [] }
        #expect(refusal(try F.checked(unsigned, to: receiver)) == nil)
    }

    @Test("a withdrawal stub (empty secret, no username) passes table R")
    func stubPassesR() throws {
        let stub = try F.stub(
            of: try entry(), version: 2, msOffset: 1000, delivery: F.delivery(author), by: author)
        #expect(refusal(try F.checked(stub, to: receiver)) == nil)
    }

    @Test("unknown top-level fields from a newer build pass table R byte for byte")
    func unknownTopLevel() throws {
        var newer = F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author))
        newer.unknownFields["fixtureFuture"] = .object(["big": .unsigned(9_007_199_254_740_993)])
        let signed = try F.signed(newer, by: author)
        let arrival = try F.arrival(signed, to: receiver)
        #expect(arrival.canonicalBytes == vaultCanonical(signed))
        #expect(arrival.entry.unknownFieldNames == ["fixtureFuture"])
    }

    @Test("arrivals print their id and version only")
    func redaction() throws {
        let arrival = try F.arrival(try entry(), to: receiver)
        let text = "\(arrival) \(String(reflecting: arrival)) \(arrival.description)"
        #expect(!text.contains("arrival-password-1"))
        #expect(!text.contains("arrival-user"))
        #expect(!text.contains("Arrival fixture"))
        #expect(text.contains(F.entryID.uuidString.lowercased()))
        let stored = VaultStoredRecord(entry: arrival.entry, canonicalBytes: arrival.canonicalBytes)
        #expect(!"\(stored) \(String(reflecting: stored))".contains("arrival-password-1"))
        var dumped = ""
        dump(arrival, to: &dumped)
        #expect(!dumped.contains("arrival-password-1"))
    }
}
