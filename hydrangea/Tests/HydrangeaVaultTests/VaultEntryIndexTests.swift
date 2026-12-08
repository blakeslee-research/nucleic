import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Rule M of the credential vault plan §6.2.3: what `credentials_list` reads. The replicator's index is built from
// metadata decodes only (`VaultEntryCodec.decodeMetadata(wiping:)`), runs `VaultEffectivePolicy.effective` on blanked
// copies with the same `heldContent` as the fill, so it always equals the metadata of `effectiveEntry`, and is dropped
// for an entry on every write the replicator performs for it.

@Suite("Vault rule M: the list index")
struct VaultEntryIndexTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    /// Records every id the index observer is told.
    final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [UUID] = []
        func append(_ id: UUID) { lock.withLock { stored.append(id) } }
        var ids: [UUID] { lock.withLock { stored } }
    }

    /// The index value and the fill path's metadata for the fixture entry agree.
    static func agrees(_ h: ReplicatorHarness, _ step: String) async {
        let indexed = await h.replicator.effectiveMetadata(F.entryID)
        let filled = await h.effective().map(VaultEntryMetadata.init(effectiveOf:))
        #expect(indexed == filled, "index and effectiveEntry disagree after \(step)")
        let listed = await h.replicator.entryIndex().filter { $0.id == F.entryID }
        #expect(listed == (filled.map { [$0] } ?? []), "entryIndex disagrees after \(step)")
    }

    @Test("After every write kind the index equals effectiveEntry's metadata, and each write drops it and tells the observer")
    func indexFollowsEveryWrite() async throws {
        let h = H.harness(F.receiverMac)
        let observed = Observed()
        await h.replicator.setIndexObserver { observed.append($0) }
        func step(_ name: String, _ action: () async throws -> Void) async throws {
            // Warm the cache, write, and check the write dropped it (the observer heard the id) and the new value agrees.
            _ = await h.replicator.effectiveMetadata(F.entryID)
            let heard = observed.ids.count
            try await action()
            #expect(observed.ids.count > heard, "\(name) did not drop the index")
            #expect(observed.ids.dropFirst(heard).allSatisfy { $0 == F.entryID })
            await Self.agrees(h, name)
        }

        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await step("a held new entry") { try await h.deliver(a1) }
        #expect(await h.replicator.effectiveMetadata(F.entryID) == nil)
        try await step("a confirm") { _ = await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(a1)) }
        let narrowing = try H.make(2, by: F.macAuthor, ms: 2_000) { $0.limits.perHour = 2 }
        try await step("an applied narrowing") { try await h.deliver(narrowing) }
        let widening = try H.make(3, by: F.macAuthor, ms: 3_000) {
            $0.limits.perHour = 2
            $0.grant.mode = .standing
            $0.label = "Widened label"
            $0.secret = .password(H.secretB)
        }
        try await step("a held widening that lends its content") { try await h.deliver(widening) }
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.label == "Widened label")
        try await step("a dismiss") { _ = await h.replicator.dismissHeld(F.entryID) }
        let rotation = try H.make(4, by: F.daemonAuthor, ms: 4_000) {
            $0.limits.perHour = 2
            $0.grant.mode = .disabled
            $0.label = "Daemon label"
            $0.username = H.userB
            $0.totp = nil
        }
        try await step("a held daemon rotation") { try await h.deliver(rotation, from: F.daemonAuthor) }
        // Rule E in the list: the label, the username behind the hint and the TOTP flag are A's; the narrowing is in force.
        let listed = try #require(await h.replicator.effectiveMetadata(F.entryID))
        #expect(listed.label == narrowing.label)
        let usernameIsA = listed.username == H.userA
        #expect(usernameIsA, "the listed username is not A's")
        #expect(listed.hasTOTP)
        #expect(listed.version == 2)
        #expect(listed.grant.mode == .disabled)
        let sibling = try H.make(2, by: F.relay, ms: 1_500) { $0.grant.devices = ["receiver-mac"] }
        try await step("a kept sibling") { try await h.deliver(sibling, from: F.relay) }
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.grant.devices == ["receiver-mac"])
        try await step("a Mac's re-signed confirm") { try await H.macConfirm(h, as: F.receiverMac) }
        let (base, heldClock) = try #require(await h.replicator.authoringBase(F.entryID))
        let disable = try H.authoring(F.receiverMac, h).newVersion(of: base, heldClock: heldClock) {
            $0.grant.mode = .disabled
        }
        try await step("own authoring") { try await h.replicator.commitAuthored(disable) }
        let stone = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: Date(timeIntervalSince1970: Double(h.clock.now) / 1000),
            originDeviceID: F.macAuthor.deviceID)
        try await step("a deletion") { await h.replicator.applyDeletions([stone], from: F.macAuthor.deviceID) }
        #expect(await h.replicator.effectiveMetadata(F.entryID) == nil)
        #expect(await h.replicator.entryIndex().isEmpty)
        #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    @Test("The index never decodes a secret: an A whose secret no full decode accepts is still listed, and not filled")
    func indexBuildsNoSecret() async throws {
        let h = H.harness(F.receiverDaemon)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.establish(a1)
        // Replace the stored secret's value with a number: `VaultEntryCodec.decode` (a full decode, which builds a
        // `VaultSecret`) refuses the item; `decodeMetadata` never decodes the value, so the index still reads it.
        let account = VaultStorage.account(for: F.entryID)
        let stored = try #require(h.backing.raw(account: account))
        let text = String(decoding: stored, as: UTF8.self)
        let secretJSON = "{\"password\":\"\(H.secretA)\"}"
        let present = text.contains(secretJSON)
        try #require(present, "the stored record does not hold the secret in its expected form")
        h.backing.seed(account: account, data: Data(text.replacingOccurrences(of: secretJSON, with: "{\"password\":7}").utf8))
        let poisoned = try #require(h.backing.raw(account: account))
        #expect(throws: (any Error).self) { _ = try VaultEntryCodec.decode(poisoned) }

        // The seed bypassed the replicator, so drop its cache with a purge, then read the index cold.
        _ = await h.replicator.purgeExpired()
        let listed = try #require(await h.replicator.effectiveMetadata(F.entryID))
        #expect(listed.version == 1)
        #expect(listed.label == a1.label)
        #expect(listed.hasTOTP)
        // The fill path decodes the whole record, so it refuses this one.
        #expect(await h.effective() == nil)
    }

}
