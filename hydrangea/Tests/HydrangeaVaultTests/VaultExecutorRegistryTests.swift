import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// The executor contract's keys, the refusal codes, and the executor registry: registration, replacement and removal,
// table X (X1 to X5), the grant half of admission, the transport for Self, the log lines (plan §6.2.3 table X, §6.2.4 P4,
// §6.2.6 L3-10 to L3-12). The fake executor lives in the conformance target and is tested there; here a stub stands in.
// Nothing here is a secret: the stub's values are public keys and fixed words, and no test name or message carries one.

// MARK: - Support

private final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func add(_ line: String) {
        lock.lock()
        stored.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class StubCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelledNonces: [Data] = []
    private var fillCount = 0

    func cancelled(_ nonce: Data) {
        lock.lock()
        cancelledNonces.append(nonce)
        lock.unlock()
    }

    func filled() {
        lock.lock()
        fillCount += 1
        lock.unlock()
    }

    var cancels: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return cancelledNonces
    }

    var fills: Int {
        lock.lock()
        defer { lock.unlock() }
        return fillCount
    }
}

/// An executor that answers fixed values: enough to see the registry route messages. It checks nothing.
private struct StubExecutor: HydrangeaVaultExecutor {
    let announced: VaultExecutorRecord
    let calls = StubCalls()

    var record: VaultExecutorRecord {
        get async { announced }
    }

    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError> {
        if request.target.ref == "unresolvable" {
            // Control characters and length, to see the registry bound what it passes on.
            return .failure(VaultExecutorError(reason: "bad\u{07}\u{1B}reason" + String(repeating: "x", count: 100)))
        }
        return .success(
            VaultAttestation(
                executorID: announced.executorID, deviceID: "device-stub", workspaceID: request.target.workspaceID,
                nonce: request.nonce, atMilliseconds: 1,
                app: VaultAttestation.App(signatureValid: true, pid: 1, frontmost: true),
                element: VaultAttestation.Element(
                    role: "AXTextField", masked: true, valueReadable: false, length: 0, focused: true,
                    enabled: true, hitTestVisible: true, frame: [0, 0, 1, 1]),
                fillMode: .axSet, elementFingerprint: Data(repeating: 1, count: 32)))
    }

    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt {
        calls.filled()
        return VaultFillReceipt(
            executorID: announced.executorID, nonce: request.nonce, outcome: "stub", filled: [], checks: [],
            fillMode: .axSet, atMilliseconds: 1)
    }

    func cancel(nonce: Data) async {
        calls.cancelled(nonce)
    }
}

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

/// Whether `body` throws.
private func throwsAnError(_ body: () throws -> Void) -> Bool {
    do {
        try body()
        return false
    } catch {
        return true
    }
}

private func uuid(_ n: Int) -> String {
    let digits = String(n)
    return "7e1c0a55-3b2d-4c8e-9f60-" + String(repeating: "0", count: 12 - digits.count) + digits
}

private func record(
    id: String, executorClass: String = "vendor.agent", tier: String = "B", host: String = "",
    keys: VaultExecutorKeys = VaultExecutorKeys(), workspace: String? = "workspace-a", version: UInt64 = 1
) -> VaultExecutorRecord {
    VaultExecutorRecord(
        executorID: id, executorClass: executorClass, tier: tier, signingKey: keys.signingPublicKey,
        sealingKey: keys.sealingPublicKey, hostDeviceID: host, workspaceID: workspace, version: version)
}

private struct Rig {
    static let selfID = "device-self"
    static let remoteID = "device-remote"

    let host: DeviceIdentity
    let remote = DeviceIdentity()
    let store: VaultCountingSecretStore
    let log = LogBox()
    let registry: VaultExecutorRegistry

    init(selfIsMac: Bool = false, store: VaultCountingSecretStore = VaultCountingSecretStore()) {
        let host = DeviceIdentity()
        let box = log
        self.host = host
        self.store = store
        self.registry = VaultExecutorRegistry(
            selfDeviceID: Self.selfID, selfIsMac: selfIsMac, store: VaultLocalStore(store: store),
            sign: { try host.sign($0) }, log: { box.add($0) })
    }

    var selfFacts: VaultDeviceFacts {
        VaultDeviceFacts(
            deviceID: Self.selfID, kind: .mac, isGuest: false, scope: .control,
            signingPublicKey: host.signingPublicKey)
    }

    func remoteFacts(
        isGuest: Bool = false, kind: PeerKind = .headless, withoutKey: Bool = false
    ) -> VaultDeviceFacts {
        VaultDeviceFacts(
            deviceID: Self.remoteID, kind: kind, isGuest: isGuest, scope: isGuest ? .approve : .control,
            signingPublicKey: withoutKey ? nil : remote.signingPublicKey)
    }

    /// A record from the remote host, signed by its identity.
    func remoteRecord(
        id: String, executorClass: String = "vendor.agent", tier: String = "B",
        keys: VaultExecutorKeys = VaultExecutorKeys()
    ) throws -> VaultExecutorRecord {
        try record(id: id, executorClass: executorClass, tier: tier, host: Self.remoteID, keys: keys)
            .signed(with: remote.sign)
    }

    func admits(
        _ record: VaultExecutorRecord, facts: VaultDeviceFacts?, trustedMac: Bool = false,
        allowsFake: Bool = false
    ) async -> VaultFillRefusal? {
        await registry.admits(
            record, hostFacts: facts, hostTrustedMac: trustedMac, allowsFake: allowsFake)
    }
}

// MARK: - Keys

@Suite("vault executor keys")
struct VaultExecutorKeysTests {
    @Test("the public keys are 32 bytes and differ between keys")
    func publicKeys() {
        let a = VaultExecutorKeys()
        let b = VaultExecutorKeys()
        #expect(a.signingPublicKey.count == 32)
        #expect(a.sealingPublicKey.count == 32)
        #expect(a.signingPublicKey != b.signingPublicKey)
        #expect(a.sealingPublicKey != b.sealingPublicKey)
        #expect(a.signingPublicKey != a.sealingPublicKey)
    }

    @Test("a signature verifies under the signing key and not under another")
    func signing() throws {
        let keys = VaultExecutorKeys()
        let message = Data("conformance message".utf8)
        let signature = try keys.sign(message)
        #expect(DeviceIdentity.verify(signature, of: message, publicKey: keys.signingPublicKey))
        #expect(!DeviceIdentity.verify(signature, of: message + Data([0]), publicKey: keys.signingPublicKey))
        #expect(!DeviceIdentity.verify(signature, of: message, publicKey: VaultExecutorKeys().signingPublicKey))
    }

    @Test("a box opens only with its sealing key and its associated data")
    func opening() throws {
        let keys = VaultExecutorKeys()
        let plaintext = Data("conformance plaintext".utf8)
        let aad = Data("aad-1".utf8)
        let box = try SealedCredentialBox.seal(plaintext, to: keys.sealingPublicKey, additionalData: aad)
        #expect(keys.open(box, additionalData: aad) == plaintext)
        #expect(keys.open(box, additionalData: Data("aad-2".utf8)) == nil)
        #expect(keys.open(box, additionalData: Data()) == nil)
        #expect(VaultExecutorKeys().open(box, additionalData: aad) == nil)
        let tampered = SealedCredentialBox(
            ephemeralPublicKey: box.ephemeralPublicKey,
            ciphertext: Data(box.ciphertext.dropLast()) + Data([box.ciphertext.last.map { $0 ^ 1 } ?? 0]))
        #expect(keys.open(tampered, additionalData: aad) == nil)
    }

    @Test("the description, the dump and the mirror carry no key material")
    func redaction() {
        let keys = VaultExecutorKeys()
        #expect(String(describing: keys) == "VaultExecutorKeys(redacted)")
        #expect(String(reflecting: keys) == "VaultExecutorKeys(redacted)")
        #expect(Mirror(reflecting: keys).children.isEmpty)
        var dumped = ""
        dump(keys, to: &dumped)
        for key in [keys.signingPublicKey, keys.sealingPublicKey] {
            #expect(!dumped.contains(hex(key)))
            #expect(!dumped.contains(key.base64EncodedString()))
        }
    }
}

// MARK: - Refusal codes

@Suite("vault fill refusal")
struct VaultFillRefusalTests {
    @Test("the misfill classes are exactly table B's")
    func misfills() {
        let misfills = Set(VaultFillRefusal.allCases.filter(\.isMisfill))
        #expect(
            misfills == [
                .workspaceNotAllowed, .originMismatch, .originUnattested, .appUnverified, .fieldNotSecure,
                .fieldUnmasked, .notVisible, .elementChanged, .watchTripped,
            ])
        #expect(!VaultFillRefusal.attestationInvalid.isMisfill)
        #expect(!VaultFillRefusal.executorFailed.isMisfill)
        #expect(!VaultFillRefusal.executorNotAllowed.isMisfill)
    }

    @Test("V1's codes map one to one, by spelling")
    func evaluatorCodes() {
        for code in VaultRefusalCode.allCases {
            #expect(VaultFillRefusal(code).rawValue == code.rawValue)
        }
        // And nothing else shares a V1 spelling by accident: every V1 code is one of the broker's.
        let spellings = Set(VaultFillRefusal.allCases.map(\.rawValue))
        #expect(VaultRefusalCode.allCases.allSatisfy { spellings.contains($0.rawValue) })
    }

    @Test("the codes are the 24 of table B, with distinct spellings")
    func codes() {
        #expect(VaultFillRefusal.allCases.count == 24)
        #expect(Set(VaultFillRefusal.allCases.map(\.rawValue)).count == 24)
        #expect(VaultFillRefusal(rawValue: "workspaceNotAllowed") == .workspaceNotAllowed)
        #expect(VaultFillRefusal(rawValue: "approvalDenied") == .approvalDenied)
    }
}

// MARK: - Registry: local executors

@Suite("vault executor registry")
struct VaultExecutorRegistryTests {
    // MARK: Registering, replacing, removing

    @Test("register signs the record with this device's identity and serves it")
    func registerSigns() async throws {
        let rig = Rig()
        let stub = StubExecutor(announced: record(id: uuid(1)))
        let signed = try await rig.registry.register(stub)
        #expect(signed.hostDeviceID == Rig.selfID)
        #expect(signed.verify(hostSigningPublicKey: rig.host.signingPublicKey))
        #expect(!signed.verify(hostSigningPublicKey: rig.remote.signingPublicKey))
        #expect(signed.signingKey == stub.announced.signingKey)
        #expect(await rig.registry.localRecords(workspaceID: nil) == [signed])
        #expect(await rig.registry.local(uuid(1)) != nil)
        #expect(rig.log.lines == ["vault: executor 7e1c0a55 registered class vendor.agent tier B"])
    }

    @Test("a record that names this device as its host registers; one that names another does not")
    func registerHost() async throws {
        let rig = Rig()
        let own = StubExecutor(announced: record(id: uuid(1), host: Rig.selfID))
        _ = try await rig.registry.register(own)
        let foreign = StubExecutor(announced: record(id: uuid(2), host: Rig.remoteID))
        await #expect(throws: VaultExecutorRegistryError.hostMismatch) {
            _ = try await rig.registry.register(foreign)
        }
        #expect(await rig.registry.local(uuid(2)) == nil)
    }

    @Test("a malformed record is refused: ID, class, tier and key sizes")
    func registerMalformed() async throws {
        let rig = Rig()
        let keys = VaultExecutorKeys()
        let good = record(id: uuid(1), keys: keys)
        var uppercase = good
        uppercase.executorID = uuid(1).uppercased()
        var notUUID = good
        notUUID.executorID = "revoked.\(uuid(1))"
        var noClass = good
        noClass.executorClass = ""
        var badTier = good
        badTier.tier = "Z"
        var shortSigning = good
        shortSigning.signingKey = Data(good.signingKey.dropLast())
        var longSealing = good
        longSealing.sealingKey = good.sealingKey + Data([0])
        for bad in [uppercase, notUUID, noClass, badTier, shortSigning, longSealing] {
            await #expect(throws: VaultExecutorRegistryError.invalidRecord) {
                _ = try await rig.registry.register(StubExecutor(announced: bad))
            }
        }
        #expect(await rig.registry.localRecords(workspaceID: nil).isEmpty)
        #expect(rig.log.lines.isEmpty)
    }

    @Test("registering an ID twice is refused; replace is the explicit way")
    func duplicates() async throws {
        let rig = Rig()
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1))))
        await #expect(throws: VaultExecutorRegistryError.alreadyRegistered) {
            _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1))))
        }
        await #expect(throws: VaultExecutorRegistryError.notRegistered) {
            _ = try await rig.registry.replace(StubExecutor(announced: record(id: uuid(2), version: 2)))
        }
        await #expect(throws: VaultExecutorRegistryError.staleVersion) {
            _ = try await rig.registry.replace(StubExecutor(announced: record(id: uuid(1), version: 1)))
        }
        #expect(await rig.registry.localRecords(workspaceID: nil).count == 1)
    }

    @Test("replace serves the new record and an admission of the old key no longer applies")
    func replaceChangesFingerprint() async throws {
        let rig = Rig()
        let old = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1), host: Rig.selfID)))
        try await rig.registry.admit(uuid(1), fingerprint: old.fingerprint)
        #expect(await rig.admits(old, facts: rig.selfFacts) == nil)

        let new = try await rig.registry.replace(
            StubExecutor(announced: record(id: uuid(1), keys: VaultExecutorKeys(), version: 2)))
        #expect(new.version == 2)
        #expect(new.fingerprint != old.fingerprint)
        #expect(await rig.registry.localRecords(workspaceID: nil) == [new])
        #expect(await rig.admits(new, facts: rig.selfFacts) == .executorNotAllowed)
        // Admitting the new fingerprint admits the new record.
        try await rig.registry.admit(uuid(1), fingerprint: new.fingerprint)
        #expect(await rig.admits(new, facts: rig.selfFacts) == nil)
    }

    @Test("unregister removes the executor, once; an unknown ID is ignored")
    func unregister() async throws {
        let rig = Rig()
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1))))
        await rig.registry.unregister(uuid(1))
        #expect(await rig.registry.local(uuid(1)) == nil)
        #expect(await rig.registry.localRecords(workspaceID: nil).isEmpty)
        await rig.registry.unregister(uuid(1))
        await rig.registry.unregister(uuid(9))
        #expect(rig.log.lines.last == "vault: executor 7e1c0a55 unregistered")
        #expect(rig.log.lines.count == 2)
        // It can register again.
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1))))
        #expect(await rig.registry.local(uuid(1)) != nil)
    }

    @Test("local records are sorted by ID and filtered by workspace; an unbound executor serves any")
    func localRecords() async throws {
        let rig = Rig()
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(3), workspace: "workspace-b")))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1), workspace: "workspace-a")))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(2), workspace: nil)))
        #expect(await rig.registry.localRecords(workspaceID: nil).map(\.executorID) == [uuid(1), uuid(2), uuid(3)])
        #expect(await rig.registry.localRecords(workspaceID: "workspace-a").map(\.executorID) == [uuid(1), uuid(2)])
        #expect(await rig.registry.localRecords(workspaceID: "workspace-b").map(\.executorID) == [uuid(2), uuid(3)])
        #expect(await rig.registry.localRecords(workspaceID: "workspace-z").map(\.executorID) == [uuid(2)])
    }

    // MARK: X1

    @Test("X1: a tampered record, a record signed by another key, and an unknown host are refused as unsigned")
    func x1() async throws {
        let rig = Rig()
        let good = try rig.remoteRecord(id: uuid(1))
        #expect(await rig.admits(good, facts: rig.remoteFacts()) == .executorNotAllowed)  // not admitted yet (X4)

        try await rig.registry.admit(uuid(1), fingerprint: good.fingerprint)
        #expect(await rig.admits(good, facts: rig.remoteFacts()) == nil)

        var tampered = good
        tampered.tier = "A"
        #expect(await rig.admits(tampered, facts: rig.remoteFacts()) == .executorNotAllowed)

        let forged = try record(id: uuid(1), host: Rig.remoteID).signed(with: DeviceIdentity().sign)
        #expect(await rig.admits(forged, facts: rig.remoteFacts()) == .executorNotAllowed)

        #expect(await rig.admits(good, facts: nil) == .executorNotAllowed)
        #expect(await rig.admits(good, facts: rig.remoteFacts(withoutKey: true)) == .executorNotAllowed)
        let other = VaultDeviceFacts(
            deviceID: "device-other", kind: .headless, isGuest: false, scope: .control,
            signingPublicKey: rig.remote.signingPublicKey)
        #expect(await rig.admits(good, facts: other) == .executorNotAllowed)
        #expect(await rig.admits(good, facts: rig.remoteFacts(isGuest: true)) == .executorNotAllowed)

        let unsignedLines = rig.log.lines.filter { $0.hasSuffix("reason unsigned") }
        #expect(unsignedLines.count == 6)
        #expect(unsignedLines.allSatisfy { $0.hasPrefix("vault: executor 7e1c0a55 refused ") })
    }

    @Test("X1: a record with a tier that is not A, B or C is refused even when its signature is made")
    func x1BadTier() async throws {
        let rig = Rig()
        var odd = record(id: uuid(1), host: Rig.remoteID)
        odd.tier = "Z"
        // P1 refuses to sign it, so a hand-made signature is the only way such a record exists.
        odd.signature = Data(repeating: 7, count: 64)
        #expect(await rig.admits(odd, facts: rig.remoteFacts(), allowsFake: true) == .executorNotAllowed)
        #expect(rig.log.lines == ["vault: executor 7e1c0a55 refused reason unsigned"])
    }

    @Test("X1: Self's own record verifies by what this registry signed, with or without facts")
    func x1Self() async throws {
        let rig = Rig()
        var fake = record(id: uuid(1), executorClass: VaultExecutorRegistry.fakeClass)
        fake.workspaceID = nil
        let signed = try await rig.registry.register(StubExecutor(announced: fake))
        #expect(await rig.admits(signed, facts: nil, allowsFake: true) == nil)
        #expect(await rig.admits(signed, facts: rig.selfFacts, allowsFake: true) == nil)

        // The same record signed by anything else does not pass without facts.
        let foreignSigned = try record(
            id: uuid(2), executorClass: VaultExecutorRegistry.fakeClass, host: Rig.selfID
        ).signed(with: DeviceIdentity().sign)
        #expect(await rig.admits(foreignSigned, facts: nil, allowsFake: true) == .executorNotAllowed)
        #expect(await rig.admits(foreignSigned, facts: rig.selfFacts, allowsFake: true) == .executorNotAllowed)

        // A record that names Self but differs from the registered one is not Self's.
        var changed = signed
        changed.version = 9
        #expect(await rig.admits(changed, facts: nil, allowsFake: true) == .executorNotAllowed)
    }

    // MARK: X2

    @Test("X2: Nucleic's classes are admitted on Self when Self is a Mac, and on a trusted Mac")
    func x2() async throws {
        for executorClass in [VaultExecutorRegistry.macOSGuestClass, VaultExecutorRegistry.linuxGuestClass] {
            let mac = Rig(selfIsMac: true)
            let onSelf = try await mac.registry.register(
                StubExecutor(announced: record(id: uuid(1), executorClass: executorClass)))
            #expect(await mac.admits(onSelf, facts: mac.selfFacts) == nil)
            #expect(await mac.admits(onSelf, facts: nil) == nil)

            let daemon = Rig(selfIsMac: false)
            let onDaemon = try await daemon.registry.register(
                StubExecutor(announced: record(id: uuid(1), executorClass: executorClass)))
            #expect(await daemon.admits(onDaemon, facts: daemon.selfFacts) == .executorNotAllowed)
            #expect(daemon.log.lines.last == "vault: executor 7e1c0a55 refused reason notAdmitted")

            let remote = try daemon.remoteRecord(id: uuid(2), executorClass: executorClass)
            #expect(await daemon.admits(remote, facts: daemon.remoteFacts(), trustedMac: true) == nil)
            #expect(await daemon.admits(remote, facts: daemon.remoteFacts(), trustedMac: false) == .executorNotAllowed)
            // A trusted Mac still has to verify (X1): a guest host or a bad signature is refused.
            #expect(
                await daemon.admits(remote, facts: daemon.remoteFacts(isGuest: true), trustedMac: true)
                    == .executorNotAllowed)
        }
    }

    @Test("X2 falls through to X4: an untrusted host's Nucleic class is admitted by fingerprint")
    func x2FallsThrough() async throws {
        let rig = Rig()
        let remote = try rig.remoteRecord(id: uuid(1), executorClass: VaultExecutorRegistry.macOSGuestClass)
        #expect(await rig.admits(remote, facts: rig.remoteFacts()) == .executorNotAllowed)
        try await rig.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        #expect(await rig.admits(remote, facts: rig.remoteFacts()) == nil)
    }

    // MARK: X3

    @Test("X3: the fake class is admitted only where the broker allows fakes")
    func x3() async throws {
        let rig = Rig()
        let fake = try rig.remoteRecord(id: uuid(1), executorClass: VaultExecutorRegistry.fakeClass)
        #expect(await rig.admits(fake, facts: rig.remoteFacts(), allowsFake: false) == .executorNotAllowed)
        #expect(rig.log.lines.last == "vault: executor 7e1c0a55 refused reason fakeNotAllowed")
        #expect(await rig.admits(fake, facts: rig.remoteFacts(), allowsFake: true) == nil)
        // Admission by fingerprint does not let the fake into production.
        try await rig.registry.admit(uuid(1), fingerprint: fake.fingerprint)
        #expect(await rig.admits(fake, facts: rig.remoteFacts(), allowsFake: false) == .executorNotAllowed)
        // Allowing fakes does not skip X1.
        var tampered = fake
        tampered.version = 5
        #expect(await rig.admits(tampered, facts: rig.remoteFacts(), allowsFake: true) == .executorNotAllowed)
    }

    // MARK: X4

    @Test("X4: any other class needs its executor ID admitted with its fingerprint")
    func x4() async throws {
        let rig = Rig()
        let remote = try rig.remoteRecord(id: uuid(1))
        #expect(await rig.admits(remote, facts: rig.remoteFacts()) == .executorNotAllowed)
        #expect(await rig.registry.awaitingAdmission() == [remote])
        #expect(rig.log.lines.last == "vault: executor 7e1c0a55 refused reason notAdmitted")

        try await rig.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        #expect(await rig.registry.awaitingAdmission().isEmpty)
        #expect(await rig.admits(remote, facts: rig.remoteFacts()) == nil)
        #expect(rig.log.lines.last == "vault: executor 7e1c0a55 admitted fingerprint \(remote.fingerprint.prefix(8))")

        // The same ID with other keys has another fingerprint: not admitted.
        let rekeyed = try rig.remoteRecord(id: uuid(1), keys: VaultExecutorKeys())
        #expect(await rig.admits(rekeyed, facts: rig.remoteFacts()) == .executorNotAllowed)
        #expect(await rig.registry.awaitingAdmission() == [rekeyed])
        // Another executor is not admitted by the first one's admission.
        let sibling = try rig.remoteRecord(id: uuid(2))
        #expect(await rig.admits(sibling, facts: rig.remoteFacts()) == .executorNotAllowed)
    }

    @Test("X4: an admission is kept in the store, so a new registry on it admits")
    func x4Persists() async throws {
        let store = VaultCountingSecretStore()
        let first = Rig(store: store)
        let remote = try first.remoteRecord(id: uuid(1))
        try await first.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        let second = Rig(store: store)
        // The record is signed by the first rig's remote host, so its facts (its pinned key) are the ones to present.
        #expect(await second.admits(remote, facts: first.remoteFacts()) == nil)
        #expect(store.raw(account: VaultLocalStateKey.executor(uuid(1))) == Data(remote.fingerprint.utf8))
    }

    @Test("admit and revoke refuse a malformed ID, and admit a malformed fingerprint")
    func admitValidation() async throws {
        let rig = Rig()
        let fingerprint = String(repeating: "a", count: 32)
        for id in ["", "not-a-uuid", uuid(1).uppercased(), "revoked." + uuid(1), uuid(1) + ".x"] {
            await #expect(throws: VaultExecutorRegistryError.invalidExecutorID) {
                try await rig.registry.admit(id, fingerprint: fingerprint)
            }
            await #expect(throws: VaultExecutorRegistryError.invalidExecutorID) {
                try await rig.registry.revoke(id)
            }
        }
        for bad in ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
            String(repeating: "A", count: 32), String(repeating: "g", count: 32)]
        {
            await #expect(throws: VaultExecutorRegistryError.invalidFingerprint) {
                try await rig.registry.admit(uuid(1), fingerprint: bad)
            }
        }
        #expect(rig.store.writes == 0)
    }

    // MARK: X5

    @Test("X5: a revoked executor is never admitted, whatever X2 to X4 say")
    func x5() async throws {
        let rig = Rig(selfIsMac: true)
        // X2 would admit it (a Mac's own guest executor), X3 and X4 would as well.
        let guest = try await rig.registry.register(
            StubExecutor(announced: record(id: uuid(1), executorClass: VaultExecutorRegistry.macOSGuestClass)))
        let fake = try await rig.registry.register(
            StubExecutor(announced: record(id: uuid(2), executorClass: VaultExecutorRegistry.fakeClass)))
        let vendor = try await rig.registry.register(StubExecutor(announced: record(id: uuid(3))))
        try await rig.registry.admit(uuid(3), fingerprint: vendor.fingerprint)
        for signed in [guest, fake, vendor] {
            #expect(await rig.admits(signed, facts: rig.selfFacts, trustedMac: true, allowsFake: true) == nil)
        }
        for id in [uuid(1), uuid(2), uuid(3)] { try await rig.registry.revoke(id) }
        for signed in [guest, fake, vendor] {
            #expect(await rig.admits(signed, facts: rig.selfFacts, trustedMac: true, allowsFake: true) == .executorNotAllowed)
        }
        #expect(rig.log.lines.filter { $0.hasSuffix("reason revoked") }.count == 3)
        #expect(rig.log.lines.contains("vault: executor 7e1c0a55 revoked"))
    }

    @Test("X5: revocation is final: it survives a new registry, blocks admit, and blocks registering")
    func x5Final() async throws {
        let store = VaultCountingSecretStore()
        let first = Rig(store: store)
        try await first.registry.revoke(uuid(1))
        let second = Rig(store: store)
        let remote = try second.remoteRecord(id: uuid(1))
        #expect(await second.admits(remote, facts: second.remoteFacts()) == .executorNotAllowed)
        #expect(second.log.lines.last == "vault: executor 7e1c0a55 refused reason revoked")
        await #expect(throws: VaultExecutorRegistryError.revoked) {
            try await second.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        }
        await #expect(throws: VaultExecutorRegistryError.revoked) {
            _ = try await second.registry.register(StubExecutor(announced: record(id: uuid(1))))
        }
        // An admission written before the revocation does not apply after it.
        let third = Rig(store: store)
        store.seed(account: VaultLocalStateKey.executor(uuid(1)), data: Data(remote.fingerprint.utf8))
        #expect(await third.admits(remote, facts: third.remoteFacts()) == .executorNotAllowed)
    }

    @Test("X5: revoking an executor that is registered here leaves it registered")
    func x5LocalStaysRegistered() async throws {
        let rig = Rig()
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1))))
        try await rig.registry.revoke(uuid(1))
        #expect(await rig.registry.local(uuid(1)) != nil)
        #expect(await rig.registry.localRecords(workspaceID: nil).count == 1)
    }

    // MARK: A store that fails

    @Test("a store that cannot be read refuses, even where X2 would admit")
    func storeReadFailure() async throws {
        let rig = Rig(selfIsMac: true)
        let guest = try await rig.registry.register(
            StubExecutor(announced: record(id: uuid(1), executorClass: VaultExecutorRegistry.macOSGuestClass)))
        #expect(await rig.admits(guest, facts: rig.selfFacts) == nil)
        rig.store.failReads = true
        #expect(await rig.admits(guest, facts: rig.selfFacts) == .executorNotAllowed)
        #expect(rig.log.lines.last == "vault: executor 7e1c0a55 refused reason notAdmitted")
        await #expect(throws: VaultExecutorRegistryError.storeFailed) {
            _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(2))))
        }
        await #expect(throws: VaultExecutorRegistryError.storeFailed) {
            try await rig.registry.admit(uuid(1), fingerprint: guest.fingerprint)
        }
    }

    @Test("a store that cannot be written reports it and admits nothing")
    func storeWriteFailure() async throws {
        let rig = Rig()
        let remote = try rig.remoteRecord(id: uuid(1))
        rig.store.failWrites = true
        await #expect(throws: VaultExecutorRegistryError.storeFailed) {
            try await rig.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        }
        await #expect(throws: VaultExecutorRegistryError.storeFailed) {
            try await rig.registry.revoke(uuid(1))
        }
        #expect(await rig.admits(remote, facts: rig.remoteFacts()) == .executorNotAllowed)
        #expect(!rig.log.lines.contains { $0.contains("admitted") || $0.hasSuffix(" revoked") })
    }

    // MARK: The grant half

    @Test("the grant check decides as the evaluator's step 5 does, over every combination")
    func grantParity() {
        let id = uuid(1)
        let tiers = ["A", "B", "C"]
        let lists: [[String]] = [[], ["vendor.agent"], [id], ["other.class"], ["other.class", "vendor.agent"]]
        let devices: [[String]] = [[], [Rig.remoteID], ["device-elsewhere"], ["device-elsewhere", Rig.remoteID]]
        for executorTier in tiers {
            for minTier in VaultGrant.Tier.allCases {
                for executors in lists {
                    for allowed in devices {
                        let grant = VaultGrant(
                            mode: .perUse, devices: allowed, executors: executors, minTier: minTier)
                        let candidate = record(id: id, tier: executorTier, host: Rig.remoteID)
                        let evaluator = VaultGrantEvaluator.evaluate(
                            grant: grant, limits: VaultLimits(), grantLease: nil,
                            context: VaultFillContext(
                                now: Date(timeIntervalSince1970: 1_800_000_000), brokerDeviceID: Rig.selfID,
                                executor: VaultExecutorIdentity(
                                    id: id, executorClass: "vendor.agent",
                                    tier: VaultGrant.Tier(rawValue: executorTier) ?? .C, hostDeviceID: Rig.remoteID)))
                        let mine = VaultExecutorRegistry.grantAllows(candidate, grant: grant)
                        switch evaluator {
                        case .requiresApproval: #expect(mine == nil)
                        case .refuse(let code): #expect(mine == VaultFillRefusal(code))
                        case .allowStanding: Issue.record("a per-use grant cannot allow standing")
                        }
                    }
                }
            }
        }
    }

    @Test("admission against a grant: table X first, then the grant")
    func admitsAgainstGrant() async throws {
        let rig = Rig()
        let remote = try rig.remoteRecord(id: uuid(1), tier: "C")
        let grant = VaultGrant(mode: .standing, devices: [Rig.remoteID], executors: ["vendor.agent"], minTier: .B)
        // Not admitted by X4 yet: that refusal comes first.
        #expect(
            await rig.registry.admits(
                remote, hostFacts: rig.remoteFacts(), hostTrustedMac: false, allowsFake: false, grant: grant)
                == .executorNotAllowed)
        try await rig.registry.admit(uuid(1), fingerprint: remote.fingerprint)
        // Admitted, but tier C is weaker than minTier B.
        #expect(
            await rig.registry.admits(
                remote, hostFacts: rig.remoteFacts(), hostTrustedMac: false, allowsFake: false, grant: grant)
                == .executorNotAllowed)
        var weaker = grant
        weaker.minTier = .C
        #expect(
            await rig.registry.admits(
                remote, hostFacts: rig.remoteFacts(), hostTrustedMac: false, allowsFake: false, grant: weaker)
                == nil)
        // The executor's ID, not its class, may be what the grant lists.
        var byID = weaker
        byID.executors = [uuid(1)]
        #expect(
            await rig.registry.admits(
                remote, hostFacts: rig.remoteFacts(), hostTrustedMac: false, allowsFake: false, grant: byID)
                == nil)
        // A host the grant does not list.
        var elsewhere = weaker
        elsewhere.devices = ["device-elsewhere"]
        #expect(
            await rig.registry.admits(
                remote, hostFacts: rig.remoteFacts(), hostTrustedMac: false, allowsFake: false, grant: elsewhere)
                == .executorNotAllowed)
    }

    // MARK: The transport for Self

    @Test("as a transport: records for Self's own host only, and the host of a workspace")
    func transportRecords() async throws {
        let rig = Rig()
        let a = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1), workspace: "workspace-a")))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(2), workspace: "workspace-b")))
        let transport: any VaultExecutorTransport = rig.registry
        #expect(await transport.executors(on: Rig.selfID, workspaceID: "workspace-a") == [a])
        #expect(await transport.executors(on: Rig.selfID, workspaceID: nil).count == 2)
        #expect(await transport.executors(on: Rig.remoteID, workspaceID: nil).isEmpty)
        #expect(await transport.hostFor(workspaceID: "workspace-a") == Rig.selfID)
        #expect(await transport.hostFor(workspaceID: "workspace-z") == nil)
        // An unbound executor makes every workspace reachable on this host.
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(3), workspace: nil)))
        #expect(await transport.hostFor(workspaceID: "workspace-z") == Rig.selfID)
    }

    @Test("as a transport: list, attest, fill and cancel reach the local executor; an unknown one is refused")
    func transportSend() async throws {
        let rig = Rig()
        let stub = StubExecutor(announced: record(id: uuid(1)))
        let signed = try await rig.registry.register(stub)
        let nonce = Data(repeating: 9, count: 16)
        let target = VaultFillTarget(workspaceID: "workspace-a")

        #expect(await rig.registry.send(.listExecutors(workspaceID: nil), to: Rig.selfID) == .executors([signed]))

        let attested = await rig.registry.send(
            .attest(VaultAttestRequest(executorID: uuid(1), nonce: nonce, target: target)), to: Rig.selfID)
        guard case .attestation(let attestation)? = attested else {
            Issue.record("attest was not answered with an attestation")
            return
        }
        #expect(attestation.nonce == nonce && attestation.executorID == uuid(1))

        let refused = await rig.registry.send(
            .attest(
                VaultAttestRequest(
                    executorID: uuid(1), nonce: nonce, target: VaultFillTarget(workspaceID: "workspace-a", ref: "unresolvable"))),
            to: Rig.selfID)
        guard case .refused(let refusedNonce, let reason)? = refused else {
            Issue.record("a failed attest was not answered with refused")
            return
        }
        #expect(refusedNonce == nonce)
        #expect(reason.count <= 64 && !reason.unicodeScalars.contains { $0.value < 0x20 })
        #expect(reason.hasPrefix("badreason"))

        let request = VaultFillRequest(
            executorID: uuid(1), nonce: nonce, attestationDigest: Data(repeating: 2, count: 32),
            entryID: uuid(5), entryVersion: 1, fields: [.password],
            box: SealedCredentialBox(ephemeralPublicKey: Data(repeating: 3, count: 32), ciphertext: Data(repeating: 4, count: 40)),
            submit: false)
        guard case .receipt(let receipt)? = await rig.registry.send(.fill(request), to: Rig.selfID) else {
            Issue.record("fill was not answered with a receipt")
            return
        }
        #expect(receipt.nonce == nonce && receipt.outcome == "stub")
        #expect(stub.calls.fills == 1)

        #expect(await rig.registry.send(.cancel(executorID: uuid(1), nonce: nonce), to: Rig.selfID) == nil)
        #expect(stub.calls.cancels == [nonce])

        // An executor that is not here, and a host that is not this one.
        let stranger = await rig.registry.send(
            .attest(VaultAttestRequest(executorID: uuid(7), nonce: nonce, target: target)), to: Rig.selfID)
        #expect(stranger == .refused(nonce: nonce, reason: "unknownExecutor"))
        let strangerFill = await rig.registry.send(
            .fill(VaultFillRequest(
                executorID: uuid(7), nonce: nonce, attestationDigest: request.attestationDigest, entryID: uuid(5),
                entryVersion: 1, fields: [.password], box: request.box, submit: false)),
            to: Rig.selfID)
        #expect(strangerFill == .refused(nonce: nonce, reason: "unknownExecutor"))
        #expect(await rig.registry.send(.listExecutors(workspaceID: nil), to: Rig.remoteID) == nil)
        #expect(stub.calls.fills == 1)
    }

    // MARK: The list answer is bounded by the message, not by an error

    /// Text of exactly 256 UTF-8 bytes (the cap of every string on the wire), starting with `tag`.
    private static func capped(_ tag: String) -> String {
        tag + String(repeating: "x", count: 256 - tag.utf8.count)
    }

    /// A registry on a host whose ID is at the string cap, so every record it signs is worst case.
    private static func worstCaseRegistry() -> (VaultExecutorRegistry, hostID: String, DeviceIdentity) {
        let identity = DeviceIdentity()
        let hostID = capped("device-host-")
        let registry = VaultExecutorRegistry(
            selfDeviceID: hostID, selfIsMac: false, store: VaultLocalStore(store: VaultCountingSecretStore()),
            sign: { try identity.sign($0) })
        return (registry, hostID, identity)
    }

    private static func listed(
        _ registry: VaultExecutorRegistry, workspace: String?, on hostID: String
    ) async -> [VaultExecutorRecord]? {
        guard case .executors(let records)? = await registry.send(.listExecutors(workspaceID: workspace), to: hostID)
        else { return nil }
        return records
    }

    @Test("64 records at the string cap do not fit one message: the list is partial, in ID order, and never refused")
    func listIsPartialWhenRecordsDoNotFit() async throws {
        let (registry, hostID, identity) = Self.worstCaseRegistry()
        let workspace = Self.capped("workspace-")
        for n in 1...64 {
            _ = try await registry.register(StubExecutor(announced: record(
                id: uuid(n), executorClass: Self.capped("class-\(n)-"), workspace: workspace)))
        }
        let all = await registry.localRecords(workspaceID: nil)
        #expect(all.count == 64)
        // The whole of it is over the message cap: it is the size, not the count, that bounds the answer.
        #expect(throwsAnError { _ = try VaultFillOutput.executors(all).encodedMessage() })

        for name in [nil, workspace] {
            let answer = await Self.listed(registry, workspace: name, on: hostID)
            let listed = try #require(answer, "the answer was not an `executors` message (workspace \(name == nil ? "none" : "named"))")
            #expect(!listed.isEmpty && listed.count < 64)
            // The longest prefix of the stable order (ascending executor ID) that fits one message.
            #expect(listed.map(\.executorID) == (1...listed.count).map(uuid))
            let message = try VaultFillOutput.executors(listed).encodedMessage()
            #expect(message.count <= VaultFillChannel.maximumMessageBytes)
            #expect(throwsAnError {
                _ = try VaultFillOutput.executors(Array(all.prefix(listed.count + 1))).encodedMessage()
            })
            // What the other side reads is what was sent, and every record still verifies.
            #expect(VaultFillOutput.decode(message: message) == .executors(listed))
            #expect(listed.allSatisfy { $0.verify(hostSigningPublicKey: identity.signingPublicKey) })
            // The same registry answers the same partial list again.
            #expect(await Self.listed(registry, workspace: name, on: hostID) == listed)
        }
    }

    @Test("with a workspace named, its records come first; without one, the order is by ID")
    func listOrdersTheNamedWorkspaceFirst() async throws {
        let (registry, hostID, _) = Self.worstCaseRegistry()
        let named = Self.capped("workspace-a-")
        let other = Self.capped("workspace-b-")
        // IDs 1 to 6 are unbound or another workspace's, which sort before the named workspace's 7 to 46.
        for n in 1...6 {
            _ = try await registry.register(StubExecutor(announced: record(
                id: uuid(n), executorClass: Self.capped("class-\(n)-"), workspace: n.isMultiple(of: 2) ? nil : other)))
        }
        for n in 7...46 {
            _ = try await registry.register(StubExecutor(announced: record(
                id: uuid(n), executorClass: Self.capped("class-\(n)-"), workspace: named)))
        }
        let forNamed = try #require(await Self.listed(registry, workspace: named, on: hostID))
        #expect(forNamed.count > 1 && forNamed.count < 40)
        // The named workspace's records first (7, 8, 9, ...); the unbound ones would follow all of them, past the cap.
        #expect(forNamed.map(\.executorID) == (7..<(7 + forNamed.count)).map(uuid))
        #expect(forNamed.allSatisfy { $0.workspaceID == named })

        // Without a workspace the same registry lists from the lowest ID.
        let unnamed = try #require(await Self.listed(registry, workspace: nil, on: hostID))
        #expect(unnamed.map(\.executorID) == (1...unnamed.count).map(uuid))
        #expect(unnamed.first?.executorID == uuid(1))
    }

    @Test("when everything fits, the answer is every record: the named workspace's first, then the unbound, by ID")
    func listWhenEverythingFits() async throws {
        let rig = Rig()
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(1), workspace: nil)))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(2), workspace: "workspace-a")))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(3), workspace: "workspace-a")))
        _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(4), workspace: "workspace-b")))
        let forA = try #require(await Self.listed(rig.registry, workspace: "workspace-a", on: Rig.selfID))
        #expect(forA.map(\.executorID) == [uuid(2), uuid(3), uuid(1)])
        let forNone = try #require(await Self.listed(rig.registry, workspace: nil, on: Rig.selfID))
        #expect(forNone.map(\.executorID) == [uuid(1), uuid(2), uuid(3), uuid(4)])
        let forZ = try #require(await Self.listed(rig.registry, workspace: "workspace-z", on: Rig.selfID))
        #expect(forZ.map(\.executorID) == [uuid(1)])
    }

    @Test("seventy small records: at most 64 are listed, in ID order, and the message fits")
    func listIsCappedByCount() async throws {
        let rig = Rig()
        for n in 1...70 {
            _ = try await rig.registry.register(StubExecutor(announced: record(id: uuid(n), executorClass: "c", workspace: nil)))
        }
        let listed = try #require(await Self.listed(rig.registry, workspace: nil, on: Rig.selfID))
        #expect(listed.count <= VaultExecutorRegistry.maximumListedRecords)
        #expect(!listed.isEmpty)
        #expect(listed.map(\.executorID) == (1...listed.count).map(uuid))
        let message = try VaultFillOutput.executors(listed).encodedMessage()
        #expect(message.count <= VaultFillChannel.maximumMessageBytes)
    }

    // MARK: Keys and log lines

    @Test("the store keys are the plan's, and distinct for an executor and a revoked one")
    func storeKeys() {
        let id = uuid(1)
        #expect(VaultLocalStateKey.executor(id) == "hydrangea.vault.local.executor." + id)
        #expect(VaultLocalStateKey.executorRevoked(id) == "hydrangea.vault.local.executor.revoked." + id)
        #expect(VaultLocalStateKey.executor(id) != VaultLocalStateKey.executorRevoked(id))
        #expect(VaultLocalStateKey.executor(id).hasPrefix(VaultLocalStateKey.prefix))
        #expect(!VaultLocalStateKey.executor(id).hasPrefix(VaultStorage.entryAccountPrefix))
    }

    @Test("no log line carries a key, a fingerprint in full, or more than eight characters of an ID")
    func logLines() async throws {
        let rig = Rig(selfIsMac: true)
        let keys = VaultExecutorKeys()
        let signed = try await rig.registry.register(
            StubExecutor(announced: record(id: uuid(1), executorClass: VaultExecutorRegistry.macOSGuestClass, keys: keys)))
        let remote = try rig.remoteRecord(id: uuid(2))
        _ = await rig.admits(remote, facts: rig.remoteFacts())
        try await rig.registry.admit(uuid(2), fingerprint: remote.fingerprint)
        try await rig.registry.revoke(uuid(2))
        _ = await rig.admits(remote, facts: nil)
        await rig.registry.unregister(uuid(1))

        let lines = rig.log.lines
        #expect(lines.count >= 6)
        for line in lines {
            #expect(line.hasPrefix("vault: executor "))
            for secret in [hex(keys.signingPublicKey), hex(keys.sealingPublicKey), keys.signingPublicKey.base64EncodedString(), signed.fingerprint, remote.fingerprint] {
                #expect(!line.contains(secret))
            }
            #expect(!line.contains(uuid(1)) && !line.contains(uuid(2)))
        }
        #expect(lines.contains("vault: executor 7e1c0a55 registered class nucleic.macos-guest-ax tier B"))
        #expect(lines.contains("vault: executor 7e1c0a55 unregistered"))
    }
}
