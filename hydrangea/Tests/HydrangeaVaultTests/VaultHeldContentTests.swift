import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Rules A and E of the credential vault plan §6.2.3 through the replicator: what a held record lends to the fill and to
// this device's next version. A Mac's new version starts from A's content (`authoringBase`), and `commitAuthored`
// refuses a version that carries a held rotation's content the user was never shown. Secrets are sentinels compared as
// redacted values or through Bools; captured lines are scanned (`HoldFixture.leaks`).

@Suite("Vault rules A and E: held content is neither filled nor re-signed unseen")
struct VaultHeldContentTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    /// A Mac receiver holding A (v1, by the member Mac) and a daemon's rotation (v2) of the secret, username and TOTP.
    static func macHoldingDaemonRotation() async throws -> (h: ReplicatorHarness, a1: VaultEntry, v2: VaultEntry) {
        let h = H.harness(F.receiverMac)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
            $0.secret = .password(H.secretB)
            $0.username = H.userB
            $0.totp = VaultTOTP(seedBase32: H.seedB)
            $0.lineage = VaultTestData.date(790_000_000)
        }
        try await h.deliver(v2, from: F.daemonAuthor)
        #expect(try H.storedHeldFor(h) == ["rotation"])
        return (h, a1, v2)
    }

    // MARK: Rule A: the authoring base

    @Test("authoringBase while a rotation is held: A's content and history, version raised to H's, H's clock")
    func authoringBaseUsesActiveContent() async throws {
        let (h, a1, v2) = try await Self.macHoldingDaemonRotation()
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        let sameContent = base.secret == a1.secret && base.username == a1.username && base.totp == a1.totp
            && base.lineage == a1.lineage && base.history == a1.history
        #expect(sameContent, "the authoring base does not carry A's secret, username, TOTP, lineage and history")
        #expect(base.version == 2)
        #expect(heldClock == v2.clock)
        // The next version orders after both A and H.
        let next = try H.authoring(F.receiverMac, h).newVersion(of: base, heldClock: heldClock) { $0.grant.mode = .disabled }
        #expect(next.version == 3)
        #expect(VaultOrder(next) > VaultOrder(v2))
    }

    @Test("authoringBase is nil with no active record, and lends a held widening's content")
    func authoringBaseEdges() async throws {
        let h = H.harness(F.receiverMac)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.deliver(a1)
        #expect(await h.replicator.authoringBase(F.entryID) == nil)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(a1)))
        // A Mac's widening that rotates is held for the widening only: its content is in force here (rule E), so the
        // base carries it.
        let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretB)
        }
        try await h.deliver(v2)
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        #expect(base.secret == v2.secret)
        #expect(base.version == 2)
        #expect(base.grant.mode == .perUse)
        #expect(heldClock == v2.clock)
    }

    // MARK: Rule A: laundering through the Mac's authoring is refused

    @Test("A narrowing built on the held rotation itself is refused heldContent; one built on authoringBase applies")
    func launderingRefused() async throws {
        let (h, a1, v2) = try await Self.macHoldingDaemonRotation()
        await h.learnKeys([F.receiverDaemon])
        let authoring = H.authoring(F.receiverMac, h)
        let auditsBefore = h.audits.values.count

        // Built on H: it would re-sign the daemon's rotation as this Mac's.
        let laundered = try authoring.newVersion(of: v2, heldClock: v2.clock) { $0.grant.mode = .disabled }
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(laundered)
        }
        #expect(h.logs.values.contains("vault: not committed entry \(h.id8) reason heldContent"))
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.active?.entry.version == 1)
        #expect(view.held?.entry.version == 2)
        #expect(h.audits.values.count == auditsBefore)
        #expect(h.mesh.pushedRecords.isEmpty)

        // One field at a time is enough to refuse: the username alone, the TOTP alone, the lineage alone.
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        let edits: [(String, (inout VaultEntry) -> Void)] = [
            ("username", { $0.username = H.userB }),
            ("totp", { $0.totp = VaultTOTP(seedBase32: H.seedB) }),
            ("lineage", { $0.lineage = VaultTestData.date(790_000_000) }),
            ("secret", { $0.secret = .password(H.secretB) }),
        ]
        for (field, edit) in edits {
            let carrying = try authoring.newVersion(of: base, heldClock: heldClock) {
                $0.grant.mode = .disabled
                edit(&$0)
            }
            var refused = false
            do { try await h.replicator.commitAuthored(carrying) } catch VaultCommitRefusal.heldContent { refused = true }
            #expect(refused, "a version carrying the held \(field) was committed")
        }

        // "Disable now" built on the authoring base carries A's content: it applies, supersedes the held rotation here,
        // and what is forwarded carries A's secret.
        let disable = try authoring.newVersion(of: base, heldClock: heldClock) { $0.grant.mode = .disabled }
        try await h.replicator.commitAuthored(disable)
        let effective = try #require(await h.effective())
        #expect(effective.secret == a1.secret)
        #expect(effective.grant.mode == .disabled)
        #expect(effective.version == 3)
        #expect(await h.replicator.localView(F.entryID)?.held == nil)
        let push = try #require(h.mesh.pushedRecords.first { $0.device == F.receiverDaemon.deviceID })
        let forwarded = try VaultEntryCodec.decode(F.open(push.record, at: F.receiverDaemon))
        #expect(forwarded.secret == a1.secret)
        let forwardedUsernameIsA = forwarded.username == a1.username
        #expect(forwardedUsernameIsA, "the forwarded version does not carry A's username")

        // At a daemon that holds the same rotation, the Mac's version applies as a narrowing with A's content.
        let daemon = H.harness(F.receiverDaemon)
        try await daemon.establish(a1)
        try await daemon.deliver(v2, from: F.daemonAuthor)
        await daemon.replicator.receive([push.record], from: F.receiverMac.deviceID, over: .host, tombstones: [])
        let atDaemon = try #require(await daemon.effective())
        #expect(atDaemon.secret == a1.secret)
        #expect(atDaemon.grant.mode == .disabled)
        #expect(await daemon.replicator.localView(F.entryID)?.held == nil)
        #expect(H.leaks(h).isEmpty && H.leaks(daemon).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    @Test("Rule A covers rotations only: a version built on a Mac's held widening that rotates is committed")
    func heldWideningIsNotLaundering() async throws {
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        // A trusted Mac's rotation is in force at once (table P3), so its widening is held for the widening only and
        // its new secret is no held rotation.
        let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretB)
        }
        try await h.deliver(v2)
        #expect(try H.storedHeldFor(h) == ["widening"])
        let next = try H.authoring(F.receiverMac, h).newVersion(of: v2, heldClock: v2.clock) { $0.label = "Renamed" }
        try await h.replicator.commitAuthored(next)
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 3)
        #expect(await h.effective()?.secret == v2.secret)
    }

    @Test("(Review fix R2) A non-Mac's held widening that rotates is laundering; one with A's content is not")
    func nonMacHeldWideningLaundering() async throws {
        // A daemon's widening that rotates is held for the rotation too: a version built on it is refused.
        let rotating = H.harness(F.receiverMac)
        try await rotating.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretB)
        }
        try await rotating.deliver(v2, from: F.daemonAuthor)
        #expect(try H.storedHeldFor(rotating) == ["widening", "rotation"])
        let laundered = try H.authoring(F.receiverMac, rotating).newVersion(of: v2, heldClock: v2.clock) {
            $0.label = "Renamed"
        }
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await rotating.replicator.commitAuthored(laundered)
        }

        // The same item stored as held for the widening alone (a reason that no longer tells the truth, no marker):
        // its content rotates against A, so it is still refused, and it fills A.
        try await H.rewriteHeldItem(rotating, heldFor: ["widening"], trustedMac: nil)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await rotating.replicator.commitAuthored(laundered)
        }
        let a1 = try #require(await rotating.replicator.localView(F.entryID)?.active?.entry)
        let fillsA = H.fillsContent(of: a1, await rotating.effective())
        #expect(fillsA, "a non-Mac's held widening that rotates lent its content")

        // A daemon's widening with A's content lends (nothing of it rotates): a version built on it is committed.
        let plain = H.harness(F.receiverMac)
        try await plain.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        let w2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.grant.mode = .standing }
        try await plain.deliver(w2, from: F.daemonAuthor)
        #expect(try H.storedHeldFor(plain) == ["widening"])
        let next = try H.authoring(F.receiverMac, plain).newVersion(of: w2, heldClock: w2.clock) { $0.label = "Renamed" }
        try await plain.replicator.commitAuthored(next)
        #expect(await plain.replicator.localView(F.entryID)?.active?.entry.version == 3)
        #expect(H.leaks(rotating).isEmpty && H.leaks(plain).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    @Test("(Review fixes 2026-11-14) Rule A covers history: a new secret with the held rotation's history is refused")
    func historyLaunderingRefused() async throws {
        let h = H.harness(F.receiverMac)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        let heldHistory = [
            VaultHistoryItem(
                secret: .password(H.secretC), lineage: VaultTestData.lineage,
                replacedAt: VaultReplicationRecord.date(milliseconds: F.baseMS + 2_000))
        ]
        let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
            $0.secret = .password(H.secretB)
            $0.history = heldHistory
        }
        try await h.deliver(v2, from: F.daemonAuthor)
        #expect(try H.storedHeldFor(h) == ["rotation"])
        let authoring = H.authoring(F.receiverMac, h)
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        let fresh = "SENTINEL-PASSWORD-FRESH-3b8e"

        // Built on A with a new secret of its own, but carrying H's history in place of the one `newVersion` gives it.
        var carrying = try authoring.newVersion(of: base, heldClock: heldClock) { $0.secret = .password(fresh) }
        carrying.history = v2.history
        carrying = try F.signed(carrying, by: F.receiverMac)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(carrying)
        }
        #expect(h.logs.values.contains("vault: not committed entry \(h.id8) reason heldContent"))
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 1)

        // The same rotation with the history `newVersion` gives it (A's secret moved in) is the Mac's own: committed.
        let rotation = try authoring.newVersion(of: base, heldClock: heldClock) { $0.secret = .password(fresh) }
        try await h.replicator.commitAuthored(rotation)
        #expect(await h.effective()?.secret == rotation.secret)
        #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        #expect(!h.logs.values.contains { $0.contains(fresh) }, "the new secret reached a log line")
    }

    @Test("(Review fixes 2026-11-14) The confirm exception covers only the current held record")
    func confirmExceptionOnlyForTheCurrentHeld() async throws {
        let (h, a1, v2) = try await Self.macHoldingDaemonRotation()
        let authoring = H.authoring(F.receiverMac, h)

        // A confirm of a record that is not held here (another daemon's rotation), passed as confirmed: refused.
        let elsewhere = try H.make(2, by: F.cloudAuthor, ms: 2_500) { $0.secret = .password(H.secretC) }
        let notHeld = try authoring.confirmed(
            active: a1, held: elsewhere, expecting: VaultOrder(elsewhere), confirmingDelivery: false)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(notHeld, audit: .confirmed)
        }
        // A version that mixes H's secret with A's username, passed as confirmed: refused.
        var mixed = try authoring.confirmed(active: a1, held: v2, expecting: VaultOrder(v2), confirmingDelivery: false)
        mixed.username = a1.username
        mixed = try F.signed(mixed, by: F.receiverMac)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(mixed, audit: .confirmed)
        }
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 1)

        // The held record is replaced by a newer rotation; a confirm of the old one (shown before) is refused, by
        // `commitAuthored` and by `confirmHeldRotation`.
        let staleConfirm = try authoring.confirmed(active: a1, held: v2, expecting: VaultOrder(v2), confirmingDelivery: false)
        let v3 = try H.make(3, by: F.cloudAuthor, ms: 3_000) { $0.secret = .password(H.secretC) }
        try await h.deliver(v3, from: F.cloudAuthor)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(staleConfirm, audit: .confirmed)
        }
        await #expect(throws: VaultAuthoringError.heldChanged) {
            try await h.replicator.confirmHeldRotation(F.entryID, expecting: VaultOrder(v2))
        }
        #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason heldChanged"))
        let fillsA = H.fillsContent(of: a1, await h.effective())
        #expect(fillsA, "the effective entry is not A's content")

        // The current one, confirmed the documented way, applies.
        let confirmed = try await h.replicator.confirmHeldRotation(F.entryID, expecting: VaultOrder(v3))
        #expect(confirmed.secret == v3.secret)
        #expect(await h.effective()?.secret == v3.secret)
        #expect(h.audits.values.last?.kind == .confirmed)
        #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    // MARK: Review fix R2: a hold reason is judged against the A in force now

    @Test("(Review fix R2) A daemon's held widening at v7, then the Mac's rotation at v6: v6 fills, and no byte-for-byte confirm")
    func staleWideningUnderANewerActive() async throws {
        for receiver in [F.receiverDaemon, F.receiverMac] {
            let h = H.harness(receiver)
            let a5 = try H.make(5, by: F.macAuthor, ms: 1_000)
            try await h.establish(a5)
            // The daemon widens the grant at v7 with A's content: held for the widening, with no trusted-Mac marker.
            let v7 = try H.make(7, by: F.daemonAuthor, ms: 3_000) { $0.grant.mode = .standing }
            try await h.deliver(v7, from: F.daemonAuthor)
            #expect(try H.storedHeldFor(h) == ["widening"])
            #expect(try H.storedHeldItem(h)?.heldFromTrustedMac == nil)
            // While its content is A's it lends as before.
            #expect(await h.effective()?.version == 7, "at \(receiver.deviceID)")

            // The Mac rotates at v6: newer than A, older than H, so it applies and H survives.
            let v6 = try H.make(6, by: F.macAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
            try await h.deliver(v6)
            let view = try #require(await h.replicator.localView(F.entryID))
            #expect(view.active?.entry.version == 6)
            #expect(view.held?.entry.version == 7)

            // H's content (A's old secret, at v7, by the daemon) is lent to nothing: v6's content and version fill.
            let fillsV6 = H.fillsContent(of: v6, await h.effective())
            #expect(fillsV6, "at \(receiver.deviceID) the effective entry is not v6's content")
            #expect(await h.effective()?.grant.mode == .perUse)
            let agrees = await H.indexAgrees(h)
            #expect(agrees, "at \(receiver.deviceID) the index and the fill disagree")
            #expect(await h.replicator.effectiveMetadata(F.entryID)?.version == 6)
            let (base, _) = try #require(await h.replicator.authoringBase(F.entryID))
            #expect(base.secret == v6.secret)
            #expect(base.version == 7)

            // No byte-for-byte confirm: it would roll the secret back with nobody on a Mac.
            #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v7)) == false)
            let refusal = receiver.kind == .mac ? "useAuthoring" : "needsMac"
            #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason \(refusal)"))
            #expect(h.audits.values.last?.reason == refusal)
            #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 6)
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("(Review fix R2) A daemon's widening that rotates, stored in the V2 layout, lends nothing and is not confirmed")
    func v2LayoutNonMacWideningLendsNothing() async throws {
        for receiver in [F.receiverDaemon, F.receiverMac] {
            let h = H.harness(receiver)
            let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
            try await h.establish(a1)
            let v2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) {
                $0.grant.mode = .standing
                $0.secret = .password(H.secretB)
            }
            try await h.deliver(v2, from: F.daemonAuthor)
            try await H.rewriteHeldItem(h, heldFor: nil, trustedMac: nil)
            let raw = try #require(try h.store.readItem(VaultLocalStateKey.held(F.entryID)))
            let text = String(decoding: raw, as: UTF8.self)
            #expect(!text.contains("heldFor") && !text.contains("heldFromTrustedMac"))
            let fillsA = H.fillsContent(of: a1, await h.effective())
            #expect(fillsA, "at \(receiver.deviceID) a V2-layout item lent a daemon's rotated content")
            let agrees = await H.indexAgrees(h)
            #expect(agrees, "at \(receiver.deviceID) the index and the fill disagree")
            #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v2)) == false)
            let refusal = receiver.kind == .mac ? "useAuthoring" : "needsMac"
            #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason \(refusal)"))
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("A Mac's re-signed confirm of the held rotation is the one version that may carry its content")
    func macConfirmIsTheException() async throws {
        let (h, _, v2) = try await Self.macHoldingDaemonRotation()
        // The same re-signed record committed without the confirm audit kind is refused: it is not a confirm.
        let view = try #require(await h.replicator.localView(F.entryID))
        let confirmed = try H.authoring(F.receiverMac, h).confirmed(
            active: view.active?.entry, held: try #require(view.held).entry, expecting: VaultOrder(v2),
            confirmingDelivery: false)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(confirmed)
        }
        try await h.replicator.commitAuthored(confirmed, audit: .confirmed)
        let effective = try #require(await h.effective())
        #expect(effective.secret == v2.secret)
        #expect(h.audits.values.last?.kind == .confirmed)
    }

    // MARK: Rule E: what a held item's reasons lend

    /// (Review fix R2, 2026-11-14, changed) A held item V2 wrote has neither reasons nor the trusted-Mac marker. It used
    /// to lend its content as V2 did whatever it carried; it now lends only while its content does not rotate against
    /// the A in force now, so this one (which rotates) fills A. The same item with A's content still lends.
    @Test("Held items as stored: a Mac's marked widening lends; V2's layout lends only what does not rotate; an unknown reason lends nothing")
    func heldReasonsAsStored() async throws {
        let h = H.harness(F.receiverDaemon)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        let v2 = try H.make(2, by: F.macAuthor, ms: 2_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretB)
        }
        try await h.deliver(v2)
        let stored = try #require(try h.store.readItem(VaultLocalStateKey.held(F.entryID)))
        var parked = try ProtocolJSON.decode(VaultParkedRecord.self, from: stored)
        #expect(parked.heldFor == ["widening"])
        #expect(parked.heldFromTrustedMac == true)
        // A trusted Mac's held widening lends its content (its rotation is in force under decision t).
        #expect(await h.effective()?.secret == v2.secret)

        // As V2 wrote it: no `heldFor` key and no marker. It rotates against A, so A's content fills.
        parked.heldFor = nil
        parked.heldFromTrustedMac = nil
        let v2Bytes = try ProtocolJSON.encode(parked)
        let v2Text = String(decoding: v2Bytes, as: UTF8.self)
        #expect(!v2Text.contains("heldFor") && !v2Text.contains("heldFromTrustedMac"))
        try h.store.writeItem(VaultLocalStateKey.held(F.entryID), v2Bytes)
        #expect(await h.replicator.localView(F.entryID)?.held?.canonicalBytes == parked.canonicalBytes)
        let fillsAForV2Layout = H.fillsContent(of: a1, await h.effective())
        #expect(fillsAForV2Layout, "a V2-layout item that rotates against A lent its content")
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v2)) == false)
        #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason needsMac"))

        // A reason this build does not know, even with the marker: content from A, and no byte-for-byte confirm.
        parked.heldFor = ["widening", "futureReason"]
        parked.heldFromTrustedMac = true
        try h.store.writeItem(VaultLocalStateKey.held(F.entryID), try ProtocolJSON.encode(parked))
        let fillsA = H.fillsContent(of: a1, await h.effective())
        #expect(fillsA, "an unknown hold reason lent the held content")
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v2)) == false)

        // V2's layout for a non-Mac's widening with A's content: it does not rotate, so it lends and is confirmed.
        let plain = H.harness(F.receiverDaemon)
        try await plain.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        let w2 = try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.grant.mode = .standing }
        try await plain.deliver(w2, from: F.daemonAuthor)
        try await H.rewriteHeldItem(plain, heldFor: nil, trustedMac: nil)
        #expect(await plain.effective()?.version == 2)
        #expect(await plain.replicator.confirmHeld(F.entryID, expecting: VaultOrder(w2)))
    }
}

// MARK: - VaultJSONMember: the byte-level member scanner

/// (Review fix of 2026-11-14) `VaultJSONMember` lets the list index compare two stored records' `secret`, `totp` and
/// `history` as raw bytes. Its use for equality rests on rule R3 (the store only holds what the codec wrote), but it
/// is tested as if it were fed hostile bytes: for every input it must either find the bytes of the one top-level
/// member of that name or answer `.malformed` / `.absent` truthfully, never lend other bytes. `.malformed` is what
/// `sameValue` turns into nil, which `storedValuesDiffer` reads as "differs", so nothing is lent. Every value here is
/// a placeholder; no test prints a secret.
@Suite("VaultJSONMember: the member scanner fails closed on hostile bytes")
struct VaultJSONMemberTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    static func lookup(_ key: String, bytes: Data) -> VaultJSONMember.Lookup {
        bytes.withUnsafeBytes { VaultJSONMember.lookup(Array(key.utf8), in: $0) }
    }

    static func lookup(_ key: String, _ json: String) -> VaultJSONMember.Lookup {
        lookup(key, bytes: Data(json.utf8))
    }

    /// The text of the found member's value; nil when the member is absent or the object malformed.
    static func value(_ key: String, _ json: String) -> String? {
        let data = Data(json.utf8)
        guard case .found(let range) = lookup(key, bytes: data) else { return nil }
        return String(decoding: data[range], as: UTF8.self)
    }

    @Test("Top-level members of every value type are found with exactly their bytes")
    func findsEachKindOfValue() {
        let json = #"{"secret":"alpha","totp":null,"history":[{"a":1},{"b":[2]}],"n":-1.5e3,"flag":true,"o":{"k":"v"}}"#
        #expect(Self.value("secret", json) == #""alpha""#)
        #expect(Self.value("totp", json) == "null")
        #expect(Self.value("history", json) == #"[{"a":1},{"b":[2]}]"#)
        #expect(Self.value("n", json) == "-1.5e3")
        #expect(Self.value("flag", json) == "true")
        #expect(Self.value("o", json) == #"{"k":"v"}"#)
        #expect(Self.lookup("label", json) == .absent)
    }

    @Test("Whitespace between tokens, before the object and after it is skipped; other bytes are not whitespace")
    func whitespace() {
        let spaced = " \n\t{ \r\n\"secret\" \t:\n \"alpha\" ,\n\"totp\"\t: 1 }\r\n "
        #expect(Self.value("secret", spaced) == #""alpha""#)
        #expect(Self.value("totp", spaced) == "1")
        // Vertical tab, form feed, a no-break space and a byte-order mark are not JSON whitespace.
        for odd in ["\u{0B}", "\u{0C}", "\u{A0}", "\u{FEFF}"] {
            #expect(Self.lookup("secret", "{\(odd)\"secret\":\"alpha\"}") == .malformed)
            #expect(Self.lookup("secret", "\(odd){\"secret\":\"alpha\"}") == .malformed)
            #expect(Self.lookup("secret", "{\"secret\":\"alpha\"\(odd)}") == .malformed)
        }
    }

    @Test("A name that appears twice is never read: the scanner answers malformed, not the first or the last")
    func duplicateKeys() {
        // Which occurrence a decoder keeps is its own business, so neither is lent.
        #expect(Self.lookup("secret", #"{"secret":"first","secret":"second"}"#) == .malformed)
        #expect(Self.lookup("secret", #"{"secret":"same","label":"x","secret":"same"}"#) == .malformed)
        #expect(
            VaultJSONMember.sameValue(
                "secret", Data(#"{"secret":"a","secret":"b"}"#.utf8), Data(#"{"secret":"a"}"#.utf8)) == nil)
        // A name repeated that is not the one asked for does not matter; the one asked for is still found.
        #expect(Self.value("secret", #"{"totp":1,"totp":2,"secret":"only"}"#) == #""only""#)
        #expect(Self.lookup("history", #"{"totp":1,"totp":2}"#) == .absent)
    }

    @Test("A quote or a backslash inside a string does not end it early or hide the next member")
    func escapesInStrings() {
        #expect(Self.value("secret", #"{"label":"say \"secret\":\"no\"","secret":"yes"}"#) == #""yes""#)
        #expect(Self.value("secret", #"{"label":"back\\","secret":"yes"}"#) == #""yes""#)
        #expect(Self.value("secret", #"{"label":"\\\"","secret":"yes"}"#) == #""yes""#)
        #expect(Self.value("secret", #"{"label":"\\\\\\","secret":"yes"}"#) == #""yes""#)
        // A value that ends in an escaped backslash, then the next member.
        let json = #"{"secret":"abc\\","totp":"t"}"#
        #expect(Self.value("secret", json) == #""abc\\""#)
        #expect(Self.value("totp", json) == #""t""#)
        // A value that ends in an escaped quote and never closes.
        #expect(Self.lookup("secret", #"{"secret":"abc\"}"#) == .malformed)
        #expect(Self.lookup("secret", #"{"secret":"abc\"#) == .malformed)
        // A \u escape inside a value is part of its bytes.
        #expect(Self.value("secret", #"{"secret":"a\u0022b","totp":"t"}"#) == #""a\u0022b""#)
    }

    @Test("Braces, brackets, colons and commas inside strings are not structure")
    func structureInsideStrings() {
        let json = #"{"label":"}{][,:","secret":"a]b}c,d:e","totp":"{[","history":["]","}"]}"#
        #expect(Self.value("secret", json) == #""a]b}c,d:e""#)
        #expect(Self.value("totp", json) == #""{[""#)
        #expect(Self.value("history", json) == #"["]","}"]"#)
        // A key that looks like a member inside a value string.
        #expect(Self.value("secret", #"{"label":"\"secret\":\"fake\"","secret":"real"}"#) == #""real""#)
        #expect(Self.value("secret", #"{"label":"{\"secret\":\"fake\"}","secret":"real"}"#) == #""real""#)
        #expect(Self.lookup("secret", #"{"label":"{\"secret\":\"fake\"}"}"#) == .absent)
    }

    @Test("A secret key nested inside another member is not top level")
    func nestedKeys() {
        let json = #"{"outer":{"secret":"nested","list":[{"secret":"n2"}]},"secret":"top","after":{"secret":"n3"}}"#
        #expect(Self.value("secret", json) == #""top""#)
        #expect(Self.value("outer", json) == #"{"secret":"nested","list":[{"secret":"n2"}]}"#)
        // Only nested copies: absent at the top.
        #expect(Self.lookup("secret", #"{"outer":{"secret":"nested"},"list":[{"secret":"n"}]}"#) == .absent)
        // A nested duplicate does not make the top-level name a duplicate.
        #expect(Self.value("secret", #"{"o":{"secret":"a"},"secret":"top","p":[{"secret":"b"}]}"#) == #""top""#)
    }

    @Test("Names that only look like the key are not it: a prefix, a suffix, another case")
    func similarNames() {
        #expect(Self.lookup("secret", #"{"secrets":"x","secre":"y","xsecret":"z","Secret":"w","secret ":"v"}"#) == .absent)
        #expect(Self.value("secret", #"{"secrets":"x","secret":"y"}"#) == #""y""#)
        #expect(Self.value("secret", #"{"":1,"secret":"y"}"#) == #""y""#)
    }

    @Test("A name written with an escape is never read as absent: the object is malformed")
    func escapedNames() {
        // `\u0072` is `r`: a decoder sees `secret`; the scanner must not call it absent and call two such records equal.
        let first = Data(#"{"sec\u0072et":"alpha"}"#.utf8)
        let second = Data(#"{"sec\u0072et":"beta"}"#.utf8)
        #expect(Self.lookup("secret", bytes: first) == .malformed)
        #expect(VaultJSONMember.sameValue("secret", first, second) == nil)
        #expect(VaultReplicator.storedValuesDiffer(first, second))
        #expect(Self.lookup("secret", #"{"a\"b":1,"secret":"s"}"#) == .malformed)
        #expect(Self.lookup("secret", #"{"a\\b":1,"secret":"s"}"#) == .malformed)
    }

    @Test("Truncated input never finds anything: every strict prefix of an object is malformed")
    func truncation() {
        let object = #"{"secret":"al\"pha é","totp":["t"],"history":[]}"#
        let bytes = Data(object.utf8)
        #expect(Self.lookup("secret", bytes: bytes) != .malformed)
        for length in 0..<bytes.count {
            for key in ["secret", "totp", "history", "absent"] {
                #expect(Self.lookup(key, bytes: bytes.prefix(length)) == .malformed, "prefix \(length) of \(key)")
            }
        }
    }

    @Test("Anything but whitespace after the closing brace makes the object malformed, even after a found member")
    func trailingBytes() {
        #expect(Self.lookup("secret", #"{"secret":"a"}x"#) == .malformed)
        #expect(Self.lookup("secret", #"{"secret":"a"}{"secret":"b"}"#) == .malformed)
        #expect(Self.lookup("secret", #"{"secret":"a"},"#) == .malformed)
        #expect(Self.lookup("secret", #"{}x"#) == .malformed)
        #expect(Self.lookup("totp", #"{"secret":"a"}x"#) == .malformed)
        #expect(Self.value("secret", "{\"secret\":\"a\"}\n") == #""a""#)
    }

    @Test("An empty object has no members; empty and non-object input is malformed")
    func emptyAndNotAnObject() {
        for json in ["{}", "{ }", " {\n} ", "{\t}\n"] {
            for key in ["secret", "totp", "history"] {
                #expect(Self.lookup(key, json) == .absent, "\(json) \(key)")
            }
        }
        for json in ["", " ", "[]", "[{}]", #""secret""#, "null", "1", "true", #"["secret"]"#, "{", "}", "{{}}"] {
            #expect(Self.lookup("secret", json) == .malformed, "\(json)")
        }
        #expect(Self.lookup("secret", bytes: Data()) == .malformed)
    }

    @Test("Members that are not name, colon, value, then a comma or the end are malformed", arguments: [
        #"{"secret"}"#, #"{"secret":}"#, #"{"secret":,}"#, #"{"secret":"a",}"#, #"{"secret":"a" "totp":"b"}"#,
        #"{secret:"a"}"#, #"{'secret':'a'}"#, #"{"secret" "a"}"#, #"{"secret"::"a"}"#, #"{,"secret":"a"}"#,
        #"{"secret":"a","totp"}"#, #"{"secret":"a","totp":}"#, #"{"secret":"a" "#, #"{"secret":1"x"}"#,
        #"{"secret":1{}}"#, #"{"secret":a:b}"#, #"{1:2}"#, #"{"a":"b"."secret":"c"}"#,
    ])
    func malformedMembers(_ json: String) {
        #expect(Self.lookup("secret", json) == .malformed)
        #expect(Self.lookup("other", json) == .malformed)
    }

    @Test("Brackets must pair by kind: a mismatched or unfinished value is malformed")
    func bracketsPair() {
        for json in [
            #"{"a":[},"secret":"x"}"#, #"{"a":{],"secret":"x"}"#, #"{"a":[{]},"secret":"x"}"#,
            #"{"a":[{}},"secret":"x"}"#, #"{"a":[,"secret":"x"}"#, #"{"a":{"secret":"x"}"#, #"{"a":[[[]]"#,
            #"{"a":]}"#, #"{"a":[]]}"#,
        ] {
            #expect(Self.lookup("secret", json) == .malformed, "\(json)")
        }
        #expect(Self.value("secret", #"{"a":[{"b":[[],{}]}],"secret":"x"}"#) == #""x""#)
    }

    @Test("Very deep nesting is walked in a loop: the right member is found, or the object is malformed")
    func deepNesting() {
        let depth = 100_000
        let open = String(repeating: "[", count: depth)
        let close = String(repeating: "]", count: depth)
        /// An object whose `outer` member is `value`, followed by `"secret":"after"`.
        func around(_ value: String) -> String { "{\"outer\":\(value),\"secret\":\"after\"}" }
        let wrapped = around(open + close)
        #expect(Self.value("secret", wrapped) == #""after""#)
        let outerIsWhole = Self.value("outer", wrapped) == open + close
        #expect(outerIsWhole)
        // Deep and never closed, closed by the wrong kind, or closed one short.
        #expect(Self.lookup("secret", around(open)) == .malformed)
        #expect(Self.lookup("secret", around(open + String(repeating: "}", count: depth))) == .malformed)
        #expect(Self.lookup("secret", around(open + String(repeating: "]", count: depth - 1))) == .malformed)
        // Objects inside objects, to the same depth.
        let nested = String(repeating: "{\"k\":", count: depth) + "1" + String(repeating: "}", count: depth)
        #expect(Self.value("secret", around(nested)) == #""after""#)
        #expect(Self.lookup("secret", "{\"outer\":\(nested)}") == .absent)
        // Mixed nesting with a string full of brackets at the bottom.
        let bottom = "\"]}]}[{\""
        let mixed = String(repeating: "[{\"k\":", count: 1_000) + bottom + String(repeating: "}]", count: 1_000)
        #expect(Self.value("secret", around(mixed)) == #""after""#)
    }

    @Test("sameValue: equal bytes are the same, absent on both sides is the same, anything else differs, malformed is nil")
    func sameValueRules() {
        func same(_ a: String, _ b: String, _ key: String = "secret") -> Bool? {
            VaultJSONMember.sameValue(key, Data(a.utf8), Data(b.utf8))
        }
        #expect(same(#"{"secret":"s","label":"a"}"#, #"{"label":"b","secret":"s"}"#) == true)
        #expect(same(#"{"secret":"s"}"#, #"{"secret":"t"}"#) == false)
        #expect(same(#"{"secret":"s"}"#, #"{"secret":"s "}"#) == false)
        #expect(same(#"{"secret":"s"}"#, #"{"secret": "s"}"#) == true)
        #expect(same(#"{"label":"a"}"#, #"{"label":"b"}"#) == true)
        #expect(same(#"{"secret":"s"}"#, #"{"label":"b"}"#) == false)
        #expect(same(#"{"label":"b"}"#, #"{"secret":"s"}"#) == false)
        #expect(same(#"{"secret":"s"}"#, #"{"secret":"s""#) == nil)
        #expect(same(#"{"secret":"s""#, #"{"secret":"s"}"#) == nil)
        #expect(same("{}", "") == nil)
        #expect(same(#"{"secret":"s"}"#, #"{"secret":"s"}"#, "totp") == true)
        // A value an object holds is not the value a string holds.
        #expect(same(#"{"secret":"{}"}"#, #"{"secret":{}}"#) == false)
        // The caller's reading: `storedValuesDiffer` is true for anything that is not "the same" on all three.
        #expect(VaultReplicator.storedValuesDiffer(Data(#"{"secret":"s"}"#.utf8), Data(#"{"secret":"t"}"#.utf8)))
        #expect(VaultReplicator.storedValuesDiffer(Data(#"{"secret":"s""#.utf8), Data(#"{"secret":"s""#.utf8)))
        #expect(!VaultReplicator.storedValuesDiffer(Data(#"{"secret":"s","label":"a"}"#.utf8), Data(#"{"secret":"s","label":"b"}"#.utf8)))
    }

    @Test("On real canonical records: found for what is present, equal exactly when the member is")
    func canonicalRecords() throws {
        let a = try H.make(1, by: F.macAuthor, ms: 1_000)
        let sameSecretOtherLabel = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.label = "Renamed" }
        let otherSecret = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
        let otherTOTP = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.totp = VaultTOTP(seedBase32: H.seedB) }
        let noTOTP = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.totp = nil }
        let withHistory = try H.make(2, by: F.macAuthor, ms: 2_000) {
            $0.history = [VaultHistoryItem(secret: .password(H.secretC), lineage: VaultTestData.date(790_000_000), replacedAt: VaultTestData.date(791_000_000))]
        }
        func bytes(_ entry: VaultEntry) throws -> Data { try VaultEntryCodec.encodeCanonical(entry) }
        let base = try bytes(a)
        let relabelled = try bytes(sameSecretOtherLabel)
        let rotated = try bytes(otherSecret)
        let reseeded = try bytes(otherTOTP)
        let seedless = try bytes(noTOTP)
        let historied = try bytes(withHistory)
        for key in ["secret", "totp", "history"] {
            #expect(Self.lookup(key, bytes: base) != .malformed, "\(key)")
        }
        if case .found = Self.lookup("secret", bytes: base) {} else { Issue.record("secret not found in a canonical record") }
        if case .found = Self.lookup("totp", bytes: base) {} else { Issue.record("totp not found in a canonical record") }
        #expect(!VaultReplicator.storedValuesDiffer(base, relabelled))
        #expect(VaultReplicator.storedValuesDiffer(base, rotated))
        #expect(VaultReplicator.storedValuesDiffer(base, reseeded))
        #expect(VaultReplicator.storedValuesDiffer(base, seedless))
        #expect(VaultReplicator.storedValuesDiffer(base, historied))
        #expect(!VaultReplicator.storedValuesDiffer(seedless, seedless))
        // Every strict prefix of a canonical record is unreadable, so it differs from itself.
        for length in stride(from: 0, to: base.count, by: 37) {
            #expect(VaultReplicator.storedValuesDiffer(base.prefix(length), base.prefix(length)), "prefix \(length)")
        }
    }
}
