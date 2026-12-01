import Foundation
import HydrangeaProtocol

// The arrival classifier (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.3, §6.1.4 W2):
// what a receiving device does with a vault record that passed table R, and with a vault
// tombstone; and table D, what a sender may seal to whom.
//
// Pure and total. Every input but the local view came from another device. The tables are
// evaluated in order S (rows S3 to S6; the others run before an arrival exists), A, O, C, P and H;
// within a table the first matching row wins and each ends in an "otherwise" row, so every arrival
// gets exactly one outcome.
//
// V2-D8 (owner, strict): no new entry or widening is ever applied on arrival, for any author;
// `autoAccept` is read only by `VaultPolicyDiff` (the `delivery` field, V2-D9), never by table P.
// The author class is computed, logged and audited, and since V3 decides one thing (decision t,
// table P3 of §6.2.3): a version that rotates is held unless its author is a trusted Mac
// (`memberMac`, rule K), whatever its change class.

// MARK: - Device facts

package enum VaultAuthorClass: String, Sendable, Codable {
    case memberMac, memberDaemon
}

/// What this device knows about another device from its pin (or about itself).
package struct VaultDeviceFacts: Sendable, Equatable {
    package var deviceID: String
    package var kind: PeerKind
    package var isGuest: Bool
    /// The pin's scope; `memberMac` needs `.control`.
    package var scope: DeviceScope
    package var signingPublicKey: Data?
    package var grant: GuestGrant?

    package init(
        deviceID: String, kind: PeerKind, isGuest: Bool, scope: DeviceScope,
        signingPublicKey: Data?, grant: GuestGrant? = nil
    ) {
        self.deviceID = deviceID
        self.kind = kind
        self.isGuest = isGuest
        self.scope = scope
        self.signingPublicKey = signingPublicKey
        self.grant = grant
    }

    /// Whether the kind may hold and author vault entries: `mac`, `headless` or `cloud`.
    var isVaultKind: Bool { kind == .mac || kind == .headless || kind == .cloud }

    /// nil for a guest, and for a kind other than mac, headless and cloud. `memberMac` only for
    /// kind `mac` at scope `.control`; every other member author is `memberDaemon`. Logged and
    /// audited. Since V3 it decides one outcome (decision t, table P3 of §6.2.3): a version that
    /// rotates is held unless its author is `memberMac`, which after the tenancy fix K0 is rule K's
    /// trusted Mac. It decides nothing else (V2-D8 still holds for new entries and widenings).
    package var authorClass: VaultAuthorClass? {
        guard !isGuest, isVaultKind else { return nil }
        return kind == .mac && scope == .control ? .memberMac : .memberDaemon
    }
}

// MARK: - Local view

/// A record as this device holds it: the decoded entry and the exact bytes received.
package struct VaultStoredRecord: Sendable, Equatable {
    package var entry: VaultEntry
    package var canonicalBytes: Data

    package init(entry: VaultEntry, canonicalBytes: Data) {
        self.entry = entry
        self.canonicalBytes = canonicalBytes
    }

    package var order: VaultOrder { VaultOrder(entry) }

    /// Equal when the bytes are equal (a non-number date is never equal to itself, so the
    /// entry's own `==` is not used).
    package static func == (a: VaultStoredRecord, b: VaultStoredRecord) -> Bool {
        a.canonicalBytes == b.canonicalBytes
    }
}

extension VaultStoredRecord: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    package var description: String {
        "VaultStoredRecord(id: \(entry.id.uuidString.lowercased()), version: \(entry.version))"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(
            self,
            children: ["id": entry.id.uuidString.lowercased(), "version": entry.version],
            displayStyle: .struct)
    }
}

/// The local state of one entry: A, H, F, Dm and the sibling (§6.1.3 Terms).
package struct VaultLocalView: Sendable, Equatable {
    package var active: VaultStoredRecord?
    package var held: VaultStoredRecord?
    package var floor: VaultFloor?
    package var dismissed: VaultFloor?
    /// The conflict item when it holds a record with A's version (the sibling the policy meet
    /// includes); else nil.
    package var sibling: VaultStoredRecord?
    /// (Review fixes 2026-11-13, item 2) The kept narrowing (`VaultLocalStateKey.narrowing`): the
    /// policy of records that left the meet while narrower than what replaced them. Policy fields
    /// only; it joins the meet like the sibling.
    package var narrowing: VaultEntry?
    /// (Review fix of 2026-11-14) Whether H came from a trusted Mac when this device held it
    /// (`VaultParkedRecord.heldFromTrustedMac`). A copy kept of such an H is an ordinary copy, never evicted before it
    /// expires; a copy of any other H is held-derived (`VaultParkedRecord.fromHeld`) and may be evicted. false when
    /// nothing is held and when the fact is unknown (an H stored before the marker existed): unknown reads as NOT from
    /// a trusted Mac, the side a device that is not a Mac cannot abuse. The store's `view` leaves it false; the
    /// replicator fills it from the held item.
    package var heldFromTrustedMac: Bool

    package init(
        active: VaultStoredRecord? = nil, held: VaultStoredRecord? = nil, floor: VaultFloor? = nil,
        dismissed: VaultFloor? = nil, sibling: VaultStoredRecord? = nil, narrowing: VaultEntry? = nil,
        heldFromTrustedMac: Bool = false
    ) {
        self.active = active
        self.held = held
        self.floor = floor
        self.dismissed = dismissed
        self.sibling = sibling
        self.narrowing = narrowing
        self.heldFromTrustedMac = heldFromTrustedMac
    }

    /// (Review fixes 2026-11-13, item 2) The policy an arrival at `order` is classified against
    /// besides A: A met with the sibling and the kept narrowing, and with H when the arrival is
    /// newer than H (so that applying or holding it would displace H). nil when there is no A, or
    /// when nothing narrows A (the comparison with A alone then decides). A's kind and unknown
    /// fields, as in the effective policy.
    package func policyBase(forArrivalAt order: VaultOrder) -> VaultEntry? {
        guard let active else { return nil }
        var others: [VaultEntry] = []
        if let sibling { others.append(sibling.entry) }
        if let narrowing { others.append(narrowing) }
        if let held, held.order < order { others.append(held.entry) }
        guard !others.isEmpty else { return nil }
        var base = active.entry
        for other in others { base = VaultEffectivePolicy.meet(base, other) }
        base.kind = active.entry.kind
        base.unknownFields = active.entry.unknownFields
        return base
    }
}

package struct VaultArrivalInput: Sendable {
    package var arrival: VaultArrival
    /// nil: the sender has no pin.
    package var sender: VaultDeviceFacts?
    package var senderAdvertisesVaultEntries: Bool
    /// nil: no pin; Self's own facts when Self is the author.
    package var author: VaultDeviceFacts?
    package var selfDeviceID: String
    package var local: VaultLocalView

    package init(
        arrival: VaultArrival, sender: VaultDeviceFacts?, senderAdvertisesVaultEntries: Bool,
        author: VaultDeviceFacts?, selfDeviceID: String, local: VaultLocalView
    ) {
        self.arrival = arrival
        self.sender = sender
        self.senderAdvertisesVaultEntries = senderAdvertisesVaultEntries
        self.author = author
        self.selfDeviceID = selfDeviceID
        self.local = local
    }
}

// MARK: - Decisions

package enum VaultChangeClass: String, Sendable, Codable, CaseIterable {
    case newEntry, widening, narrowing, rotation, neutral, withdrawal
}

package enum VaultIgnoreReason: String, Sendable, Codable, CaseIterable {
    case belowFloor, notInDelivery, notNewer, duplicate, olderThanHeld, dismissed, tombstoned
}

package enum VaultArrivalOutcome: Sendable, Equatable {
    /// (V2-D8) Never an auto-accepted new entry or widening.
    case apply
    case hold
    case withdraw
    case keepConflict
    case ignore(VaultIgnoreReason)
    case refuse(VaultArrivalRefusal)
}

package struct VaultArrivalDecision: Sendable, Equatable {
    package var outcome: VaultArrivalOutcome
    package var change: VaultChangeClass?
    package var diff: VaultPolicyDiff?
    package var authorClass: VaultAuthorClass?
    package var verifiedDomain: VaultAuthorship.Domain?
    /// The record this decision displaces into the conflict item (V2-D3), if any.
    package var conflictLoser: VaultStoredRecord?
    /// After an apply: delete the held record (row H1).
    package var clearsHeld: Bool
    /// (V3, table P3 of §6.2.3) Why the arrival is held, in table P3's order; set only for `.hold`, else empty. The
    /// hold writes it into the parked record (`VaultParkedRecord.heldFor`), where rule E and table L3 read it.
    package var heldFor: [VaultHeldReason]

    package init(
        outcome: VaultArrivalOutcome, change: VaultChangeClass? = nil, diff: VaultPolicyDiff? = nil,
        authorClass: VaultAuthorClass? = nil, verifiedDomain: VaultAuthorship.Domain? = nil,
        conflictLoser: VaultStoredRecord? = nil, clearsHeld: Bool = false, heldFor: [VaultHeldReason] = []
    ) {
        self.outcome = outcome
        self.change = change
        self.diff = diff
        self.authorClass = authorClass
        self.verifiedDomain = verifiedDomain
        self.conflictLoser = conflictLoser
        self.clearsHeld = clearsHeld
        self.heldFor = heldFor
    }
}

// MARK: - Policy diff

/// The policy fields of an entry: everything that decides who or what may use its secret.
package enum VaultPolicyField: String, Sendable, Codable, CaseIterable {
    case kind, bindings, ssoOrigins, revealUsername
    case grantMode, grantDevices, grantExecutors, grantMinTier, grantProducts
    case limitsPerHour, limitsPerDay, limitsConcurrent, limitsWindow, limitsNotAfter, grantLease, unknownFields
    case delivery
}

/// How an arriving version differs from the active one, field by field (§6.1.4, the "Wider and
/// the meet" table). A set-valued field can be both widened and narrowed by one version.
package struct VaultPolicyDiff: Sendable, Equatable {
    package var widened: Set<VaultPolicyField>
    package var narrowed: Set<VaultPolicyField>
    /// The secret, username, TOTP or lineage differ.
    package var rotated: Bool

    package init(
        widened: Set<VaultPolicyField> = [], narrowed: Set<VaultPolicyField> = [],
        rotated: Bool = false
    ) {
        self.widened = widened
        self.narrowed = narrowed
        self.rotated = rotated
    }

    /// The widened fields' raw values sorted, else the narrowed ones' (the audit and log `fields`).
    package var fieldNames: [String] {
        (widened.isEmpty ? narrowed : widened).map(\.rawValue).sorted()
    }

    package static func compare(from active: VaultEntry, to arriving: VaultEntry) -> VaultPolicyDiff {
        var diff = VaultPolicyDiff()
        func mark(_ field: VaultPolicyField, wider: Bool, narrower: Bool) {
            if wider { diff.widened.insert(field) }
            if narrower { diff.narrowed.insert(field) }
        }

        // kind: any change is a widening (fail closed, choice 3).
        mark(.kind, wider: active.kind.rawValue != arriving.kind.rawValue, narrower: false)

        // bindings: an arriving binding no active binding covers widens; an active binding no
        // arriving binding covers narrows.
        mark(
            .bindings,
            wider: arriving.bindings.contains { new in !active.bindings.contains { $0.covers(new) } },
            narrower: active.bindings.contains { old in !arriving.bindings.contains { $0.covers(old) } })

        // ssoOrigins: an origin added or removed.
        let oldOrigins = Set(active.ssoOrigins.map(VaultBytes.init))
        let newOrigins = Set(arriving.ssoOrigins.map(VaultBytes.init))
        mark(
            .ssoOrigins, wider: !newOrigins.isSubset(of: oldOrigins),
            narrower: !oldOrigins.isSubset(of: newOrigins))

        mark(
            .revealUsername, wider: !active.revealUsername && arriving.revealUsername,
            narrower: active.revealUsername && !arriving.revealUsername)

        // grant.mode: disabled < perUse < standing.
        let oldMode = modeRank(active.grant.mode)
        let newMode = modeRank(arriving.grant.mode)
        mark(.grantMode, wider: newMode > oldMode, narrower: newMode < oldMode)

        let devices = setChange(active.grant.devices, arriving.grant.devices)
        mark(.grantDevices, wider: devices.wider, narrower: devices.narrower)
        let executors = setChange(active.grant.executors, arriving.grant.executors)
        mark(.grantExecutors, wider: executors.wider, narrower: executors.narrower)

        // minTier: a larger tier is a weaker one.
        mark(
            .grantMinTier, wider: arriving.grant.minTier > active.grant.minTier,
            narrower: arriving.grant.minTier < active.grant.minTier)

        // products: nil is unrestricted.
        switch (active.grant.products, arriving.grant.products) {
        case (nil, nil):
            break
        case (.some, nil):
            mark(.grantProducts, wider: true, narrower: false)
        case (nil, .some):
            mark(.grantProducts, wider: false, narrower: true)
        case (.some(let old), .some(let new)):
            let products = setChange(old, new)
            mark(.grantProducts, wider: products.wider, narrower: products.narrower)
        }

        let oldLimits = active.limits
        let newLimits = arriving.limits
        mark(
            .limitsPerHour, wider: newLimits.perHour > oldLimits.perHour,
            narrower: newLimits.perHour < oldLimits.perHour)
        mark(
            .limitsPerDay, wider: newLimits.perDay > oldLimits.perDay,
            narrower: newLimits.perDay < oldLimits.perDay)
        mark(
            .limitsConcurrent, wider: newLimits.concurrent > oldLimits.concurrent,
            narrower: newLimits.concurrent < oldLimits.concurrent)

        // window: nil is any time; windows compared as whole values.
        switch (oldLimits.window, newLimits.window) {
        case (nil, nil):
            break
        case (.some, nil):
            mark(.limitsWindow, wider: true, narrower: false)
        case (nil, .some):
            mark(.limitsWindow, wider: false, narrower: true)
        case (.some(let old), .some(let new)):
            mark(
                .limitsWindow, wider: new.contains { !old.contains($0) },
                narrower: old.contains { !new.contains($0) })
        }

        // notAfter: nil (or a date that is not a number, which never expires) is the widest.
        let oldNotAfter = notAfterKey(oldLimits.notAfter)
        let newNotAfter = notAfterKey(newLimits.notAfter)
        mark(.limitsNotAfter, wider: newNotAfter > oldNotAfter, narrower: newNotAfter < oldNotAfter)

        // lease: nil (or an expiry that is not a number, which is always expired) is the
        // narrowest; a change of `renewedBy` alone is neutral (choice 4).
        let oldLease = leaseKey(active.grantLease)
        let newLease = leaseKey(arriving.grantLease)
        mark(.grantLease, wider: newLease > oldLease, narrower: newLease < oldLease)

        // Unknown top-level fields: any difference is a widening (this build cannot tell what
        // they restrict).
        mark(.unknownFields, wider: active.unknownFields != arriving.unknownFields, narrower: false)

        // delivery (V2-D9): a device added or its autoAccept turned on widens; the reverse
        // narrows. A duplicate device (refused by validation) reads as the narrower value on the
        // active side and the wider on the arriving side, so it can only add widenings.
        let oldDelivery = Dictionary(
            active.delivery.map { (VaultBytes($0.deviceID), $0.autoAccept) },
            uniquingKeysWith: { $0 && $1 })
        let newDelivery = Dictionary(
            arriving.delivery.map { (VaultBytes($0.deviceID), $0.autoAccept) },
            uniquingKeysWith: { $0 || $1 })
        var deliveryWider = false
        var deliveryNarrower = false
        for (device, autoAccept) in newDelivery {
            if let old = oldDelivery[device] {
                if autoAccept && !old { deliveryWider = true }
                if !autoAccept && old { deliveryNarrower = true }
            } else {
                deliveryWider = true
            }
        }
        for device in oldDelivery.keys where newDelivery[device] == nil {
            deliveryNarrower = true
        }
        mark(.delivery, wider: deliveryWider, narrower: deliveryNarrower)

        // Rotation: the secret, username, TOTP or lineage, compared byte for byte.
        diff.rotated =
            !sameSecret(active.secret, arriving.secret)
            || !sameOptionalText(active.username, arriving.username)
            || !sameTOTP(active.totp, arriving.totp)
            || VaultReplicationRecord.milliseconds(active.lineage)
                != VaultReplicationRecord.milliseconds(arriving.lineage)
        return diff
    }

    /// Whether `new` adds an element to `old` (wider) and whether it drops one (narrower), byte
    /// for byte.
    private static func setChange(_ old: [String], _ new: [String]) -> (wider: Bool, narrower: Bool) {
        let oldSet = Set(old.map(VaultBytes.init))
        let newSet = Set(new.map(VaultBytes.init))
        return (!newSet.isSubset(of: oldSet), !oldSet.isSubset(of: newSet))
    }

    static func modeRank(_ mode: VaultGrant.Mode) -> Int {
        switch mode {
        case .disabled: 0
        case .perUse: 1
        case .standing: 2
        }
    }

    /// `limits.notAfter` as a total order key: nil and a non-number are +infinity (never expire).
    static func notAfterKey(_ date: Date?) -> Double {
        guard let value = date?.timeIntervalSinceReferenceDate, !value.isNaN else {
            return .infinity
        }
        return value
    }

    /// `grantLease.expiresAt` as a total order key: no lease and a non-number expiry are
    /// -infinity (V1's evaluator treats both as expired).
    static func leaseKey(_ lease: VaultGrantLease?) -> Double {
        guard let value = lease?.expiresAt.timeIntervalSinceReferenceDate, !value.isNaN else {
            return -.infinity
        }
        return value
    }
}

/// A string compared and hashed by its UTF-8 bytes. `String`'s own `==` treats canonically
/// equivalent Unicode as equal, which would let two different secrets or identifiers compare equal.
struct VaultBytes: Hashable {
    let bytes: [UInt8]
    init(_ text: String) { bytes = Array(text.utf8) }
}

func sameText(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

func sameOptionalText(_ a: String?, _ b: String?) -> Bool {
    switch (a, b) {
    case (nil, nil): true
    case (.some(let x), .some(let y)): sameText(x, y)
    default: false
    }
}

func sameSecret(_ a: VaultSecret, _ b: VaultSecret) -> Bool {
    a.field == b.field && sameText(a.value, b.value)
}

func sameTOTP(_ a: VaultTOTP?, _ b: VaultTOTP?) -> Bool {
    switch (a, b) {
    case (nil, nil): true
    case (.some(let x), .some(let y)):
        sameText(x.seedBase32, y.seedBase32) && x.algorithm == y.algorithm
            && x.digits == y.digits && x.period == y.period
    default: false
    }
}

// MARK: - Tombstones and admission results

package enum VaultTombstoneDecision: Sendable, Equatable {
    case honour
    case refuse(VaultArrivalRefusal)
}

package enum VaultDeliveryRefusal: String, Sendable, Codable, CaseIterable {
    case isSelf, notInDelivery, noCapability, mayNotHold, guestWithoutGrant, guestGrantLacksKind
    case guestDeferred
}

// MARK: - Classifier

package enum VaultArrivalPolicy {
    /// Rows S3 to S6 and tables A, O, C, P and H. (S1, S2, S7, S8 and R happen before an arrival
    /// exists.)
    package static func classify(_ input: VaultArrivalInput) -> VaultArrivalDecision {
        let entry = input.arrival.entry
        let bytes = input.arrival.canonicalBytes
        let order = input.arrival.order

        // Table S, rows S3 to S6.
        guard let sender = input.sender else { return refused(.senderUnknown) }
        if sender.isGuest { return refused(.senderGuest) }
        if !sender.isVaultKind { return refused(.senderMayNotHold) }
        if !input.senderAdvertisesVaultEntries { return refused(.senderNoCapability) }

        // Table A.
        guard let authorship = entry.authoredBy else { return refused(.unsigned) }
        // A2. Facts for a device other than the one `authoredBy` names are no pin of the author.
        guard let author = input.author, sameText(author.deviceID, authorship.deviceID) else {
            return refused(.authorUnknown)
        }
        guard let key = author.signingPublicKey else { return refused(.authorKeyMissing) }
        guard let domain = VaultAuthorship.verifiedDomain(of: entry, signingPublicKey: key) else {
            return refused(.badSignature)
        }
        let selfInDelivery = entry.delivery.contains { sameText($0.deviceID, input.selfDeviceID) }
        if domain == .withdrawal && selfInDelivery {
            return refused(.stubForHolder, domain: domain)
        }
        if author.isGuest { return refused(.authorGuest, domain: domain) }
        guard let authorClass = author.authorClass else {
            return refused(.authorMayNotAuthor, domain: domain)
        }
        guard sameText(entry.clock.deviceID, authorship.deviceID) else {
            return refused(.clockNotAuthor, domain: domain)
        }
        let senderIsAuthor = sameText(sender.deviceID, authorship.deviceID)
        if !senderIsAuthor, !entry.delivery.contains(where: { sameText($0.deviceID, sender.deviceID) }) {
            return refused(.senderNotInDelivery, domain: domain)
        }

        // A10: from here every decision carries the author class and the domain.
        func decide(
            _ outcome: VaultArrivalOutcome, change: VaultChangeClass? = nil,
            diff: VaultPolicyDiff? = nil, loser: VaultStoredRecord? = nil, clearsHeld: Bool = false
        ) -> VaultArrivalDecision {
            VaultArrivalDecision(
                outcome: outcome, change: change, diff: diff, authorClass: authorClass,
                verifiedDomain: domain, conflictLoser: loser, clearsHeld: clearsHeld)
        }

        // Table O.
        let local = input.local
        let active = local.active
        let held = local.held

        // O1.
        if let floor = local.floor, order <= floor.order { return decide(.ignore(.belowFloor)) }

        // O1a. Subtraction only after the comparison, so nothing can overflow.
        let heldVersions = [active?.entry.version, held?.entry.version, local.floor?.order.version]
            .compactMap { $0 }
        if let highest = heldVersions.max(), entry.version > highest,
            entry.version - highest > VaultReplicationRecord.maxVersionStep
        {
            return decide(.refuse(.versionJump))
        }

        // O2 to O4: Self is not in the arriving delivery. A withdrawal-domain record always lands
        // here (A5), so no stub is ever stored or applied.
        if !selfInDelivery {
            let present = [active, held].compactMap { $0 }
            // O2.
            if present.isEmpty { return decide(.ignore(.notInDelivery)) }
            // O3.
            if present.contains(where: { $0.order < order }) {
                return decide(.withdraw, change: .withdrawal)
            }
            // O4: older than (or equal to) every A and H; an equal order with other bytes is
            // divergent.
            if present.contains(where: { $0.order == order && $0.canonicalBytes != bytes }) {
                return decide(.refuse(.divergent))
            }
            return decide(.ignore(.notNewer))
        }

        // O5: only a record that may be stored is validated.
        do throws(VaultEntryValidationError) {
            try VaultEntryCodec.validate(entry)
        } catch {
            return decide(.refuse(.invalid))
        }

        if let active {
            if order == active.order {
                // O6, O7.
                return active.canonicalBytes == bytes
                    ? decide(.ignore(.duplicate)) : decide(.refuse(.divergent))
            }
            if order < active.order {
                // The sibling already kept, again: a duplicate (no rewrite, no second audit event).
                if let sibling = local.sibling, sibling.canonicalBytes == bytes {
                    return decide(.ignore(.duplicate))
                }
                // O8: an older sibling (same version) is kept as the conflict item. A live sibling
                // it replaces is folded into the kept narrowing first (effects), so neither
                // sibling's narrowing leaves the meet.
                if entry.version == active.entry.version, bytes != active.canonicalBytes {
                    return decide(
                        .keepConflict,
                        diff: VaultPolicyDiff.compare(from: active.entry, to: entry),
                        loser: VaultStoredRecord(entry: entry, canonicalBytes: bytes))
                }
                // O9.
                return decide(.ignore(.notNewer))
            }
        }

        // The held record itself, again (interpretation: the divergence rule of O4 and O7
        // applies to H too, ahead of table C, whatever the class).
        if let held, held.order == order {
            return held.canonicalBytes == bytes
                ? decide(.ignore(.duplicate)) : decide(.refuse(.divergent))
        }

        // O10, O11 and table C.
        let change: VaultChangeClass
        var diff: VaultPolicyDiff? = nil
        var activeLoser: VaultStoredRecord? = nil
        if let active {
            // (Review fixes 2026-11-13, item 2) Compared with A, and with the policy in force (A met
            // with the sibling, the kept narrowing and, when the arrival would displace it, H): a
            // field the arrival widens against either is a widening, so it is held, never applied
            // past a narrowing that is in force.
            var compared = VaultPolicyDiff.compare(from: active.entry, to: entry)
            if let base = local.policyBase(forArrivalAt: order) {
                compared.widened.formUnion(VaultPolicyDiff.compare(from: base, to: entry).widened)
            }
            diff = compared
            if !compared.widened.isEmpty {
                change = .widening
            } else if !compared.narrowed.isEmpty {
                change = .narrowing
            } else if compared.rotated {
                change = .rotation
            } else {
                change = .neutral
            }
            // O11: a newer sibling, or an older lineage with a different secret, displaces A
            // into the conflict item (only if the arrival is applied).
            let sameVersion = entry.version == active.entry.version
            var olderLineage = false
            if let newLineage = VaultReplicationRecord.milliseconds(entry.lineage),
                let oldLineage = VaultReplicationRecord.milliseconds(active.entry.lineage)
            {
                olderLineage = newLineage < oldLineage
            }
            if sameVersion || (olderLineage && !sameSecret(entry.secret, active.entry.secret)) {
                activeLoser = active
            }
        } else {
            change = .newEntry
        }

        // Table P3 (§6.2.3; V2-D8 for new entries and widenings, decision t for rotations), then table H. `autoAccept`
        // decides nothing; the author class decides one thing: a version that rotates (`diff.rotated`: the secret's value
        // or field, the username, the TOTP seed or parameters, or the lineage differ from A) is held unless its author is
        // a trusted Mac (rule K: `memberMac`, member of kind mac at control scope), whatever its change class. A held
        // narrowing still narrows at once: H joins the meet (`VaultEffectivePolicy.effective`); only its content waits.
        let rotatesUntrusted = (diff?.rotated ?? false) && authorClass != .memberMac
        var heldFor: [VaultHeldReason] = []
        switch change {
        case .newEntry:
            heldFor = [.newEntry]
        case .widening:
            heldFor = rotatesUntrusted ? [.widening, .rotation] : [.widening]
        case .narrowing, .rotation:
            if rotatesUntrusted { heldFor = [.rotation] }
        case .neutral, .withdrawal:
            // `neutral` never rotates (table C). `withdrawal` cannot reach this point, so the hold block has no
            // `|| change == .withdrawal`: a withdrawal-domain record names Self (refused `stubForHolder` at row A5
            // above) or does not (and every arrival that does not name Self returned at rows O2 to O4 above, O3 being
            // the one that withdraws), and `change` here is only table C's class or `newEntry`. The case is listed only
            // because the switch is exhaustive, and it holds nothing. Pinned by
            // `VaultArrivalPolicyTests.withdrawalNeverClassifiesAsAHold`.
            break
        }
        if !heldFor.isEmpty {
            // H3.
            if let dismissed = local.dismissed, order <= dismissed.order {
                return decide(.ignore(.dismissed), change: change, diff: diff)
            }
            var heldLoser: VaultStoredRecord? = nil
            if let held {
                // H5 ran above (equal order). H6.
                if held.order > order {
                    return decide(.ignore(.olderThanHeld), change: change, diff: diff)
                }
                // H7: an older sibling H with a different secret goes to the conflict item.
                if held.entry.version == entry.version, !sameSecret(held.entry.secret, entry.secret) {
                    heldLoser = held
                }
            }
            // H4, H7.
            var holding = decide(.hold, change: change, diff: diff, loser: heldLoser)
            holding.heldFor = heldFor
            return holding
        }
        // H1, H2: a narrowing or a rotation by a trusted Mac, a narrowing that does not rotate, a neutral change.
        let clears = held.map { $0.order <= order } ?? false
        return decide(.apply, change: change, diff: diff, loser: activeLoser, clearsHeld: clears)
    }

    /// Rows T2 to T5. A local deletion passes Self's facts and `true`. Row T2a needs the
    /// tombstone's date; the node calls the overload below, which runs it in its place.
    package static func classifyTombstone(
        kind: CredentialKind, sender: VaultDeviceFacts?, senderAdvertisesVaultEntries: Bool
    ) -> VaultTombstoneDecision {
        // T2.
        guard kind.vaultEntryID != nil else { return .refuse(.malformedKind) }
        return classifyTombstoneSender(sender, senderAdvertisesVaultEntries)
    }

    /// Rows T2, T2a, T3, T4 and T5 in order: the frozen overload with row T2a, which refuses a
    /// `deletedAt` that does not convert to milliseconds or that is more than
    /// `SharedStateClock.maxSkewMS` plus one second ahead of `nowMS`.
    package static func classifyTombstone(
        kind: CredentialKind, deletedAt: Date, nowMS: Int64, sender: VaultDeviceFacts?,
        senderAdvertisesVaultEntries: Bool
    ) -> VaultTombstoneDecision {
        guard kind.vaultEntryID != nil else { return .refuse(.malformedKind) }
        guard tombstoneDateWithinBounds(deletedAt, nowMS: nowMS) else {
            return .refuse(.clockOutOfBounds)
        }
        return classifyTombstoneSender(sender, senderAdvertisesVaultEntries)
    }

    /// Row T2a's bound.
    package static func tombstoneDateWithinBounds(_ deletedAt: Date, nowMS: Int64) -> Bool {
        guard let deletedMS = VaultReplicationRecord.milliseconds(deletedAt) else { return false }
        let (withSkew, overflow1) = nowMS.addingReportingOverflow(SharedStateClock.maxSkewMS)
        if overflow1 { return true }
        let (limit, overflow2) = withSkew.addingReportingOverflow(1000)
        return overflow2 || deletedMS <= limit
    }

    private static func classifyTombstoneSender(
        _ sender: VaultDeviceFacts?, _ advertises: Bool
    ) -> VaultTombstoneDecision {
        // T3.
        guard let sender else { return .refuse(.senderUnknown) }
        if sender.isGuest { return .refuse(.senderGuest) }
        guard sender.authorClass != nil else { return .refuse(.senderMayNotAuthor) }
        // T4.
        guard advertises else { return .refuse(.senderNoCapability) }
        // T5.
        return .honour
    }

    /// Whether applying `arriving` in place of `active` rotates it: the secret (value or field), the
    /// username, the TOTP seed or parameters, or the lineage differ, byte for byte (V2-D10 as
    /// revised by the review fixes of 2026-11-13, item 1). On a Mac the displaced A is then kept as
    /// a recently-deleted copy, whatever `arriving.history` says: the author writes `history`, so
    /// it proves nothing about what the receiver still holds.
    package static func rotates(_ active: VaultEntry, to arriving: VaultEntry) -> Bool {
        !sameSecret(active.secret, arriving.secret)
            || !sameOptionalText(active.username, arriving.username)
            || !sameTOTP(active.totp, arriving.totp)
            || VaultReplicationRecord.milliseconds(active.lineage)
                != VaultReplicationRecord.milliseconds(arriving.lineage)
    }

    private static func refused(
        _ reason: VaultArrivalRefusal, domain: VaultAuthorship.Domain? = nil
    ) -> VaultArrivalDecision {
        VaultArrivalDecision(outcome: .refuse(reason), verifiedDomain: domain)
    }
}

// MARK: - Effects

/// One local-state write a decision implies, in the order to perform it.
package enum VaultArrivalWrite: Sendable, Equatable {
    /// The arrival's received bytes become A.
    case putActive(VaultStoredRecord)
    case removeActive
    case putHeld(VaultParkedRecord)
    case removeHeld
    case putConflict(VaultParkedRecord)
    case removeConflict
    case putFloor(VaultFloor)
    /// A recently-deleted copy (V2-D10), only on a receiver that keeps them.
    case putDeleted(VaultParkedRecord)
    /// (Review fixes 2026-11-13, item 2) The kept narrowing, replaced by this policy entry.
    case putNarrowing(VaultEntry)
    case removeNarrowing
}

/// What a decision does to local state, which audit events it writes and its log verb. Pure; the
/// replicator performs the writes in order.
package struct VaultArrivalEffects: Sendable, Equatable {
    package var writes: [VaultArrivalWrite]
    package var audit: [VaultAuditKind]
    /// `applied`, `held`, `withdrawn`, `conflict`, `ignored` or `refused`.
    package var verb: String
    /// The audit and log `fields`: the widened, else the narrowed, policy fields, sorted.
    package var fields: [String]

    package init(writes: [VaultArrivalWrite], audit: [VaultAuditKind], verb: String, fields: [String]) {
        self.writes = writes
        self.audit = audit
        self.verb = verb
        self.fields = fields
    }
}

extension VaultArrivalPolicy {
    /// The writes and audit kinds of `decision` for `input` (§6.1.3 tables O, P and H and the
    /// recently-deleted rule under table P). `keepsRecentlyDeleted` is the delegate's
    /// `vaultKeepsRecentlyDeleted()`. Copies are kept before anything is removed. On a withdrawal
    /// only the records that are removed (those older than the arrival) are kept as copies.
    package static func effects(
        of decision: VaultArrivalDecision, for input: VaultArrivalInput,
        keepsRecentlyDeleted: Bool, nowMilliseconds: Int64
    ) -> VaultArrivalEffects {
        let arrival = VaultStoredRecord(
            entry: input.arrival.entry, canonicalBytes: input.arrival.canonicalBytes)
        let senderID = input.sender?.deviceID ?? ""
        let expiry = expiresAt(nowMilliseconds)
        let fields = decision.diff?.fieldNames ?? []

        func parked(
            _ record: VaultStoredRecord, from device: String, expires: Int64?, fields: [String] = [],
            fromHeld: Bool = false
        ) -> VaultParkedRecord {
            VaultParkedRecord(
                canonicalBytes: record.canonicalBytes, fromDeviceID: device,
                atMilliseconds: nowMilliseconds, expiresAtMilliseconds: expires, fields: fields,
                fromHeld: fromHeld ? true : nil)
        }
        func authorOf(_ record: VaultStoredRecord) -> String {
            record.entry.authoredBy?.deviceID ?? ""
        }

        // (Review fixes 2026-11-13, item 2) A record leaves the meet only through a write below; each
        // one that could take a narrowing with it folds that record's policy into the kept narrowing
        // first. `narrowing` is the kept narrowing as the writes leave it.
        let local = input.local
        var narrowing = local.narrowing
        func fold(_ record: VaultStoredRecord) {
            narrowing = VaultEffectivePolicy.foldNarrowing(narrowing, record.entry)
        }
        /// The write that leaves the kept narrowing as `narrowing`, if it changed.
        func narrowingWrite() -> [VaultArrivalWrite] {
            if narrowing == local.narrowing { return [] }
            if let narrowing { return [.putNarrowing(narrowing)] }
            return [.removeNarrowing]
        }
        /// (Review fix R1, 2026-11-14; V2-D10) Whether a receiver that keeps recently-deleted copies keeps the held
        /// record `held` that this write removes or replaces: when its content (secret, username, TOTP or lineage)
        /// differs from A's before the write (A stays, or A's own copy is kept) and from `next`, the record in force
        /// after it. So a held rotation is never thrown away with no copy; a copy is only ever shown to a person on
        /// this device, never filled or listed. The same rule as `VaultReplicator.keepsDisplacedHeld`.
        func keepsDisplacedHeld(_ held: VaultStoredRecord, after next: VaultEntry) -> Bool {
            guard keepsRecentlyDeleted, let active = local.active else { return false }
            return rotates(active.entry, to: held.entry) && rotates(held.entry, to: next)
        }

        switch decision.outcome {
        case .ignore:
            return VaultArrivalEffects(writes: [], audit: [], verb: "ignored", fields: fields)
        case .refuse:
            return VaultArrivalEffects(writes: [], audit: [.refused], verb: "refused", fields: fields)
        case .keepConflict:
            // O8 replaces the conflict item: a live sibling there keeps its narrowing.
            if let sibling = local.sibling { fold(sibling) }
            return VaultArrivalEffects(
                writes: narrowingWrite() + [.putConflict(parked(arrival, from: senderID, expires: expiry))],
                audit: [.conflict], verb: "conflict", fields: fields)
        case .hold:
            var writes: [VaultArrivalWrite] = []
            var audit: [VaultAuditKind] = [.held]
            // (Review fix R1, 2026-11-14) A newer hold replacing H (H4) keeps H on a Mac when its content would
            // otherwise be lost; not when H moves to the conflict item (H7), which keeps it there.
            if let held = local.held, held.order < arrival.order, decision.conflictLoser == nil,
                let active = local.active, keepsDisplacedHeld(held, after: active.entry)
            {
                writes.append(.putDeleted(parked(
                    held, from: authorOf(held), expires: expiry, fromHeld: !local.heldFromTrustedMac)))
            }
            if let active = local.active {
                // H7: a replaced H keeps the narrowings it had in force (the meet of A and H), when it
                // narrowed A and the arrival widens it somewhere...
                if let held = local.held, held.order < arrival.order {
                    let inForce = VaultEffectivePolicy.heldPolicy(held.entry, under: active.entry)
                    if !VaultPolicyDiff.compare(from: active.entry, to: inForce).narrowed.isEmpty,
                        !VaultPolicyDiff.compare(from: inForce, to: arrival.entry).widened.isEmpty
                    {
                        narrowing = VaultEffectivePolicy.foldNarrowing(narrowing, inForce)
                    }
                }
                // ...and a live sibling the held loser displaces from the conflict item keeps its own.
                if decision.conflictLoser != nil, let sibling = local.sibling { fold(sibling) }
            }
            writes += narrowingWrite()
            if let loser = decision.conflictLoser {
                writes.append(.putConflict(parked(loser, from: authorOf(loser), expires: expiry)))
                audit.append(.conflict)
            }
            let widened = (decision.diff?.widened ?? []).map(\.rawValue).sorted()
            // (V3, table P3) The hold reasons travel with the held item (local state only, never sent): rule E reads
            // `rotation` there, and table L3 refuses a byte-for-byte confirm of it.
            var heldItem = parked(arrival, from: senderID, expires: nil, fields: widened)
            if !decision.heldFor.isEmpty { heldItem.heldFor = decision.heldFor.map(\.rawValue) }
            // (Review fix R2) Whether the author was a trusted Mac when this was held: rule E lends a held record's
            // content without comparing it with the current A only then. Never written as false (absent otherwise).
            if decision.authorClass == .memberMac { heldItem.heldFromTrustedMac = true }
            writes.append(.putHeld(heldItem))
            return VaultArrivalEffects(writes: writes, audit: audit, verb: "held", fields: fields)
        case .apply:
            var writes: [VaultArrivalWrite] = []
            var audit: [VaultAuditKind]
            switch decision.change {
            case .rotation: audit = [.rotated]
            case .narrowing: audit = [.narrowed]
            default: audit = [.accepted]
            }
            // V2-D10 (item 1): every applied rotation keeps the displaced A on a Mac, whatever the
            // arrival's `history` says.
            if keepsRecentlyDeleted, let active = local.active, rotates(active.entry, to: arrival.entry) {
                writes.append(.putDeleted(parked(active, from: authorOf(active), expires: expiry)))
            }
            // (Review fix R1, 2026-11-14) H1: an apply that clears H keeps H on a Mac too when its content is neither
            // A's (whose copy covers it) nor the arrival's, so a held rotation the arrival catches up with is not lost.
            if decision.clearsHeld, let held = local.held, keepsDisplacedHeld(held, after: arrival.entry) {
                writes.append(.putDeleted(parked(
                    held, from: authorOf(held), expires: expiry, fromHeld: !local.heldFromTrustedMac)))
            }
            // O11 moves A into the conflict item: a live sibling there keeps its narrowing.
            if decision.conflictLoser != nil, let sibling = local.sibling { fold(sibling) }
            // The arrival was classified against the policy in force, so it is at least as narrow
            // as the kept narrowing in every field it can be; the narrowing then adds nothing and goes.
            if let kept = narrowing,
                VaultPolicyDiff.compare(from: kept, to: arrival.entry).widened.isEmpty
            {
                narrowing = nil
            }
            writes += narrowingWrite()
            if let loser = decision.conflictLoser {
                writes.append(.putConflict(parked(loser, from: authorOf(loser), expires: expiry)))
                audit.append(.conflict)
            }
            writes.append(.putActive(arrival))
            if decision.clearsHeld {
                writes.append(.removeHeld)
                audit.append(.heldSuperseded)
            }
            return VaultArrivalEffects(writes: writes, audit: audit, verb: "applied", fields: fields)
        case .withdraw:
            let order = arrival.order
            let removesActive = input.local.active.map { $0.order < order } ?? false
            let removesHeld = input.local.held.map { $0.order < order } ?? false
            var writes: [VaultArrivalWrite] = []
            if keepsRecentlyDeleted {
                if removesActive, let active = input.local.active {
                    writes.append(.putDeleted(parked(active, from: authorOf(active), expires: expiry)))
                }
                if removesHeld, let held = input.local.held {
                    writes.append(.putDeleted(parked(
                        held, from: authorOf(held), expires: expiry, fromHeld: !local.heldFromTrustedMac)))
                }
            }
            if removesActive { writes.append(.removeActive) }
            if removesHeld { writes.append(.removeHeld) }
            writes.append(.removeConflict)
            if local.narrowing != nil { writes.append(.removeNarrowing) }
            writes.append(
                .putFloor(VaultFloor(order: order, reason: .withdrawn, atMilliseconds: nowMilliseconds)))
            return VaultArrivalEffects(writes: writes, audit: [.withdrawn], verb: "withdrawn", fields: fields)
        }
    }

    /// `now` plus the 30-day retention, saturating.
    static func expiresAt(_ nowMilliseconds: Int64) -> Int64 {
        let (sum, overflow) = nowMilliseconds.addingReportingOverflow(VaultLocalStore.retentionMilliseconds)
        return overflow ? Int64.max : sum
    }
}

// MARK: - Seal-side admission

package enum VaultAdmission {
    /// The kind a guest grant must name, besides the exact `vault-entry/<uuid>` (V2-D5).
    static let guestWildcardKind = "vault-entry/*"

    /// Table D. nil: the entry may be sealed to `recipient`.
    package static func mayDeliver(
        _ entry: VaultEntry, to recipient: VaultDeviceFacts, selfDeviceID: String,
        recipientAdvertisesVaultEntries: Bool
    ) -> VaultDeliveryRefusal? {
        // D1.
        if sameText(recipient.deviceID, selfDeviceID) { return .isSelf }
        // D2.
        guard entry.delivery.contains(where: { sameText($0.deviceID, recipient.deviceID) }) else {
            return .notInDelivery
        }
        // D3.
        guard recipientAdvertisesVaultEntries else { return .noCapability }
        // D4.
        if !recipient.isGuest, !recipient.isVaultKind { return .mayNotHold }
        // D4a: every guest in V2 (tenancy T3 N1). T6 removes this row; rows D5 and D6 are
        // `guestGrantRefusal`, kept and tested for it.
        if recipient.isGuest { return .guestDeferred }
        // D7.
        return nil
    }

    /// Rows D5 and D6, for T6: a guest needs a grant holding `credentials.receive` whose kinds
    /// contain the literal `vault-entry/*` or the exact kind. No other pattern matches.
    package static func guestGrantRefusal(
        _ entry: VaultEntry, grant: GuestGrant?
    ) -> VaultDeliveryRefusal? {
        guard let grant, grant.holds(.credentialsReceive) else { return .guestWithoutGrant }
        let exact = CredentialKind.vaultEntry(entry.id).rawValue
        let names = grant.kinds.contains { sameText($0, guestWildcardKind) || sameText($0, exact) }
        return names ? nil : .guestGrantLacksKind
    }
}

// MARK: - Hold reasons

/// (V3, table P3 of §6.2.3) Why a version is held. Stored by raw value in `VaultParkedRecord.heldFor`; an item V2 wrote
/// has none, which reads as `[]`. (Review fix R2, 2026-11-14) A reason is computed once, against the A of the arrival;
/// beside it the hold records `VaultParkedRecord.heldFromTrustedMac`, and rule E lends a `newEntry` or `widening` hold's
/// content only when that marker is set or the content does not rotate against the A in force now
/// (`VaultReplicator.heldLendsContent`).
package enum VaultHeldReason: String, Sendable, Codable, CaseIterable {
    case newEntry, widening, rotation
}
