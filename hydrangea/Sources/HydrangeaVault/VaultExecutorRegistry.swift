import Foundation
import HydrangeaProtocol

// The executor registry (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Executor-facing contract" step 1,
// §6.2.3 table X, §6.2.4 P4, §6.2.6 L3-10 to L3-12).
//
// It does two jobs. For executors that run on this device it is the host's registry: registering one signs its record
// with this device's identity (X1) and serves the record to brokers here and, through P6's fill view, to brokers on
// other devices; it is also the `VaultExecutorTransport` for Self. For a record learned from another host it applies
// table X (`admits`): who may receive sealed fields. Its answer is a refusal from `VaultFillRefusal`, always
// `executorNotAllowed`, with the reason in the log line.
//
// Admission is local state: V4's `vault executors approve` and V7's sheet call `admit(_:fingerprint:)` after a person
// compared the fingerprint; `revoke(_:)` is final. Both are device-local items under `VaultLocalStateKey.executor(_:)`
// and `.executorRevoked(_:)`, never replicated.
//
// Nothing here reads, logs or stores a secret, a seed, a filled value or key material: it handles public records, public
// fingerprints and the executor's own (opaque) calls. A store that cannot be read fails closed: nothing is admitted.
//
// Attestation age is the broker's, measured from its own send to the answer's arrival (table B, B5). The registry takes
// no part in freshness and looks at no timestamp.

package enum VaultExecutorRegistryError: Error, Sendable, Equatable {
    /// The record the executor announced is malformed: a bad ID, class or tier, or a key that is not 32 bytes.
    case invalidRecord
    /// The record names another device as its host.
    case hostMismatch
    /// `register` for an ID that is already registered (use `replace`, or `unregister` first).
    case alreadyRegistered
    /// `replace` for an ID that is not registered.
    case notRegistered
    /// `replace` with a record whose `version` is not greater than the registered one's.
    case staleVersion
    /// The ID was revoked on this device (X5): it never registers, is never admitted.
    case revoked
    case invalidExecutorID
    /// Not 32 lowercase hexadecimal characters (`VaultExecutorRecord.fingerprint`).
    case invalidFingerprint
    case signingFailed
    /// The local store could not be read or written.
    case storeFailed
}

package actor VaultExecutorRegistry {
    /// Class of the conformance fake (X3): admitted only where the broker allows fakes.
    package static let fakeClass = "hydrangea.fake"
    /// Nucleic's own classes (X2): admitted when the host is Self on a Mac or a trusted Mac.
    package static let macOSGuestClass = "nucleic.macos-guest-ax"
    package static let linuxGuestClass = "nucleic.linux-guest-atspi"
    /// At most this many records answer a `listExecutors` (the wire's cap, P1); fewer when they do not fit one message
    /// (`VaultFillChannel.maximumMessageBytes`).
    package static let maximumListedRecords = 64
    /// At most this many records wait for admission in memory.
    package static let maximumAwaitingRecords = 64

    private struct Local {
        var executor: any HydrangeaVaultExecutor
        var record: VaultExecutorRecord
    }

    private let selfDeviceID: String
    private let selfIsMac: Bool
    private let store: VaultLocalStore
    private let sign: @Sendable (Data) throws -> Data
    private let log: @Sendable (String) -> Void
    private var locals: [String: Local] = [:]
    private var awaiting: [String: VaultExecutorRecord] = [:]

    /// - Parameters:
    ///   - selfDeviceID: this device's ID: the host of every executor registered here.
    ///   - selfIsMac: whether this device is a Mac (X2 for an executor on Self).
    ///   - store: where admitted and revoked executors are kept.
    ///   - sign: Ed25519 by this device's identity key (X1).
    ///   - log: one line per registration, refusal, admission and revocation (L3-10 to L3-12). Never a key, a
    ///     label, an origin or a secret.
    package init(
        selfDeviceID: String, selfIsMac: Bool, store: VaultLocalStore,
        sign: @escaping @Sendable (Data) throws -> Data,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.selfDeviceID = selfDeviceID
        self.selfIsMac = selfIsMac
        self.store = store
        self.sign = sign
        self.log = log
    }

    // MARK: Executors on this device

    /// Signs the record with this device's identity (X1) and serves it to brokers on this device and through the view.
    /// The executor's own `record` must be well formed and name this device (or none) as its host; its signature, if
    /// any, is replaced. An ID that is registered, or revoked, is refused: replacing is `replace(_:)`, explicit.
    package func register(_ executor: any HydrangeaVaultExecutor) async throws -> VaultExecutorRecord {
        let announced = await executor.record
        let signed = try prepared(announced)
        guard locals[signed.executorID] == nil else { throw VaultExecutorRegistryError.alreadyRegistered }
        try requireNotRevoked(signed.executorID)
        locals[signed.executorID] = Local(executor: executor, record: signed)
        log("vault: executor \(Self.short(signed.executorID)) registered class \(signed.executorClass) tier \(signed.tier)")
        return signed
    }

    /// Replaces the registered executor with this ID by `executor`, which must announce a greater `version`: the new
    /// record is signed and served in its place. A different key under the same ID changes the record's fingerprint,
    /// so an admission recorded for the old one (X4) no longer applies.
    package func replace(_ executor: any HydrangeaVaultExecutor) async throws -> VaultExecutorRecord {
        let announced = await executor.record
        let signed = try prepared(announced)
        guard let current = locals[signed.executorID] else { throw VaultExecutorRegistryError.notRegistered }
        guard signed.version > current.record.version else { throw VaultExecutorRegistryError.staleVersion }
        try requireNotRevoked(signed.executorID)
        locals[signed.executorID] = Local(executor: executor, record: signed)
        log("vault: executor \(Self.short(signed.executorID)) registered class \(signed.executorClass) tier \(signed.tier)")
        return signed
    }

    /// Removes the executor with this ID from this device. An unknown ID is ignored.
    package func unregister(_ executorID: String) async {
        guard locals.removeValue(forKey: executorID) != nil else { return }
        log("vault: executor \(Self.short(executorID)) unregistered")
    }

    package func local(_ executorID: String) -> (any HydrangeaVaultExecutor)? {
        locals[executorID]?.executor
    }

    /// The signed records of the executors on this device, sorted by ID. With a workspace: those bound to it and those
    /// bound to none (an executor with no `workspaceID` serves any workspace on this host).
    package func localRecords(workspaceID: String?) async -> [VaultExecutorRecord] {
        locals.values
            .map(\.record)
            .filter { record in
                guard let workspaceID, let bound = record.workspaceID else { return true }
                return bound == workspaceID
            }
            .sorted { $0.executorID < $1.executorID }
    }

    // MARK: Table X

    /// Table X for a record learned from another host (or from this one). nil when admitted; otherwise
    /// `executorNotAllowed`, with the reason in the log line (`unsigned`, `notAdmitted`, `revoked`, `fakeNotAllowed`).
    /// In order:
    /// - X1: the record verifies under the pinned signing key of its host, and the host is Self or a member
    ///   (`hostFacts`: this device's pin of `record.hostDeviceID`; for Self, this device's own facts, or none, in
    ///   which case the record must be the one this registry signed). Anything else is `unsigned`.
    /// - X5: revoked on this device is never admitted, whatever follows.
    /// - X3: class `hydrangea.fake` only when `allowsFake`.
    /// - X2: Nucleic's own classes when the host is Self on a Mac, or `hostTrustedMac` (rule K, the caller's
    ///   `vaultTrustsMacKind`).
    /// - X4: any other record only when its executor ID was admitted here with this record's fingerprint.
    ///
    /// A store that cannot be read refuses (`notAdmitted`). A record refused at X4 is listed in
    /// `awaitingAdmission()`.
    package func admits(
        _ record: VaultExecutorRecord, hostFacts: VaultDeviceFacts?, hostTrustedMac: Bool,
        allowsFake: Bool
    ) -> VaultFillRefusal? {
        let hostIsSelf = record.hostDeviceID == selfDeviceID

        // X1
        guard Self.isLowercaseUUID(record.executorID), VaultGrant.Tier(rawValue: record.tier) != nil,
            hostVerifies(record, hostFacts: hostFacts, hostIsSelf: hostIsSelf)
        else { return refuse(record, "unsigned") }

        // X5
        do {
            if try store.readItem(VaultLocalStateKey.executorRevoked(record.executorID)) != nil {
                return refuse(record, "revoked")
            }
        } catch {
            return refuse(record, "notAdmitted")
        }

        // X3
        if record.executorClass == Self.fakeClass {
            return allowsFake ? nil : refuse(record, "fakeNotAllowed")
        }

        // X2
        if record.executorClass == Self.macOSGuestClass || record.executorClass == Self.linuxGuestClass,
            (hostIsSelf && selfIsMac) || hostTrustedMac
        {
            return nil
        }

        // X4 (and X2's fall-through)
        do {
            if let admitted = try store.readItem(VaultLocalStateKey.executor(record.executorID)),
                admitted == Data(record.fingerprint.utf8)
            {
                awaiting.removeValue(forKey: record.executorID)
                return nil
            }
        } catch {
            return refuse(record, "notAdmitted")
        }
        if awaiting[record.executorID] != nil || awaiting.count < Self.maximumAwaitingRecords {
            awaiting[record.executorID] = record
        }
        return refuse(record, "notAdmitted")
    }

    /// Table X, then the entry's grant: step 5 of the broker's decision (`VaultGrantEvaluator.evaluate`): the
    /// executor's class or ID is in `grant.executors`, its host is in `grant.devices`, and its tier is not weaker than
    /// `grant.minTier`. nil when both admit.
    package func admits(
        _ record: VaultExecutorRecord, hostFacts: VaultDeviceFacts?, hostTrustedMac: Bool,
        allowsFake: Bool, grant: VaultGrant
    ) -> VaultFillRefusal? {
        if let refusal = admits(
            record, hostFacts: hostFacts, hostTrustedMac: hostTrustedMac, allowsFake: allowsFake)
        {
            return refusal
        }
        return Self.grantAllows(record, grant: grant)
    }

    /// The grant half of admission, as `VaultGrantEvaluator.evaluate` decides it (its step 5): `executorNotAllowed` when
    /// neither the class nor the ID is listed, the host is not in `grant.devices`, or the tier is weaker than
    /// `minTier` (or is not a tier); nil otherwise.
    package static func grantAllows(_ record: VaultExecutorRecord, grant: VaultGrant) -> VaultFillRefusal? {
        guard grant.executors.contains(record.executorClass) || grant.executors.contains(record.executorID),
            grant.devices.contains(record.hostDeviceID),
            let tier = VaultGrant.Tier(rawValue: record.tier), tier <= grant.minTier
        else { return .executorNotAllowed }
        return nil
    }

    /// Records refused at X4 and not admitted or revoked since, sorted by ID: what V4's `vault executors` and V7's
    /// sheet list as awaiting admission. In memory only, at most `maximumAwaitingRecords`.
    package func awaitingAdmission() -> [VaultExecutorRecord] {
        awaiting.values.sorted { $0.executorID < $1.executorID }
    }

    /// X4: records that `executorID` is admitted with this fingerprint (`VaultExecutorRecord.fingerprint`), which a
    /// person has compared. A record of that ID with another key has another fingerprint and is not admitted. Refuses
    /// an ID that is not a lowercase UUID, a fingerprint that is not 32 lowercase hexadecimal characters, and an ID
    /// revoked here. V4 and V7 call it.
    package func admit(_ executorID: String, fingerprint: String) throws {
        guard Self.isLowercaseUUID(executorID) else { throw VaultExecutorRegistryError.invalidExecutorID }
        guard Self.isFingerprintText(fingerprint) else { throw VaultExecutorRegistryError.invalidFingerprint }
        try requireNotRevoked(executorID)
        do {
            try store.writeItem(VaultLocalStateKey.executor(executorID), Data(fingerprint.utf8))
        } catch {
            throw VaultExecutorRegistryError.storeFailed
        }
        awaiting.removeValue(forKey: executorID)
        log("vault: executor \(Self.short(executorID)) admitted fingerprint \(fingerprint.prefix(8))")
    }

    /// X5: this device never admits `executorID` again, whatever X2 to X4 say. Final: no call undoes it, and an
    /// admission written earlier no longer applies. An executor of that ID on this device stays registered (other
    /// devices' brokers decide for themselves) and is refused by `admits`. V4 and V7 call it.
    package func revoke(_ executorID: String) throws {
        guard Self.isLowercaseUUID(executorID) else { throw VaultExecutorRegistryError.invalidExecutorID }
        do {
            try store.writeItem(VaultLocalStateKey.executorRevoked(executorID), Data("revoked".utf8))
        } catch {
            throw VaultExecutorRegistryError.storeFailed
        }
        awaiting.removeValue(forKey: executorID)
        log("vault: executor \(Self.short(executorID)) revoked")
    }

    // MARK: Helpers

    private func refuse(_ record: VaultExecutorRecord, _ reason: String) -> VaultFillRefusal {
        log("vault: executor \(Self.short(record.executorID)) refused reason \(reason)")
        return .executorNotAllowed
    }

    /// Whether `record` verifies under its host's pinned key, and the host is Self or a member.
    private func hostVerifies(
        _ record: VaultExecutorRecord, hostFacts: VaultDeviceFacts?, hostIsSelf: Bool
    ) -> Bool {
        let signedHere = hostIsSelf && locals[record.executorID]?.record == record
        guard let facts = hostFacts else { return signedHere }
        guard facts.deviceID == record.hostDeviceID, !facts.isGuest else { return false }
        guard let key = facts.signingPublicKey else { return signedHere }
        return record.verify(hostSigningPublicKey: key)
    }

    /// The announced record checked and signed with this device's identity.
    private func prepared(_ announced: VaultExecutorRecord) throws -> VaultExecutorRecord {
        guard Self.isLowercaseUUID(announced.executorID),
            !announced.executorClass.isEmpty, announced.executorClass.utf8.count <= 256,
            VaultGrant.Tier(rawValue: announced.tier) != nil,
            announced.signingKey.count == 32, announced.sealingKey.count == 32
        else { throw VaultExecutorRegistryError.invalidRecord }
        guard announced.hostDeviceID.isEmpty || announced.hostDeviceID == selfDeviceID else {
            throw VaultExecutorRegistryError.hostMismatch
        }
        var record = announced
        record.hostDeviceID = selfDeviceID
        record.signature = Data()
        do {
            return try record.signed(with: sign)
        } catch {
            throw VaultExecutorRegistryError.signingFailed
        }
    }

    private func requireNotRevoked(_ executorID: String) throws {
        let revoked: Bool
        do {
            revoked = try store.readItem(VaultLocalStateKey.executorRevoked(executorID)) != nil
        } catch {
            throw VaultExecutorRegistryError.storeFailed
        }
        if revoked { throw VaultExecutorRegistryError.revoked }
    }

    /// The first 8 characters of an ID, for log lines.
    private static func short(_ id: String) -> String { String(id.prefix(8)) }

    /// An executor ID is a lowercase UUID: it is part of a store account name, so nothing else is accepted (an ID
    /// of the form "revoked.<id>" could otherwise name another executor's item).
    private static func isLowercaseUUID(_ text: String) -> Bool {
        guard let id = UUID(uuidString: text) else { return false }
        return id.uuidString.lowercased() == text
    }

    private static func isFingerprintText(_ text: String) -> Bool {
        text.utf8.count == 32
            && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// An executor's error text, bounded for the wire: control characters dropped, at most 64 characters.
    fileprivate static func bounded(_ reason: String) -> String {
        var text = ""
        for scalar in reason.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F {
            text.unicodeScalars.append(scalar)
            if text.count >= 64 { break }
        }
        return text
    }

    fileprivate func localExecutor(named executorID: String) -> (any HydrangeaVaultExecutor)? {
        locals[executorID]?.executor
    }

    fileprivate func serves(workspaceID: String) -> Bool {
        locals.values.contains { $0.record.workspaceID == nil || $0.record.workspaceID == workspaceID }
    }

    fileprivate var selfID: String { selfDeviceID }
}

// MARK: - The transport for Self

/// The registry is the `VaultExecutorTransport` for executors on this device (P4); P6 implements the transport for a
/// remote host. A message for any other host has no answer (nil).
extension VaultExecutorRegistry: VaultExecutorTransport {
    package func executors(on hostDeviceID: String, workspaceID: String?) async -> [VaultExecutorRecord] {
        guard hostDeviceID == selfID else { return [] }
        return await localRecords(workspaceID: workspaceID)
    }

    package func hostFor(workspaceID: String) async -> String? {
        serves(workspaceID: workspaceID) ? selfID : nil
    }

    /// The records a `listExecutors` answer carries: the records of `localRecords(workspaceID:)` in a stable order,
    /// added one at a time while the whole `executors` message still encodes within
    /// `VaultFillChannel.maximumMessageBytes` and the count stays within `maximumListedRecords`. The order: with a
    /// workspace named, the records bound to that workspace first and then those bound to none; each group by executor
    /// ID, ascending. Without one, by executor ID, ascending. When not every record fits, the answer is the longest
    /// prefix of that order that does, so the same registry always answers the same partial list, and never an error: a
    /// message that cannot be encoded would make every executor on this host unreachable. Worst-case records (every
    /// string at its 256-byte cap) are about 1 KiB each, so a full list of them does not fit.
    private func listedRecords(workspaceID: String?) async -> [VaultExecutorRecord] {
        let all = await localRecords(workspaceID: workspaceID)
        let ordered: [VaultExecutorRecord]
        if let workspaceID {
            ordered = all.filter { $0.workspaceID == workspaceID } + all.filter { $0.workspaceID != workspaceID }
        } else {
            ordered = all
        }
        var listed: [VaultExecutorRecord] = []
        for record in ordered.prefix(Self.maximumListedRecords) {
            listed.append(record)
            guard (try? VaultFillOutput.executors(listed).encodedMessage()) != nil else {
                listed.removeLast()
                break
            }
        }
        return listed
    }

    /// `listExecutors` answers `executors` (a partial list when the records do not all fit one message, see
    /// `listedRecords`); `attest` answers the executor's attestation, or `refused` with the
    /// request's nonce and the executor's error text; `fill` answers its receipt; `cancel` has no answer (nil). An
    /// executor ID that is not registered here is `refused`, reason `unknownExecutor`. The sealed box in a `fill` is
    /// handed to the executor as it is: never opened, decoded or logged here.
    package func send(_ input: VaultFillInput, to hostDeviceID: String) async -> VaultFillOutput? {
        guard hostDeviceID == selfID else { return nil }
        switch input {
        case .listExecutors(let workspaceID):
            return .executors(await listedRecords(workspaceID: workspaceID))
        case .attest(let request):
            guard let executor = localExecutor(named: request.executorID) else {
                return .refused(nonce: request.nonce, reason: "unknownExecutor")
            }
            switch await executor.attest(request) {
            case .success(let attestation):
                return .attestation(attestation)
            case .failure(let error):
                return .refused(nonce: request.nonce, reason: Self.bounded(error.reason))
            }
        case .fill(let request):
            guard let executor = localExecutor(named: request.executorID) else {
                return .refused(nonce: request.nonce, reason: "unknownExecutor")
            }
            return .receipt(await executor.fill(request))
        case .cancel(let executorID, let nonce):
            if let executor = localExecutor(named: executorID) { await executor.cancel(nonce: nonce) }
            return nil
        }
    }
}
