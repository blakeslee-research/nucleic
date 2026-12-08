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

    // MARK: Rule E: what a held item's reasons lend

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
