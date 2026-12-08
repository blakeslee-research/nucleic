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

    static func versions(_ range: ClosedRange<UInt64>) -> [UInt64] { Array(range) }

    // MARK: A held record from a trusted Mac is an ordinary copy (review fix of 2026-11-14)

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

}
