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

// MARK: - Registry: local executors

@Suite("vault executor registry")
struct VaultExecutorRegistryTests {
    // MARK: Registering, replacing, removing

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

    // MARK: X3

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

    // MARK: X5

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

    // MARK: A store that fails

    // MARK: The grant half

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

    // MARK: Keys and log lines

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
