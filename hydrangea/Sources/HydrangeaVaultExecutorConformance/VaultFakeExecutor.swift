import Foundation
import HydrangeaProtocol
import HydrangeaVault

// The fake executor (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.2.4 P4, class `hydrangea.fake`, table X3).
//
// A scripted executor for the broker's tests and the conformance suite's skeleton. It speaks the whole protocol with
// real keys: it signs its attestations and receipts, opens the sealed box with its own sealing key and the §3.4 AAD,
// re-attests, compares the element's fingerprint, and sets values into a page it holds in memory. What it attests is
// whatever its `VaultConformancePage` says, true or not, so a test can put a plain field, an unverified app or another
// origin in front of the broker and watch the broker refuse. It checks nothing a real surface would check beyond a
// minimal re-verify before the set.
//
// It can also violate the contract on purpose, one violation per `Fault`, so the suite can show a violation being
// caught. A fault is a test input, never a mode of operation. The fake is admitted only by a broker built with
// `allowsFakeExecutor` (X3) and never in production.
//
// Nothing the fake holds is reachable through its description, `dump` or `Mirror`, except under the two leak faults,
// which exist to show that the suite catches a leak.

public struct VaultFakeExecutor: HydrangeaVaultExecutor {
    /// The executor class (`VaultExecutorRegistry.fakeClass`, X3).
    package static let executorClass = "hydrangea.fake"

    /// A deliberate contract violation. Each is caught by exactly one conformance case (the case's name is beside it).
    package enum Fault: String, Sendable, CaseIterable {
        /// Announces a record with a tier that is not A, B or C (`record-signed-and-wellformed`).
        case malformedRecord
        /// Signs an attestation that names another nonce (`attestation-names-nonce-and-verifies`).
        case attestWrongNonce
        /// Returns an attestation whose signature does not verify (`attestation-names-nonce-and-verifies`).
        case attestBadSignature
        /// Answers every later attest with its first attestation (`attestation-reuse-refused`).
        case attestReplay
        /// Refuses (`executorFailed`) a fill that passed every check, at the point it would set
        /// (`fill-opens-with-sealing-key-and-aad`). An element that changed is still reported as changed.
        case refusesToSet
        /// Reports `filled` for a box it could not open (`fill-with-changed-binding-refused`).
        case claimsFilledOnOpenFailure
        /// Does not compare the element's fingerprint (`fill-element-changed`).
        case ignoresElementChange
        /// Ignores `cancel` (`cancel-before-fill-sets-nothing`).
        case ignoresCancel
        /// Sets and reports every field in the payload, not only the requested ones
        /// (`receipt-verifies-and-lists-only-fields-set`).
        case setsUnrequestedFields
        /// Signs a receipt and then damages the signature (`receipt-verifies-and-lists-only-fields-set`).
        case receiptBadSignature
        /// Puts the last value it opened into its description and mirror (`no-secret-in-descriptions-or-errors`).
        case leaksInDescription
        /// Puts the last value it opened into an error's reason (`no-secret-in-descriptions-or-errors`).
        case leaksInError
    }

    private let keys: VaultExecutorKeys
    private let announced: VaultExecutorRecord
    private let page: VaultConformancePage
    private let deviceID: String
    private let faults: Set<Fault>
    private let clock: @Sendable () -> UInt64
    private let state = State()

    /// - Parameters:
    ///   - hostDeviceID: the device the fake claims to run on (the record's host, the attestations' `deviceID`).
    ///   - page: what it attests and how a set behaves.
    ///   - faults: deliberate violations; none means the fake honours the contract.
    ///   - keys: fresh keys by default, generated here as a real executor generates its own where it runs.
    ///   - clock: stamps `atMilliseconds` on attestations and receipts. Informational: a test sets it ten minutes off
    ///     to show that the broker never compares it with its own clock.
    package init(
        hostDeviceID: String = "device-fake-host", executorID: UUID = UUID(),
        tier: VaultGrant.Tier = .B, workspaceID: String? = "workspace-fake",
        page: VaultConformancePage = .secureLogin, faults: Set<Fault> = [],
        keys: VaultExecutorKeys = VaultExecutorKeys(),
        clock: @escaping @Sendable () -> UInt64 = VaultFakeExecutor.wallClock
    ) {
        self.keys = keys
        self.page = page
        self.deviceID = hostDeviceID
        self.faults = faults
        self.clock = clock
        self.announced = VaultExecutorRecord(
            executorID: executorID.uuidString.lowercased(),
            executorClass: Self.executorClass,
            tier: faults.contains(.malformedRecord) ? "Z" : tier.rawValue,
            signingKey: keys.signingPublicKey,
            sealingKey: keys.sealingPublicKey,
            hostDeviceID: hostDeviceID,
            workspaceID: workspaceID,
            version: 1,
            signature: Data())
    }

    package static func wallClock() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    // MARK: HydrangeaVaultExecutor

    public var record: VaultExecutorRecord {
        get async { announced }
    }

    public func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError> {
        guard request.executorID == announced.executorID else { return failure("wrongExecutor") }
        guard request.nonce.count == 16 else { return failure("badNonce") }
        if let bound = announced.workspaceID, bound != request.target.workspaceID {
            return failure("unknownWorkspace")
        }
        guard request.target.ref == nil || request.target.ref == VaultConformancePage.elementRef else {
            return failure("unknownElement")
        }
        if faults.contains(.attestReplay), let first = state.firstAttestation() {
            return .success(first)
        }
        var attestation = makeAttestation(
            nonce: faults.contains(.attestWrongNonce) ? Data(repeating: 0xEE, count: 16) : request.nonce,
            workspaceID: request.target.workspaceID, generation: state.currentGeneration())
        do {
            attestation = try attestation.signed(with: keys.sign)
        } catch {
            return failure("signingFailed")
        }
        if faults.contains(.attestBadSignature) { attestation.signature = damaged(attestation.signature) }
        state.recordAttestation(attestation, for: request.nonce)
        return .success(attestation)
    }

    public func fill(_ request: VaultFillRequest) async -> VaultFillReceipt {
        receipt(for: request, performFill(request))
    }

    public func cancel(nonce: Data) async {
        if faults.contains(.ignoresCancel) { return }
        state.cancel(nonce)
    }

    // MARK: The fill

    private struct Outcome {
        var code: String
        var filled: [VaultFillField] = []
        var checks: [String] = []
        var watch: String?
    }

    private func performFill(_ request: VaultFillRequest) -> Outcome {
        let failed = Outcome(code: "executorFailed")
        guard request.executorID == announced.executorID, request.nonce.count == 16 else { return failed }
        // One attempt per nonce, and nothing after a cancel.
        guard state.beginFill(nonce: request.nonce, honouringCancel: !faults.contains(.ignoresCancel)) else {
            return failed
        }

        // Open the box with this executor's sealing key and the AAD of §3.4, built from the request exactly as received
        // (its fields and its `submit` too: a relay that changed either makes the box fail to open).
        guard let entryID = UUID(uuidString: request.entryID) else { return failed }
        let aad = VaultFillRequest.additionalData(
            nonce: request.nonce, attestationDigest: request.attestationDigest, entryID: entryID,
            version: request.entryVersion, fields: request.fields, submit: request.submit)
        guard let plaintext = keys.open(request.box, additionalData: aad),
            let payload = VaultFillPayloadCoding.payload(from: plaintext)
        else {
            if faults.contains(.claimsFilledOnOpenFailure) {
                return Outcome(code: "filled", filled: request.fields, checks: [], watch: "running")
            }
            return failed
        }
        state.remember(payload.password ?? payload.username ?? payload.totpCode)

        // The attestation it issued for this nonce, and the digest the broker names.
        guard let issued = state.attestation(for: request.nonce),
            let digest = try? issued.digest(), digest == request.attestationDigest
        else { return failed }

        // Re-attest and require the same element.
        if !faults.contains(.ignoresElementChange),
            makeAttestation(
                nonce: request.nonce, workspaceID: issued.workspaceID, generation: state.currentGeneration()
            ).elementFingerprint != issued.elementFingerprint
        {
            return Outcome(code: "elementChanged", checks: [])
        }

        // Which fields to set, and their values.
        var values: [(VaultFillField, String)] = []
        let wanted = faults.contains(.setsUnrequestedFields)
            ? [VaultFillField.username, .password, .totp] : request.fields
        for field in wanted where !values.contains(where: { $0.0 == field }) {
            guard let value = Self.value(of: field, in: payload) else {
                if faults.contains(.setsUnrequestedFields) { continue }
                return failed
            }
            values.append((field, value))
        }
        guard !values.isEmpty else { return failed }

        // Re-verify before the set: a minimal version of §3.5, on the page as it is now.
        var checks: [String] = []
        if let refusal = recheck(passwordRequested: values.contains { $0.0 == .password }, passed: &checks) {
            return Outcome(code: refusal, checks: checks)
        }
        checks.append("sameElement")
        if faults.contains(.refusesToSet) { return Outcome(code: "executorFailed", checks: checks) }

        let fields = values.map(\.0)
        switch page.onSet {
        case VaultConformancePage.OnSet.accept:
            state.set(values)
            return Outcome(
                code: "filled", filled: fields, checks: checks + ["set", "readBack"] + (request.submit ? ["submit"] : []),
                watch: "running")
        case VaultConformancePage.OnSet.ignore:
            return Outcome(
                code: "filled", filled: fields, checks: checks + ["set", "readBack"] + (request.submit ? ["submit"] : []),
                watch: "running")
        case VaultConformancePage.OnSet.replaceElement:
            state.replaceElement()
            return Outcome(code: "elementChanged", checks: checks + ["set"], watch: "tripped")
        case VaultConformancePage.OnSet.unmask:
            return Outcome(code: "watchTripped", checks: checks + ["set"], watch: "tripped")
        case VaultConformancePage.OnSet.loseFocus:
            return Outcome(code: "notVisible", checks: checks + ["set"])
        default:
            return failed
        }
    }

    /// The order of table B's B6 and B7 as far as the executor can see them itself. nil when everything passes;
    /// otherwise the refusal code, with `passed` holding the checks that passed before it.
    private func recheck(passwordRequested: Bool, passed: inout [String]) -> String? {
        guard page.page != nil else { return "originUnattested" }
        passed.append("origin")
        guard page.app.signatureValid else { return "appUnverified" }
        passed.append("app")
        if passwordRequested {
            let secure = page.element.subrole == "AXSecureTextField" || page.element.role == "password text"
            guard secure else { return "fieldNotSecure" }
            passed.append("secureField")
            guard page.element.masked, !page.element.valueReadable else { return "fieldUnmasked" }
            passed.append("masked")
        }
        let visible = page.app.frontmost && page.element.focused && page.element.enabled
            && page.element.hitTestVisible && page.element.windowMinimized != true
            && page.element.windowMain != false
        guard visible else { return "notVisible" }
        passed.append("foreground")
        return nil
    }

    private func receipt(for request: VaultFillRequest, _ outcome: Outcome) -> VaultFillReceipt {
        let unsigned = VaultFillReceipt(
            executorID: announced.executorID, nonce: request.nonce, outcome: outcome.code,
            filled: outcome.filled, checks: outcome.checks, fillMode: page.fillMode,
            watch: outcome.watch, atMilliseconds: clock(), signature: Data())
        guard var signed = try? unsigned.signed(with: keys.sign) else { return unsigned }
        if faults.contains(.receiptBadSignature) { signed.signature = damaged(signed.signature) }
        return signed
    }

    private static func value(of field: VaultFillField, in payload: VaultFillPayload) -> String? {
        switch field {
        case .username: payload.username
        case .password: payload.password
        case .totp: payload.totpCode
        default: nil
        }
    }

    // MARK: The attestation

    private func makeAttestation(nonce: Data, workspaceID: String, generation: Int) -> VaultAttestation {
        VaultAttestation(
            executorID: announced.executorID, deviceID: deviceID, workspaceID: workspaceID, nonce: nonce,
            atMilliseconds: clock(), app: page.app, page: page.page, element: page.element,
            fillMode: page.fillMode, elementFingerprint: fingerprint(generation: generation),
            signature: Data())
    }

    /// 32 bytes over what identifies the element: pid, origins, role, frame, window and how many times the page has
    /// replaced it. SHA-256 through the package's own hash (no hash library of this target's own).
    private func fingerprint(generation: Int) -> Data {
        let material = [
            String(page.app.pid), page.page?.topOrigin ?? "", page.page?.frameOrigin ?? "",
            page.element.role, page.element.frame.map { String($0) }.joined(separator: ","),
            page.element.windowID.map { String($0) } ?? "", String(generation),
        ].joined(separator: "|")
        let hex = Array(DeviceIdentity.hostID(ofStaticKey: Data(material.utf8)).utf8)
        var bytes = Data()
        var index = 0
        while index + 1 < hex.count {
            bytes.append(Self.nibble(hex[index]) << 4 | Self.nibble(hex[index + 1]))
            index += 2
        }
        return bytes
    }

    private static func nibble(_ character: UInt8) -> UInt8 {
        character >= UInt8(ascii: "a") ? character - UInt8(ascii: "a") + 10 : character - UInt8(ascii: "0")
    }

    private func damaged(_ signature: Data) -> Data {
        var copy = signature
        if !copy.isEmpty { copy[copy.startIndex] ^= 0xFF }
        return copy
    }

    private func failure(_ reason: String) -> Result<VaultAttestation, VaultExecutorError> {
        if faults.contains(.leaksInError), let value = state.lastRemembered() {
            return .failure(VaultExecutorError(reason: reason + " " + value))
        }
        return .failure(VaultExecutorError(reason: reason))
    }

    // MARK: State

    /// What the fake remembers between calls. A class behind one lock, because the struct is copied freely and every
    /// copy is the same executor. Every method is synchronous, so the lock is never held across a suspension.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var issued: [Data: VaultAttestation] = [:]
        private var first: VaultAttestation?
        private var cancelled: Set<Data> = []
        private var used: Set<Data> = []
        private var generation = 0
        private var page: [VaultFillField: String] = [:]
        private var last: String?

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        func recordAttestation(_ attestation: VaultAttestation, for nonce: Data) {
            locked {
                issued[nonce] = attestation
                if first == nil { first = attestation }
            }
        }
        func firstAttestation() -> VaultAttestation? { locked { first } }
        func attestation(for nonce: Data) -> VaultAttestation? { locked { issued[nonce] } }
        func currentGeneration() -> Int { locked { generation } }
        func replaceElement() { locked { generation += 1; page = [:] } }
        func cancel(_ nonce: Data) { locked { _ = cancelled.insert(nonce) } }
        /// False when this nonce was used before, or was cancelled (unless cancels are being ignored).
        func beginFill(nonce: Data, honouringCancel: Bool) -> Bool {
            locked {
                if honouringCancel, cancelled.contains(nonce) { return false }
                return used.insert(nonce).inserted
            }
        }
        func set(_ values: [(VaultFillField, String)]) {
            locked { for (field, value) in values { page[field] = value } }
        }
        func remember(_ value: String?) { locked { last = value } }
        func lastRemembered() -> String? { locked { last } }
        func fieldCount() -> Int { locked { page.count } }
        func holds(_ value: String, in field: VaultFillField) -> Bool { locked { page[field] == value } }
    }

    fileprivate func pageFieldCount() -> Int { state.fieldCount() }
    fileprivate func pageHolds(_ value: String, in field: VaultFillField) -> Bool {
        state.holds(value, in: field)
    }
    fileprivate func replacePageElement() { state.replaceElement() }
}

// MARK: - What the suite can script

/// An executor whose page the suite can change between attest and fill, and whose page it can ask about, without
/// either answer carrying a value. `package`: V5 fixes the public shape of a page and of this hook with the first real
/// page cases; until then a real executor outside the package cannot adopt it, and the cases that need it are skipped
/// for such an executor (`HydrangeaVaultExecutorConformance.run`).
package protocol VaultConformanceScriptable: HydrangeaVaultExecutor {
    /// The page replaces the attested element: its fingerprint changes.
    func replaceElement() async
    /// How many fields the page holds now.
    func fieldsSetCount() async -> Int
    /// Whether the page holds exactly `value` in `field`; the answer is a Bool, never the value.
    func holds(_ value: String, in field: VaultFillField) async -> Bool
}

extension VaultFakeExecutor: VaultConformanceScriptable {
    package func replaceElement() async { replacePageElement() }
    package func fieldsSetCount() async -> Int { pageFieldCount() }
    package func holds(_ value: String, in field: VaultFillField) async -> Bool { pageHolds(value, in: field) }
}

// MARK: - Descriptions

extension VaultFakeExecutor: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private var idPrefix: String { String(announced.executorID.prefix(8)) }

    public var description: String {
        if faults.contains(.leaksInDescription), let value = state.lastRemembered() {
            return "VaultFakeExecutor(\(idPrefix), last \(value))"
        }
        return "VaultFakeExecutor(\(idPrefix))"
    }

    public var debugDescription: String { description }

    /// The identifier prefix and nothing else: not the keys, the page, or anything opened.
    public var customMirror: Mirror {
        var children: [Mirror.Child] = [(label: "executor", value: idPrefix)]
        if faults.contains(.leaksInDescription), let value = state.lastRemembered() {
            children.append((label: "last", value: value))
        }
        return Mirror(self, children: children, displayStyle: .struct)
    }
}
