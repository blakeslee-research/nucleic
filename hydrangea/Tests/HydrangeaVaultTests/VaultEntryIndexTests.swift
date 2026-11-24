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

    @Test("(Review fixes R1, R2) The list lends what the fill lends: a widening that went stale under a newer A, V2's layout, never a kept copy")
    func indexFollowsTheHeldContentRules() async throws {
        let h = H.harness(F.receiverMac)
        let a5 = try H.make(5, by: F.macAuthor, ms: 1_000)
        try await h.establish(a5)
        // A daemon's widening with A's content and its own label: it lends, so the list shows its label at v7.
        let v7 = try H.make(7, by: F.daemonAuthor, ms: 3_000) {
            $0.grant.mode = .standing
            $0.label = "Daemon label"
        }
        try await h.deliver(v7, from: F.daemonAuthor)
        await Self.agrees(h, "a daemon's held widening with A's content")
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.label == "Daemon label")
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.version == 7)

        // The Mac rotates at v6 under it: the widening now carries A's old content, and lends nothing to the list.
        let v6 = try H.make(6, by: F.macAuthor, ms: 2_000) { $0.secret = .password(H.secretB) }
        try await h.deliver(v6)
        await Self.agrees(h, "the Mac's rotation under the held widening")
        let listed = try #require(await h.replicator.effectiveMetadata(F.entryID))
        #expect(listed.label == v6.label)
        #expect(listed.version == 6)
        #expect(listed.authoredBy == v6.authoredBy)

        // Dismissing it keeps it as a copy on this Mac (R1); the list never shows a kept copy.
        #expect(await h.replicator.dismissHeld(F.entryID))
        let storedV7 = try F.stored(v7, at: F.receiverMac)
        #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).map(\.canonicalBytes).contains(storedV7.canonicalBytes))
        await Self.agrees(h, "dismissing the stale widening")
        #expect(await h.replicator.entryIndex().map(\.version) == [6])

        // V2's layout for a daemon's widening that rotates: the list shows A's label, as the fill fills A.
        let v8 = try H.make(8, by: F.daemonAuthor, ms: 4_000) {
            $0.grant.mode = .standing
            $0.secret = .password(H.secretC)
            $0.label = "Daemon label"
        }
        try await h.deliver(v8, from: F.daemonAuthor)
        try await H.rewriteHeldItem(h, heldFor: nil, trustedMac: nil)
        await Self.agrees(h, "a V2-layout item that rotates")
        #expect(await h.replicator.effectiveMetadata(F.entryID)?.label == v6.label)
        #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
    }

    @Test("A withdrawal drops the index; a purge drops it wholesale")
    func withdrawalAndPurge() async throws {
        let h = H.harness(F.receiverDaemon)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        #expect(await h.replicator.effectiveMetadata(F.entryID) != nil)
        h.backing.resetCounters()
        _ = await h.replicator.effectiveMetadata(F.entryID)
        #expect(h.backing.reads == 0, "a cached index read went to the store")
        _ = await h.replicator.purgeExpired()
        h.backing.resetCounters()
        _ = await h.replicator.effectiveMetadata(F.entryID)
        #expect(h.backing.reads > 0, "the purge left the index cached")

        let withdrawn = try F.signed(
            F.entry(version: 2, author: F.macAuthor, msOffset: 2_000,
                    delivery: H.delivery.filter { $0.deviceID != F.receiverDaemon.deviceID }),
            by: F.macAuthor)
        try await h.deliver(withdrawn)
        #expect(await h.replicator.localView(F.entryID)?.active == nil)
        #expect(await h.replicator.effectiveMetadata(F.entryID) == nil)
        await Self.agrees(h, "a withdrawal")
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

    @Test("A cold index reads the store, a warm one reads nothing, and the stored items are left intact")
    func cachedUntilAWrite() async throws {
        let h = H.harness(F.receiverMac)
        try await h.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        try await h.deliver(try H.make(2, by: F.daemonAuthor, ms: 2_000) { $0.secret = .password(H.secretB) },
                            from: F.daemonAuthor)
        _ = await h.replicator.purgeExpired()
        h.backing.resetCounters()
        let first = await h.replicator.entryIndex()
        let coldReads = h.backing.reads
        #expect(first.count == 1)
        #expect(coldReads > 0)
        h.backing.resetCounters()
        let second = await h.replicator.entryIndex()
        #expect(second == first)
        #expect(h.backing.reads == 0, "a warm index went to the store")
        // The stored items are untouched by the index's wiping (it wipes only its own buffers).
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)
        // The stored A itself: a record re-made with `H.make` carries a fresh (randomized) signature.
        let a1 = try #require(await h.replicator.localView(F.entryID)?.active?.entry)
        #expect(a1.version == 1)
        let fillsA = H.fillsContent(of: a1, await h.effective())
        #expect(fillsA, "the effective entry is not A's content")
    }

    @Test("A held-only entry and an entry with unknown fields anywhere in the meet are left out, as the fill leaves them")
    func leftOutLikeTheFill() async throws {
        let h = H.harness(F.receiverDaemon)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        try await h.deliver(a1)
        #expect(await h.replicator.effectiveMetadata(F.entryID) == nil)
        #expect(await h.replicator.entryIndex().isEmpty)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(a1)))
        var future = F.entry(version: 2, author: F.macAuthor, msOffset: 2_000, delivery: H.delivery) {
            $0.secret = .password(H.secretA)
            $0.username = H.userA
            $0.totp = VaultTOTP(seedBase32: H.seedA)
        }
        future.unknownFields = ["futureRestriction": .bool(true)]
        try await h.deliver(try F.signed(future, by: F.macAuthor))
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.hasUnknownFields == true)
        #expect(await h.effective() == nil)
        #expect(await h.replicator.effectiveMetadata(F.entryID) == nil)
        #expect(await h.replicator.dismissHeld(F.entryID))
        await Self.agrees(h, "dismissing the record with unknown fields")
        #expect(await h.replicator.effectiveMetadata(F.entryID) != nil)
    }
}
