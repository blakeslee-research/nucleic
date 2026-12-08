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

    // MARK: Milliseconds

    // MARK: Order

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

}
