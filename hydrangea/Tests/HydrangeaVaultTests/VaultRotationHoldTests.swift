import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Decision t (credential vault plan §6.2.3, table P3 and rule E): a rotation authored by a device that is not a trusted
// Mac is held on every receiver until a Mac confirms it, and nothing of it is filled before that. Every arrival goes
// the production way (signed, sealed to the receiver, handed to `VaultReplicator.receive`). Secrets are sentinels; no
// check prints one: secrets are compared as `VaultSecret` and `VaultTOTP` values (whose descriptions are redacted) or
// through a Bool named in the message, and every log line and audit draft is scanned for the sentinels.

// MARK: - Shared fixture for the V3 hold tests

/// Sentinel content and helpers shared by `VaultRotationHoldTests`, `VaultHeldContentTests`, `VaultConfirmRulesTests`
/// and `VaultEntryIndexTests`.
enum HoldFixture {
    typealias F = VaultArrivalFixture

    static let secretA = "SENTINEL-PASSWORD-7f3a"
    static let secretB = "SENTINEL-PASSWORD-ROTATED-91c2"
    static let secretC = "SENTINEL-PASSWORD-SECOND-5d07"
    static let userA = "sentinel-user-a@example.com"
    static let userB = "sentinel-user-b@example.com"
    static let seedA = "SENTINELSEEDAAAA"
    static let seedB = "SENTINELSEEDBBBB"
    static let sentinels = [secretA, secretB, secretC, userA, userB, seedA, seedB]

    /// Every fixture author and both member receivers; each author's record may be relayed by the others.
    static let delivery = F.delivery(
        F.macAuthor, F.daemonAuthor, F.cloudAuthor, F.receiverMac, F.receiverDaemon, F.relay)

    /// The fixture entry at `version` by `author`, carrying the A sentinels (secret, username, TOTP seed), then `edit`,
    /// signed by `author`.
    static func make(
        _ version: UInt64, by author: VaultTestDevice, ms: Int64, counter: Int = 0,
        _ edit: (inout VaultEntry) -> Void = { _ in }
    ) throws -> VaultEntry {
        var entry = F.entry(version: version, author: author, msOffset: ms, counter: counter, delivery: delivery) {
            $0.secret = .password(secretA)
            $0.username = userA
            $0.totp = VaultTOTP(seedBase32: seedA)
        }
        edit(&entry)
        return try F.signed(entry, by: author)
    }

    /// A receiver harness: a Mac keeps recently-deleted copies, a daemon does not.
    static func harness(_ receiver: VaultTestDevice) -> ReplicatorHarness {
        ReplicatorHarness(self: receiver, keepsRecentlyDeleted: receiver.kind == .mac)
    }

    /// Authoring as `device`, on the harness clock.
    static func authoring(_ device: VaultTestDevice, _ h: ReplicatorHarness) -> VaultAuthoring {
        let clock = h.clock
        return VaultAuthoring(deviceID: device.deviceID, sign: device.identity.sign, nowMilliseconds: { clock.now })
    }

    /// Table L, a Mac's confirm at the order the user was shown. On the harness's own device it goes the documented way,
    /// `confirmHeldRotation` (review fixes 2026-11-14: built by `VaultAuthoring.confirmed` and committed in one actor
    /// turn); for another device, the held record re-signed by `mac` and committed with audit kind `confirmed`.
    @discardableResult
    static func macConfirm(_ h: ReplicatorHarness, as mac: VaultTestDevice) async throws -> VaultEntry {
        let view = try #require(await h.replicator.localView(F.entryID))
        let held = try #require(view.held)
        if mac.deviceID == h.selfDevice.deviceID {
            return try await h.replicator.confirmHeldRotation(F.entryID, expecting: held.order)
        }
        let confirmed = try authoring(mac, h).confirmed(
            active: view.active?.entry, held: held.entry, expecting: held.order, confirmingDelivery: false)
        try await h.replicator.commitAuthored(confirmed, audit: .confirmed)
        return confirmed
    }

    /// The held item as stored.
    static func storedHeldItem(_ h: ReplicatorHarness, id: UUID = F.entryID) throws -> VaultParkedRecord? {
        guard let data = try h.store.readItem(VaultLocalStateKey.held(id)) else { return nil }
        return try ProtocolJSON.decode(VaultParkedRecord.self, from: data)
    }

    /// The held item's reasons as stored.
    static func storedHeldFor(_ h: ReplicatorHarness, id: UUID = F.entryID) throws -> [String]? {
        try storedHeldItem(h, id: id)?.heldFor
    }

    /// Rewrites the held item with `heldFor` and the trusted-Mac marker as given (nil and nil: the layout V2 wrote).
    static func rewriteHeldItem(
        _ h: ReplicatorHarness, heldFor: [String]?, trustedMac: Bool?, id: UUID = F.entryID
    ) async throws {
        var parked = try #require(try storedHeldItem(h, id: id))
        parked.heldFor = heldFor
        parked.heldFromTrustedMac = trustedMac
        try h.store.writeItem(VaultLocalStateKey.held(id), try ProtocolJSON.encode(parked))
        // The write bypassed the replicator: a purge drops its index (rule M), so the list reads the item afresh.
        _ = await h.replicator.purgeExpired()
    }

    /// The recently-deleted copies kept for the entry, as their stored bytes.
    static func keptCopies(_ h: ReplicatorHarness, id: UUID = F.entryID) throws -> [Data] {
        try h.store.deleted(id, nowMilliseconds: h.clock.now).map(\.canonicalBytes)
    }

    /// Whether the index value for the entry is the metadata of the fill path's effective entry (rule M).
    static func indexAgrees(_ h: ReplicatorHarness, id: UUID = F.entryID) async -> Bool {
        let indexed = await h.replicator.effectiveMetadata(id)
        let filled = await h.replicator.effectiveEntry(id).map(VaultEntryMetadata.init(effectiveOf:))
        return indexed == filled
    }

    /// Where a sentinel appears in what the harness captured: every log line and every audit draft (its description, the
    /// label, the reason and the fields), raw or as hex. The result names places, never values.
    static func leaks(_ h: ReplicatorHarness, also values: [String] = []) -> [String] {
        let needles = sentinels + sentinels.map { Data($0.utf8).vaultHex }
        var places: [String] = []
        for (index, line) in h.logs.values.enumerated() where needles.contains(where: { line.contains($0) }) {
            places.append("log line \(index)")
        }
        for (index, draft) in h.audits.values.enumerated() {
            let text = [String(describing: draft), draft.label ?? "", draft.reason ?? ""] + (draft.fields ?? [])
            if text.contains(where: { part in needles.contains(where: { part.contains($0) }) }) {
                places.append("audit draft \(index)")
            }
        }
        for (index, value) in values.enumerated() where needles.contains(where: { value.contains($0) }) {
            places.append("value \(index)")
        }
        return places
    }

    /// Whether `entry` fills exactly `record`'s content: secret, username, TOTP, lineage, version, clock, label, history
    /// and author (rule E's nine fields). A Bool, so a failed check never prints a secret.
    static func fillsContent(of record: VaultEntry, _ entry: VaultEntry?) -> Bool {
        guard let entry else { return false }
        return entry.secret == record.secret && entry.username == record.username && entry.totp == record.totp
            && entry.lineage == record.lineage && entry.version == record.version && entry.clock == record.clock
            && entry.label == record.label && entry.history == record.history && entry.authoredBy == record.authoredBy
    }
}

// MARK: - Decision t through the replicator

@Suite("Vault decision t: rotations by a device that is not a Mac are held")
struct VaultRotationHoldTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    @Test("A daemon's rotation is held on a Mac and on a daemon; fills keep A's content and A's version")
    func daemonRotationHeldEverywhere() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let h = H.harness(receiver)
            let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
            try await h.establish(a1)
            let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
            try await h.deliver(v2, from: F.daemonAuthor)

            let view = try #require(await h.replicator.localView(F.entryID))
            #expect(view.active?.entry.version == 1, "at \(receiver.deviceID)")
            #expect(view.held?.entry.version == 2, "at \(receiver.deviceID)")
            #expect(try H.storedHeldFor(h) == ["rotation"])
            let fillsA = H.fillsContent(of: a1, await h.effective())
            #expect(fillsA, "the effective entry at \(receiver.deviceID) is not A's content")
            #expect(h.logs.values.contains(
                "vault: held entry \(h.id8) v2 from daemon-a author daemon-a memberDaemon rotation for rotation"))
            let held = try #require(h.audits.values.last)
            #expect(held.kind == .held)
            #expect(held.reason == "rotation")
            #expect(held.entryVersion == 2)
            // A held rotation leaves A in place: nothing is kept, nothing is relayed.
            #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).isEmpty)
            #expect(h.mesh.pushedRecords.isEmpty)
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("A trusted Mac's rotation applies at once on a Mac and on a daemon")
    func macRotationApplies() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let h = H.harness(receiver)
            let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
            try await h.establish(a1)
            let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
            try await h.deliver(v2)
            let fillsV2 = H.fillsContent(of: v2, await h.effective())
            #expect(fillsV2, "the effective entry at \(receiver.deviceID) is not the rotation's content")
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            #expect(h.logs.values.contains(
                "vault: applied entry \(h.id8) v2 from mac-auth author mac-auth memberMac rotation"))
            #expect(h.audits.values.last?.kind == .rotated)
            // The Mac keeps the displaced A (V2-D10); the daemon keeps nothing.
            let copies = try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now)
            #expect(copies.count == (receiver.kind == .mac ? 1 : 0))
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("A Mac confirming a held rotation re-signs it: it applies there, and on a daemon when it arrives")
    func macConfirmAppliesEverywhere() async throws {
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }

        let mac = H.harness(F.receiverMac)
        try await mac.establish(a1)
        try await mac.deliver(v2, from: F.daemonAuthor)
        let confirmed = try await H.macConfirm(mac, as: F.receiverMac)
        #expect(confirmed.version == 3)
        #expect(confirmed.secret == v2.secret)
        #expect(confirmed.authoredBy?.deviceID == F.receiverMac.deviceID)
        let onMac = try #require(await mac.effective())
        #expect(onMac.secret == v2.secret)
        #expect(onMac.version == 3)
        #expect(await mac.replicator.localView(F.entryID)?.held == nil)
        #expect(mac.audits.values.last?.kind == .confirmed)
        // The confirm applied a rotation here: the Mac keeps A.
        let copies = try mac.store.deleted(F.entryID, nowMilliseconds: mac.clock.now)
        let storedA = try F.stored(a1, at: F.receiverMac)
        #expect(copies.map(\.canonicalBytes) == [storedA.canonicalBytes])

        // The daemon held the same rotation; the Mac's re-signed version applies there as a trusted Mac's rotation.
        let daemon = H.harness(F.receiverDaemon)
        try await daemon.establish(a1)
        try await daemon.deliver(v2, from: F.daemonAuthor)
        try await daemon.deliver(confirmed, from: F.receiverMac)
        let onDaemon = try #require(await daemon.effective())
        #expect(onDaemon.secret == v2.secret)
        #expect(onDaemon.version == 3)
        #expect(await daemon.replicator.localView(F.entryID)?.held == nil)
        #expect(daemon.logs.values.contains(
            "vault: applied entry \(daemon.id8) v3 from receiver author receiver memberMac rotation"))
        #expect(daemon.audits.values.suffix(2).map(\.kind) == [.rotated, .heldSuperseded])
        #expect(H.leaks(mac).isEmpty && H.leaks(daemon).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    @Test("A daemon's narrowing that also rotates narrows at once and keeps filling A's secret at A's version")
    func narrowingThatRotates() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let h = H.harness(receiver)
            let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
            try await h.establish(a1)
            let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
                $0.grant.mode = .disabled
                $0.secret = .password(H.secretB)
            }
            try await h.deliver(v2, from: F.daemonAuthor)
            let effective = try #require(await h.effective())
            // The narrowing is in force (H joins the meet); only the content waits.
            #expect(effective.grant.mode == .disabled)
            #expect(effective.secret == a1.secret)
            #expect(effective.version == 1)
            #expect(try H.storedHeldFor(h) == ["rotation"])
            #expect(h.logs.values.contains(
                "vault: held entry \(h.id8) v2 from daemon-a author daemon-a memberDaemon narrowing fields grantMode for rotation"))
        }
    }

    @Test("A Mac's widening that rotates fills the new secret while the widening waits")
    func macWideningThatRotates() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let h = H.harness(receiver)
            try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
            let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) {
                $0.grant.mode = .standing
                $0.secret = .password(H.secretB)
            }
            try await h.deliver(v2)
            #expect(try H.storedHeldFor(h) == ["widening"])
            let effective = try #require(await h.effective())
            #expect(effective.secret == v2.secret)
            #expect(effective.version == 2)
            #expect(effective.grant.mode == .perUse)
            #expect(h.logs.values.contains(
                "vault: held entry \(h.id8) v2 from mac-auth author mac-auth memberMac widening fields grantMode for widening"))
        }
    }

    @Test("A daemon's widening that rotates the username and TOTP fills A's content, version, label and author")
    func daemonWideningThatRotates() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let h = H.harness(receiver)
            let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
            try await h.establish(a1)
            // The case V2 got wrong: a held daemon version that changes the username would have been filled under the
            // new account before any confirm.
            let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
                $0.grant.mode = .standing
                $0.username = H.userB
                $0.totp = VaultTOTP(seedBase32: H.seedB)
                $0.label = "Daemon label"
            }
            try await h.deliver(v2, from: F.daemonAuthor)
            #expect(try H.storedHeldFor(h) == ["widening", "rotation"])
            let effective = try #require(await h.effective())
            let fillsA = H.fillsContent(of: a1, effective)
            #expect(fillsA, "the effective entry at \(receiver.deviceID) is not A's content")
            #expect(effective.grant.mode == .perUse)
            #expect(h.logs.values.contains(
                "vault: held entry \(h.id8) v2 from daemon-a author daemon-a memberDaemon widening fields grantMode for widening,rotation"))
            #expect(h.audits.values.last?.reason == "rotation")
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("Two daemons rotating at once: in either order the newer held version stays, A fills, a Mac confirms it")
    func twoDaemonsRotating() async throws {
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        let byDaemon = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
        let byCloud = try H.make(2, by: F.cloudAuthor, ms: 3_000) { $0.secret = .password(H.secretC) }
        let orders: [[(VaultEntry, VaultTestDevice)]] = [
            [(byDaemon, F.daemonAuthor), (byCloud, F.cloudAuthor)],
            [(byCloud, F.cloudAuthor), (byDaemon, F.daemonAuthor)],
        ]
        for (index, order) in orders.enumerated() {
            let h = H.harness(F.receiverMac)
            try await h.establish(a1)
            for (entry, sender) in order { try await h.deliver(entry, from: sender) }
            let view = try #require(await h.replicator.localView(F.entryID))
            // The newer by VaultOrder (the later clock at the same version) is held; the other is not in the meet.
            #expect(view.held?.entry.clock.deviceID == F.cloudAuthor.deviceID, "order \(index)")
            #expect(view.sibling == nil, "order \(index)")
            let fillsA = H.fillsContent(of: a1, await h.effective())
            #expect(fillsA, "order \(index): the effective entry is not A's content")
            #expect(try H.storedHeldFor(h) == ["rotation"])
            // A Mac confirms the one it is shown.
            try await H.macConfirm(h, as: F.receiverMac)
            let confirmed = try #require(await h.effective())
            #expect(confirmed.secret == byCloud.secret, "order \(index)")
            #expect(confirmed.version == 3)
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("A held rotation whose author is then removed stays held; a Mac can still confirm it, shown as author removed")
    func revokedAuthorStaysHeld() async throws {
        let h = H.harness(F.receiverMac)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        #expect(await h.replicator.heldAuthorRemoved(F.entryID) == nil)
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
        try await h.deliver(v2, from: F.daemonAuthor)
        #expect(await h.replicator.heldAuthorRemoved(F.entryID) == false)

        h.mesh.unpin(F.daemonAuthor.deviceID)
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)
        #expect(await h.replicator.heldAuthorRemoved(F.entryID) == true)
        let fillsA = H.fillsContent(of: a1, await h.effective())
        #expect(fillsA, "the effective entry is not A's content")

        try await H.macConfirm(h, as: F.receiverMac)
        let effective = try #require(await h.effective())
        #expect(effective.secret == v2.secret)
        #expect(effective.authoredBy?.deviceID == F.receiverMac.deviceID)
        #expect(await h.replicator.heldAuthorRemoved(F.entryID) == nil)
    }
}

// MARK: - Review fix R1: a displaced held rotation is kept on a Mac

/// (Review fix R1, 2026-11-14; V2-D10) Wherever a write removes or replaces a held rotation, a Mac keeps it as a
/// recently-deleted copy first, so a daemon's new secret (perhaps already set at the site) is never thrown away with no
/// copy anywhere in the mesh. A daemon keeps nothing (owner decision). A kept copy is never filled or listed.
@Suite("Vault review fix R1: a displaced held rotation is kept on a Mac")
struct VaultDisplacedHeldRotationTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    /// `receiver` holding A (v1, by the Mac) and a daemon's rotation of the secret (v2).
    static func holdingDaemonRotation(at receiver: VaultTestDevice) async throws
        -> (h: ReplicatorHarness, a1: VaultEntry, v2: VaultEntry)
    {
        let h = H.harness(receiver)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
        try await h.deliver(v2, from: F.daemonAuthor)
        #expect(try H.storedHeldFor(h) == ["rotation"])
        #expect(try H.keptCopies(h).isEmpty)
        return (h, a1, v2)
    }

    /// (Review fix of 2026-11-14) The versions of the entry's kept copies that are (`heldDerived: true`) or are not tagged
    /// as copies of a held record, oldest copy first.
    static func copyVersions(_ h: ReplicatorHarness, heldDerived: Bool) throws -> [UInt64] {
        try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now)
            .filter { $0.isHeldDerived == heldDerived }
            .map { try VaultEntryCodec.decode($0.canonicalBytes).version }
    }

    /// The fill and the list after the write: the record in force, never the kept copy.
    static func expectNothingLent(_ h: ReplicatorHarness, inForce record: VaultEntry, _ step: String) async {
        let fills = H.fillsContent(of: record, await h.effective())
        #expect(fills, "after \(step) the effective entry is not the record in force")
        let agrees = await H.indexAgrees(h)
        #expect(agrees, "after \(step) the index and the fill disagree")
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.version == record.version)
    }

    @Test("The Mac's Disable now over a held rotation keeps it as a copy, audited heldSuperseded; a daemon keeps none")
    func disableNowKeepsTheHeldRotation() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let (h, _, v2) = try await Self.holdingDaemonRotation(at: receiver)
            let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
            let disable = try H.authoring(receiver, h).newVersion(of: base, heldClock: heldClock) {
                $0.grant.mode = .disabled
            }
            try await h.replicator.commitAuthored(disable)
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            let storedV2 = try F.stored(v2, at: receiver)
            #expect(try H.keptCopies(h) == (receiver.kind == .mac ? [storedV2.canonicalBytes] : []), "at \(receiver.deviceID)")
            if receiver.kind == .mac {
                let kept = try #require(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).first)
                #expect(kept.fromDeviceID == F.daemonAuthor.deviceID)
                #expect(kept.expiresAtMilliseconds == h.clock.now + VaultLocalStore.retentionMilliseconds)
                // The copy is of a held record, and is tagged so.
                #expect(kept.fromHeld == true)
            }
            let superseded = try #require(h.audits.values.last)
            #expect(superseded.kind == .heldSuperseded)
            #expect(superseded.entryVersion == 2)
            #expect(superseded.authorDeviceID == F.daemonAuthor.deviceID)
            await Self.expectNothingLent(h, inForce: disable, "Disable now at \(receiver.deviceID)")
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("An arriving apply that clears a held rotation keeps it as a copy on a Mac; a daemon keeps none")
    func arrivingApplyKeepsTheHeldRotation() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let (h, _, v2) = try await Self.holdingDaemonRotation(at: receiver)
            // Another Mac's "Disable now" with A's content arrives: a narrowing, applied, which clears H (row H1).
            let disable = try H.make(3, by: F.macAuthor, ms: 3_000) { $0.grant.mode = .disabled }
            try await h.deliver(disable)
            #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 3)
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            #expect(h.audits.values.suffix(2).map(\.kind) == [.narrowed, .heldSuperseded])
            let storedV2 = try F.stored(v2, at: receiver)
            #expect(try H.keptCopies(h) == (receiver.kind == .mac ? [storedV2.canonicalBytes] : []), "at \(receiver.deviceID)")
            #expect(try Self.copyVersions(h, heldDerived: true) == (receiver.kind == .mac ? [2] : []))
            #expect(try Self.copyVersions(h, heldDerived: false).isEmpty)
            let inForce = try #require(await h.replicator.localView(F.entryID)?.active?.entry)
            await Self.expectNothingLent(h, inForce: inForce, "the arriving apply at \(receiver.deviceID)")
        }
    }

    @Test("A newer hold replacing a held rotation keeps the replaced one as a copy on a Mac; a daemon keeps none")
    func newerHoldKeepsTheReplacedRotation() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let (h, a1, v2) = try await Self.holdingDaemonRotation(at: receiver)
            let v3 = try H.make(3, by: F.cloudAuthor, ms: 3_000) { $0.secret = .password(H.secretC) }
            try await h.deliver(v3, from: F.cloudAuthor)
            #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 3)
            let storedV2 = try F.stored(v2, at: receiver)
            #expect(try H.keptCopies(h) == (receiver.kind == .mac ? [storedV2.canonicalBytes] : []), "at \(receiver.deviceID)")
            #expect(try Self.copyVersions(h, heldDerived: true) == (receiver.kind == .mac ? [2] : []))
            #expect(try Self.copyVersions(h, heldDerived: false).isEmpty)
            let storedA = try #require(await h.replicator.localView(F.entryID)?.active?.entry)
            #expect(storedA.version == a1.version)
            await Self.expectNothingLent(h, inForce: storedA, "the newer hold at \(receiver.deviceID)")
        }
    }

    @Test("Dismissing a held rotation keeps it as a copy on a Mac; a daemon keeps none")
    func dismissKeepsTheHeldRotation() async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let (h, _, v2) = try await Self.holdingDaemonRotation(at: receiver)
            #expect(await h.replicator.dismissHeld(F.entryID))
            #expect(await h.replicator.localView(F.entryID)?.held == nil)
            #expect(h.audits.values.last?.kind == .dismissed)
            let storedV2 = try F.stored(v2, at: receiver)
            #expect(try H.keptCopies(h) == (receiver.kind == .mac ? [storedV2.canonicalBytes] : []), "at \(receiver.deviceID)")
            #expect(try Self.copyVersions(h, heldDerived: true) == (receiver.kind == .mac ? [2] : []))
            #expect(try Self.copyVersions(h, heldDerived: false).isEmpty)
            let storedA = try #require(await h.replicator.localView(F.entryID)?.active?.entry)
            await Self.expectNothingLent(h, inForce: storedA, "the dismiss at \(receiver.deviceID)")
        }
    }

    @Test("Nothing is kept where nothing is lost: a held widening with A's content, and a Mac's confirm of the rotation")
    func nothingKeptWhenNothingIsLost() async throws {
        // A daemon's held widening carries A's content: dismissing it loses nothing.
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        try await h.deliver(try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.grant.mode = .standing }, from: F.daemonAuthor)
        #expect(await h.replicator.dismissHeld(F.entryID))
        #expect(try H.keptCopies(h).isEmpty)

        // The Mac's confirm of the held rotation applies its content: only the displaced A is kept.
        let (mac, a1, _) = try await Self.holdingDaemonRotation(at: F.receiverMac)
        try await H.macConfirm(mac, as: F.receiverMac)
        #expect(try H.keptCopies(mac) == [try F.stored(a1, at: F.receiverMac).canonicalBytes])
        #expect(!mac.audits.values.contains { $0.kind == .heldSuperseded })
        // The displaced A is a copy of an active record: not tagged as held-derived.
        #expect(try Self.copyVersions(mac, heldDerived: false) == [1])
        #expect(try Self.copyVersions(mac, heldDerived: true).isEmpty)
    }
}

// MARK: - Review fix of 2026-11-14: copies of held records are capped and evicted first

/// (V2-D10, plan §6.1) A Mac keeps a copy of what a version displaces, 30 days, at most eight per entry, and a new copy
/// is refused when the eight are taken. A held record is authored by a device the hold distrusts, so a stream of held
/// rotations must not be able to take the eight: copies of held records are tagged (`VaultParkedRecord.fromHeld`),
/// capped at two per entry (the oldest of them evicted for a third), and the only copies ever evicted to make room for
/// a copy of an active record. No test prints a secret; every log line is scanned for the sentinels.
@Suite("Vault review fix: copies of held records cannot crowd out the owner's own")
struct VaultHeldDerivedCopyTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture
    typealias Displaced = VaultDisplacedHeldRotationTests

    /// A daemon's rotation of the entry to `version`, with a secret of its own.
    static func daemonRotation(_ version: UInt64) throws -> VaultEntry {
        try H.make(version, by: F.daemonAuthor, ms: Int64(version) * 1_000) {
            $0.secret = .password("SENTINEL-PASSWORD-DAEMON-\(version)")
        }
    }

    /// A trusted Mac's rotation of the entry to `version`, which a Mac receiver applies at once, keeping the displaced A.
    static func ownerRotation(_ version: UInt64) throws -> VaultEntry {
        try H.make(version, by: F.macAuthor, ms: Int64(version) * 1_000) {
            $0.secret = .password("SENTINEL-PASSWORD-OWNER-\(version)")
        }
    }

    /// A Mac receiver holding A at `last`, after the Mac's rotations v2 to `last` applied, so it keeps copies of v1 to
    /// `last - 1` that are not held-derived. Each step advances the harness clock, so copies are ordered by time.
    static func macWithOwnerRotations(upTo last: UInt64) async throws -> ReplicatorHarness {
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        if last >= 2 {
            for version in UInt64(2)...last {
                try await h.deliver(try ownerRotation(version))
                h.clock.advance(1_000)
            }
        }
        return h
    }

    static func deliverDaemonRotation(_ version: UInt64, to h: ReplicatorHarness) async throws {
        try await h.deliver(try daemonRotation(version), from: F.daemonAuthor)
        h.clock.advance(1_000)
    }

    static func versions(_ range: ClosedRange<UInt64>) -> [UInt64] { Array(range) }

    static func evictionLines(_ h: ReplicatorHarness) -> [String] {
        h.logs.values.filter { $0.hasPrefix("vault: evicted entry ") }
    }

    static func deletedFullLines(_ h: ReplicatorHarness) -> [String] {
        h.logs.values.filter { $0.hasSuffix("reason deletedFull") }
    }

    /// Whether any captured line names a sentinel secret, username or seed, raw or in hex.
    static func logsReveal(_ h: ReplicatorHarness) -> Bool {
        h.logs.values.contains { $0.contains("SENTINEL") } || !H.leaks(h).isEmpty
    }

    @Test("Nine daemon rotations, then the Mac's own rotation: the owner's previous record is kept, and only the newest two held copies stay")
    func nineDaemonRotationsDoNotCrowdOutTheOwnersCopy() async throws {
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        for version in UInt64(2)...10 {
            try await Self.deliverDaemonRotation(version, to: h)
        }
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 10)
        // Copies of v2 to v9 were offered, one per displaced held record; the newest two (v8, v9) stay. None was refused.
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [8, 9])
        #expect(try Displaced.copyVersions(h, heldDerived: false).isEmpty)
        #expect(Self.evictionLines(h).count == 6)
        #expect(Self.deletedFullLines(h).isEmpty)

        // The owner changes the password on the Mac: their previous record (A, v1) is kept, as is the held v10 it displaces.
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        let rotated = try H.authoring(F.receiverMac, h).newVersion(of: base, heldClock: heldClock) {
            $0.secret = .password(H.secretC)
        }
        try await h.replicator.commitAuthored(rotated)
        #expect(await h.replicator.localView(F.entryID)?.held == nil)
        #expect(try Displaced.copyVersions(h, heldDerived: false) == [1])
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [9, 10])
        #expect(Self.deletedFullLines(h).isEmpty)
        #expect(Self.evictionLines(h).count == 7)
        #expect(!Self.logsReveal(h), "a sentinel reached a log line or an audit draft")
    }

    @Test("Eight copies of active records and a displaced held record arriving: it is refused, and no active record's copy is evicted")
    func fullOfActiveCopiesRefusesAHeldCopy() async throws {
        // Rotations v2 to v9 by the Mac: A is v9, and the copies of v1 to v8 are the eight.
        let h = try await Self.macWithOwnerRotations(upTo: 9)
        #expect(try Displaced.copyVersions(h, heldDerived: false) == Self.versions(1...8))
        try await Self.deliverDaemonRotation(10, to: h)
        #expect(Self.deletedFullLines(h).isEmpty)
        // v11 displaces the held v10: its copy has no slot, and nothing else gives way for it.
        try await Self.deliverDaemonRotation(11, to: h)
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 11)
        #expect(try Displaced.copyVersions(h, heldDerived: false) == Self.versions(1...8))
        #expect(try Displaced.copyVersions(h, heldDerived: true).isEmpty)
        #expect(Self.deletedFullLines(h) == ["vault: not kept entry \(h.id8) reason deletedFull"])
        #expect(Self.evictionLines(h).isEmpty)
        #expect(!Self.logsReveal(h), "a sentinel reached a log line or an audit draft")
    }

    @Test("A held copy takes a held-derived slot only, evicting the oldest held copy, once, with a count and no content; an active record's copy evicts held copies before it is refused")
    func evictionIsLoggedOnceAndRevealsNothing() async throws {
        // A is v8; the copies of v1 to v7 are seven active copies.
        let h = try await Self.macWithOwnerRotations(upTo: 8)
        #expect(try Displaced.copyVersions(h, heldDerived: false) == Self.versions(1...7))
        try await Self.deliverDaemonRotation(9, to: h)
        // v10 displaces the held v9: the eighth slot is a held-derived slot, so it is kept, and nothing is evicted.
        try await Self.deliverDaemonRotation(10, to: h)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [9])
        #expect(Self.evictionLines(h).isEmpty)
        #expect(Self.deletedFullLines(h).isEmpty)

        // v11 displaces the held v10: the eight are taken, one is held-derived (v9): it makes room, once.
        try await Self.deliverDaemonRotation(11, to: h)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [10])
        #expect(try Displaced.copyVersions(h, heldDerived: false) == Self.versions(1...7))
        #expect(Self.evictionLines(h) == ["vault: evicted entry \(h.id8) copies 1 reason heldCopyCap"])
        #expect(Self.deletedFullLines(h).isEmpty)

        // The Mac's own rotation to v12 applies and clears the held v11. A's copy (v8) is never refused for held copies:
        // it evicts the held v10. The displaced held v11 then has no held-derived slot to take, and is refused.
        try await h.deliver(try Self.ownerRotation(12))
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 12)
        #expect(await h.replicator.localView(F.entryID)?.held == nil)
        #expect(try Displaced.copyVersions(h, heldDerived: false) == Self.versions(1...8))
        #expect(try Displaced.copyVersions(h, heldDerived: true).isEmpty)
        #expect(Self.evictionLines(h).count == 2)
        #expect(Self.evictionLines(h).allSatisfy { $0 == "vault: evicted entry \(h.id8) copies 1 reason heldCopyCap" })
        #expect(Self.deletedFullLines(h).count == 1)
        #expect(!Self.logsReveal(h), "a sentinel reached a log line or an audit draft")
    }

    @Test("A withdrawal and a deletion that remove a held rotation keep it tagged as held-derived; A's copy is not")
    func withdrawalAndDeletionTagTheHeldCopy() async throws {
        // Withdrawal: an entry-domain record from the Mac that no longer names this Mac in its delivery (row O3).
        let (arrived, _, _) = try await Displaced.holdingDaemonRotation(at: F.receiverMac)
        let remaining = H.delivery.filter { $0.deviceID != F.receiverMac.deviceID }
        let withdrawing = try H.make(3, by: F.macAuthor, ms: 3_000) { $0.delivery = remaining }
        try await arrived.deliver(withdrawing)
        #expect(await arrived.replicator.localView(F.entryID)?.active == nil)
        #expect(try Displaced.copyVersions(arrived, heldDerived: false) == [1])
        #expect(try Displaced.copyVersions(arrived, heldDerived: true) == [2])

        // Deletion by a tombstone.
        let (deleted, _, _) = try await Displaced.holdingDaemonRotation(at: F.receiverMac)
        let stone = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: Date(timeIntervalSince1970: Double(deleted.clock.now) / 1000),
            originDeviceID: F.macAuthor.deviceID)
        await deleted.replicator.applyDeletions([stone], from: F.macAuthor.deviceID)
        #expect(await deleted.replicator.localView(F.entryID)?.active == nil)
        #expect(try Displaced.copyVersions(deleted, heldDerived: false) == [1])
        #expect(try Displaced.copyVersions(deleted, heldDerived: true) == [2])
    }

    // MARK: A held record from a trusted Mac is an ordinary copy (review fix of 2026-11-14)

    /// A Mac receiver holding A (v1, by the Mac) and v2, authored by the trusted Mac: a new password together with a
    /// delivery-style widening, so it is held for the widening only, marked as from a trusted Mac.
    static func holdingTrustedMacWidening() async throws -> ReplicatorHarness {
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretB)
        }
        try await h.deliver(v2)
        #expect(try H.storedHeldFor(h) == ["widening"])
        let marker = try H.storedHeldItem(h)?.heldFromTrustedMac
        #expect(marker == true, "the held item is not marked as from a trusted Mac")
        return h
    }

    static func evictionFailedLines(_ h: ReplicatorHarness) -> [String] {
        h.logs.values.filter { $0.hasPrefix("vault: eviction failed entry ") }
    }

    @Test("A trusted Mac's held record displaced by a daemon's hold is an ordinary copy that further daemon holds never evict; a daemon's held record is tagged and evicted as before")
    func trustedMacHeldRecordSurvivesDaemonHolds() async throws {
        let h = try await Self.holdingTrustedMacWidening()
        for version in UInt64(3)...7 {
            try await Self.deliverDaemonRotation(version, to: h)
        }
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 7)
        // v2 (the trusted Mac's) is kept untagged and stays through five daemon holds; the daemons' own copies are
        // capped at the newest two.
        #expect(try Displaced.copyVersions(h, heldDerived: false) == [2])
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [5, 6])
        let first = try #require(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).first)
        #expect(first.fromDeviceID == F.macAuthor.deviceID)
        #expect(first.fromHeld == nil)
        #expect(Self.evictionLines(h).count == 2)
        #expect(Self.deletedFullLines(h).isEmpty)
        #expect(!Self.logsReveal(h), "a sentinel reached a log line or an audit draft")

        // The same sequence over a held record from a daemon: its copy is tagged, and the third daemon hold after it
        // evicts it.
        let (daemon, _, _) = try await Displaced.holdingDaemonRotation(at: F.receiverMac)
        for version in UInt64(3)...7 {
            try await Self.deliverDaemonRotation(version, to: daemon)
        }
        #expect(try Displaced.copyVersions(daemon, heldDerived: false).isEmpty)
        #expect(try Displaced.copyVersions(daemon, heldDerived: true) == [5, 6])
        #expect(Self.evictionLines(daemon).count == 3)
        #expect(!Self.logsReveal(daemon), "a sentinel reached a log line or an audit draft")
    }

    @Test("A held record whose origin is unknown (stored before the marker existed) is kept tagged")
    func unknownOriginHeldRecordIsKeptTagged() async throws {
        let h = try await Self.holdingTrustedMacWidening()
        try await H.rewriteHeldItem(h, heldFor: ["widening"], trustedMac: nil)
        try await Self.deliverDaemonRotation(3, to: h)
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 3)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [2])
        #expect(try Displaced.copyVersions(h, heldDerived: false).isEmpty)
    }

    @Test("A trusted Mac's held record is kept as an ordinary copy when a dismiss, a Mac's rotation, an arriving apply, a withdrawal or a deletion removes it")
    func trustedMacHeldRecordIsKeptUntaggedWhereverItIsRemoved() async throws {
        // Dismiss.
        let dismissed = try await Self.holdingTrustedMacWidening()
        #expect(await dismissed.replicator.dismissHeld(F.entryID))
        #expect(try Displaced.copyVersions(dismissed, heldDerived: false) == [2])
        #expect(try Displaced.copyVersions(dismissed, heldDerived: true).isEmpty)

        // The Mac's own next version (a rotation over the held content), committed here.
        let committed = try await Self.holdingTrustedMacWidening()
        let (base, heldClock) = try #require(await committed.replicator.authoringBase(F.entryID))
        let rotated = try H.authoring(F.receiverMac, committed).newVersion(of: base, heldClock: heldClock) {
            $0.secret = .password(H.secretC)
        }
        try await committed.replicator.commitAuthored(rotated)
        #expect(await committed.replicator.localView(F.entryID)?.held == nil)
        #expect(try Displaced.copyVersions(committed, heldDerived: false).sorted() == [1, 2])
        #expect(try Displaced.copyVersions(committed, heldDerived: true).isEmpty)

        // An arriving apply that clears it: another Mac's rotation.
        let applied = try await Self.holdingTrustedMacWidening()
        try await applied.deliver(try Self.ownerRotation(3))
        #expect(await applied.replicator.localView(F.entryID)?.active?.entry.version == 3)
        #expect(await applied.replicator.localView(F.entryID)?.held == nil)
        #expect(try Displaced.copyVersions(applied, heldDerived: false).sorted() == [1, 2])
        #expect(try Displaced.copyVersions(applied, heldDerived: true).isEmpty)

        // A withdrawal: an entry-domain record from the Mac that no longer names this Mac in its delivery.
        let withdrawn = try await Self.holdingTrustedMacWidening()
        let remaining = H.delivery.filter { $0.deviceID != F.receiverMac.deviceID }
        try await withdrawn.deliver(try H.make(3, by: F.macAuthor, ms: 3_000) { $0.delivery = remaining })
        #expect(await withdrawn.replicator.localView(F.entryID)?.active == nil)
        #expect(try Displaced.copyVersions(withdrawn, heldDerived: false).sorted() == [1, 2])
        #expect(try Displaced.copyVersions(withdrawn, heldDerived: true).isEmpty)

        // A deletion by a tombstone.
        let deleted = try await Self.holdingTrustedMacWidening()
        let stone = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: Date(timeIntervalSince1970: Double(deleted.clock.now) / 1000),
            originDeviceID: F.macAuthor.deviceID)
        await deleted.replicator.applyDeletions([stone], from: F.macAuthor.deviceID)
        #expect(await deleted.replicator.localView(F.entryID)?.active == nil)
        #expect(try Displaced.copyVersions(deleted, heldDerived: false).sorted() == [1, 2])
        #expect(try Displaced.copyVersions(deleted, heldDerived: true).isEmpty)
    }

    @Test("A copy that cannot be evicted after it was written stays kept: the hold lands, one line is logged, and the next keep tries again")
    func failedEvictionDoesNotUndoTheKeep() async throws {
        let h = try await Displaced.holdingDaemonRotation(at: F.receiverMac).h
        // v3 and v4 displace v2 and v3: two held-derived copies, the cap.
        try await Self.deliverDaemonRotation(3, to: h)
        try await Self.deliverDaemonRotation(4, to: h)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [2, 3])

        // v5 displaces v4: its copy needs the oldest (v2) out, and the store refuses the removal.
        h.backing.failRemoves = true
        try await Self.deliverDaemonRotation(5, to: h)
        h.backing.failRemoves = false
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 5)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [2, 3, 4])
        #expect(Self.evictionFailedLines(h) == ["vault: eviction failed entry \(h.id8) reason heldCopyCap"])
        #expect(!h.logs.values.contains { $0.hasPrefix("vault: store failed") })
        #expect(Self.evictionLines(h).isEmpty)

        // The next keep tries again: v6 displaces v5, and the two oldest go.
        try await Self.deliverDaemonRotation(6, to: h)
        #expect(try Displaced.copyVersions(h, heldDerived: true) == [4, 5])
        #expect(Self.evictionLines(h) == ["vault: evicted entry \(h.id8) copies 2 reason heldCopyCap"])
        #expect(Self.evictionFailedLines(h).count == 1)
        #expect(!Self.logsReveal(h), "a sentinel reached a log line or an audit draft")
    }

    // MARK: The store alone

    static func copy(_ name: String, at milliseconds: Int64, heldDerived: Bool) -> VaultParkedRecord {
        VaultParkedRecord(
            canonicalBytes: Data(name.utf8), fromDeviceID: "daemon-a", atMilliseconds: milliseconds,
            expiresAtMilliseconds: milliseconds + VaultLocalStore.retentionMilliseconds, fields: [],
            fromHeld: heldDerived ? true : nil)
    }

    /// The names of the entry's unexpired copies at `now`, oldest first.
    static func names(_ store: VaultLocalStore, now: Int64) throws -> [String] {
        try store.deleted(F.entryID, nowMilliseconds: now).map { String(decoding: $0.canonicalBytes, as: UTF8.self) }
    }

    @Test("putDeleted keeps at most two held-derived copies, evicts the oldest of them first, and refuses only when the room is all taken by other copies")
    func putDeletedRules() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let id = F.entryID
        typealias Keep = VaultLocalStore.DeletedKeep
        // Kept: two held-derived copies.
        #expect(try store.keepDeleted(Self.copy("h1", at: 10, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        #expect(try store.keepDeleted(Self.copy("h2", at: 20, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        // The same bytes again, while unexpired: true, nothing written (the first copy and its time stand).
        #expect(try store.keepDeleted(Self.copy("h1", at: 25, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        #expect(try store.deleted(id, nowMilliseconds: 25).first?.atMilliseconds == 10)
        // A third evicts the oldest held-derived copy (h1), leaving the newest two.
        #expect(try store.keepDeleted(Self.copy("h3", at: 30, heldDerived: true), for: id) == Keep(kept: true, evicted: 1))
        #expect(try Self.names(store, now: 30) == ["h2", "h3"])
        // Copies of active records fill the rest: six more make eight.
        for n in 0..<6 {
            let kept = try store.keepDeleted(Self.copy("a\(n)", at: 40 + Int64(n), heldDerived: false), for: id)
            #expect(kept == Keep(kept: true, evicted: 0), "a\(n)")
        }
        #expect(try Self.names(store, now: 50) == ["h2", "h3", "a0", "a1", "a2", "a3", "a4", "a5"])
        // A held-derived copy with the eight taken and two held-derived among them: the oldest held-derived makes room.
        #expect(try store.keepDeleted(Self.copy("h4", at: 60, heldDerived: true), for: id) == Keep(kept: true, evicted: 1))
        #expect(try Self.names(store, now: 60) == ["h3", "a0", "a1", "a2", "a3", "a4", "a5", "h4"])
        // A copy of an active record with the eight taken: the oldest held-derived copy makes room, never an active one.
        #expect(try store.keepDeleted(Self.copy("a6", at: 70, heldDerived: false), for: id) == Keep(kept: true, evicted: 1))
        #expect(try Self.names(store, now: 70) == ["a0", "a1", "a2", "a3", "a4", "a5", "h4", "a6"])
        #expect(try store.putDeleted(Self.copy("a7", at: 80, heldDerived: false), for: id))
        #expect(try Self.names(store, now: 80) == ["a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7"])
        // Eight copies of active records: a ninth is refused as before (the oldest is never evicted), and a held-derived
        // copy has no slot either; nothing is written or evicted.
        #expect(try store.keepDeleted(Self.copy("a8", at: 90, heldDerived: false), for: id) == Keep(kept: false, evicted: 0))
        #expect(try store.keepDeleted(Self.copy("h5", at: 91, heldDerived: true), for: id) == Keep(kept: false, evicted: 0))
        #expect(try store.putDeleted(Self.copy("h6", at: 92, heldDerived: true), for: id) == false)
        #expect(try Self.names(store, now: 92) == ["a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7"])
    }

    @Test("A held-derived copy that has expired is not counted or evicted; a copy of the same bytes from an active record clears the tag")
    func expiryAndRetagging() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let id = F.entryID
        typealias Keep = VaultLocalStore.DeletedKeep
        #expect(try store.putDeleted(Self.copy("h1", at: 0, heldDerived: true), for: id))
        #expect(try store.putDeleted(Self.copy("h2", at: 1, heldDerived: true), for: id))
        // After their 30 days both are expired: a third held-derived copy evicts nothing.
        let later = VaultLocalStore.retentionMilliseconds + 5
        #expect(try store.keepDeleted(Self.copy("h3", at: later, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        #expect(try Self.names(store, now: later) == ["h3"])

        // The same bytes kept as held-derived, then displaced again as an active record: the copy stays (the first
        // expiry stands) and is no longer held-derived, so it can no longer be evicted for another held copy.
        #expect(try store.putDeleted(Self.copy("x", at: later + 10, heldDerived: true), for: id))
        #expect(try store.keepDeleted(Self.copy("x", at: later + 20, heldDerived: false), for: id) == Keep(kept: true, evicted: 0))
        let x = try #require(try store.deleted(id, nowMilliseconds: later + 20).first { $0.canonicalBytes == Data("x".utf8) })
        #expect(x.fromHeld == nil)
        #expect(x.atMilliseconds == later + 10)
        #expect(x.expiresAtMilliseconds == later + 10 + VaultLocalStore.retentionMilliseconds)
        // The opposite order changes nothing: a copy kept from an active record stays one.
        #expect(try store.putDeleted(Self.copy("y", at: later + 30, heldDerived: false), for: id))
        #expect(try store.keepDeleted(Self.copy("y", at: later + 40, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        let y = try #require(try store.deleted(id, nowMilliseconds: later + 40).first { $0.canonicalBytes == Data("y".utf8) })
        #expect(y.fromHeld == nil)
    }

    @Test("A copy written before the tag existed reads as not held-derived: it is never evicted for a held copy, and its stored bytes are unchanged")
    func untaggedCopiesReadAsNotHeldDerived() throws {
        let store = VaultLocalStore(store: VaultCountingSecretStore())
        let id = F.entryID
        typealias Keep = VaultLocalStore.DeletedKeep
        // Eight copies as an earlier build wrote them: the stored form has no tag.
        for n in 0..<8 {
            #expect(try store.putDeleted(Self.copy("old\(n)", at: Int64(n), heldDerived: false), for: id), "old\(n)")
        }
        let account = VaultLocalStateKey.deleted(id, canonicalBytes: Data("old0".utf8))
        let raw = try #require(try store.readItem(account))
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.contains("fromHeld"), "an untagged copy's stored form carries the tag key")
        let decoded = try ProtocolJSON.decode(VaultParkedRecord.self, from: raw)
        #expect(decoded.fromHeld == nil)
        #expect(!decoded.isHeldDerived)
        // The item re-encodes to the same bytes: the field adds nothing to what was stored before.
        #expect(try ProtocolJSON.encode(decoded) == raw)
        // And a tagged copy does carry it.
        let tagged = try ProtocolJSON.encode(Self.copy("t", at: 0, heldDerived: true))
        #expect(String(decoding: tagged, as: UTF8.self).contains("fromHeld"))

        // With the eight taken and none held-derived, a held copy is refused and evicts nothing; so is a ninth old copy.
        #expect(try store.keepDeleted(Self.copy("held", at: 100, heldDerived: true), for: id) == Keep(kept: false, evicted: 0))
        #expect(try store.keepDeleted(Self.copy("old8", at: 101, heldDerived: false), for: id) == Keep(kept: false, evicted: 0))
        #expect(try Self.names(store, now: 101) == (0..<8).map { "old\($0)" })
    }

    @Test("A removal that fails after the copy was written does not throw: the copy is kept, the eviction reported as not done, and the next keep removes the copies left over; a failed write still throws")
    func failedEvictionKeepsTheCopy() throws {
        let backing = VaultCountingSecretStore()
        let store = VaultLocalStore(store: backing)
        let id = F.entryID
        typealias Keep = VaultLocalStore.DeletedKeep
        #expect(try store.keepDeleted(Self.copy("h1", at: 10, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))
        #expect(try store.keepDeleted(Self.copy("h2", at: 20, heldDerived: true), for: id) == Keep(kept: true, evicted: 0))

        // A third held-derived copy needs h1 out; the store refuses the removal. The copy is stored all the same.
        backing.failRemoves = true
        let third = try store.keepDeleted(Self.copy("h3", at: 30, heldDerived: true), for: id)
        #expect(third == Keep(kept: true, evicted: 0, evictionsFailed: 1))
        #expect(try Self.names(store, now: 30) == ["h1", "h2", "h3"])
        // The count of copies may exceed the cap by the ones that could not go; a copy of an active record is still kept.
        #expect(try store.putDeleted(Self.copy("a0", at: 40, heldDerived: false), for: id))
        #expect(try Self.names(store, now: 40) == ["h1", "h2", "h3", "a0"])

        // Once the store removes again, the next held-derived keep takes out what could not go: the oldest held-derived
        // copies first, until the newest one is left beside the new copy.
        backing.failRemoves = false
        #expect(try store.keepDeleted(Self.copy("h4", at: 50, heldDerived: true), for: id) == Keep(kept: true, evicted: 2))
        #expect(try Self.names(store, now: 50) == ["h3", "a0", "h4"])

        // A failed WRITE still throws, and writes and evicts nothing.
        backing.failWrites = true
        #expect(throws: VaultLocalStateError.self) {
            try store.keepDeleted(Self.copy("h5", at: 60, heldDerived: true), for: id)
        }
        backing.failWrites = false
        #expect(try Self.names(store, now: 60) == ["h3", "a0", "h4"])
    }
}

// MARK: - The daemon-rotation corpus vectors (fixtures/vault-entry/v1, additions)

extension VaultArrivalFixture {
    /// The corpus daemon (`fixtures/vault-entry/v1/daemon.signing-public-key.hex`): Ed25519 seed bytes 0x60 to 0x7f, a
    /// member of kind headless, so its author class is `memberDaemon`.
    static let corpusDaemon = VaultTestDevice("device-fixture-d", seed: 0x60, kind: .headless)
}

extension VaultSignedEntryFixtureTests {
    static let daemonRotationFile = "signed-rotation-daemon.json"
    static let daemonKeyFile = "daemon.signing-public-key.hex"
    static let daemonRotationVerdictFile = "signed-rotation-daemon.verdict"
    /// Table P3 at a holder of `signed-web-login.json`: held, for the rotation.
    static let daemonRotationVerdict = "held: rotation"

    /// `web-login`'s next version as the corpus daemon rotates it: version 4, the daemon's clock one second after
    /// `web-login`'s, a new password and lineage; every policy field unchanged, so table C calls it a rotation.
    static func unsignedDaemonRotation() -> VaultEntry {
        var entry = unsignedWebLogin()
        entry.version = 4
        entry.clock = VaultEntryClock(
            ms: VaultTestData.clockA.ms + 1_000, counter: 0, deviceID: VaultArrivalFixture.corpusDaemon.deviceID)
        entry.secret = .password("fixture-password-rotated-by-daemon")
        entry.lineage = VaultTestData.date(784_166_401)
        return entry
    }

    /// The three new files' contents, for the updater, which writes each only when it does not exist. The signed record
    /// is signed afresh on every call (Ed25519 signatures are randomized), so it is never written over a stored one.
    static func daemonRotationFileContents() throws -> [(name: String, data: Data)] {
        let daemon = VaultArrivalFixture.corpusDaemon
        let signed = try VaultArrivalFixture.signed(unsignedDaemonRotation(), by: daemon)
        return [
            (daemonKeyFile, Data((daemon.identity.signingPublicKey.vaultHex + "\n").utf8)),
            (daemonRotationFile, try VaultEntryCodec.encodeCanonical(signed)),
            (daemonRotationVerdictFile, Data((daemonRotationVerdict + "\n").utf8)),
        ]
    }

    /// The stored daemon rotation checked against the fixed values: the key file is the daemon's key, the verdict file
    /// the verdict, and the signed record's content minus its signature is `unsignedDaemonRotation()`, canonical, and
    /// verified under the entry domain with the daemon's key. Throws on any drift; never rewrites.
    @discardableResult
    static func checkDaemonRotationFiles() throws -> VaultEntry {
        let daemon = VaultArrivalFixture.corpusDaemon
        guard try readHex(daemonKeyFile) == daemon.identity.signingPublicKey else {
            throw UpdateError.storedContentDrifted(daemonKeyFile)
        }
        guard try readText(daemonRotationVerdictFile) == daemonRotationVerdict else {
            throw UpdateError.storedContentDrifted(daemonRotationVerdictFile)
        }
        let bytes = try read(daemonRotationFile)
        let stored = try VaultEntryCodec.decode(bytes)
        let unsigned = unsignedDaemonRotation()
        guard stored.authoredBy?.deviceID == daemon.deviceID,
            try VaultEntryCodec.signingPayload(stored) == VaultEntryCodec.signingPayload(unsigned)
        else { throw UpdateError.storedContentDrifted(daemonRotationFile) }
        var rebuilt = unsigned
        rebuilt.authoredBy = stored.authoredBy
        guard try VaultEntryCodec.encodeCanonical(rebuilt) == bytes else {
            throw UpdateError.storedContentDrifted(daemonRotationFile)
        }
        guard VaultAuthorship.verifiedDomain(of: stored, signingPublicKey: daemon.identity.signingPublicKey) == .entry
        else { throw UpdateError.storedSignatureNoLongerVerifies(daemonRotationFile) }
        return stored
    }
}

@Suite("vault-entry/v1: a daemon's signed rotation")
struct VaultDaemonRotationFixtureTests {
    typealias Corpus = VaultSignedEntryFixtureTests

    @Test("The daemon's key, its signed rotation and the verdict match the fixed values")
    func storedFilesMatch() throws {
        #expect(Corpus.updateFailure == nil, "\(Corpus.updateFailure ?? "")")
        let stored = try Corpus.checkDaemonRotationFiles()
        #expect(stored.authoredBy?.signature.count == VaultAuthorship.signatureByteCount)
        #expect(vaultValidationError(stored) == nil)
        // Not under the corpus author's key.
        #expect(VaultAuthorship.verifiedDomain(
            of: stored, signingPublicKey: Corpus.author.identity.signingPublicKey) == nil)
    }

    /// `held: rotation`: at a holder of `signed-web-login.json` (device-fixture-b, in its delivery) that pins the daemon
    /// as a member of kind headless, the rotation is held for the rotation (table P3), through seal, open and table R.
    @Test("At a holder of web-login, the daemon's rotation is held for the rotation")
    func verdictHeldForRotation() throws {
        #expect(Corpus.updateFailure == nil, "\(Corpus.updateFailure ?? "")")
        #expect(try Corpus.readText(Corpus.daemonRotationVerdictFile) == Corpus.daemonRotationVerdict)
        let daemon = VaultArrivalFixture.corpusDaemon
        let rotation = try VaultEntryCodec.decode(try Corpus.read(Corpus.daemonRotationFile))
        let webLogin = try VaultEntryCodec.decode(try Corpus.read("signed-web-login.json"))
        let active = try VaultArrivalFixture.stored(webLogin, at: Corpus.other)
        let decision = try VaultArrivalFixture.classify(
            rotation, at: Corpus.other, from: daemon, senderFacts: daemon.facts, author: .facts(daemon.facts),
            local: VaultLocalView(active: active))
        #expect(decision.outcome == .hold)
        #expect(decision.change == .rotation)
        #expect(decision.authorClass == .memberDaemon)
        #expect(decision.heldFor == [.rotation])
        #expect(decision.diff == VaultPolicyDiff(rotated: true))
        // Pinned as a trusted Mac instead, the same record would apply: the author class is the only trust input.
        let asMac = VaultDeviceFacts(
            deviceID: daemon.deviceID, kind: .mac, isGuest: false, scope: .control,
            signingPublicKey: daemon.identity.signingPublicKey)
        let trusted = try VaultArrivalFixture.classify(
            rotation, at: Corpus.other, from: daemon, senderFacts: asMac, author: .facts(asMac),
            local: VaultLocalView(active: active))
        #expect(trusted.outcome == .apply)
    }
}
