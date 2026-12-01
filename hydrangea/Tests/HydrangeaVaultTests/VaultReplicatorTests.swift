import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// The replicator over in-memory fakes of its directory and transport (credential vault plan §6.1.5, W4 "Tests"): what
// is costly end to end. Every arrival goes the production way: an entry signed by a fixed-seed device
// (`VaultArrivalFixture.signed`), sealed with `VaultReplicationRecord.seal` to the receiver's key, and handed to
// `VaultReplicator.receive`, which opens it, checks it and classifies it. No test builds a `VaultArrival`.

@Suite("Vault replicator")
struct VaultReplicatorTests {
    typealias F = VaultArrivalFixture

    // MARK: Recently-deleted copies (V2-D10)

    @Test("A Mac keeps a copy per secret-dropping rotation, at most eight, the original's among them; a daemon keeps none")
    func recentlyDeletedCopiesAcrossNineRotations() async throws {
        for keeps in [true, false] {
            let h = ReplicatorHarness(self: keeps ? F.receiverMac : F.receiverDaemon, keepsRecentlyDeleted: keeps)
            try await h.establish(version: 1, secret: "secret-1")
            for version in UInt64(2)...10 {
                try await h.deliver(h.rotation(version: version))
            }
            let view = try #require(await h.replicator.localView(F.entryID))
            #expect(view.active?.entry.version == 10)
            #expect(view.active?.entry.secret.value == "secret-10")
            let copies = try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now)
            if keeps {
                // Nine copies were offered (v1 to v9); the first eight stay, the ninth is refused.
                #expect(copies.count == VaultLocalStore.maxDeletedPerEntry)
                let secrets = try copies.map { try VaultEntryCodec.decode($0.canonicalBytes).secret.value }
                #expect(secrets.contains("secret-1"))
                #expect(!secrets.contains("secret-9"))
                #expect(h.logs.values.contains("vault: not kept entry \(h.id8) reason deletedFull"))
            } else {
                #expect(copies.isEmpty)
            }
            #expect(h.audits.values.filter { $0.kind == .rotated }.count == 9)
        }
    }

    @Test("A withdrawal leaves a recently-deleted copy on a Mac, none on a daemon, and a floor on both")
    func withdrawalKeepsCopyOnMacOnly() async throws {
        for keeps in [true, false] {
            let receiver = keeps ? F.receiverMac : F.receiverDaemon
            let h = ReplicatorHarness(self: receiver, keepsRecentlyDeleted: keeps)
            try await h.establish(version: 1, secret: "secret-1")
            // v2 drops the receiver from `delivery`: row O3.
            let withdrawn = try F.signed(
                F.entry(version: 2, author: F.macAuthor, msOffset: 2_000,
                        delivery: F.standardDelivery(author: F.macAuthor).filter { $0.deviceID != receiver.deviceID }) {
                    $0.secret = .password("secret-1")
                },
                by: F.macAuthor)
            try await h.deliver(withdrawn)
            let view = try #require(await h.replicator.localView(F.entryID))
            #expect(view.active == nil)
            #expect(view.floor?.reason == .withdrawn)
            #expect(view.floor?.order.version == 2)
            let copies = try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now)
            #expect(copies.count == (keeps ? 1 : 0))
            #expect(h.audits.values.last?.kind == .withdrawn)
            #expect(h.logs.values.contains(
                "vault: withdrawn entry \(h.id8) v2 from \(F.macAuthor.deviceID.prefix(8)) author "
                    + "\(F.macAuthor.deviceID.prefix(8)) memberMac withdrawal"))
            // A stale resend of v1 is below the floor: ignored, nothing written.
            let before = h.audits.values.count
            try await h.deliver(h.version1)
            #expect(await h.replicator.localView(F.entryID)?.active == nil)
            #expect(h.audits.values.count == before)
        }
    }

    // MARK: Purge and its timer

    @Test("Purge removes recently-deleted and conflict copies after 30 days, not before")
    func purgeAtThirtyDays() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(version: 1, secret: "secret-1")
        try await h.deliver(h.rotation(version: 2))
        #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).count == 1)
        h.clock.advance(VaultLocalStore.retentionMilliseconds - 1_000)
        _ = await h.replicator.purgeExpired()
        #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).count == 1)
        h.clock.advance(2_000)
        _ = await h.replicator.purgeExpired()
        #expect(try h.store.deleted(F.entryID, nowMilliseconds: 0).isEmpty)
    }

    @Test("The purge timer runs at start and every interval until stop")
    func purgeTimer() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(version: 1, secret: "secret-1")
        try await h.deliver(h.rotation(version: 2))
        await h.replicator.start(purgeEvery: .milliseconds(20))
        #expect(await h.replicator.isPurgeTimerRunning)
        h.clock.advance(VaultLocalStore.retentionMilliseconds + 1_000)
        var purged = false
        for _ in 0..<200 {
            if (try? h.store.deleted(F.entryID, nowMilliseconds: 0))?.isEmpty == true {
                purged = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(purged)
        await h.replicator.stop()
        #expect(await !h.replicator.isPurgeTimerRunning)
    }

    // MARK: Refusal rate limit

    @Test("Identical refusals are logged every time and audited once per 10 minutes")
    func identicalRefusalsAuditedOnce() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        // Sealed to another device's key: row S8 at this receiver.
        let wrongKey = try VaultReplicationRecord.seal(h.version1, to: F.outsider.sealingKey)
        for _ in 0..<3 {
            await h.replicator.receive([wrongKey], from: F.macAuthor.deviceID, over: .client, tombstones: [])
        }
        let line = "vault: refused entry \(h.id8) from \(F.macAuthor.deviceID.prefix(8)) reason sealOpenFailed"
        #expect(h.logs.values.filter { $0 == line }.count == 3)
        #expect(h.audits.values.filter { $0.kind == .refused }.count == 1)
        h.clock.advance(VaultReplicator.refusalRepeatWindowMS)
        await h.replicator.receive([wrongKey], from: F.macAuthor.deviceID, over: .client, tombstones: [])
        #expect(h.audits.values.filter { $0.kind == .refused && $0.reason == "sealOpenFailed" }.count == 2)
    }

    @Test("At most ten refusal events per sender per 10 minutes, then one rateLimited event with the suppressed count")
    func perSenderRefusalCap() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        for n in 0..<15 {
            let entry = try F.signed(
                F.entry(id: VaultTestData.uuid(500 + n), version: 1, author: F.macAuthor,
                        delivery: F.standardDelivery(author: F.macAuthor)),
                by: F.macAuthor)
            let record = try VaultReplicationRecord.seal(entry, to: F.outsider.sealingKey)
            await h.replicator.receive([record], from: F.macAuthor.deviceID, over: .client, tombstones: [])
        }
        #expect(h.audits.values.filter { $0.reason == "sealOpenFailed" }.count == 10)
        #expect(h.logs.values.filter { $0.hasSuffix("reason sealOpenFailed") }.count == 15)
        h.clock.advance(VaultReplicator.refusalRepeatWindowMS)
        _ = await h.replicator.purgeExpired()
        let summary = try #require(h.audits.values.first { $0.reason == "rateLimited" })
        #expect(summary.kind == .refused)
        #expect(summary.peerDeviceID == F.macAuthor.deviceID)
        #expect(summary.fields == ["suppressed=5"])
    }

    @Test("Sender refusals (rows S3 to S6) are audited at most once per sender and reason per hour")
    func quietRefusalsHourly() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        h.mesh.unpin(F.outsider.deviceID)
        let record = try F.seal(h.version1, to: F.receiverMac)
        for _ in 0..<5 {
            await h.replicator.receive([record], from: F.outsider.deviceID, over: .client, tombstones: [])
        }
        #expect(h.audits.values.filter { $0.reason == "senderUnknown" }.count == 1)
        h.clock.advance(VaultReplicator.quietRefusalWindowMS)
        await h.replicator.receive([record], from: F.outsider.deviceID, over: .client, tombstones: [])
        #expect(h.audits.values.filter { $0.reason == "senderUnknown" }.count == 2)
    }

    @Test("A malformed vault kind and an identity-free arrival are refused, never opened")
    func malformedAndUnauthenticatedRefused() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        let good = try F.seal(h.version1, to: F.receiverMac)
        let malformed = SealedCredentialRecord(
            kind: CredentialKind(rawValue: "vault-entry/" + F.entryID.uuidString.uppercased()),
            updatedAt: good.updatedAt, box: good.box, lineage: good.lineage)
        await h.replicator.receive([malformed], from: F.macAuthor.deviceID, over: .client, tombstones: [])
        await h.replicator.receive([good], from: nil, over: nil, tombstones: [])
        #expect(h.opened.value == 0)
        #expect(h.audits.values.map(\.reason) == ["malformedKind", "unauthenticated"])
        #expect(await h.replicator.localView(F.entryID)?.held == nil)
    }

    // MARK: Relay rule

    @Test("Only A is relayed, to devices in A's delivery and, while H is held, in H's; never a held record")
    func relayOnlyActiveWithinBothDeliveries() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        await h.learnKeys([F.relay, F.receiverDaemon, F.daemonAuthor, F.receiverGuest])
        // A held new entry is relayed to nobody.
        let v1 = try h.version1
        try await h.deliver(v1)
        #expect(h.mesh.pushedRecords.isEmpty)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v1)))
        // v3 adds daemonAuthor to delivery and drops receiverDaemon: a widening, held, and never relayed.
        let widening = try F.signed(
            F.entry(version: 3, author: F.macAuthor, msOffset: 3_000,
                    delivery: F.delivery(F.macAuthor, F.receiverMac, F.receiverGuest, F.relay, F.daemonAuthor)),
            by: F.macAuthor)
        try await h.deliver(widening)
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 3)
        #expect(h.mesh.pushedRecords.isEmpty)
        // A narrowing v2 (the guest receiver removed) is newer than A and older than H: it applies, H stays (row H2),
        // and the new A is relayed only to devices in both deliveries: the relay. Not to the sender, not to
        // receiverDaemon (in A's delivery, not in H's), not to daemonAuthor (only H would add it).
        let narrowing = try F.signed(
            F.entry(version: 2, author: F.macAuthor, msOffset: 2_000,
                    delivery: F.delivery(F.macAuthor, F.receiverMac, F.receiverDaemon, F.relay)),
            by: F.macAuthor)
        try await h.deliver(narrowing)
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.active?.entry.version == 2)
        #expect(view.held?.entry.version == 3)
        #expect(h.mesh.pushedRecords.map(\.device) == [F.relay.deviceID])
        // The pushed record is A (v2), sealed to the relay's key.
        let push = try #require(h.mesh.pushedRecords.first)
        #expect(push.record.kind == .vaultEntry(F.entryID))
        #expect(try VaultEntryCodec.decode(F.open(push.record, at: F.relay)).version == 2)
    }

    @Test("A record whose author is no longer pinned stays in force but is relayed to nobody (V2-D7)")
    func unpairedAuthorNotRelayed() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        await h.learnKeys([F.receiverDaemon])
        try await h.establish(version: 1, secret: "secret-1")
        h.mesh.unpin(F.macAuthor.deviceID)
        // Still in force.
        #expect(await h.replicator.effectiveEntry(F.entryID)?.version == 1)
        // Not offered to a device that asks for it.
        let answer = await h.replicator.peerNeed(
            [.vaultEntry(F.entryID)], sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID)
        #expect(answer.isEmpty)
        // The next version from that author is refused authorUnknown... from a sender that is still pinned (a relay).
        let next = try F.signed(
            F.entry(version: 2, author: F.macAuthor, msOffset: 2_000,
                    delivery: F.standardDelivery(author: F.macAuthor)) { $0.secret = .password("secret-1") },
            by: F.macAuthor)
        try await h.deliver(next, from: F.relay)
        #expect(h.audits.values.last?.reason == "authorUnknown")
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 1)
    }

    // MARK: Manifests

    @Test("A client's manifest: push when its descriptor is absent or differs, ask when it differs, always send the key")
    func manifestDescriptorsComparedForDifference() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(version: 1, secret: "secret-1")
        let ours = await h.replicator.descriptors()
        #expect(ours.map(\.kind) == [.vaultEntry(F.entryID)])
        // Same descriptor: nothing pushed, an empty need carrying the key.
        await h.replicator.peerManifest(
            descriptors: ours, sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID,
            tombstones: [])
        #expect(h.mesh.pushedRecords.isEmpty)
        #expect(h.mesh.needs.last?.need.kinds == [])
        #expect(h.mesh.needs.last?.need.sealingPublicKey == F.receiverMac.sealingKey)
        // A descriptor older by clock but different: pushed and asked (not compared for age).
        let other = VaultTestData.uuid(777)
        let differing = CredentialRecordDescriptor(
            kind: .vaultEntry(F.entryID), updatedAt: Date(timeIntervalSince1970: 1), provenanceDeviceID: "x")
        let theirsOnly = CredentialRecordDescriptor(
            kind: .vaultEntry(other), updatedAt: Date(timeIntervalSince1970: 2), provenanceDeviceID: "y")
        await h.replicator.peerManifest(
            descriptors: [differing, theirsOnly], sealingKey: F.receiverDaemon.sealingKey,
            from: F.receiverDaemon.deviceID, tombstones: [])
        #expect(h.mesh.pushedRecords.map(\.device) == [F.receiverDaemon.deviceID])
        #expect(Set(h.mesh.needs.last?.need.kinds ?? []) == [.vaultEntry(F.entryID), .vaultEntry(other)])
        // A tombstoned kind is not asked for.
        await h.replicator.peerManifest(
            descriptors: [theirsOnly], sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID,
            tombstones: [CredentialTombstone(
                kind: .vaultEntry(other), deletedAt: Date(timeIntervalSince1970: 10), originDeviceID: "z")])
        #expect(h.mesh.needs.last?.need.kinds == [])
    }

    // MARK: Effective entry

    @Test("An A carrying unknown top-level fields is held, kept and confirmed, but not fillable here")
    func unknownFieldsNotFillable() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        var entry = F.entry(version: 1, author: F.macAuthor, delivery: F.standardDelivery(author: F.macAuthor))
        entry.unknownFields = ["futureRestriction": .bool(true)]
        let signed = try F.signed(entry, by: F.macAuthor)
        try await h.deliver(signed)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(signed)))
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.hasUnknownFields == true)
        #expect(await h.replicator.effectiveEntry(F.entryID) == nil)
    }

    // MARK: Tombstones

    @Test("Vault tombstones: honoured from a member author with the bit; refused malformed, far-future, phone, without the bit")
    func tombstoneSenderRules() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        let now = Date(timeIntervalSince1970: Double(h.clock.now) / 1000)
        let good = CredentialTombstone(kind: .vaultEntry(F.entryID), deletedAt: now, originDeviceID: "mac")
        let malformed = CredentialTombstone(
            kind: CredentialKind(rawValue: "vault-entry/nope"), deletedAt: now, originDeviceID: "mac")
        let future = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: now.addingTimeInterval(3 * 86_400), originDeviceID: "mac")
        #expect(await h.replicator.receiveTombstones([good, malformed, future], from: F.macAuthor.deviceID,
                                                     over: .client) == [good])
        #expect(await h.replicator.receiveTombstones([good], from: F.phone.deviceID, over: .client).isEmpty)
        h.mesh.setAdvertises(F.relay.deviceID, false)
        #expect(await h.replicator.receiveTombstones([good], from: F.relay.deviceID, over: .client).isEmpty)
        #expect(await h.replicator.receiveTombstones([good], from: nil, over: nil).isEmpty)
        let reasons = h.audits.values.filter { $0.kind == .deletionRefused }.compactMap(\.reason)
        #expect(Set(reasons) == ["malformedKind", "clockOutOfBounds", "senderMayNotAuthor", "senderNoCapability",
                                 "unauthenticated"])
        #expect(h.logs.values.contains(
            "vault: deletion refused entry \(h.id8) from \(F.phone.deviceID.prefix(8)) reason senderMayNotAuthor"))
    }

    @Test("Applying a deletion removes A and H, keeps copies on a Mac only, and audits deleted")
    func applyDeletionKeepsCopiesOnMac() async throws {
        for keeps in [true, false] {
            let h = ReplicatorHarness(self: keeps ? F.receiverMac : F.receiverDaemon, keepsRecentlyDeleted: keeps)
            try await h.establish(version: 1, secret: "secret-1")
            let stone = CredentialTombstone(
                kind: .vaultEntry(F.entryID), deletedAt: Date(timeIntervalSince1970: Double(h.clock.now) / 1000),
                originDeviceID: F.macAuthor.deviceID)
            await h.replicator.applyDeletions([stone], from: F.macAuthor.deviceID)
            let view = try #require(await h.replicator.localView(F.entryID))
            #expect(view.active == nil && view.held == nil)
            #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).count == (keeps ? 1 : 0))
            #expect(h.audits.values.last?.kind == .deleted)
            #expect(h.logs.values.contains(
                "vault: deleted entry \(h.id8) by tombstone from \(F.macAuthor.deviceID.prefix(8))"))
        }
    }
}

// MARK: - Review fixes of 2026-11-13

/// The adversarial review's findings (credential vault plan §6.1, "Review fixes recorded (2026-11-13)"), each through the
/// production path: a sealed record handed to `VaultReplicator.receive`, which opens, checks, classifies and writes it.
@Suite("Vault replicator: review fixes of 2026-11-13")
struct VaultReplicatorReviewFixTests {
    typealias F = VaultArrivalFixture

    static func make(
        _ version: UInt64, by author: VaultTestDevice, ms: Int64, counter: Int = 0, id: UUID = VaultArrivalFixture.entryID,
        delivery: [VaultDelivery]? = nil, _ edit: (inout VaultEntry) -> Void = { _ in }
    ) throws -> VaultEntry {
        try F.signed(
            F.entry(id: id, version: version, author: author, msOffset: ms, counter: counter,
                    delivery: delivery ?? F.standardDelivery(author: author), edit),
            by: author)
    }

    static func copies(_ h: ReplicatorHarness, id: UUID = VaultArrivalFixture.entryID) throws -> [VaultEntry] {
        try h.store.deleted(id, nowMilliseconds: h.clock.now).map { try VaultEntryCodec.decode($0.canonicalBytes) }
    }

    // MARK: Item 1: every applied rotation keeps the displaced record on a Mac

    // (V3) Decision t holds a daemon's rotations until a Mac confirms them (table P3), so these item 1 cases are
    // authored by a member Mac, whose rotations still apply at once; the daemon's held rotation and its copy on confirm
    // are `VaultRotationHoldTests`' and `VaultArrivalRoundTripTests.heldRotationCopiesOnlyOnConfirm`'s.
    @Test("Item 1: an author shifting history across two rotations cannot destroy the original secret on a Mac")
    func historyShiftKeepsEveryDisplacedSecret() async throws {
        for keeps in [true, false] {
            let h = ReplicatorHarness(self: keeps ? F.receiverMac : F.receiverDaemon, keepsRecentlyDeleted: keeps)
            let v1 = try Self.make(1, by: F.macAuthor, ms: 1_000) { $0.secret = .password("S") }
            try await h.establish(v1, from: F.macAuthor)
            // v2 carries X1 and lists S in history; v3 carries X2 and lists only X1. Both rotations apply at once.
            let v2 = try Self.make(2, by: F.macAuthor, ms: 2_000) {
                $0.secret = .password("X1")
                $0.history = [VaultHistoryItem(secret: .password("S"), lineage: v1.lineage, replacedAt: VaultTestData.date(790_000_000))]
            }
            let v3 = try Self.make(3, by: F.macAuthor, ms: 3_000) {
                $0.secret = .password("X2")
                $0.history = [VaultHistoryItem(secret: .password("X1"), lineage: v1.lineage, replacedAt: VaultTestData.date(790_000_000))]
            }
            try await h.deliver(v2, from: F.macAuthor)
            try await h.deliver(v3, from: F.macAuthor)
            #expect(await h.replicator.localView(F.entryID)?.active?.entry.secret.value == "X2")
            let kept = try Self.copies(h).map(\.secret.value).sorted()
            #expect(kept == (keeps ? ["S", "X1"] : []))
        }
    }

    @Test("Item 1: a rotation of the TOTP seed alone, or of the username alone, keeps the displaced record on a Mac")
    func totpAndUsernameRotationsKeepCopies() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        let v1 = try Self.make(1, by: F.macAuthor, ms: 1_000) { $0.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP") }
        try await h.establish(v1, from: F.macAuthor)
        let seedOnly = try Self.make(2, by: F.macAuthor, ms: 2_000) { $0.totp = VaultTOTP(seedBase32: "GEZDGNBVGY3TQOJQ") }
        try await h.deliver(seedOnly, from: F.macAuthor)
        #expect(h.audits.values.last?.kind == .rotated)
        #expect(try Self.copies(h).map { $0.totp?.seedBase32 } == ["JBSWY3DPEHPK3PXP"])
        let usernameOnly = try Self.make(3, by: F.macAuthor, ms: 3_000) {
            $0.totp = VaultTOTP(seedBase32: "GEZDGNBVGY3TQOJQ")
            $0.username = "attacker@example.com"
        }
        try await h.deliver(usernameOnly, from: F.macAuthor)
        #expect(h.audits.values.last?.kind == .rotated)
        let kept = try Self.copies(h)
        #expect(kept.count == 2)
        #expect(kept.contains { $0.username == "arrival-user@example.com" && $0.totp?.seedBase32 == "GEZDGNBVGY3TQOJQ" })
    }

    @Test("Item 1: nine rotations that each list the previous secret in history; the first displaced record survives")
    func nineHistoryListingRotationsKeepTheFirst() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(version: 1, secret: "secret-1")
        for version in UInt64(2)...10 {
            let previous = "secret-\(version - 1)"
            try await h.deliver(try Self.make(version, by: F.macAuthor, ms: Int64(version) * 1_000) {
                $0.secret = .password("secret-\(version)")
                $0.history = [VaultHistoryItem(secret: .password(previous), lineage: VaultTestData.lineage,
                                               replacedAt: VaultTestData.date(790_000_000))]
            })
        }
        let kept = try Self.copies(h).map(\.secret.value)
        #expect(kept.count == VaultLocalStore.maxDeletedPerEntry)
        #expect(kept.contains("secret-1"))
        #expect(!kept.contains("secret-9"))
    }

    // MARK: Item 2: a narrowing in force is never lost

    @Test("Item 2: the racing author's next version cannot undo a sibling's narrowing; it is held")
    func racingAuthorsNextVersionIsHeld() async throws {
        let delivery = F.delivery(F.macAuthor, F.daemonAuthor, F.receiverMac, F.receiverDaemon)
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(try Self.make(4, by: F.macAuthor, ms: 0, delivery: delivery) { $0.grant.mode = .standing })
        // The daemon's v5 arrives first and applies (neutral); the Mac's v5 "Disable now" is the sibling.
        try await h.deliver(try Self.make(5, by: F.daemonAuthor, ms: 5_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.label = "Daemon edit"
        }, from: F.daemonAuthor)
        try await h.deliver(try Self.make(5, by: F.macAuthor, ms: 1_000, delivery: delivery) { $0.grant.mode = .disabled })
        #expect(await h.effective()?.grant.mode == .disabled)
        // The daemon's v6 with standing access is neutral against its own v5 but widens the policy in force: held.
        let v6 = try Self.make(6, by: F.daemonAuthor, ms: 6_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.label = "Daemon edit"
        }
        try await h.deliver(v6, from: F.daemonAuthor)
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.active?.entry.version == 5)
        #expect(view.held?.entry.version == 6)
        #expect(await h.effective()?.grant.mode == .disabled)
        #expect(h.logs.values.contains { $0.hasPrefix("vault: held entry \(h.id8) v6") && $0.contains("fields grantMode") })
    }

    @Test("Item 2: after a meet, a third version and a second sibling never widen the policy in force, in every order")
    func narrowingNeverLostInAnyArrivalOrder() async throws {
        let delivery = F.delivery(F.macAuthor, F.daemonAuthor, F.relay, F.receiverMac, F.receiverDaemon)
        let v4 = try Self.make(4, by: F.macAuthor, ms: 0, delivery: delivery) { $0.grant.mode = .standing }
        let macV5 = try Self.make(5, by: F.macAuthor, ms: 1_000, delivery: delivery) { $0.grant.mode = .disabled }
        let daemonV5 = try Self.make(5, by: F.daemonAuthor, ms: 5_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.label = "Daemon edit"
        }
        // A second sibling, by a third author, narrowing another field.
        let relayV5 = try Self.make(5, by: F.relay, ms: 3_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.grant.devices = ["receiver-mac"]
        }
        let daemonV6 = try Self.make(6, by: F.daemonAuthor, ms: 6_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.label = "Daemon edit"
        }
        let arrivals: [(name: String, entry: VaultEntry, from: VaultTestDevice)] = [
            ("macV5", macV5, F.macAuthor), ("daemonV5", daemonV5, F.daemonAuthor), ("relayV5", relayV5, F.relay),
            ("daemonV6", daemonV6, F.daemonAuthor),
        ]
        var orders: [[Int]] = []
        func permute(_ prefix: [Int], _ rest: [Int]) {
            if rest.isEmpty { orders.append(prefix); return }
            for (i, next) in rest.enumerated() {
                var remaining = rest
                remaining.remove(at: i)
                permute(prefix + [next], remaining)
            }
        }
        permute([], Array(arrivals.indices))
        #expect(orders.count == 24)

        for order in orders {
            let names = order.map { arrivals[$0].name }.joined(separator: ", ")
            let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
            try await h.establish(v4)
            var inForce = try #require(await h.effective())
            var disabledInForce = false
            for index in order {
                try await h.deliver(arrivals[index].entry, from: arrivals[index].from)
                let now = try #require(await h.effective(), "not fillable after \(arrivals[index].name) in \(names)")
                // No arrival from another device ever widens the policy in force (only a confirm here could).
                let widened = VaultPolicyDiff.compare(from: inForce, to: now).widened
                #expect(widened.isEmpty, "\(arrivals[index].name) widened \(widened.map(\.rawValue)) in \(names)")
                if now.grant.mode == .disabled { disabledInForce = true }
                if disabledInForce { #expect(now.grant.mode == .disabled, "disable lost in \(names)") }
                inForce = now
            }
            // Wherever the Mac's v5 arrived before the daemon's v6, its disable entered the meet and stayed.
            let macIndex = order.firstIndex(of: 0) ?? 0
            let v6Index = order.firstIndex(of: 3) ?? 0
            if macIndex < v6Index { #expect(inForce.grant.mode == .disabled, "order \(names)") }
        }
    }

    @Test("Item 2: an older sibling replacing a live sibling folds its narrowing into the kept narrowing")
    func evictedSiblingFoldsIntoNarrowing() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        // One delivery for all three authors: `standardDelivery(author: F.relay)` would list the relay twice, and a
        // record with a duplicate delivery device is refused as invalid before it reaches table O.
        let delivery = F.delivery(F.macAuthor, F.daemonAuthor, F.receiverMac, F.receiverDaemon, F.relay)
        try await h.establish(
            try Self.make(5, by: F.daemonAuthor, ms: 5_000, delivery: delivery) { $0.grant.mode = .standing },
            from: F.daemonAuthor)
        // Sibling 1 (disable) is kept; sibling 2 (fewer executors, still standing) replaces it in the conflict item.
        try await h.deliver(try Self.make(5, by: F.macAuthor, ms: 2_000, delivery: delivery) { $0.grant.mode = .disabled })
        try await h.deliver(try Self.make(5, by: F.relay, ms: 1_000, delivery: delivery) {
            $0.grant.mode = .standing
            $0.grant.executors = []
        }, from: F.relay)
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.sibling?.entry.clock.deviceID == F.relay.deviceID)
        let kept = try #require(view.narrowing)
        #expect(kept.grant.mode == .disabled)
        #expect(kept.secret.value.isEmpty && kept.username == nil && kept.label.isEmpty)
        let effective = try #require(await h.effective())
        #expect(effective.grant.mode == .disabled)
        #expect(effective.grant.executors.isEmpty)
        // A version at least as narrow in every field supersedes it: the kept narrowing goes.
        try await h.deliver(try Self.make(6, by: F.macAuthor, ms: 6_000, delivery: delivery) {
            $0.grant.mode = .disabled
            $0.grant.executors = []
        })
        #expect(await h.replicator.localView(F.entryID)?.narrowing == nil)
        #expect(await h.effective()?.grant.mode == .disabled)
    }

    @Test("Item 2: a dismissed held version keeps the narrowing it had in force; a confirm here clears it")
    func dismissKeepsNarrowingConfirmClears() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await h.establish(version: 1, secret: "secret-1")
        // v2 narrows perHour and widens grantMode: held, and the narrowing is in force at once.
        let v2 = try Self.make(2, by: F.macAuthor, ms: 2_000) {
            $0.secret = .password("secret-1")
            $0.limits.perHour = 1
            $0.grant.mode = .standing
        }
        try await h.deliver(v2)
        #expect(await h.effective()?.limits.perHour == 1)
        #expect(await h.replicator.dismissHeld(F.entryID))
        #expect(await h.effective()?.limits.perHour == 1)
        #expect(await h.effective()?.grant.mode == .perUse)
        // A later version that is not as narrow is held rather than applied; confirming it here is the user's choice.
        let v3 = try Self.make(3, by: F.macAuthor, ms: 3_000) {
            $0.secret = .password("secret-1")
            $0.label = "Renamed"
        }
        try await h.deliver(v3)
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 3)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(v3)))
        #expect(await h.replicator.localView(F.entryID)?.narrowing == nil)
        #expect(await h.effective()?.limits.perHour != 1)
    }

    // MARK: Item 4: full orders in descriptors

    @Test("Item 4: two versions in one millisecond reach a device that reconnects holding the older")
    func sameMillisecondVersionsReachReconnectingDevice() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        let v1 = try Self.make(1, by: F.macAuthor, ms: 1_000, counter: 0) { $0.secret = .password("secret-1") }
        try await h.establish(v1)
        let v2 = try Self.make(2, by: F.macAuthor, ms: 1_000, counter: 1) {
            $0.secret = .password("secret-1")
            $0.grant.mode = .disabled
        }
        try await h.deliver(v2)
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 2)
        // The reconnecting device lists v1: same millisecond, same author.
        let theirs = VaultReplicator.descriptor(of: try F.stored(v1, at: F.receiverDaemon))
        let ours = try #require(await h.replicator.descriptors().first)
        #expect(VaultReplicationRecord.milliseconds(theirs.updatedAt) == VaultReplicationRecord.milliseconds(ours.updatedAt))
        #expect(ours.provenanceDeviceID == "\(F.macAuthor.deviceID)#2.1")
        #expect(VaultReplicator.differs(theirs, ours))
        let before = h.mesh.pushedRecords.count
        await h.replicator.peerManifest(
            descriptors: [theirs], sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID, tombstones: [])
        let pushed = Array(h.mesh.pushedRecords.dropFirst(before))
        #expect(pushed.map(\.device) == [F.receiverDaemon.deviceID])
        let record = try #require(pushed.first).record
        #expect(try VaultEntryCodec.decode(F.open(record, at: F.receiverDaemon)).version == 2)
        // And asked for, so a newer record the device holds would come back.
        #expect(h.mesh.needs.last?.need.kinds == [.vaultEntry(F.entryID)])
    }

    @Test("Item 4: the descriptor order is parsed defensively", arguments: [
        "", "#1.0", "a#0.0", "a#1", "a#1.0.0", "a#1.-1", "a#+1.0", "a#1.+0", "a#\u{FF11}.0", "a#1.1000001",
        "a#9007199254740993.0", "a#1.", "a#.0", "a 1.0", "a#99999999999999999999999.0",
    ])
    func descriptorParseRefuses(_ provenance: String) {
        #expect(VaultOrder.parseDescriptor(provenance: provenance, milliseconds: 1_000) == nil)
    }

    @Test("Item 4: a well-formed descriptor order round-trips; the last # splits the author")
    func descriptorParseAccepts() {
        let order = VaultOrder(version: 7, clock: VaultEntryClock(ms: 1_234, counter: 9, deviceID: "dev#ice"))
        #expect(VaultOrder.parseDescriptor(provenance: order.descriptorProvenance, milliseconds: 1_234) == order)
        #expect(VaultOrder.parseDescriptor(provenance: order.descriptorProvenance, milliseconds: nil) == nil)
        #expect(VaultOrder.parseDescriptor(provenance: order.descriptorProvenance, milliseconds: -1) == nil)
        let long = String(repeating: "x", count: VaultOrder.maxDescriptorProvenanceBytes) + "#1.0"
        #expect(VaultOrder.parseDescriptor(provenance: long, milliseconds: 1) == nil)
    }

    // MARK: Item 5: flood caps

    @Test("Item 5: at most 32 new entries held per author; beyond, refused tooManyHeld; held events share the window")
    func heldNewEntryCapAndOutcomeWindow() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        let ids = (0..<40).map { VaultTestData.uuid(600 + $0) }
        for id in ids {
            try await h.deliver(try Self.make(1, by: F.daemonAuthor, ms: 1_000, id: id), from: F.daemonAuthor)
        }
        var held = 0
        for id in ids {
            if await h.replicator.localView(id)?.held != nil { held += 1 }
        }
        #expect(held == VaultReplicator.maxPendingNewEntriesPerAuthor)
        #expect(h.audits.values.filter { $0.kind == .held }.count == VaultReplicator.outcomeEventsPerSenderWindow)
        #expect(h.audits.values.filter { $0.reason == "tooManyHeld" }.count == 8)
        #expect(h.logs.values.filter { $0.hasSuffix("reason tooManyHeld") }.count == 8)
        // Another author's entries are not counted against this one.
        try await h.deliver(try Self.make(1, by: F.macAuthor, ms: 1_000, id: VaultTestData.uuid(700)))
        #expect(await h.replicator.localView(VaultTestData.uuid(700))?.held != nil)

        // The daemon's window is full: its rotations are held (decision t, table P3; each newer hold replaces the last,
        // row H4), and their `held` events are counted, not written.
        let first = try #require(ids.first)
        let v1 = try Self.make(1, by: F.daemonAuthor, ms: 1_000, id: first)
        #expect(await h.replicator.confirmHeld(first, expecting: VaultOrder(v1)))
        for version in UInt64(2)...4 {
            try await h.deliver(try Self.make(version, by: F.daemonAuthor, ms: Int64(version) * 1_000, id: first) {
                $0.secret = .password("rotated-\(version)")
            }, from: F.daemonAuthor)
        }
        #expect(await h.replicator.localView(first)?.active?.entry.version == 1)
        #expect(await h.replicator.localView(first)?.held?.entry.version == 4)
        #expect(h.audits.values.filter { $0.kind == .rotated }.isEmpty)
        h.clock.advance(VaultReplicator.refusalRepeatWindowMS)
        _ = await h.replicator.purgeExpired()
        let summary = try #require(h.audits.values.first { $0.reason == "rateLimited" && $0.peerDeviceID == F.daemonAuthor.deviceID })
        #expect(summary.kind == .refused)
        #expect(summary.fields == ["suppressed=3", "held=3"])
    }

    @Test("Item 5: a Mac's 33 applied rotations share the sender's window; the summary counts the rotated event over it")
    func rotatedEventsShareTheWindow() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await h.establish(version: 1, secret: "secret-1")
        // Close the window the establishing `held` event opened, so the rotations start a fresh one.
        h.clock.advance(VaultReplicator.refusalRepeatWindowMS)
        _ = await h.replicator.purgeExpired()
        let before = h.audits.values.count
        // A trusted Mac's rotations apply at once (table P3), each audited `rotated`, up to the window's cap.
        for version in UInt64(2)...34 {
            try await h.deliver(h.rotation(version: version))
        }
        #expect(await h.replicator.localView(F.entryID)?.active?.entry.version == 34)
        let written = h.audits.values.dropFirst(before)
        #expect(written.filter { $0.kind == .rotated }.count == VaultReplicator.outcomeEventsPerSenderWindow)
        #expect(h.logs.values.filter { $0.contains(" memberMac rotation") && $0.hasPrefix("vault: applied") }.count == 33)
        h.clock.advance(VaultReplicator.refusalRepeatWindowMS)
        _ = await h.replicator.purgeExpired()
        let summary = try #require(
            h.audits.values.first { $0.reason == "rateLimited" && $0.peerDeviceID == F.macAuthor.deviceID })
        #expect(summary.kind == .refused)
        #expect(summary.fields == ["suppressed=1", "rotated=1"])
    }

    @Test("Item 5: a bulk import by the user's Mac is held 32 at a time and the rest are taken once some are confirmed")
    func bulkImportUnderTheCap() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        let entries = try (0..<40).map { try Self.make(1, by: F.macAuthor, ms: 1_000, id: VaultTestData.uuid(800 + $0)) }
        for entry in entries { try await h.deliver(entry) }
        let refused = entries.suffix(8)
        for entry in refused { #expect(await h.replicator.localView(entry.id)?.held == nil) }
        for entry in entries.prefix(8) {
            #expect(await h.replicator.confirmHeld(entry.id, expecting: VaultOrder(entry)))
        }
        // The Mac offers them again at the next manifest exchange: now there is room.
        for entry in refused { try await h.deliver(entry) }
        for entry in refused { #expect(await h.replicator.localView(entry.id)?.held != nil) }
    }

    // MARK: Item 6: a confirmation names what it confirms

    @Test("Item 6: confirming after the held record was replaced is refused; the replacement needs its own confirm")
    func confirmAfterReplacementRefused() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await h.establish(version: 1, secret: "secret-1")
        let shown = try Self.make(2, by: F.daemonAuthor, ms: 2_000) {
            $0.secret = .password("secret-1")
            $0.grant.mode = .standing
        }
        try await h.deliver(shown, from: F.daemonAuthor)
        let replacement = try Self.make(3, by: F.daemonAuthor, ms: 3_000) {
            $0.secret = .password("secret-1")
            $0.grant.mode = .standing
            $0.grant.devices.append("attacker-device")
        }
        try await h.deliver(replacement, from: F.daemonAuthor)
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(shown)) == false)
        #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason heldChanged"))
        let view = try #require(await h.replicator.localView(F.entryID))
        #expect(view.active?.entry.version == 1)
        #expect(view.held?.entry.version == 3)
        #expect(!h.audits.values.contains { $0.kind == .confirmed && $0.entryVersion != 1 })
        #expect(await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(replacement)))
    }

    // MARK: Item 8: unknown fields anywhere in the meet fail closed

    @Test("Item 8: unknown top-level fields on a held record or on a sibling leave the entry unfillable here")
    func unknownFieldsOnHeldOrSiblingFailClosed() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await h.establish(version: 1, secret: "secret-1")
        var future = F.entry(version: 2, author: F.macAuthor, msOffset: 2_000, delivery: F.standardDelivery(author: F.macAuthor))
        future.secret = .password("secret-1")
        future.unknownFields = ["futureRestriction": .bool(true)]
        try await h.deliver(F.signed(future, by: F.macAuthor))
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.hasUnknownFields == true)
        #expect(await h.effective() == nil)
        // Dismissing it (it narrowed nothing this build can see) makes the entry fillable again.
        #expect(await h.replicator.dismissHeld(F.entryID))
        #expect(await h.effective() != nil)

        let s = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await s.establish(try Self.make(2, by: F.macAuthor, ms: 2_000))
        var sibling = F.entry(version: 2, author: F.daemonAuthor, msOffset: 1_500, delivery: F.standardDelivery(author: F.macAuthor))
        sibling.unknownFields = ["futureRestriction": .bool(true)]
        try await s.deliver(F.signed(sibling, by: F.daemonAuthor), from: F.daemonAuthor)
        #expect(await s.replicator.localView(F.entryID)?.sibling?.entry.hasUnknownFields == true)
        #expect(await s.effective() == nil)
    }

    // MARK: Item 11: failures are not reported as done

    @Test("Item 11: a deletion whose removal fails is not audited, stays pending and lands on the next purge")
    func failedDeletionRetried() async throws {
        let h = ReplicatorHarness(self: F.receiverMac, keepsRecentlyDeleted: true)
        try await h.establish(version: 1, secret: "secret-1")
        let stone = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: Date(timeIntervalSince1970: Double(h.clock.now) / 1000),
            originDeviceID: F.macAuthor.deviceID)
        h.backing.failRemoves = true
        await h.replicator.applyDeletions([stone], from: F.macAuthor.deviceID)
        #expect(!h.audits.values.contains { $0.kind == .deleted })
        #expect(h.logs.values.contains("vault: deletion pending entry \(h.id8) reason storeFailed"))
        #expect(await h.replicator.pendingDeletionIDs == [F.entryID])
        #expect(await h.replicator.localView(F.entryID)?.active != nil)
        h.backing.failRemoves = false
        _ = await h.replicator.purgeExpired()
        #expect(await h.replicator.pendingDeletionIDs.isEmpty)
        #expect(await h.replicator.localView(F.entryID)?.active == nil)
        #expect(h.audits.values.filter { $0.kind == .deleted }.count == 1)
        #expect(h.audits.values.last { $0.kind == .deleted }?.entryVersion == 1)
        #expect(await h.replicator.localView(F.entryID)?.floor?.reason == .deleted)
        #expect(try h.store.deleted(F.entryID, nowMilliseconds: h.clock.now).count == 1)
    }

    @Test("Item 11: at start, a recorded tombstone whose removal never landed is finished; a later edit is left alone")
    func reconcileDeletionsFromRecordedTombstones() async throws {
        let h = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        try await h.establish(version: 1, secret: "secret-1")
        let older = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: VaultReplicationRecord.date(milliseconds: F.baseMS + 500),
            originDeviceID: F.macAuthor.deviceID)
        await h.replicator.reconcileDeletions([older])
        #expect(await h.replicator.localView(F.entryID)?.active != nil)
        let covering = CredentialTombstone(
            kind: .vaultEntry(F.entryID), deletedAt: VaultReplicationRecord.date(milliseconds: F.baseMS + 5_000),
            originDeviceID: F.macAuthor.deviceID)
        await h.replicator.reconcileDeletions([covering])
        #expect(await h.replicator.localView(F.entryID)?.active == nil)
        #expect(h.audits.values.last?.kind == .deleted)
    }
}

// MARK: - Harness

/// One replicator over an in-memory store, a fake mesh where every fixture device is pinned and advertises the bit,
/// recorders for audit drafts and log lines, and a settable clock at `VaultArrivalFixture.nowMS`.
struct ReplicatorHarness {
    typealias F = VaultArrivalFixture

    let selfDevice: VaultTestDevice
    let backing = VaultCountingSecretStore()
    let store: VaultLocalStore
    let mesh = FakeVaultMesh()
    let audits = VaultRecorder<VaultAuditDraft>()
    let logs = VaultRecorder<String>()
    let opened = VaultCounter()
    let clock = VaultTestClock(F.nowMS)
    let replicator: VaultReplicator

    init(self device: VaultTestDevice, keepsRecentlyDeleted: Bool) {
        selfDevice = device
        store = VaultLocalStore(store: backing)
        for pinned in F.devices where pinned.deviceID != device.deviceID {
            mesh.pin(pinned.facts)
        }
        // Capture the Sendable device, not its key: swift-crypto's X25519 private key is not Sendable on Linux.
        let audits = self.audits
        let logs = self.logs
        let opened = self.opened
        let clock = self.clock
        replicator = VaultReplicator(
            selfFacts: device.facts,
            sealingPublicKey: device.sealingKey,
            store: store,
            directory: mesh,
            transport: mesh,
            open: { box, additionalData in
                opened.increment()
                return try? box.open(with: device.identity.staticKey, additionalData: additionalData)
            },
            keepsRecentlyDeleted: keepsRecentlyDeleted,
            audit: { audits.append($0) },
            log: { level, line in if level == .info { logs.append(line) } },
            nowMilliseconds: { clock.now },
            // (Review fixes 2026-11-14) This device's authoring on the harness clock, for `confirmHeldRotation`.
            authoring: VaultAuthoring(deviceID: device.deviceID, sign: device.identity.sign, nowMilliseconds: { clock.now }))
    }

    var id8: String { String(F.entryID.uuidString.lowercased().prefix(8)) }

    /// Version 1 of the fixture entry, authored and signed by the member Mac, delivered to every fixture receiver.
    var version1: VaultEntry {
        get throws {
            try F.signed(
                F.entry(version: 1, author: F.macAuthor, msOffset: 1_000,
                        delivery: F.standardDelivery(author: F.macAuthor)) { $0.secret = .password("secret-1") },
                by: F.macAuthor)
        }
    }

    /// A rotation to `secret-<version>` with an empty `history`, so it drops the previous secret.
    func rotation(version: UInt64) throws -> VaultEntry {
        try F.signed(
            F.entry(version: version, author: F.macAuthor, msOffset: Int64(version) * 1_000,
                    delivery: F.standardDelivery(author: F.macAuthor)) {
                $0.secret = .password("secret-\(version)")
            },
            by: F.macAuthor)
    }

    /// Seals `entry` to this receiver and hands it to the replicator as if `sender` pushed it.
    func deliver(_ entry: VaultEntry, from sender: VaultTestDevice = VaultArrivalFixture.macAuthor) async throws {
        let record = try F.seal(entry, to: selfDevice)
        await replicator.receive([record], from: sender.deviceID, over: .client, tombstones: [])
    }

    /// Version 1 arrives (a new entry: held, V2-D8) and is confirmed here, so it is A.
    func establish(version: UInt64, secret: String) async throws {
        try await establish(version1)
    }

    /// `entry` arrives from `sender` as a new entry (held) and is confirmed here at the order it arrived with, so it
    /// is A: the production path, sealed, received, classified, written by `act`.
    func establish(_ entry: VaultEntry, from sender: VaultTestDevice = VaultArrivalFixture.macAuthor) async throws {
        try await deliver(entry, from: sender)
        #expect(await replicator.localView(entry.id)?.held?.entry.version == entry.version)
        #expect(await replicator.confirmHeld(entry.id, expecting: VaultOrder(entry)))
        #expect(await replicator.localView(entry.id)?.active?.entry.version == entry.version)
    }

    /// The effective entry as the replicator computes it (nil when not fillable).
    func effective(_ id: UUID = VaultArrivalFixture.entryID) async -> VaultEntry? {
        await replicator.effectiveEntry(id)
    }

    /// Teaches the replicator each device's sealing key, as a need from it would.
    func learnKeys(_ devices: [VaultTestDevice]) async {
        for device in devices {
            _ = await replicator.peerNeed([], sealingKey: device.sealingKey, from: device.deviceID)
        }
    }
}

final class FakeVaultMesh: VaultReplicatorDirectory, VaultReplicatorTransport, @unchecked Sendable {
    struct Push: Sendable {
        let device: String
        let record: SealedCredentialRecord
    }
    struct Need: Sendable {
        let device: String
        let need: WireCredentialNeed
    }

    private let lock = NSLock()
    private var pins: [String: VaultDeviceFacts] = [:]
    private var notAdvertising: Set<String> = []
    private var pushes: [Push] = []
    private var sentNeeds: [Need] = []

    func pin(_ facts: VaultDeviceFacts) { lock.withLock { pins[facts.deviceID] = facts } }
    func unpin(_ deviceID: String) { lock.withLock { pins[deviceID] = nil } }
    func setAdvertises(_ deviceID: String, _ value: Bool) {
        lock.withLock {
            if value { notAdvertising.remove(deviceID) } else { notAdvertising.insert(deviceID) }
        }
    }
    var pushedRecords: [Push] { lock.withLock { pushes } }
    var needs: [Need] { lock.withLock { sentNeeds } }

    func facts(for deviceID: String) async -> VaultDeviceFacts? { lock.withLock { pins[deviceID] } }

    func advertisesVaultEntries(_ deviceID: String, over link: VaultLink?) async -> Bool {
        lock.withLock { pins[deviceID] != nil && !notAdvertising.contains(deviceID) }
    }

    @discardableResult
    func push(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        lock.withLock { pushes += envelope.records.map { Push(device: deviceID, record: $0) } }
        return true
    }

    @discardableResult
    func sendNeed(_ need: WireCredentialNeed, to deviceID: String) async -> Bool {
        lock.withLock { sentNeeds.append(Need(device: deviceID, need: need)) }
        return true
    }
}

final class VaultRecorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.withLock { stored.append(value) } }
    var values: [Value] { lock.withLock { stored } }
}

final class VaultCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

final class VaultTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64
    init(_ ms: Int64) { self.ms = ms }
    var now: Int64 { lock.withLock { ms } }
    func advance(_ delta: Int64) { lock.withLock { ms += delta } }
}
