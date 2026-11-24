import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// `VaultAuthoring` (credential vault plan §6.1.5, W4 step 3): V2's authoring seam, exercised by tests only (V2-D4).
// Every authored record is checked the way a receiver would see it: signature domain, clock succession, and, where it
// matters, sealed and received through a real replicator.

@Suite("Vault authoring")
struct VaultAuthoringTests {
    typealias F = VaultArrivalFixture

    static let mac = F.macAuthor
    static func authoring(_ device: VaultTestDevice = mac, now: VaultTestClock) -> VaultAuthoring {
        VaultAuthoring(deviceID: device.deviceID, sign: device.identity.sign, nowMilliseconds: { now.now })
    }

    static func draft() -> VaultEntry {
        F.entry(version: 99, author: F.outsider, delivery: F.standardDelivery(author: mac))
    }

    @Test("create: version 1, this device's clock at now, lineage now, signed under the entry domain")
    func create() throws {
        let clock = VaultTestClock(F.nowMS)
        let entry = try Self.authoring(now: clock).create(Self.draft())
        #expect(entry.version == 1)
        #expect(entry.clock == VaultEntryClock(ms: F.nowMS, counter: 0, deviceID: Self.mac.deviceID))
        #expect(VaultReplicationRecord.milliseconds(entry.lineage) == F.nowMS)
        #expect(entry.authoredBy?.deviceID == Self.mac.deviceID)
        #expect(VaultAuthorship.verifiedDomain(of: entry, signingPublicKey: Self.mac.identity.signingPublicKey) == .entry)
    }

    @Test("newVersion: version + 1, a hybrid-clock successor, history kept to two, lineage moved only by a secret change")
    func newVersionClockAndHistory() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(now: clock)
        let v1 = try authoring.create(Self.draft())
        // Same millisecond: the counter advances, so the new version never orders below v1 by clock.
        let v2 = try authoring.newVersion(of: v1) { $0.label = "relabelled" }
        #expect(v2.version == 2)
        #expect(v2.clock == VaultEntryClock(ms: F.nowMS, counter: 1, deviceID: Self.mac.deviceID))
        #expect(v2.lineage == v1.lineage)
        #expect(v2.history.isEmpty)
        // A held record ahead by clock (another author's, within skew) is succeeded too.
        let ahead = VaultEntryClock(ms: F.nowMS + 5_000, counter: 7, deviceID: "zz-other")
        let v3 = try authoring.newVersion(of: v2, heldClock: ahead) { $0.secret = .password("rotated-1") }
        #expect(v3.clock == VaultEntryClock(ms: F.nowMS + 5_000, counter: 8, deviceID: Self.mac.deviceID))
        #expect(VaultReplicationRecord.milliseconds(v3.lineage) == F.nowMS)
        #expect(v3.history.map(\.secret.value) == [v1.secret.value])
        clock.advance(10_000)
        let v4 = try authoring.newVersion(of: v3) { $0.secret = .password("rotated-2") }
        let v5 = try authoring.newVersion(of: v4) { $0.secret = .password("rotated-3") }
        #expect(v5.history.map(\.secret.value) == ["rotated-2", "rotated-1"])
        #expect(v5.history.count == VaultHistoryItem.maxCount)
        #expect(VaultOrder(v5) > VaultOrder(v4))
        // History older than 30 days is dropped.
        clock.advance(VaultLocalStore.retentionMilliseconds + 1)
        let v6 = try authoring.newVersion(of: v5) { $0.secret = .password("rotated-4") }
        #expect(v6.history.map(\.secret.value) == ["rotated-3"])
    }

    @Test("Mac confirm re-sign: max version + 1, own clock, delivery from A unless the delivery widening is confirmed")
    func confirmedTakesDeliveryFromActive() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(F.receiverMac, now: clock)
        let active = try F.signed(
            F.entry(version: 4, author: F.daemonAuthor, msOffset: 100, delivery: F.standardDelivery(author: Self.mac)),
            by: F.daemonAuthor)
        let held = try F.signed(
            F.entry(version: 6, author: F.daemonAuthor, msOffset: 200,
                    delivery: F.standardDelivery(author: Self.mac) + F.delivery(F.outsider)) {
                $0.grant.mode = .standing
            },
            by: F.daemonAuthor)
        let other = try authoring.confirmed(
            active: active, held: held, expecting: VaultOrder(held), confirmingDelivery: false)
        #expect(other.version == 7)
        #expect(other.clock.deviceID == F.receiverMac.deviceID)
        #expect(VaultOrder(other) > VaultOrder(held))
        #expect(other.grant.mode == .standing)
        #expect(other.delivery == active.delivery)
        #expect(other.authoredBy?.deviceID == F.receiverMac.deviceID)
        let withDelivery = try authoring.confirmed(
            active: active, held: held, expecting: VaultOrder(held), confirmingDelivery: true)
        #expect(withDelivery.delivery.map(\.deviceID).contains(F.outsider.deviceID))
    }

    @Test("Mac confirm re-sign (item 9): a device the held version removed is not put back, and autoAccept is the AND")
    func confirmedDoesNotReAddRemovedDevice() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(F.receiverMac, now: clock)
        let active = try F.signed(
            F.entry(version: 4, author: F.daemonAuthor, msOffset: 100,
                    delivery: F.standardDelivery(author: Self.mac, autoAccept: [F.relay.deviceID])),
            by: F.daemonAuthor)
        // H removes receiverDaemon (a narrowing in force at once), turns autoAccept on for receiverGuest (a widening the
        // user is not confirming), and widens grantMode (the change the user confirms).
        let held = try F.signed(
            F.entry(version: 5, author: F.daemonAuthor, msOffset: 200,
                    delivery: F.delivery(Self.mac, F.receiverMac, F.receiverGuest, F.relay,
                                         autoAccept: [F.receiverGuest.deviceID, F.relay.deviceID])) {
                $0.grant.mode = .standing
            },
            by: F.daemonAuthor)
        let confirmed = try authoring.confirmed(
            active: active, held: held, expecting: VaultOrder(held), confirmingDelivery: false)
        #expect(!confirmed.delivery.contains { $0.deviceID == F.receiverDaemon.deviceID })
        #expect(confirmed.delivery.map(\.deviceID) == [Self.mac, F.receiverMac, F.receiverGuest, F.relay].map(\.deviceID))
        #expect(confirmed.delivery.first { $0.deviceID == F.receiverGuest.deviceID }?.autoAccept == false)
        #expect(confirmed.delivery.first { $0.deviceID == F.relay.deviceID }?.autoAccept == true)
        #expect(confirmed.grant.mode == .standing)
        // Classified at a receiver holding A, the re-signed version narrows delivery and widens only grantMode.
        let diff = VaultPolicyDiff.compare(from: active, to: confirmed)
        #expect(diff.widened == [.grantMode])
        #expect(diff.narrowed == [.delivery])
    }

    @Test("Mac confirm re-sign (item 6): a held record other than the one the user saw is refused")
    func confirmedRefusesAReplacedHeldRecord() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(F.receiverMac, now: clock)
        let active = try F.signed(
            F.entry(version: 4, author: F.daemonAuthor, msOffset: 100, delivery: F.standardDelivery(author: Self.mac)),
            by: F.daemonAuthor)
        let shown = try F.signed(
            F.entry(version: 5, author: F.daemonAuthor, msOffset: 200, delivery: F.standardDelivery(author: Self.mac)) {
                $0.grant.mode = .standing
            },
            by: F.daemonAuthor)
        let replaced = try F.signed(
            F.entry(version: 6, author: F.daemonAuthor, msOffset: 300, delivery: F.standardDelivery(author: Self.mac)) {
                $0.grant.mode = .standing
                $0.grant.devices.append("attacker-device")
            },
            by: F.daemonAuthor)
        #expect(throws: VaultAuthoringError.heldChanged) {
            try authoring.confirmed(
                active: active, held: replaced, expecting: VaultOrder(shown), confirmingDelivery: false)
        }
    }

    @Test("successor (item 3): a newest clock at the maximum counter rolls over to the next millisecond, counter 0")
    func successorRollsOverAtMaximumCounter() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(now: clock)
        // A daemon's neutral version stamped at the latest allowed time with the largest counter.
        let latest = F.nowMS + SharedStateClock.maxSkewMS
        let hostile = VaultEntryClock(ms: latest, counter: SharedStateClock.maxCounter, deviceID: "daemon-author")
        let next = authoring.successor(of: [hostile], now: F.nowMS)
        #expect(next == VaultEntryClock(ms: latest + 1, counter: 0, deviceID: Self.mac.deviceID))
        #expect(next > hostile)
        // Valid once the receiver's wall clock has moved one millisecond, never blocked for a day.
        #expect(next.isWithinBounds(nowMS: F.nowMS + 1))
        // A malformed counter above the maximum rolls over as well; below it, the counter advances.
        #expect(authoring.successor(of: [VaultEntryClock(ms: latest, counter: SharedStateClock.maxCounter + 5,
                                                         deviceID: "x")], now: F.nowMS).counter == 0)
        #expect(authoring.successor(of: [VaultEntryClock(ms: latest, counter: 41, deviceID: "x")], now: F.nowMS)
            == VaultEntryClock(ms: latest, counter: 42, deviceID: Self.mac.deviceID))
        // Through the whole authoring path: the successor version validates and passes a receiver's table R.
        var current = F.entry(version: 3, author: F.daemonAuthor, delivery: F.standardDelivery(author: Self.mac))
        current.clock = hostile
        let edited = try authoring.newVersion(of: current) { $0.grant.mode = .disabled }
        try VaultEntryCodec.validate(edited)
        clock.advance(1)
        let checked = try F.checked(edited, to: F.receiverDaemon, nowMS: clock.now)
        #expect((try? checked.get()) != nil)
    }

    @Test("Withdrawal: the next version without the device, and a stub of the same order signed under the withdrawal domain")
    func withdrawalStub() throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(now: clock)
        var current = try authoring.create(Self.draft())
        current.username = "someone@example.com"
        current.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP")
        current = try authoring.newVersion(of: current) { _ in }
        let (next, stub) = try authoring.withdrawal(of: current, removing: F.receiverDaemon.deviceID)
        #expect(VaultOrder(next) == VaultOrder(stub))
        #expect(next.version == current.version + 1)
        #expect(!next.delivery.contains { $0.deviceID == F.receiverDaemon.deviceID })
        #expect(next.secret == current.secret)
        #expect(stub.secret.field == current.secret.field)
        #expect(stub.secret.value.isEmpty)
        #expect(stub.username == nil && stub.totp == nil && stub.history.isEmpty)
        #expect(stub.delivery == next.delivery)
        let key = Self.mac.identity.signingPublicKey
        #expect(VaultAuthorship.verifiedDomain(of: next, signingPublicKey: key) == .entry)
        #expect(VaultAuthorship.verifiedDomain(of: stub, signingPublicKey: key) == .withdrawal)
    }

    @Test("Local deletion tombstone: the entry's kind, dated now, from this device")
    func deletion() {
        let clock = VaultTestClock(F.nowMS)
        let stone = Self.authoring(now: clock).deletion(of: F.entryID)
        #expect(stone.kind == .vaultEntry(F.entryID))
        #expect(VaultReplicationRecord.milliseconds(stone.deletedAt) == F.nowMS)
        #expect(stone.originDeviceID == Self.mac.deviceID)
    }

    @Test("An authored entry, committed, is sealed and relayed; the receiver holds it, and the stub withdraws it there")
    func authoredRecordsThroughTheReceiver() async throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(now: clock)
        let author = ReplicatorHarness(self: Self.mac, keepsRecentlyDeleted: true)
        let receiver = ReplicatorHarness(self: F.receiverDaemon, keepsRecentlyDeleted: false)
        await author.learnKeys([F.receiverDaemon])

        let v1 = try authoring.create(Self.draft())
        try await author.replicator.commitAuthored(v1)
        #expect(try await author.replicator.localView(v1.id)?.active?.canonicalBytes
            == VaultEntryCodec.encodeCanonical(v1))
        let pushed = try #require(author.mesh.pushedRecords.first { $0.device == F.receiverDaemon.deviceID })
        await receiver.replicator.receive([pushed.record], from: Self.mac.deviceID, over: .host, tombstones: [])
        // A new entry is held on the receiver, whoever authored it (V2-D8), and its bytes are the author's.
        #expect(try await receiver.replicator.localView(v1.id)?.held?.canonicalBytes
            == VaultEntryCodec.encodeCanonical(v1))
        #expect(await receiver.replicator.confirmHeld(v1.id, expecting: VaultOrder(v1)))

        let (next, stub) = try authoring.withdrawal(of: v1, removing: F.receiverDaemon.deviceID)
        try await author.replicator.commitWithdrawal(newVersion: next, stub: stub, removing: F.receiverDaemon.deviceID)
        let stubPush = try #require(author.mesh.pushedRecords.last)
        #expect(stubPush.device == F.receiverDaemon.deviceID)
        await receiver.replicator.receive([stubPush.record], from: Self.mac.deviceID, over: .host, tombstones: [])
        let view = try #require(await receiver.replicator.localView(v1.id))
        #expect(view.active == nil)
        #expect(view.floor?.reason == .withdrawn)
        // The author re-sends the stub when the device returns still listing the entry.
        let listed = CredentialRecordDescriptor(
            kind: .vaultEntry(v1.id), updatedAt: VaultReplicationRecord.date(milliseconds: v1.clock.ms),
            provenanceDeviceID: VaultOrder(v1).descriptorProvenance)
        let before = author.mesh.pushedRecords.count
        await author.replicator.peerManifest(
            descriptors: [listed], sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID,
            tombstones: [])
        #expect(author.mesh.pushedRecords.count == before + 1)
        let resentRecord = try #require(author.mesh.pushedRecords.last).record
        #expect(try F.open(resentRecord, at: F.receiverDaemon) == VaultEntryCodec.encodeCanonical(stub))
        let stubKey = VaultLocalStateKey.withdrawal(v1.id, device: F.receiverDaemon.deviceID)

        // (Item 12) Once the device stops listing the entry, the stub has done its work and goes.
        await author.replicator.peerManifest(
            descriptors: [], sealingKey: F.receiverDaemon.sealingKey, from: F.receiverDaemon.deviceID, tombstones: [])
        #expect(try author.store.readItem(stubKey) == nil)
    }

    @Test("Item 12: a withdrawal stub is cleared when the device is re-added, and removed (not emptied) once expired")
    func withdrawalStubLifecycle() async throws {
        let clock = VaultTestClock(F.nowMS)
        let authoring = Self.authoring(now: clock)
        let author = ReplicatorHarness(self: Self.mac, keepsRecentlyDeleted: true)
        await author.learnKeys([F.receiverDaemon])
        let v1 = try authoring.create(Self.draft())
        try await author.replicator.commitAuthored(v1)
        let stubKey = VaultLocalStateKey.withdrawal(v1.id, device: F.receiverDaemon.deviceID)

        // Re-added by a later version: the stub goes.
        let (v2, stub) = try authoring.withdrawal(of: v1, removing: F.receiverDaemon.deviceID)
        try await author.replicator.commitWithdrawal(newVersion: v2, stub: stub, removing: F.receiverDaemon.deviceID)
        #expect(try author.store.readItem(stubKey) != nil)
        let v3 = try authoring.newVersion(of: v2) { $0.delivery = v1.delivery }
        try await author.replicator.commitAuthored(v3)
        #expect(try author.store.readItem(stubKey) == nil)

        // Withdrawn again; after 30 days the stub is removed by the purge, not overwritten with empty bytes.
        let (v4, stub4) = try authoring.withdrawal(of: v3, removing: F.receiverDaemon.deviceID)
        try await author.replicator.commitWithdrawal(newVersion: v4, stub: stub4, removing: F.receiverDaemon.deviceID)
        #expect(try author.store.readItem(stubKey) != nil)
        author.clock.advance(VaultLocalStore.retentionMilliseconds + 1)
        _ = await author.replicator.purgeExpired()
        #expect(author.backing.raw(account: stubKey) == nil)
    }
}
