import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// The arrival classifier against §6.1.3 of hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md, row by
// row, and the full product of table P. Every arrival goes through seal, open and check first
// (`VaultArrivalFixture`).

private typealias F = VaultArrivalFixture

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

    @Test("A4: a signature by another key is refused")
    func wrongKey() throws {
        // Signed by the relay's key but naming the Mac author.
        let forged = try VaultAuthorship.sign(
            unsigned(), domain: .entry, deviceID: F.macAuthor.deviceID, with: F.relay.identity.sign)
        let decision = try F.classify(forged, at: F.receiverDaemon, from: F.macAuthor)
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

    @Test("A5: a stub with the holder added after signing fails its signature")
    func stubWithHolderAdded() throws {
        var stub = try F.stub(
            of: unsigned(), version: 2, msOffset: 1000, delivery: F.delivery(F.macAuthor),
            by: F.macAuthor)
        stub.delivery.append(VaultDelivery(deviceID: F.receiverDaemon.deviceID))
        let decision = try F.classify(stub, at: F.receiverDaemon, from: F.macAuthor)
        #expect(decision.outcome == .refuse(.badSignature))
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

    @Test("O3: a newer entry-domain record without Self withdraws it (the rule keys on delivery)")
    func withdrawByDelivery() throws {
        let active = try stored(try make(1))
        let removed = try make(2, ms: 1000, delivery: F.delivery(author, F.relay))
        let decision = try classify(removed, VaultLocalView(active: active))
        #expect(decision.outcome == .withdraw)
        #expect(decision.change == .withdrawal)
        #expect(decision.verifiedDomain == .entry)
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

    // MARK: Item 2 at the classifier: arrivals are classified against the policy in force

}

// MARK: - Table T

// MARK: - Table D
