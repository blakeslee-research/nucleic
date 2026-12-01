import Foundation
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaVault

// Shared machinery for the V2 arrival tests (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md
// §6.1.5 W2 "Tests"). Every arrival is built the production way: an entry signed with a fixed-seed
// Ed25519 key (`VaultAuthorship.sign`), sealed with `VaultReplicationRecord.seal` to a fixed X25519
// key, opened with `SealedCredentialBox.open`, and passed through `VaultReplicationRecord.check`
// before `VaultArrivalPolicy.classify`. No test builds a `VaultArrival` by hand: a regression once
// shipped because tests built an intermediate value and skipped the step that dropped a field.
//
// Keys come from `DeviceIdentity(importingRaw:)` (32 bytes of X25519 seed, then 32 of Ed25519
// seed), so this target needs no crypto import of its own.

struct VaultArrivalTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A device in the arrival tests. Fixed seeds, so its keys never move.
struct VaultTestDevice: Sendable {
    let deviceID: String
    let identity: DeviceIdentity
    var kind: PeerKind
    var isGuest: Bool
    var scope: DeviceScope
    var grant: GuestGrant?

    init(
        _ deviceID: String, seed: UInt8, kind: PeerKind, isGuest: Bool = false,
        scope: DeviceScope = .control, grant: GuestGrant? = nil
    ) {
        self.deviceID = deviceID
        self.identity = VaultArrivalFixture.identity(seed: seed)
        self.kind = kind
        self.isGuest = isGuest
        self.scope = scope
        self.grant = grant
    }

    /// The facts this device's pin gives, with its signing key.
    var facts: VaultDeviceFacts {
        VaultDeviceFacts(
            deviceID: deviceID, kind: kind, isGuest: isGuest, scope: scope,
            signingPublicKey: identity.signingPublicKey, grant: grant)
    }

    /// The X25519 public key records are sealed to.
    var sealingKey: Data { identity.staticPublicKey }

    func with(kind: PeerKind? = nil, isGuest: Bool? = nil, scope: DeviceScope? = nil) -> VaultTestDevice {
        var copy = self
        if let kind { copy.kind = kind }
        if let isGuest { copy.isGuest = isGuest }
        if let scope { copy.scope = scope }
        return copy
    }
}

/// How a test pins the arriving record's author.
enum VaultAuthorPin {
    /// The pin of the device `authoredBy` names, looked up among `VaultArrivalFixture.devices`.
    case pinned
    /// No pin.
    case none
    /// These facts, whatever `authoredBy` says.
    case facts(VaultDeviceFacts)
}

enum VaultArrivalFixture {
    // MARK: Keys and devices

    /// A device identity from a one-byte seed: X25519 seed bytes `seed + 0x80 + i`, Ed25519 seed
    /// bytes `seed + i`, for i in 0..<32.
    static func identity(seed: UInt8) -> DeviceIdentity {
        let staticSeed = Data((0..<32).map { UInt8($0) &+ seed &+ 0x80 })
        let signingSeed = Data((0..<32).map { UInt8($0) &+ seed })
        do {
            return try DeviceIdentity(importingRaw: staticSeed + signingSeed)
        } catch {
            preconditionFailure("fixed identity seed rejected")
        }
    }

    /// The corpus author (`fixtures/vault-entry/v1/author.signing-public-key.hex`): Ed25519 seed
    /// bytes 0x20 to 0x3f. Its device ID is `web-login`'s clock device.
    static let corpusAuthor = VaultTestDevice("device-fixture-a", seed: 0x20, kind: .mac)
    /// The other corpus device, whose key a `changed-author` record would need.
    static let corpusOther = VaultTestDevice("device-fixture-b", seed: 0x40, kind: .mac)

    static let macAuthor = VaultTestDevice("mac-author", seed: 0x01, kind: .mac)
    static let daemonAuthor = VaultTestDevice("daemon-author", seed: 0x02, kind: .headless)
    static let receiverMac = VaultTestDevice("receiver-mac", seed: 0x03, kind: .mac)
    static let receiverDaemon = VaultTestDevice("receiver-daemon", seed: 0x04, kind: .headless)
    static let receiverGuest = VaultTestDevice(
        "receiver-guest", seed: 0x05, kind: .headless, isGuest: true, scope: .approve)
    static let relay = VaultTestDevice("relay-mac", seed: 0x06, kind: .mac)
    static let phone = VaultTestDevice("phone", seed: 0x07, kind: .iphone, scope: .approve)
    static let guestAuthor = VaultTestDevice(
        "guest-author", seed: 0x08, kind: .headless, isGuest: true, scope: .approve)
    static let outsider = VaultTestDevice("outsider-mac", seed: 0x09, kind: .mac)
    static let cloudAuthor = VaultTestDevice("cloud-author", seed: 0x0a, kind: .cloud)

    static let devices: [VaultTestDevice] = [
        corpusAuthor, corpusOther, macAuthor, daemonAuthor, receiverMac, receiverDaemon,
        receiverGuest, relay, phone, guestAuthor, outsider, cloudAuthor,
    ]

    static func device(named deviceID: String) -> VaultTestDevice? {
        devices.first { $0.deviceID == deviceID }
    }

    // MARK: Time

    /// `VaultTestData.clockA`'s millisecond: the base of every arrival clock.
    static let baseMS: Int64 = 1_762_790_400_000
    /// The receivers' "now": an hour after the base.
    static let nowMS: Int64 = baseMS + 3_600_000

    // MARK: Entries

    static let entryID = VaultTestData.uuid(100)

    /// A valid web-login entry, unsigned, at `version` with a clock `msOffset` after the base,
    /// stamped by `author`.
    static func entry(
        id: UUID = entryID, version: UInt64, author: VaultTestDevice, msOffset: Int64 = 0,
        counter: Int = 0, delivery: [VaultDelivery], _ edit: (inout VaultEntry) -> Void = { _ in }
    ) -> VaultEntry {
        var entry = VaultEntry(
            id: id,
            version: version,
            clock: VaultEntryClock(ms: baseMS + msOffset, counter: counter, deviceID: author.deviceID),
            lineage: VaultTestData.lineage,
            label: "Arrival fixture",
            kind: .webLogin,
            username: "arrival-user@example.com",
            secret: .password("arrival-password-1"),
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            delivery: delivery,
            grant: VaultGrant(
                mode: .perUse, devices: ["receiver-mac", "receiver-daemon"],
                executors: ["executor-class.fixture"], minTier: .B),
            limits: VaultLimits(),
            grantLease: VaultGrantLease(
                expiresAt: VaultTestData.date(800_000_000), renewedBy: "relay-mac"))
        edit(&entry)
        return entry
    }

    static func delivery(_ devices: VaultTestDevice..., autoAccept: Set<String> = []) -> [VaultDelivery] {
        devices.map { VaultDelivery(deviceID: $0.deviceID, autoAccept: autoAccept.contains($0.deviceID)) }
    }

    /// The usual delivery: the author and both member receivers and the guest receiver.
    static func standardDelivery(author: VaultTestDevice, autoAccept: Set<String> = []) -> [VaultDelivery] {
        delivery(author, receiverMac, receiverDaemon, receiverGuest, relay, autoAccept: autoAccept)
    }

    // MARK: Signing

    static func signed(
        _ entry: VaultEntry, by device: VaultTestDevice,
        domain: VaultAuthorship.Domain = .entry
    ) throws -> VaultEntry {
        try VaultAuthorship.sign(
            entry, domain: domain, deviceID: device.deviceID, with: device.identity.sign)
    }

    /// The withdrawal stub `VaultAuthoring` would send: `entry` at `version`, the secret's value
    /// emptied under its own field, `username`, `totp` and `history` cleared, `delivery` as given,
    /// signed under the withdrawal domain.
    static func stub(
        of entry: VaultEntry, version: UInt64, msOffset: Int64, delivery: [VaultDelivery],
        by device: VaultTestDevice
    ) throws -> VaultEntry {
        var stub = entry
        stub.version = version
        stub.clock = VaultEntryClock(ms: baseMS + msOffset, counter: 0, deviceID: device.deviceID)
        stub.secret = VaultSecret(field: entry.secret.field, value: "")
        stub.username = nil
        stub.totp = nil
        stub.history = []
        stub.delivery = delivery
        return try signed(stub, by: device, domain: .withdrawal)
    }

    // MARK: The production path

    /// Seals `entry` (its canonical encoding) to `receiver`.
    static func seal(_ entry: VaultEntry, to receiver: VaultTestDevice) throws -> SealedCredentialRecord {
        try VaultReplicationRecord.seal(entry, to: receiver.sealingKey)
    }

    /// Opens a record at `receiver`, as `vaultOpen` does.
    static func open(_ record: SealedCredentialRecord, at receiver: VaultTestDevice) throws -> Data {
        try record.box.open(with: receiver.identity.staticKey, additionalData: record.additionalData)
    }

    /// Seal, open and table R.
    static func checked(
        _ entry: VaultEntry, to receiver: VaultTestDevice, nowMS: Int64 = nowMS
    ) throws -> Result<VaultArrival, VaultArrivalRefusal> {
        let record = try seal(entry, to: receiver)
        return VaultReplicationRecord.check(record, plaintext: try open(record, at: receiver), nowMS: nowMS)
    }

    /// Seal, open and table R, which must pass.
    static func arrival(_ entry: VaultEntry, to receiver: VaultTestDevice) throws -> VaultArrival {
        switch try checked(entry, to: receiver) {
        case .success(let arrival): return arrival
        case .failure(let refusal):
            throw VaultArrivalTestError("table R refused a fixture record: \(refusal.rawValue)")
        }
    }

    /// A record as a receiver holds it, made through the same path as an arrival.
    static func stored(_ entry: VaultEntry, at receiver: VaultTestDevice) throws -> VaultStoredRecord {
        let arrival = try Self.arrival(entry, to: receiver)
        return VaultStoredRecord(entry: arrival.entry, canonicalBytes: arrival.canonicalBytes)
    }

    /// The classifier's input for `entry` arriving at `receiver` from `sender`.
    static func input(
        _ entry: VaultEntry, at receiver: VaultTestDevice, from sender: VaultTestDevice?,
        senderFacts: VaultDeviceFacts? = nil, author: VaultAuthorPin = .pinned,
        senderAdvertises: Bool = true, local: VaultLocalView = VaultLocalView()
    ) throws -> VaultArrivalInput {
        let arrival = try Self.arrival(entry, to: receiver)
        let authorFacts: VaultDeviceFacts?
        switch author {
        case .pinned:
            authorFacts = entry.authoredBy.flatMap { device(named: $0.deviceID)?.facts }
        case .none:
            authorFacts = nil
        case .facts(let facts):
            authorFacts = facts
        }
        return VaultArrivalInput(
            arrival: arrival, sender: senderFacts ?? sender?.facts,
            senderAdvertisesVaultEntries: senderAdvertises, author: authorFacts,
            selfDeviceID: receiver.deviceID, local: local)
    }

    /// Seal, open, check and classify.
    static func classify(
        _ entry: VaultEntry, at receiver: VaultTestDevice, from sender: VaultTestDevice?,
        senderFacts: VaultDeviceFacts? = nil, author: VaultAuthorPin = .pinned,
        senderAdvertises: Bool = true, local: VaultLocalView = VaultLocalView()
    ) throws -> VaultArrivalDecision {
        VaultArrivalPolicy.classify(
            try input(
                entry, at: receiver, from: sender, senderFacts: senderFacts, author: author,
                senderAdvertises: senderAdvertises, local: local))
    }

    // MARK: Round trips through the store
    //
    // (Review fixes 2026-11-13) There is no test-side write loop: a test that needs an arrival's
    // writes to land hands the sealed record to a real `VaultReplicator` (`ReplicatorHarness` in
    // `VaultReplicatorTests.swift`), so `VaultReplicator.act` performs them exactly as a device does.

    /// The parked form the effects give a record at the fixture's `now`.
    static func parked(
        _ record: VaultStoredRecord, from deviceID: String, expires: Bool, fields: [String] = []
    ) -> VaultParkedRecord {
        VaultParkedRecord(
            canonicalBytes: record.canonicalBytes, fromDeviceID: deviceID, atMilliseconds: nowMS,
            expiresAtMilliseconds: expires ? nowMS + VaultLocalStore.retentionMilliseconds : nil,
            fields: fields)
    }
}

// MARK: - Hex

extension Data {
    var vaultHex: String { map { String(format: "%02x", $0) }.joined() }

    init?(vaultHex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard
                let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16)
            else { return nil }
            bytes.append(byte)
            index += 2
        }
        self = Data(bytes)
    }
}
