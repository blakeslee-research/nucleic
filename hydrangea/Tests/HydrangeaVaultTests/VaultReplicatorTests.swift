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

    // MARK: Purge and its timer

    // MARK: Refusal rate limit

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

    // MARK: Manifests

    // MARK: Effective entry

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

    // MARK: Item 2: a narrowing in force is never lost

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

    // MARK: Item 4: full orders in descriptors

    // MARK: Item 5: flood caps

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
