import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// The arrival classifier against §6.1.3 of hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md, row by
// row, and the full product of table P. Every arrival goes through seal, open and check first
// (`VaultArrivalFixture`).

private typealias F = VaultArrivalFixture

/// (Review fix of 2026-11-14) A recently-deleted copy of a HELD record, as the effects give it: the parked form with the
/// held-derived tag (`VaultParkedRecord.fromHeld`) a copy of an active record never carries.
private func heldCopy(_ parked: VaultParkedRecord) -> VaultParkedRecord {
    var copy = parked
    copy.fromHeld = true
    return copy
}

// MARK: - Table P: the full product

/// The receiver classes of table P3 that classify. The class enters through the recently-deleted rule (a Mac keeps
/// copies, V2-D10) and table L3, never through `classify`. (V3) Guests receive nothing (row D4a), so the guest receiver
/// class left the product.
enum VaultReceiverClass: String, CaseIterable, Sendable {
    case mac, memberDaemon

    var device: VaultTestDevice {
        switch self {
        case .mac: VaultArrivalFixture.receiverMac
        case .memberDaemon: VaultArrivalFixture.receiverDaemon
        }
    }

    /// `vaultKeepsRecentlyDeleted()`: true on a Mac only.
    var keepsRecentlyDeleted: Bool { self == .mac }
}

/// The change rows of table P3: table C's six classes, plus a narrowing and a widening that also rotate.
enum VaultTablePChange: String, CaseIterable, Sendable {
    case newEntry, widening, wideningRotating, narrowing, narrowingRotating, rotation, neutral, withdrawal

    /// The class table C gives the arrival.
    var change: VaultChangeClass {
        switch self {
        case .newEntry: .newEntry
        case .widening, .wideningRotating: .widening
        case .narrowing, .narrowingRotating: .narrowing
        case .rotation: .rotation
        case .neutral: .neutral
        case .withdrawal: .withdrawal
        }
    }

    /// Whether the arrival's secret differs from A's (`VaultPolicyDiff.rotated`).
    var rotates: Bool { self == .wideningRotating || self == .narrowingRotating || self == .rotation }
}

struct VaultTablePCase: Sendable, Hashable, CustomTestStringConvertible {
    let row: VaultTablePChange
    let authorClass: VaultAuthorClass
    let autoAccept: Bool
    let receiver: VaultReceiverClass

    var testDescription: String {
        "\(row.rawValue) by \(authorClass.rawValue), autoAccept \(autoAccept ? "on" : "off"), at \(receiver.rawValue)"
    }

    /// (V3, §6.2.3 table P3 notes) 8 change rows x 2 author classes x autoAccept on and off x 2 receiver classes.
    static let all: [VaultTablePCase] = VaultTablePChange.allCases.flatMap { row in
        [VaultAuthorClass.memberMac, .memberDaemon].flatMap { authorClass in
            [false, true].flatMap { autoAccept in
                VaultReceiverClass.allCases.map { receiver in
                    VaultTablePCase(
                        row: row, authorClass: authorClass, autoAccept: autoAccept,
                        receiver: receiver)
                }
            }
        }
    }

    var author: VaultTestDevice {
        authorClass == .memberMac ? VaultArrivalFixture.macAuthor : VaultArrivalFixture.daemonAuthor
    }

    /// Table P3's last column: why the arrival is held; empty when it is applied or withdrawn. The author class decides
    /// only whether a rotation joins it (decision t; rule K: a trusted Mac is `memberMac`).
    var expectedHeldFor: [VaultHeldReason] {
        let untrustedRotation = row.rotates && authorClass != .memberMac
        switch row {
        case .newEntry: return [.newEntry]
        case .widening: return [.widening]
        case .wideningRotating: return untrustedRotation ? [.widening, .rotation] : [.widening]
        case .narrowingRotating, .rotation: return untrustedRotation ? [.rotation] : []
        case .narrowing, .neutral, .withdrawal: return []
        }
    }
}

@Suite("vault arrival classifier: table P product")
struct VaultArrivalTablePTests {
    @Test("the product has exactly 64 distinct cases")
    func productSize() {
        #expect(VaultTablePCase.all.count == 64)
        #expect(Set(VaultTablePCase.all).count == 64)
        #expect(VaultTablePChange.allCases.count == 8)
        #expect(Set(VaultTablePChange.allCases.map(\.change)) == Set(VaultChangeClass.allCases))
    }

    /// Every cell: the outcome, the change, the author class, why a hold holds, the local state written and the audit
    /// events. A new entry or a widening is held for every author with `autoAccept` on or off (V2-D8); a version that
    /// rotates is held unless its author is a trusted Mac (decision t, table P3), and a held rotation's content is not
    /// what the entry fills (rule E).
    ///
    /// (Review fixes 2026-11-13) Driven through the production path: A is established on a real
    /// replicator configured as the receiver class (its `keepsRecentlyDeleted`), the classifier is
    /// checked against the local view read back from that store (not one built by hand), and the
    /// arrival is then handed, sealed, to `VaultReplicator.receive`, whose `act` performs the writes
    /// and audits that are compared with the pure effects.
    @Test(arguments: VaultTablePCase.all)
    func cell(_ cell: VaultTablePCase) async throws {
        let author = cell.author
        let receiver = cell.receiver.device
        let accept: Set<String> = cell.autoAccept ? [receiver.deviceID] : []
        let deliveryWithReceiver = F.delivery(author, receiver, autoAccept: accept)
        let change = cell.row.change
        let heldFor = cell.expectedHeldFor
        let heldForRotation = heldFor.contains(.rotation)

        // A: version 1, through the production path (held as a new entry, then confirmed here). None for a new entry.
        let base = F.entry(version: 1, author: author, delivery: deliveryWithReceiver)
        let signedA = try F.signed(base, by: author)
        let harness = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: cell.receiver.keepsRecentlyDeleted)
        if change != .newEntry { try await harness.establish(signedA, from: author) }
        let local = try #require(await harness.replicator.localView(F.entryID))
        let active = local.active
        #expect((active == nil) == (change == .newEntry))

        // The arrival.
        func version2(_ edit: (inout VaultEntry) -> Void) throws -> VaultEntry {
            try F.signed(F.entry(version: 2, author: author, msOffset: 1000, delivery: deliveryWithReceiver, edit), by: author)
        }
        let arriving: VaultEntry
        switch cell.row {
        case .newEntry:
            arriving = signedA
        case .widening:
            arriving = try version2 { $0.grant.mode = .standing }
        case .wideningRotating:
            arriving = try version2 {
                $0.grant.mode = .standing
                $0.secret = .password("arrival-password-2")
            }
        case .narrowing:
            arriving = try version2 { $0.grant.mode = .disabled }
        case .narrowingRotating:
            arriving = try version2 {
                $0.grant.mode = .disabled
                $0.secret = .password("arrival-password-2")
            }
        case .rotation:
            arriving = try version2 {
                $0.secret = .password("arrival-password-2")
                $0.lineage = VaultTestData.date(790_000_000)
            }
        case .neutral:
            arriving = try version2 { $0.label = "Arrival fixture renamed" }
        case .withdrawal:
            arriving = try F.stub(
                of: base, version: 2, msOffset: 1000, delivery: F.delivery(author), by: author)
        }

        let input = try F.input(arriving, at: receiver, from: author, local: local)
        let decision = VaultArrivalPolicy.classify(input)
        let effects = VaultArrivalPolicy.effects(
            of: decision, for: input, keepsRecentlyDeleted: cell.receiver.keepsRecentlyDeleted,
            nowMilliseconds: F.nowMS)
        let arrivalRecord = VaultStoredRecord(
            entry: input.arrival.entry, canonicalBytes: input.arrival.canonicalBytes)

        #expect(decision.change == change)
        #expect(decision.authorClass == cell.authorClass)
        #expect(decision.verifiedDomain == (change == .withdrawal ? .withdrawal : .entry))
        #expect(decision.conflictLoser == nil)
        #expect(decision.clearsHeld == false)
        #expect(decision.heldFor == heldFor)

        let copyOfA: [VaultArrivalWrite] =
            cell.receiver.keepsRecentlyDeleted && active != nil
            ? [.putDeleted(F.parked(active!, from: author.deviceID, expires: true))] : []
        /// The held item the hold writes: the widened fields, why it is held, and (review fix R2) whether its author was
        /// a trusted Mac, marked only when it was.
        func heldItem(fields: [String]) -> VaultParkedRecord {
            var parked = F.parked(arrivalRecord, from: author.deviceID, expires: false, fields: fields)
            parked.heldFor = heldFor.map(\.rawValue)
            parked.heldFromTrustedMac = cell.authorClass == .memberMac ? true : nil
            return parked
        }

        if !heldFor.isEmpty {
            // Every hold: table H4 with the reasons written into the held item.
            #expect(decision.outcome == .hold)
            let widened: [String] = change == .widening ? ["grantMode"] : []
            #expect(effects.writes == [.putHeld(heldItem(fields: widened))])
            #expect(effects.audit == [.held])
            #expect(effects.verb == "held")
            // The audit and log `fields`: the widened, else the narrowed, policy fields.
            let expectedFields: [String] = change == .newEntry || cell.row == .rotation ? [] : ["grantMode"]
            #expect(effects.fields == expectedFields)
        }
        switch cell.row {
        case .newEntry:
            #expect(decision.diff == nil)
        case .widening:
            #expect(decision.diff == VaultPolicyDiff(widened: [.grantMode]))
        case .wideningRotating:
            #expect(decision.diff == VaultPolicyDiff(widened: [.grantMode], rotated: true))
        case .narrowing:
            #expect(decision.outcome == .apply)
            #expect(decision.diff == VaultPolicyDiff(narrowed: [.grantMode]))
            #expect(effects.writes == [.putActive(arrivalRecord)])
            #expect(effects.audit == [.narrowed])
            #expect(effects.fields == ["grantMode"])
            #expect(effects.verb == "applied")
        case .narrowingRotating:
            #expect(decision.diff == VaultPolicyDiff(narrowed: [.grantMode], rotated: true))
            if !heldForRotation {
                // A trusted Mac's narrowing that rotates applies at once; a Mac keeps A first (V2-D10, item 1).
                #expect(decision.outcome == .apply)
                #expect(effects.writes == copyOfA + [.putActive(arrivalRecord)])
                #expect(effects.audit == [.narrowed])
                #expect(effects.verb == "applied")
            }
        case .rotation:
            #expect(decision.diff == VaultPolicyDiff(rotated: true))
            if !heldForRotation {
                // The rotation drops A's secret (no history), so a Mac keeps A first (V2-D10).
                #expect(decision.outcome == .apply)
                #expect(effects.writes == copyOfA + [.putActive(arrivalRecord)])
                #expect(effects.audit == [.rotated])
                #expect(effects.verb == "applied")
            }
        case .neutral:
            #expect(decision.outcome == .apply)
            #expect(decision.diff == VaultPolicyDiff())
            #expect(effects.writes == [.putActive(arrivalRecord)])
            #expect(effects.audit == [.accepted])
            #expect(effects.verb == "applied")
        case .withdrawal:
            #expect(decision.outcome == .withdraw)
            #expect(
                effects.writes
                    == copyOfA + [
                        .removeActive, .removeConflict,
                        .putFloor(
                            VaultFloor(order: arrivalRecord.order, reason: .withdrawn, atMilliseconds: F.nowMS)),
                    ])
            #expect(effects.audit == [.withdrawn])
            #expect(effects.verb == "withdrawn")
        }
        // V2-D8: no outcome applies a new entry or a widening, whoever wrote it. Decision t: no outcome applies a
        // rotation by an author that is not a trusted Mac.
        if change == .newEntry || change == .widening || (cell.row.rotates && cell.authorClass != .memberMac) {
            #expect(decision.outcome != .apply)
        }

        // The production path: the sealed record reaches the receiver's replicator.
        let auditMark = harness.audits.values.count
        try await harness.deliver(arriving, from: author)
        let after = try #require(await harness.replicator.localView(F.entryID))
        let written = Array(harness.audits.values.dropFirst(auditMark))
        #expect(written.map(\.kind) == effects.audit)
        if !heldFor.isEmpty {
            #expect(after.held?.canonicalBytes == arrivalRecord.canonicalBytes)
            #expect(after.active?.canonicalBytes == active?.canonicalBytes)
            // The reasons reach the store, and the `held` event names a rotation (§6.2.6).
            let item = try #require(try harness.store.readItem(VaultLocalStateKey.held(F.entryID)))
            let storedItem = try ProtocolJSON.decode(VaultParkedRecord.self, from: item)
            #expect(storedItem.heldFor == heldFor.map(\.rawValue))
            #expect(storedItem.heldFromTrustedMac == (cell.authorClass == .memberMac ? true : nil))
            // The marker is absent from the encoding unless set.
            let markerEncoded = String(decoding: item, as: UTF8.self).contains("heldFromTrustedMac")
            #expect(markerEncoded == (cell.authorClass == .memberMac))
            #expect(written.first?.reason == (heldForRotation ? "rotation" : nil))
            if let active {
                // Rule E: a held rotation lends nothing; a hold for a new entry or a widening alone lends its content.
                let effective = try #require(await harness.effective())
                let lent = heldForRotation ? active.entry : arrivalRecord.entry
                #expect(effective.secret == lent.secret)
                #expect(effective.version == lent.version)
                #expect(effective.authoredBy == lent.authoredBy)
            } else {
                #expect(await harness.effective() == nil)
            }
        } else if change == .withdrawal {
            #expect(after.active == nil)
            #expect(after.floor == VaultFloor(order: arrivalRecord.order, reason: .withdrawn, atMilliseconds: F.nowMS))
        } else {
            #expect(after.active?.canonicalBytes == arrivalRecord.canonicalBytes)
            #expect(after.held == nil)
        }
        let keptCopies = try harness.store.deleted(F.entryID, nowMilliseconds: F.nowMS)
        let appliedRotation = cell.row.rotates && heldFor.isEmpty
        let keepsACopy = cell.receiver.keepsRecentlyDeleted && (appliedRotation || change == .withdrawal)
        #expect(keptCopies.map(\.canonicalBytes) == (keepsACopy ? [active?.canonicalBytes].compactMap { $0 } : []))
    }
}

// MARK: - Table S (rows S3 to S6)

@Suite("vault arrival classifier: table S")
struct VaultArrivalTableSTests {
    func record() throws -> VaultEntry {
        try F.signed(
            F.entry(version: 1, author: F.macAuthor, delivery: F.standardDelivery(author: F.macAuthor)),
            by: F.macAuthor)
    }

    @Test("S3: a sender without a pin is refused")
    func senderUnknown() throws {
        let decision = try F.classify(record(), at: F.receiverDaemon, from: nil)
        #expect(decision.outcome == .refuse(.senderUnknown))
        #expect(decision.authorClass == nil)
    }

    @Test("S4: a guest sender is refused")
    func senderGuest() throws {
        let guest = F.relay.with(isGuest: true, scope: .approve)
        let decision = try F.classify(record(), at: F.receiverDaemon, from: guest)
        #expect(decision.outcome == .refuse(.senderGuest))
    }

    @Test("S5: a member phone or an unknown kind may not hold", arguments: ["iphone", "toaster", ""])
    func senderMayNotHold(_ kind: String) throws {
        let sender = F.relay.with(kind: PeerKind(rawValue: kind))
        let decision = try F.classify(record(), at: F.receiverDaemon, from: sender)
        #expect(decision.outcome == .refuse(.senderMayNotHold))
    }

    @Test("S6: a sender that did not advertise canHoldVaultEntries is refused")
    func senderNoCapability() throws {
        let decision = try F.classify(
            record(), at: F.receiverDaemon, from: F.macAuthor, senderAdvertises: false)
        #expect(decision.outcome == .refuse(.senderNoCapability))
    }

    @Test("S9: mac, headless and cloud members with the bit continue", arguments: ["mac", "headless", "cloud"])
    func senderContinues(_ kind: String) throws {
        let sender = F.relay.with(kind: PeerKind(rawValue: kind))
        let decision = try F.classify(record(), at: F.receiverDaemon, from: sender)
        #expect(decision.outcome == .hold)
    }
}

// MARK: - Table A

@Suite("vault arrival classifier: table A")
struct VaultArrivalTableATests {
    func unsigned(_ author: VaultTestDevice = F.macAuthor, delivery: [VaultDelivery]? = nil) -> VaultEntry {
        F.entry(version: 1, author: author, delivery: delivery ?? F.standardDelivery(author: author))
    }

    @Test("A1: an unsigned record is refused")
    func unsignedRefused() throws {
        let decision = try F.classify(unsigned(), at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.unsigned))
    }

    @Test("A2: an author without a pin is refused (V2-D7: an unpaired author's new versions)")
    func authorUnknown() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.relay, author: .none)
        #expect(decision.outcome == .refuse(.authorUnknown))
    }

    @Test("A2: facts for another device are not the author's pin")
    func authorFactsForAnotherDevice() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        let decision = try F.classify(
            signed, at: F.receiverDaemon, from: F.relay, author: .facts(F.relay.facts))
        #expect(decision.outcome == .refuse(.authorUnknown))
    }

    @Test("A3: an author pin without a signing key is refused")
    func authorKeyMissing() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        var facts = F.macAuthor.facts
        facts.signingPublicKey = nil
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor, author: .facts(facts))
        #expect(decision.outcome == .refuse(.authorKeyMissing))
    }

    @Test("A4: a signature by another key is refused")
    func wrongKey() throws {
        // Signed by the relay's key but naming the Mac author.
        let forged = try VaultAuthorship.sign(
            unsigned(), domain: .entry, deviceID: F.macAuthor.deviceID, with: F.relay.identity.sign)
        let decision = try F.classify(forged, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
    }

    @Test("A4: a truncated signature is refused")
    func truncatedSignature() throws {
        var signed = try F.signed(unsigned(), by: F.macAuthor)
        let truncated = Data(signed.authoredBy!.signature.prefix(63))
        signed.authoredBy?.signature = truncated
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
    }

    @Test("A4: a signature made for one entry presented for another is refused")
    func signatureFromAnotherEntry() throws {
        let other = try F.signed(
            F.entry(id: VaultTestData.uuid(101), version: 1, author: F.macAuthor,
                    delivery: F.standardDelivery(author: F.macAuthor)), by: F.macAuthor)
        var transplanted = unsigned()
        transplanted.authoredBy = other.authoredBy
        let decision = try F.classify(transplanted, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
    }

    @Test("A4: a field changed after signing is refused")
    func tamperedAfterSigning() throws {
        var signed = try F.signed(unsigned(), by: F.macAuthor)
        signed.grant.mode = .standing
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
    }

    @Test("A5: a withdrawal stub arriving at a device in its delivery is refused")
    func stubForHolder() throws {
        let stub = try F.signed(unsigned(), by: F.macAuthor, domain: .withdrawal)
        let decision = try F.classify(stub, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.stubForHolder))
        #expect(decision.verifiedDomain == .withdrawal)
    }

    @Test("A5: a stub with the holder added after signing fails its signature")
    func stubWithHolderAdded() throws {
        var stub = try F.stub(
            of: unsigned(), version: 2, msOffset: 1000, delivery: F.delivery(F.macAuthor),
            by: F.macAuthor)
        stub.delivery.append(VaultDelivery(deviceID: F.receiverDaemon.deviceID))
        let decision = try F.classify(stub, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
    }

    @Test("A6: a guest author is refused")
    func authorGuest() throws {
        let entry = unsigned(F.guestAuthor, delivery: F.delivery(F.guestAuthor, F.relay, F.receiverDaemon))
        let signed = try F.signed(entry, by: F.guestAuthor)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.relay)
        #expect(decision.outcome == .refuse(.authorGuest))
    }

    @Test("A7: a member phone or unknown kind may not author", arguments: ["iphone", "toaster"])
    func authorMayNotAuthor(_ kind: String) throws {
        let entry = unsigned(F.phone, delivery: F.delivery(F.phone, F.relay, F.receiverDaemon))
        let signed = try F.signed(entry, by: F.phone)
        var facts = F.phone.facts
        facts.kind = PeerKind(rawValue: kind)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.relay, author: .facts(facts))
        #expect(decision.outcome == .refuse(.authorMayNotAuthor))
    }

    @Test("A8: a clock stamped by another device than the author is refused")
    func clockNotAuthor() throws {
        // The Mac author signs a record whose clock names the daemon author.
        let entry = unsigned(F.daemonAuthor)
        let signed = try VaultAuthorship.sign(
            entry, domain: .entry, deviceID: F.macAuthor.deviceID, with: F.macAuthor.identity.sign)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.clockNotAuthor))
    }

    @Test("A8: changing authoredBy alone keeps the signature valid for the old key, and is refused")
    func changedAuthorStillRefused() throws {
        var signed = try F.signed(unsigned(), by: F.macAuthor)
        signed.authoredBy?.deviceID = F.daemonAuthor.deviceID
        // Pinned as the daemon: its key does not verify.
        #expect(try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor).outcome == .refuse(.badSignature))
        // Even with the Mac's key under the daemon's name, the clock does not name the author.
        var facts = F.macAuthor.facts
        facts.deviceID = F.daemonAuthor.deviceID
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.macAuthor, author: .facts(facts))
        #expect(decision.outcome == .refuse(.clockNotAuthor))
    }

    @Test("A9: a relaying sender outside the delivery is refused")
    func senderNotInDelivery() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.outsider)
        #expect(decision.outcome == .refuse(.senderNotInDelivery))
    }

    @Test("A9: a relaying sender in the delivery continues")
    func relayInDelivery() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        let decision = try F.classify(signed, at: F.receiverDaemon, from: F.relay)
        #expect(decision.outcome == .hold)
        #expect(decision.authorClass == .memberMac)
    }

    @Test("A10: the author class: mac at control is memberMac; mac below control, headless and cloud are memberDaemon")
    func authorClass() {
        #expect(F.macAuthor.facts.authorClass == .memberMac)
        #expect(F.macAuthor.with(scope: .approve).facts.authorClass == .memberDaemon)
        #expect(F.macAuthor.with(scope: .view).facts.authorClass == .memberDaemon)
        #expect(F.daemonAuthor.facts.authorClass == .memberDaemon)
        #expect(F.cloudAuthor.facts.authorClass == .memberDaemon)
        #expect(F.guestAuthor.facts.authorClass == nil)
        #expect(F.macAuthor.with(isGuest: true).facts.authorClass == nil)
        #expect(F.phone.facts.authorClass == nil)
    }

    @Test("A10: a mac pin below control scope authors as memberDaemon, and is held like any author")
    func macBelowControl() throws {
        let signed = try F.signed(unsigned(), by: F.macAuthor)
        let facts = F.macAuthor.with(scope: .approve).facts
        let decision = try F.classify(
            signed, at: F.receiverDaemon, from: F.macAuthor, senderFacts: facts, author: .facts(facts))
        #expect(decision.authorClass == .memberDaemon)
        #expect(decision.outcome == .hold)
    }
}

// MARK: - Table O

@Suite("vault arrival classifier: table O")
struct VaultArrivalTableOTests {
    let author = F.macAuthor
    let receiver = F.receiverDaemon

    func make(
        _ version: UInt64, ms: Int64 = 0, delivery: [VaultDelivery]? = nil,
        _ edit: (inout VaultEntry) -> Void = { _ in }
    ) throws -> VaultEntry {
        try F.signed(
            F.entry(
                version: version, author: author, msOffset: ms,
                delivery: delivery ?? F.standardDelivery(author: author), edit),
            by: author)
    }

    func classify(_ entry: VaultEntry, _ local: VaultLocalView) throws -> VaultArrivalDecision {
        try F.classify(entry, at: receiver, from: author, local: local)
    }

    func stored(_ entry: VaultEntry) throws -> VaultStoredRecord { try F.stored(entry, at: receiver) }

    func floor(_ entry: VaultEntry, _ reason: VaultFloor.Reason = .withdrawn) -> VaultFloor {
        VaultFloor(order: VaultOrder(entry), reason: reason, atMilliseconds: F.nowMS)
    }

    @Test("O1: at or below the floor is ignored")
    func belowFloor() throws {
        let v3 = try make(3, ms: 3000)
        #expect(try classify(v3, VaultLocalView(floor: floor(v3))).outcome == .ignore(.belowFloor))
        #expect(try classify(try make(2, ms: 9000), VaultLocalView(floor: floor(v3))).outcome == .ignore(.belowFloor))
        // Above the floor it continues (a re-add after a withdrawal is a new entry, held).
        #expect(try classify(try make(4, ms: 4000), VaultLocalView(floor: floor(v3))).outcome == .hold)
    }

    @Test("O1a: a version more than 65,536 above everything held is refused")
    func versionJump() throws {
        let active = try stored(try make(1))
        let atStep = try make(1 + VaultReplicationRecord.maxVersionStep, ms: 1000) { $0.grant.mode = .disabled }
        #expect(try classify(atStep, VaultLocalView(active: active)).outcome == .apply)
        let beyond = try make(2 + VaultReplicationRecord.maxVersionStep, ms: 1000) { $0.grant.mode = .disabled }
        #expect(try classify(beyond, VaultLocalView(active: active)).outcome == .refuse(.versionJump))
        // Against the floor too.
        let v3 = try make(3, ms: 3000)
        let pastFloor = try make(4 + VaultReplicationRecord.maxVersionStep, ms: 4000)
        #expect(try classify(pastFloor, VaultLocalView(floor: floor(v3))).outcome == .refuse(.versionJump))
        // With nothing held, only the cap of row R7a applies.
        #expect(try classify(try make(VaultReplicationRecord.maxVersion), VaultLocalView()).outcome == .hold)
    }

    @Test("O2: not in delivery and nothing held is ignored")
    func notInDelivery() throws {
        let entry = try make(1, delivery: F.delivery(author, F.relay))
        #expect(try classify(entry, VaultLocalView()).outcome == .ignore(.notInDelivery))
    }

    @Test("O3: a newer entry-domain record without Self withdraws it (the rule keys on delivery)")
    func withdrawByDelivery() throws {
        let active = try stored(try make(1))
        let removed = try make(2, ms: 1000, delivery: F.delivery(author, F.relay))
        let decision = try classify(removed, VaultLocalView(active: active))
        #expect(decision.outcome == .withdraw)
        #expect(decision.change == .withdrawal)
        #expect(decision.verifiedDomain == .entry)
    }

    @Test("O3: a withdrawal older than a held re-add deletes only what is older")
    func withdrawalBelowHeld() throws {
        let a1 = try stored(try make(1))
        let h3 = try stored(try make(3, ms: 3000) { $0.grant.mode = .standing })
        let stub = try F.stub(
            of: try make(1), version: 2, msOffset: 2000, delivery: F.delivery(author), by: author)
        let input = try F.input(stub, at: receiver, from: author, local: VaultLocalView(active: a1, held: h3))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .withdraw)
        let effects = VaultArrivalPolicy.effects(
            of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        #expect(
            effects.writes == [
                .putDeleted(F.parked(a1, from: author.deviceID, expires: true)),
                .removeActive, .removeConflict,
                .putFloor(VaultFloor(order: VaultOrder(stub), reason: .withdrawn, atMilliseconds: F.nowMS)),
            ])
    }

    @Test("O3: a withdrawal newer than both A and H removes both, keeping both on a Mac (V2-D10)")
    func withdrawalRemovesBoth() throws {
        let a1 = try stored(try make(1))
        let h2 = try stored(try make(2, ms: 2000) { $0.grant.mode = .standing })
        let stub = try F.stub(
            of: try make(1), version: 3, msOffset: 3000, delivery: F.delivery(author), by: author)
        let input = try F.input(stub, at: receiver, from: author, local: VaultLocalView(active: a1, held: h2))
        let decision = VaultArrivalPolicy.classify(input)
        let mac = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        let floor = VaultArrivalWrite.putFloor(
            VaultFloor(order: VaultOrder(stub), reason: .withdrawn, atMilliseconds: F.nowMS))
        #expect(
            mac.writes == [
                .putDeleted(F.parked(a1, from: author.deviceID, expires: true)),
                .putDeleted(heldCopy(F.parked(h2, from: author.deviceID, expires: true))),
                .removeActive, .removeHeld, .removeConflict, floor,
            ])
        let daemon = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        #expect(daemon.writes == [.removeActive, .removeHeld, .removeConflict, floor])
    }

    /// (Review fix of 2026-11-14) `classify`'s hold block has no `|| change == .withdrawal`: a withdrawal returns at row O3
    /// (or O2, O4) when it does not name Self, and is refused at row A5 when it does, so it can never reach table P3's
    /// switch. Pinned over every author class, both receiver classes and every local state, for a stub (withdrawal
    /// domain) and for an entry-domain record that leaves Self out of its delivery.
    @Test("O3: a withdrawal by each author class never classifies as a hold, at either receiver, over any local state")
    func withdrawalNeverClassifiesAsAHold() throws {
        let delivery = F.standardDelivery(author: F.macAuthor) + F.delivery(F.daemonAuthor, F.cloudAuthor)
        let a1Entry = try F.signed(F.entry(version: 1, author: F.macAuthor, delivery: delivery), by: F.macAuthor)
        let h2Entry = try F.signed(
            F.entry(version: 2, author: F.daemonAuthor, msOffset: 1000, delivery: delivery) {
                $0.secret = .password("held-rotation-secret")
            }, by: F.daemonAuthor)
        let writers: [(device: VaultTestDevice, authorClass: VaultAuthorClass)] = [
            (F.macAuthor, .memberMac), (F.daemonAuthor, .memberDaemon), (F.cloudAuthor, .memberDaemon),
        ]
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let a1 = try F.stored(a1Entry, at: receiver)
            let h2 = try F.stored(h2Entry, at: receiver)
            let states: [(name: String, local: VaultLocalView)] = [
                ("nothing", VaultLocalView()), ("A", VaultLocalView(active: a1)),
                ("A and H", VaultLocalView(active: a1, held: h2)), ("H", VaultLocalView(held: h2)),
            ]
            for writer in writers {
                let stub = try F.stub(
                    of: a1Entry, version: 5, msOffset: 5000, delivery: F.delivery(writer.device), by: writer.device)
                let removal = try F.signed(
                    F.entry(version: 5, author: writer.device, msOffset: 5000, delivery: F.delivery(writer.device)),
                    by: writer.device)
                let namingSelf = try F.signed(
                    F.entry(
                        version: 5, author: writer.device, msOffset: 5000,
                        delivery: F.delivery(writer.device, receiver)),
                    by: writer.device, domain: .withdrawal)
                for state in states {
                    for (kind, arriving) in [("stub", stub), ("removal", removal)] {
                        let label = "\(kind) by \(writer.device.deviceID) at \(receiver.deviceID) over \(state.name)"
                        let input = try F.input(arriving, at: receiver, from: writer.device, local: state.local)
                        let decision = VaultArrivalPolicy.classify(input)
                        #expect(decision.authorClass == writer.authorClass, "\(label)")
                        #expect(decision.heldFor.isEmpty, "\(label)")
                        #expect(decision.outcome != .hold, "\(label)")
                        // With anything older held it withdraws; with nothing held it is ignored (row O2).
                        let expected: VaultArrivalOutcome = state.name == "nothing" ? .ignore(.notInDelivery) : .withdraw
                        #expect(decision.outcome == expected, "\(label)")
                        if decision.outcome == .withdraw { #expect(decision.change == .withdrawal, "\(label)") }
                        let effects = VaultArrivalPolicy.effects(
                            of: decision, for: input, keepsRecentlyDeleted: receiver.kind == .mac,
                            nowMilliseconds: F.nowMS)
                        #expect(effects.verb != "held", "\(label)")
                        #expect(
                            !effects.writes.contains {
                                if case .putHeld = $0 { return true }
                                return false
                            }, "\(label)")
                    }
                    // A withdrawal-domain record that names Self is refused at A5, whoever wrote it.
                    let refused = try VaultArrivalPolicy.classify(
                        F.input(namingSelf, at: receiver, from: writer.device, local: state.local))
                    #expect(
                        refused.outcome == .refuse(.stubForHolder),
                        "naming self by \(writer.device.deviceID) at \(receiver.deviceID) over \(state.name)")
                    #expect(refused.heldFor.isEmpty)
                }
            }
        }
    }

    @Test("O4: not in delivery and older than A is ignored; an equal order with other bytes is divergent")
    func notInDeliveryOlder() throws {
        let active = try stored(try make(2, ms: 2000))
        let older = try make(1, delivery: F.delivery(author, F.relay))
        #expect(try classify(older, VaultLocalView(active: active)).outcome == .ignore(.notNewer))
        let sameOrder = try make(2, ms: 2000, delivery: F.delivery(author, F.relay))
        #expect(try classify(sameOrder, VaultLocalView(active: active)).outcome == .refuse(.divergent))
        // The same against H.
        let held = try stored(try make(3, ms: 3000) { $0.grant.mode = .standing })
        let sameAsHeld = try make(3, ms: 3000, delivery: F.delivery(author, F.relay))
        #expect(
            try classify(sameAsHeld, VaultLocalView(active: try stored(try make(4, ms: 4000)), held: held)).outcome
                == .refuse(.divergent))
    }

    @Test("O4: a stub resent after the withdrawal is ignored by the floor")
    func staleStub() throws {
        let stub = try F.stub(of: try make(1), version: 2, msOffset: 1000, delivery: F.delivery(author), by: author)
        #expect(try classify(stub, VaultLocalView(floor: floor(stub))).outcome == .ignore(.belowFloor))
        // And a stale holder's resend of v1 too.
        #expect(try classify(try make(1), VaultLocalView(floor: floor(stub))).outcome == .ignore(.belowFloor))
    }

    @Test("O5: a record that fails validation is refused")
    func invalid() throws {
        let noBindings = try make(1) { $0.bindings = [] }
        #expect(try classify(noBindings, VaultLocalView()).outcome == .refuse(.invalid))
        let duplicateDelivery = try make(1) { $0.delivery.append(VaultDelivery(deviceID: "receiver-daemon")) }
        #expect(try classify(duplicateDelivery, VaultLocalView()).outcome == .refuse(.invalid))
    }

    @Test("O6: the same record again is a duplicate")
    func duplicate() throws {
        let entry = try make(1)
        #expect(try classify(entry, VaultLocalView(active: try stored(entry))).outcome == .ignore(.duplicate))
    }

    @Test("O7: the same order with other bytes is divergent")
    func divergent() throws {
        let active = try stored(try make(1))
        let other = try make(1) { $0.label = "Equivocation" }
        let decision = try classify(other, VaultLocalView(active: active))
        #expect(decision.outcome == .refuse(.divergent))
        let input = try F.input(other, at: receiver, from: author, local: VaultLocalView(active: active))
        #expect(
            VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS).audit
                == [.refused])
    }

    @Test("O8: an older sibling is kept as the conflict item")
    func olderSibling() throws {
        let active = try stored(try make(2, ms: 2000))
        let sibling = try make(2, ms: 1500) { $0.grant.mode = .disabled }
        let input = try F.input(sibling, at: receiver, from: author, local: VaultLocalView(active: active))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .keepConflict)
        #expect(decision.conflictLoser?.canonicalBytes == input.arrival.canonicalBytes)
        let effects = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        let record = VaultStoredRecord(entry: input.arrival.entry, canonicalBytes: input.arrival.canonicalBytes)
        #expect(effects.writes == [.putConflict(F.parked(record, from: author.deviceID, expires: true, fields: []))])
        #expect(effects.audit == [.conflict])
    }

    @Test("O9: an older version is ignored")
    func olderVersion() throws {
        let active = try stored(try make(2, ms: 2000))
        #expect(try classify(try make(1, ms: 9000), VaultLocalView(active: active)).outcome == .ignore(.notNewer))
    }

    @Test("O10: no A is a new entry, held")
    func newEntry() throws {
        let decision = try classify(try make(1), VaultLocalView())
        #expect(decision.change == .newEntry)
        #expect(decision.outcome == .hold)
    }

    @Test("O11: a newer sibling that applies displaces A into the conflict item")
    func newerSibling() throws {
        let active = try stored(try make(2, ms: 1000))
        let sibling = try make(2, ms: 2000) { $0.grant.mode = .disabled }
        let input = try F.input(sibling, at: receiver, from: author, local: VaultLocalView(active: active))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .apply)
        #expect(decision.conflictLoser == active)
        let effects = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        let record = VaultStoredRecord(entry: input.arrival.entry, canonicalBytes: input.arrival.canonicalBytes)
        #expect(
            effects.writes == [
                .putConflict(F.parked(active, from: author.deviceID, expires: true)), .putActive(record),
            ])
        #expect(effects.audit == [.narrowed, .conflict])
    }

    @Test("O11: an older lineage with a different secret displaces A too")
    func olderLineage() throws {
        let active = try stored(try make(1) { $0.lineage = VaultTestData.date(790_000_000) })
        let rotation = try make(2, ms: 1000) { $0.secret = .password("older-lineage") }
        let decision = try classify(rotation, VaultLocalView(active: active))
        #expect(decision.outcome == .apply)
        #expect(decision.change == .rotation)
        #expect(decision.conflictLoser == active)
    }

    @Test("O11: a newer sibling that is a widening is held and displaces nothing")
    func newerSiblingWidening() throws {
        let active = try stored(try make(2, ms: 1000))
        let sibling = try make(2, ms: 2000) { $0.grant.mode = .standing }
        let decision = try classify(sibling, VaultLocalView(active: active))
        #expect(decision.outcome == .hold)
        #expect(decision.conflictLoser == nil)
    }
}

// MARK: - Table C and the delivery rule (V2-D9)

@Suite("vault arrival classifier: table C")
struct VaultArrivalTableCTests {
    let author = F.macAuthor
    let receiver = F.receiverDaemon

    func decide(
        activeDelivery: [VaultDelivery], arrivingDelivery: [VaultDelivery],
        _ edit: (inout VaultEntry) -> Void = { _ in }
    ) throws -> VaultArrivalDecision {
        let active = try F.stored(
            try F.signed(F.entry(version: 1, author: author, delivery: activeDelivery), by: author),
            at: receiver)
        let arriving = try F.signed(
            F.entry(version: 2, author: author, msOffset: 1000, delivery: arrivingDelivery, edit), by: author)
        return try F.classify(arriving, at: receiver, from: author, local: VaultLocalView(active: active))
    }

    @Test("a device added to delivery is a widening, held even from a member Mac with autoAccept on")
    func deliveryAddition() throws {
        let decision = try decide(
            activeDelivery: F.delivery(author, receiver, autoAccept: [receiver.deviceID]),
            arrivingDelivery: F.delivery(author, receiver, F.outsider, autoAccept: [receiver.deviceID]))
        #expect(decision.change == .widening)
        #expect(decision.diff?.widened == [.delivery])
        #expect(decision.outcome == .hold)
        #expect(decision.authorClass == .memberMac)
    }

    @Test("autoAccept turned on is a widening, held")
    func autoAcceptOn() throws {
        let decision = try decide(
            activeDelivery: F.delivery(author, receiver),
            arrivingDelivery: F.delivery(author, receiver, autoAccept: [receiver.deviceID]))
        #expect(decision.change == .widening)
        #expect(decision.outcome == .hold)
    }

    @Test("a device removed (not Self) and autoAccept turned off are narrowings, applied")
    func deliveryNarrowings() throws {
        let removal = try decide(
            activeDelivery: F.delivery(author, receiver, F.relay),
            arrivingDelivery: F.delivery(author, receiver))
        #expect(removal.change == .narrowing)
        #expect(removal.diff?.narrowed == [.delivery])
        #expect(removal.outcome == .apply)
        let off = try decide(
            activeDelivery: F.delivery(author, receiver, autoAccept: [receiver.deviceID]),
            arrivingDelivery: F.delivery(author, receiver))
        #expect(off.change == .narrowing)
        #expect(off.outcome == .apply)
    }

    @Test("C2: a version that narrows one field and widens another is a widening, held")
    func mixed() throws {
        let decision = try decide(
            activeDelivery: F.delivery(author, receiver), arrivingDelivery: F.delivery(author, receiver)
        ) {
            $0.limits.perHour = 1
            $0.ssoOrigins = ["accounts.example.com"]
        }
        #expect(decision.change == .widening)
        #expect(decision.diff?.widened == [.ssoOrigins])
        #expect(decision.diff?.narrowed == [.limitsPerHour])
        #expect(decision.outcome == .hold)
    }

    @Test("a kind change and an unknown top-level field are widenings (fail closed)")
    func failClosedFields() throws {
        let kind = try decide(
            activeDelivery: F.delivery(author, receiver), arrivingDelivery: F.delivery(author, receiver)
        ) { $0.kind = .apiToken }
        #expect(kind.diff?.widened == [.kind])
        #expect(kind.outcome == .hold)
        let unknown = try decide(
            activeDelivery: F.delivery(author, receiver), arrivingDelivery: F.delivery(author, receiver)
        ) { $0.unknownFields["fixtureFutureRestriction"] = .bool(true) }
        #expect(unknown.diff?.widened == [.unknownFields])
        #expect(unknown.outcome == .hold)
    }

    @Test("a renewedBy change alone is neutral; a later lease expiry a widening")
    func lease() throws {
        let renewedBy = try decide(
            activeDelivery: F.delivery(author, receiver), arrivingDelivery: F.delivery(author, receiver)
        ) { $0.grantLease?.renewedBy = "receiver-mac" }
        #expect(renewedBy.change == .neutral)
        #expect(renewedBy.outcome == .apply)
        let later = try decide(
            activeDelivery: F.delivery(author, receiver), arrivingDelivery: F.delivery(author, receiver)
        ) { $0.grantLease?.expiresAt = VaultTestData.date(900_000_000) }
        #expect(later.change == .widening)
    }
}

// MARK: - Table H

@Suite("vault arrival classifier: table H")
struct VaultArrivalTableHTests {
    let author = F.daemonAuthor
    let receiver = F.receiverMac

    func make(_ version: UInt64, ms: Int64, _ edit: (inout VaultEntry) -> Void = { _ in }) throws -> VaultEntry {
        try F.signed(
            F.entry(version: version, author: author, msOffset: ms, delivery: F.standardDelivery(author: author), edit),
            by: author)
    }

    func stored(_ entry: VaultEntry) throws -> VaultStoredRecord { try F.stored(entry, at: receiver) }

    func input(_ entry: VaultEntry, _ local: VaultLocalView) throws -> VaultArrivalInput {
        try F.input(entry, at: receiver, from: author, local: local)
    }

    @Test("H1: an apply at or above H deletes H and audits heldSuperseded")
    func applySupersedesHeld() throws {
        let a1 = try stored(try make(1, ms: 0))
        let h2 = try stored(try make(2, ms: 1000) { $0.grant.mode = .standing })
        let v3 = try make(3, ms: 2000) { $0.grant.mode = .disabled }
        let input = try self.input(v3, VaultLocalView(active: a1, held: h2))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .apply)
        #expect(decision.clearsHeld)
        let effects = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        #expect(effects.writes.last == .removeHeld)
        #expect(effects.audit == [.narrowed, .heldSuperseded])
    }

    @Test("H2: an apply below H keeps H, and the meet with H stays in force")
    func applyBelowHeld() throws {
        let a1 = try stored(try make(1, ms: 0))
        let h3 = try stored(try make(3, ms: 2000) { $0.grant.mode = .standing })
        let v2 = try make(2, ms: 1000) { $0.limits.perHour = 2 }
        let decision = VaultArrivalPolicy.classify(try input(v2, VaultLocalView(active: a1, held: h3)))
        #expect(decision.outcome == .apply)
        #expect(!decision.clearsHeld)
    }

    @Test("H3: a hold at or below the dismissed marker is ignored")
    func dismissed() throws {
        let a1 = try stored(try make(1, ms: 0))
        let v2 = try make(2, ms: 1000) { $0.grant.mode = .standing }
        let marker = VaultFloor(order: VaultOrder(v2), reason: .dismissed, atMilliseconds: F.nowMS)
        #expect(
            VaultArrivalPolicy.classify(try input(v2, VaultLocalView(active: a1, dismissed: marker))).outcome
                == .ignore(.dismissed))
        let v3 = try make(3, ms: 2000) { $0.grant.mode = .standing }
        #expect(
            VaultArrivalPolicy.classify(try input(v3, VaultLocalView(active: a1, dismissed: marker))).outcome
                == .hold)
    }

    @Test("H4: a hold with no H writes H with sender, time and widened fields")
    func firstHold() throws {
        let a1 = try stored(try make(1, ms: 0))
        let v2 = try make(2, ms: 1000) { $0.grant.mode = .standing }
        let input = try self.input(v2, VaultLocalView(active: a1))
        let decision = VaultArrivalPolicy.classify(input)
        let effects = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        let record = VaultStoredRecord(entry: input.arrival.entry, canonicalBytes: input.arrival.canonicalBytes)
        // (V3, table P3) The held item also records why it is held: a widening that does not rotate.
        var expected = F.parked(record, from: author.deviceID, expires: false, fields: ["grantMode"])
        expected.heldFor = ["widening"]
        // (Review fix R2) A daemon author: no trusted-Mac marker.
        #expect(expected.heldFromTrustedMac == nil)
        #expect(effects.writes == [.putHeld(expected)])
        #expect(effects.audit == [.held])

        // (Review fix R2) The same hold by a trusted Mac carries the marker.
        let mac = F.macAuthor
        let macA1 = try F.stored(
            try F.signed(F.entry(version: 1, author: mac, delivery: F.standardDelivery(author: mac)), by: mac), at: receiver)
        let macV2 = try F.signed(
            F.entry(version: 2, author: mac, msOffset: 1000, delivery: F.standardDelivery(author: mac)) {
                $0.grant.mode = .standing
            }, by: mac)
        let macInput = try F.input(macV2, at: receiver, from: mac, local: VaultLocalView(active: macA1))
        let macEffects = VaultArrivalPolicy.effects(
            of: VaultArrivalPolicy.classify(macInput), for: macInput, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        let macRecord = VaultStoredRecord(entry: macInput.arrival.entry, canonicalBytes: macInput.arrival.canonicalBytes)
        var macExpected = F.parked(macRecord, from: mac.deviceID, expires: false, fields: ["grantMode"])
        macExpected.heldFor = ["widening"]
        macExpected.heldFromTrustedMac = true
        #expect(macEffects.writes == [.putHeld(macExpected)])
    }

    @Test("H5: H again is a duplicate; the same order with other bytes is divergent")
    func heldDuplicate() throws {
        let a1 = try stored(try make(1, ms: 0))
        let v2 = try make(2, ms: 1000) { $0.grant.mode = .standing }
        let h2 = try stored(v2)
        #expect(VaultArrivalPolicy.classify(try input(v2, VaultLocalView(active: a1, held: h2))).outcome == .ignore(.duplicate))
        let other = try make(2, ms: 1000) { $0.grant.mode = .standing; $0.label = "Equivocation" }
        #expect(
            VaultArrivalPolicy.classify(try input(other, VaultLocalView(active: a1, held: h2))).outcome
                == .refuse(.divergent))
    }

    @Test("H6: a hold older than H is ignored")
    func olderThanHeld() throws {
        let a1 = try stored(try make(1, ms: 0))
        let h3 = try stored(try make(3, ms: 2000) { $0.grant.mode = .standing })
        let v2 = try make(2, ms: 1000) { $0.revealUsername = true }
        #expect(
            VaultArrivalPolicy.classify(try input(v2, VaultLocalView(active: a1, held: h3))).outcome
                == .ignore(.olderThanHeld))
    }

    @Test("H7: a newer hold replaces H")
    func replaceHeld() throws {
        let a1 = try stored(try make(1, ms: 0))
        let h2 = try stored(try make(2, ms: 1000) { $0.grant.mode = .standing })
        let v3 = try make(3, ms: 2000) { $0.grant.mode = .standing; $0.revealUsername = true }
        let decision = VaultArrivalPolicy.classify(try input(v3, VaultLocalView(active: a1, held: h2)))
        #expect(decision.outcome == .hold)
        #expect(decision.conflictLoser == nil)
    }

    @Test("H7: an older sibling H with a different secret goes to the conflict item")
    func replaceSiblingHeld() throws {
        let a1 = try stored(try make(1, ms: 0))
        let h2 = try stored(try make(2, ms: 1000) { $0.grant.mode = .standing })
        let sibling = try make(2, ms: 1500) { $0.grant.mode = .standing; $0.secret = .password("sibling") }
        let input = try self.input(sibling, VaultLocalView(active: a1, held: h2))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .hold)
        #expect(decision.conflictLoser == h2)
        let effects = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        #expect(effects.audit == [.held, .conflict])
        #expect(effects.writes.first == .putConflict(F.parked(h2, from: author.deviceID, expires: true)))
    }
}

// MARK: - Sibling meet and round trips through the store

@Suite("vault arrival classifier: siblings and round trips")
struct VaultArrivalRoundTripTests {
    @Test("siblings arriving in either order leave the same effective policy (a narrowing is never lost)")
    func siblingsBothOrders() async throws {
        let mac = F.macAuthor
        let daemon = F.daemonAuthor
        let receiver = F.receiverMac
        let delivery = F.delivery(mac, daemon, receiver, F.receiverDaemon)
        let v4 = try F.signed(
            F.entry(version: 4, author: mac, delivery: delivery) { $0.grant.mode = .standing }, by: mac)
        // The Mac's "Disable now" at v5, and a daemon's concurrent v5 stamped later.
        let macV5 = try F.signed(
            F.entry(version: 5, author: mac, msOffset: 1000, delivery: delivery) { $0.grant.mode = .disabled },
            by: mac)
        let daemonV5 = try F.signed(
            F.entry(version: 5, author: daemon, msOffset: 5000, delivery: delivery) {
                $0.grant.mode = .standing
                $0.label = "Daemon edit"
            }, by: daemon)

        // Through a real replicator (review fixes 2026-11-13): v4 arrives held and is confirmed here, then the two
        // siblings arrive sealed in the given order.
        func run(_ first: VaultEntry, _ second: VaultEntry) async throws -> VaultEntry? {
            let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: true)
            try await h.establish(v4, from: mac)
            try await h.deliver(first, from: try #require(F.device(named: first.clock.deviceID)))
            try await h.deliver(second, from: try #require(F.device(named: second.clock.deviceID)))
            return await h.effective()
        }

        let macFirst = try await run(macV5, daemonV5)
        let daemonFirst = try await run(daemonV5, macV5)
        #expect(macFirst?.grant.mode == .disabled)
        #expect(daemonFirst?.grant.mode == .disabled)
        #expect(macFirst?.grant == daemonFirst?.grant)
    }

    @Test("a version that narrows one field and widens another narrows at once while held")
    func narrowingInForceWhileHeld() async throws {
        let author = F.daemonAuthor
        let receiver = F.receiverMac
        let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: true)
        let a1 = try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author)), by: author)
        try await h.establish(a1, from: author)
        let v2 = try F.signed(
            F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author)) {
                $0.limits.perHour = 1
                $0.grant.mode = .standing
            }, by: author)
        try await h.deliver(v2, from: author)
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.held?.entry.version == 2)
        #expect(view.active?.canonicalBytes == (try F.stored(a1, at: receiver)).canonicalBytes)
        let effective = await h.effective()
        #expect(effective?.limits.perHour == 1)
        #expect(effective?.grant.mode == .perUse)
    }

    @Test("a rotation that drops the old secret keeps a copy on a Mac and not on a daemon")
    func rotationCopy() async throws {
        // (V3) A trusted Mac's rotation, which applies at once (table P3); a daemon's is held (the case below).
        let author = F.macAuthor
        let a1 = try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author)), by: author)
        let v2 = try F.signed(
            F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author)) {
                $0.secret = .password("")
            }, by: author)
        for keeps in [true, false] {
            let h = ReplicatorHarness(self: keeps ? F.receiverMac : F.receiverDaemon, keepsRecentlyDeleted: keeps)
            try await h.establish(a1, from: author)
            try await h.deliver(v2, from: author)
            let copies = try h.store.deleted(F.entryID, nowMilliseconds: F.nowMS)
            #expect(copies.count == (keeps ? 1 : 0))
            if keeps {
                #expect(copies.first?.canonicalBytes == (try F.stored(a1, at: F.receiverMac)).canonicalBytes)
            }
        }
    }

    @Test("(V3) a daemon's rotation is held and keeps no copy anywhere until a Mac's confirmation applies it")
    func heldRotationCopiesOnlyOnConfirm() async throws {
        let author = F.daemonAuthor
        let a1 = try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author)), by: author)
        let v2 = try F.signed(
            F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author)) {
                $0.secret = .password("")
            }, by: author)
        for keeps in [true, false] {
            let receiver = keeps ? F.receiverMac : F.receiverDaemon
            let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: keeps)
            try await h.establish(a1, from: author)
            try await h.deliver(v2, from: author)
            #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)
            #expect(try h.store.deleted(F.entryID, nowMilliseconds: F.nowMS).isEmpty)
            // The byte-for-byte confirm is refused on both (table L3), so nothing is applied and nothing kept.
            #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v2)) == false)
            #expect(try h.store.deleted(F.entryID, nowMilliseconds: F.nowMS).isEmpty)
            // (Review fixes 2026-11-14) The documented confirm of a held rotation is refused on a daemon (decision u).
            if !keeps {
                await #expect(throws: VaultConfirmRefusal.needsMac) {
                    try await h.replicator.confirmHeldRotation(F.entryID, expecting: VaultOrder(v2))
                }
                #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)
                continue
            }
            // On the Mac the confirm is re-signed (table L) by `confirmHeldRotation`: it applies the rotation as this
            // Mac's, and keeps A; the held record's content is now A's, so no copy of it is kept.
            let confirmed = try await h.replicator.confirmHeldRotation(F.entryID, expecting: VaultOrder(v2))
            #expect(confirmed.authoredBy?.deviceID == receiver.deviceID)
            #expect(confirmed.secret == v2.secret)
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            let copies = try h.store.deleted(F.entryID, nowMilliseconds: F.nowMS)
            let storedA = try F.stored(a1, at: F.receiverMac)
            #expect(copies.map(\.canonicalBytes) == [storedA.canonicalBytes])
        }
    }

    // MARK: Review fix R1: a displaced held rotation is kept on a Mac

    /// Whether `write` keeps a recently-deleted copy.
    static func isCopy(_ write: VaultArrivalWrite) -> Bool {
        if case .putDeleted = write { return true }
        return false
    }

    /// A (v1, by the Mac), and H, a daemon's rotation at v2, as a Mac receiver stores them.
    static func activeAndHeldRotation() throws -> (a1: VaultStoredRecord, h2: VaultStoredRecord) {
        let delivery = F.standardDelivery(author: F.macAuthor) + F.delivery(F.daemonAuthor)
        let a1 = try F.stored(
            try F.signed(F.entry(version: 1, author: F.macAuthor, delivery: delivery), by: F.macAuthor), at: F.receiverMac)
        let h2 = try F.stored(
            try F.signed(
                F.entry(version: 2, author: F.daemonAuthor, msOffset: 1000, delivery: delivery) {
                    $0.secret = .password("held-rotation-secret")
                }, by: F.daemonAuthor),
            at: F.receiverMac)
        return (a1, h2)
    }

    @Test("R1: an apply that clears a held rotation keeps it as a copy on a Mac, not on a daemon, not when it carries H's content")
    func applyClearingHeldRotationKeepsIt() throws {
        let (a1, h2) = try Self.activeAndHeldRotation()
        let local = VaultLocalView(active: a1, held: h2)
        // The Mac's "Disable now" at v3 with A's secret, from the Mac.
        let disable = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: a1.entry.delivery) {
                $0.grant.mode = .disabled
            }, by: F.macAuthor)
        let input = try F.input(disable, at: F.receiverMac, from: F.macAuthor, local: local)
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .apply)
        #expect(decision.clearsHeld)
        let keptH = VaultArrivalWrite.putDeleted(heldCopy(F.parked(h2, from: F.daemonAuthor.deviceID, expires: true)))
        let mac = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        #expect(mac.writes.first == keptH)
        #expect(mac.writes.filter(Self.isCopy).count == 1)
        #expect(mac.writes.last == .removeHeld)
        #expect(mac.audit == [.narrowed, .heldSuperseded])
        let daemon = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        #expect(!daemon.writes.contains(keptH))

        // A Mac's confirmed version carrying H's secret: H's content becomes A, so only A is kept.
        let confirmed = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: a1.entry.delivery) {
                $0.secret = .password("held-rotation-secret")
            }, by: F.macAuthor)
        let confirmInput = try F.input(confirmed, at: F.receiverMac, from: F.macAuthor, local: local)
        let confirmEffects = VaultArrivalPolicy.effects(
            of: VaultArrivalPolicy.classify(confirmInput), for: confirmInput, keepsRecentlyDeleted: true,
            nowMilliseconds: F.nowMS)
        #expect(confirmEffects.writes.first == .putDeleted(F.parked(a1, from: F.macAuthor.deviceID, expires: true)))
        #expect(!confirmEffects.writes.contains(keptH))
    }

    @Test("R1: a newer hold replacing a held rotation keeps it as a copy on a Mac; a held widening with A's content is not kept")
    func newerHoldReplacingHeldRotationKeepsIt() throws {
        let (a1, h2) = try Self.activeAndHeldRotation()
        let newer = try F.signed(
            F.entry(version: 3, author: F.daemonAuthor, msOffset: 2000, delivery: a1.entry.delivery) {
                $0.secret = .password("newer-held-rotation-secret")
            }, by: F.daemonAuthor)
        let input = try F.input(newer, at: F.receiverMac, from: F.daemonAuthor, local: VaultLocalView(active: a1, held: h2))
        let decision = VaultArrivalPolicy.classify(input)
        #expect(decision.outcome == .hold)
        #expect(decision.conflictLoser == nil)
        let keptH = VaultArrivalWrite.putDeleted(heldCopy(F.parked(h2, from: F.daemonAuthor.deviceID, expires: true)))
        let mac = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        #expect(mac.writes.first == keptH)
        #expect(mac.audit == [.held])
        let daemon = VaultArrivalPolicy.effects(of: decision, for: input, keepsRecentlyDeleted: false, nowMilliseconds: F.nowMS)
        #expect(!daemon.writes.contains(keptH))

        // A held widening that carries A's content loses nothing when replaced: no copy.
        let widening = try F.stored(
            try F.signed(
                F.entry(version: 2, author: F.daemonAuthor, msOffset: 1000, delivery: a1.entry.delivery) {
                    $0.grant.mode = .standing
                }, by: F.daemonAuthor),
            at: F.receiverMac)
        let replacing = try F.input(
            newer, at: F.receiverMac, from: F.daemonAuthor, local: VaultLocalView(active: a1, held: widening))
        let replaced = VaultArrivalPolicy.effects(
            of: VaultArrivalPolicy.classify(replacing), for: replacing, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        #expect(!replaced.writes.contains(where: Self.isCopy))
    }

    @Test("Review fix of 2026-11-14: a kept copy of a held record carries the held-derived tag, a kept copy of an active record never does")
    func keptCopiesCarryTheTagOnlyWhenHeld() throws {
        func copies(_ effects: VaultArrivalEffects) -> [VaultParkedRecord] {
            effects.writes.compactMap {
                if case .putDeleted(let parked) = $0 { return parked }
                return nil
            }
        }
        func effects(_ entry: VaultEntry, over local: VaultLocalView) throws -> VaultArrivalEffects {
            let input = try F.input(entry, at: F.receiverMac, from: entry.authoredBy.flatMap { author in
                F.device(named: author.deviceID)
            }, local: local)
            return VaultArrivalPolicy.effects(
                of: VaultArrivalPolicy.classify(input), for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        }
        let (a1, h2) = try Self.activeAndHeldRotation()
        let both = VaultLocalView(active: a1, held: h2)
        let delivery = a1.entry.delivery

        // An apply that clears H keeps H, tagged.
        let disable = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: delivery) { $0.grant.mode = .disabled },
            by: F.macAuthor)
        #expect(copies(try effects(disable, over: both)) == [heldCopy(F.parked(h2, from: F.daemonAuthor.deviceID, expires: true))])
        #expect(copies(try effects(disable, over: both)).map(\.fromHeld) == [true])

        // A newer hold replacing H keeps H, tagged.
        let newer = try F.signed(
            F.entry(version: 3, author: F.daemonAuthor, msOffset: 2000, delivery: delivery) {
                $0.secret = .password("newer-held-rotation-secret")
            }, by: F.daemonAuthor)
        #expect(copies(try effects(newer, over: both)).map(\.fromHeld) == [true])

        // A rotation applied over A keeps A, not tagged; with H present and carrying H's content, only A is kept.
        let rotated = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: delivery) {
                $0.secret = .password("owner-rotation-secret")
            }, by: F.macAuthor)
        let overA = copies(try effects(rotated, over: VaultLocalView(active: a1)))
        #expect(overA == [F.parked(a1, from: F.macAuthor.deviceID, expires: true)])
        #expect(overA.map(\.fromHeld) == [nil])
        let confirmed = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: delivery) {
                $0.secret = .password("held-rotation-secret")
            }, by: F.macAuthor)
        #expect(copies(try effects(confirmed, over: both)).map(\.fromHeld) == [nil])
        // A rotation applied over A and H keeps both: A untagged first, H tagged.
        #expect(copies(try effects(rotated, over: both)).map(\.fromHeld) == [nil, true])

        // The stored form: the tag is absent unless set, so a copy of an active record has the bytes it always had.
        let untagged = try ProtocolJSON.encode(F.parked(a1, from: F.macAuthor.deviceID, expires: true))
        let tagged = try ProtocolJSON.encode(heldCopy(F.parked(h2, from: F.daemonAuthor.deviceID, expires: true)))
        #expect(!String(decoding: untagged, as: UTF8.self).contains("fromHeld"))
        #expect(String(decoding: tagged, as: UTF8.self).contains("fromHeld"))
    }

    @Test("Review fix of 2026-11-14: a kept copy of a held record carries the tag only when the view says H did not come from a trusted Mac, at all three effects")
    func keptCopiesAreTaggedOnlyWhenHeldFromAnotherDevice() throws {
        func copies(_ effects: VaultArrivalEffects) -> [VaultParkedRecord] {
            effects.writes.compactMap {
                if case .putDeleted(let parked) = $0 { return parked }
                return nil
            }
        }
        func effects(_ entry: VaultEntry, from author: VaultTestDevice, over local: VaultLocalView) throws
            -> VaultArrivalEffects
        {
            let input = try F.input(entry, at: F.receiverMac, from: author, local: local)
            return VaultArrivalPolicy.effects(
                of: VaultArrivalPolicy.classify(input), for: input, keepsRecentlyDeleted: true, nowMilliseconds: F.nowMS)
        }
        let (a1, h2) = try Self.activeAndHeldRotation()
        let delivery = a1.entry.delivery
        // The view's default is "not from a trusted Mac": the fact is unknown for an H stored before the marker existed.
        #expect(VaultLocalView(active: a1, held: h2).heldFromTrustedMac == false)
        let views: [(name: String, view: VaultLocalView, tagged: Bool)] = [
            ("not from a trusted Mac", VaultLocalView(active: a1, held: h2, heldFromTrustedMac: false), true),
            ("unknown", VaultLocalView(active: a1, held: h2), true),
            ("from a trusted Mac", VaultLocalView(active: a1, held: h2, heldFromTrustedMac: true), false),
        ]

        // Effect 1: an apply that clears H.
        let disable = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 2000, delivery: delivery) { $0.grant.mode = .disabled },
            by: F.macAuthor)
        // Effect 2: a newer hold replacing H.
        let newer = try F.signed(
            F.entry(version: 3, author: F.daemonAuthor, msOffset: 2000, delivery: delivery) {
                $0.secret = .password("newer-held-rotation-secret")
            }, by: F.daemonAuthor)
        // Effect 3: a withdrawal (an entry-domain record that leaves Self out of its delivery) removing H.
        let withdrawing = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 3000, delivery: F.delivery(F.macAuthor, F.relay)),
            by: F.macAuthor)

        for (name, view, tagged) in views {
            let tag: Bool? = tagged ? true : nil
            let cleared = copies(try effects(disable, from: F.macAuthor, over: view))
            #expect(cleared.map(\.fromHeld) == [tag], "apply, H \(name)")
            #expect(cleared.map(\.canonicalBytes) == [h2.canonicalBytes], "apply, H \(name)")

            let replaced = copies(try effects(newer, from: F.daemonAuthor, over: view))
            #expect(replaced.map(\.fromHeld) == [tag], "newer hold, H \(name)")
            #expect(replaced.map(\.canonicalBytes) == [h2.canonicalBytes], "newer hold, H \(name)")

            // The withdrawal also keeps A, an active record's copy, which is never tagged.
            let withdrawn = copies(try effects(withdrawing, from: F.macAuthor, over: view))
            #expect(withdrawn.map(\.fromHeld) == [nil, tag], "withdrawal, H \(name)")
            #expect(withdrawn.map(\.canonicalBytes) == [a1.canonicalBytes, h2.canonicalBytes], "withdrawal, H \(name)")
        }

        // The untagged copy is, but for the tag, the copy it always was: expiry and sender are unchanged.
        let trusted = copies(try effects(newer, from: F.daemonAuthor, over: views[2].view))
        #expect(trusted == [F.parked(h2, from: F.daemonAuthor.deviceID, expires: true)])
    }

    @Test("Item 1: what counts as a rotation (and so keeps a copy on a Mac), whatever history says")
    func rotationRule() throws {
        let author = F.daemonAuthor
        let a1 = F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author))
        var v2 = F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author))
        v2.secret = .password("arrival-password-2")
        // (Review fixes 2026-11-13, item 1, changed from "keeps no copy") Listing the old secret in history does not
        // stop the copy: the author writes history.
        v2.history = [
            VaultHistoryItem(secret: a1.secret, lineage: a1.lineage, replacedAt: VaultTestData.date(790_000_000))
        ]
        #expect(VaultArrivalPolicy.rotates(a1, to: v2))
        v2.history = []
        #expect(VaultArrivalPolicy.rotates(a1, to: v2))
        // The TOTP seed alone, the username alone, the secret's field alone.
        var seed = a1
        seed.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP")
        #expect(VaultArrivalPolicy.rotates(a1, to: seed))
        var user = a1
        user.username = "someone-else@example.com"
        #expect(VaultArrivalPolicy.rotates(a1, to: user))
        var field = a1
        field.secret = VaultSecret(field: .token, value: a1.secret.value)
        #expect(VaultArrivalPolicy.rotates(a1, to: field))
        // A label or policy change alone is not a rotation.
        var relabelled = a1
        relabelled.label = "Renamed"
        relabelled.grant.mode = .disabled
        #expect(!VaultArrivalPolicy.rotates(a1, to: relabelled))
        // Byte comparison: a canonically equivalent but different encoding is a different secret.
        var nfc = a1
        nfc.secret = .password("caf\u{E9}")
        var nfd = a1
        nfd.secret = .password("cafe\u{301}")
        #expect(VaultArrivalPolicy.rotates(nfc, to: nfd))
    }

    @Test("an applied version from an author later unpaired stays; its next version is refused (V2-D7)")
    func unpairedAuthor() async throws {
        let author = F.cloudAuthor
        let receiver = F.receiverMac
        let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: true)
        let a1 = try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author)), by: author)
        try await h.establish(a1, from: author)
        let v2 = try F.signed(
            F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author)) {
                $0.grant.mode = .disabled
            }, by: author)
        try await h.deliver(v2, from: author)
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 2)
        // Unpaired: no pin for the author or the sender any more.
        h.mesh.unpin(author.deviceID)
        let v3 = try F.signed(
            F.entry(version: 3, author: author, msOffset: 2000, delivery: F.standardDelivery(author: author)) {
                $0.grant.mode = .disabled
                $0.limits.perDay = 1
            }, by: author)
        try await h.deliver(v3, from: F.relay)
        #expect(h.audits.values.last?.reason == "authorUnknown")
        try await h.deliver(v3, from: author)
        #expect(h.audits.values.last?.reason == "senderUnknown")
        // v2 stays in force.
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 2)
        #expect(await h.effective()?.version == 2)
    }

    @Test("unknown top-level fields from a newer build are stored byte for byte and held as a widening")
    func unknownFieldsFromNewerBuild() async throws {
        let author = F.macAuthor
        let receiver = F.receiverDaemon
        let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: false)
        let a1 = try F.signed(F.entry(version: 1, author: author, delivery: F.standardDelivery(author: author)), by: author)
        try await h.establish(a1, from: author)
        var v2 = F.entry(version: 2, author: author, msOffset: 1000, delivery: F.standardDelivery(author: author))
        v2.unknownFields["fixtureFutureList"] = .array([.unsigned(UInt64.max), .string("alpha")])
        let signed = try F.signed(v2, by: author)
        try await h.deliver(signed, from: author)
        let held = await h.replicator.localView(F.entryID)?.held
        #expect(held?.canonicalBytes == (try F.arrival(signed, to: receiver)).canonicalBytes)
        #expect(held?.entry.unknownFieldNames == ["fixtureFutureList"])
        #expect(h.audits.values.last?.kind == .held)
    }

    // MARK: Item 2 at the classifier: arrivals are classified against the policy in force

    @Test("Item 2: an arrival neutral against A but wider than the sibling's narrowing is a widening, held")
    func classifiedAgainstTheMeet() throws {
        let receiver = F.receiverMac
        let delivery = F.standardDelivery(author: F.daemonAuthor)
        let a5 = try F.stored(try F.signed(
            F.entry(version: 5, author: F.daemonAuthor, msOffset: 5_000, delivery: delivery) { $0.grant.mode = .standing },
            by: F.daemonAuthor), at: receiver)
        let sibling = try F.stored(try F.signed(
            F.entry(version: 5, author: F.macAuthor, msOffset: 1_000, delivery: delivery) { $0.grant.mode = .disabled },
            by: F.macAuthor), at: receiver)
        let v6 = try F.signed(
            F.entry(version: 6, author: F.daemonAuthor, msOffset: 6_000, delivery: delivery) { $0.grant.mode = .standing },
            by: F.daemonAuthor)
        // Against A alone it would be neutral and applied.
        #expect(try F.classify(v6, at: receiver, from: F.daemonAuthor, local: VaultLocalView(active: a5)).outcome == .apply)
        let decision = try F.classify(
            v6, at: receiver, from: F.daemonAuthor, local: VaultLocalView(active: a5, sibling: sibling))
        #expect(decision.outcome == .hold)
        #expect(decision.change == .widening)
        #expect(decision.diff?.widened == [.grantMode])
        // The kept narrowing counts the same way.
        let kept = VaultEffectivePolicy.foldNarrowing(nil, sibling.entry)
        #expect(try F.classify(
            v6, at: receiver, from: F.daemonAuthor, local: VaultLocalView(active: a5, narrowing: kept)).outcome == .hold)
    }

    @Test("Item 2: the same sibling again is a duplicate, not a second conflict")
    func siblingDuplicateIgnored() throws {
        let receiver = F.receiverMac
        let delivery = F.standardDelivery(author: F.daemonAuthor)
        let a5 = try F.stored(try F.signed(
            F.entry(version: 5, author: F.daemonAuthor, msOffset: 5_000, delivery: delivery), by: F.daemonAuthor), at: receiver)
        let signedSibling = try F.signed(
            F.entry(version: 5, author: F.macAuthor, msOffset: 1_000, delivery: delivery) { $0.grant.mode = .disabled },
            by: F.macAuthor)
        let sibling = try F.stored(signedSibling, at: receiver)
        #expect(try F.classify(
            signedSibling, at: receiver, from: F.macAuthor, local: VaultLocalView(active: a5, sibling: sibling)).outcome
            == .ignore(.duplicate))
    }
}

// MARK: - Table T

@Suite("vault arrival classifier: table T")
struct VaultArrivalTableTTests {
    let kind = CredentialKind.vaultEntry(VaultArrivalFixture.entryID)
    let now = VaultArrivalFixture.nowMS

    func decide(
        _ kind: CredentialKind, deletedAtMS: Int64? = nil, sender: VaultDeviceFacts?, bit: Bool = true
    ) -> VaultTombstoneDecision {
        VaultArrivalPolicy.classifyTombstone(
            kind: kind,
            deletedAt: VaultReplicationRecord.date(milliseconds: deletedAtMS ?? now),
            nowMS: now, sender: sender, senderAdvertisesVaultEntries: bit)
    }

    @Test("T1 and T5: a member author with the bit, or Self, is honoured")
    func honoured() {
        #expect(decide(kind, sender: F.macAuthor.facts) == .honour)
        #expect(decide(kind, sender: F.daemonAuthor.facts) == .honour)
        #expect(decide(kind, sender: F.cloudAuthor.facts) == .honour)
        #expect(
            VaultArrivalPolicy.classifyTombstone(
                kind: kind, sender: F.receiverMac.facts, senderAdvertisesVaultEntries: true) == .honour)
    }

    @Test("T2: a malformed vault kind is refused", arguments: [
        "vault-entry/", "vault-entry/not-a-uuid",
        "vault-entry/0B5E3C2A-7D41-4F6E-9A10-000000000100",
        "vault-entry/0b5e3c2a-7d41-4f6e-9a10-000000000100x",
    ])
    func malformed(_ raw: String) {
        #expect(decide(CredentialKind(rawValue: raw), sender: F.macAuthor.facts) == .refuse(.malformedKind))
        #expect(
            VaultArrivalPolicy.classifyTombstone(
                kind: CredentialKind(rawValue: raw), sender: F.macAuthor.facts,
                senderAdvertisesVaultEntries: true) == .refuse(.malformedKind))
    }

    @Test("T2a: a tombstone more than a day and a second ahead, or not a number, is refused")
    func farFuture() {
        let limit = now + SharedStateClock.maxSkewMS + 1000
        #expect(decide(kind, deletedAtMS: limit, sender: F.macAuthor.facts) == .honour)
        #expect(decide(kind, deletedAtMS: limit + 1, sender: F.macAuthor.facts) == .refuse(.clockOutOfBounds))
        for date in [
            Date(timeIntervalSinceReferenceDate: .nan), .distantFuture,
            Date(timeIntervalSinceReferenceDate: .infinity), Date(timeIntervalSinceReferenceDate: 1e300),
        ] {
            #expect(
                VaultArrivalPolicy.classifyTombstone(
                    kind: kind, deletedAt: date, nowMS: now, sender: F.macAuthor.facts,
                    senderAdvertisesVaultEntries: true) == .refuse(.clockOutOfBounds))
        }
    }

    @Test("T3: no pin, a guest, a phone or an unknown kind is refused")
    func senders() {
        #expect(decide(kind, sender: nil) == .refuse(.senderUnknown))
        #expect(decide(kind, sender: F.guestAuthor.facts) == .refuse(.senderGuest))
        #expect(decide(kind, sender: F.phone.facts) == .refuse(.senderMayNotAuthor))
        #expect(decide(kind, sender: F.relay.with(kind: PeerKind(rawValue: "toaster")).facts) == .refuse(.senderMayNotAuthor))
    }

    @Test("T4: a member author without the bit (a 1042 Mac relaying) is refused")
    func noBit() {
        #expect(decide(kind, sender: F.macAuthor.facts, bit: false) == .refuse(.senderNoCapability))
    }
}

// MARK: - Table D

@Suite("vault admission: table D")
struct VaultAdmissionTests {
    let entry = VaultArrivalFixture.entry(
        version: 1, author: VaultArrivalFixture.macAuthor,
        delivery: VaultArrivalFixture.standardDelivery(author: VaultArrivalFixture.macAuthor) + [
            VaultDelivery(deviceID: "phone")
        ])

    func admit(_ device: VaultTestDevice, bit: Bool = true) -> VaultDeliveryRefusal? {
        VaultAdmission.mayDeliver(
            entry, to: device.facts, selfDeviceID: F.macAuthor.deviceID, recipientAdvertisesVaultEntries: bit)
    }

    @Test("D1 to D7")
    func rows() {
        #expect(admit(F.macAuthor) == .isSelf)
        #expect(admit(F.outsider) == .notInDelivery)
        #expect(admit(F.receiverDaemon, bit: false) == .noCapability)
        #expect(admit(F.phone) == .mayNotHold)
        #expect(admit(F.receiverGuest) == .guestDeferred)
        #expect(admit(F.receiverDaemon) == nil)
        #expect(admit(F.receiverMac) == nil)
    }

    @Test("D4a: a guest with a full grant is still deferred in V2")
    func guestDeferredWithGrant() {
        var guest = F.receiverGuest
        guest.grant = GuestGrant(
            deviceID: guest.deviceID, grants: [.credentialsReceive], projects: [], kinds: ["vault-entry/*"],
            revision: 1, grantedBy: F.macAuthor.deviceID, grantedAtMilliseconds: 1)
        #expect(admit(guest) == .guestDeferred)
    }

    @Test("D5 and D6 (for T6): the grant must hold credentials.receive and name vault-entry/* or the exact kind")
    func guestGrantRows() {
        func grant(_ grants: [DeviceGrant], _ kinds: [String]) -> GuestGrant {
            GuestGrant(
                deviceID: "receiver-guest", grants: grants, projects: [], kinds: kinds, revision: 1,
                grantedBy: "mac-author", grantedAtMilliseconds: 1)
        }
        let exact = CredentialKind.vaultEntry(entry.id).rawValue
        #expect(VaultAdmission.guestGrantRefusal(entry, grant: nil) == .guestWithoutGrant)
        #expect(VaultAdmission.guestGrantRefusal(entry, grant: grant([.meshView], ["vault-entry/*"])) == .guestWithoutGrant)
        #expect(VaultAdmission.guestGrantRefusal(entry, grant: grant([.credentialsReceive], ["vault-entry/*"])) == nil)
        #expect(VaultAdmission.guestGrantRefusal(entry, grant: grant([.credentialsReceive], [exact])) == nil)
        for pattern in ["*", "vault-*", "vault-entry/", "vault-entry/**", exact.uppercased(), "vault-entry/*/"] {
            #expect(
                VaultAdmission.guestGrantRefusal(entry, grant: grant([.credentialsReceive], [pattern]))
                    == .guestGrantLacksKind)
        }
    }
}
