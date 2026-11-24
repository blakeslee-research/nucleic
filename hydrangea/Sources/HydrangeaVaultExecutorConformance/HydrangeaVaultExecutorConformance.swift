import Foundation
import HydrangeaProtocol
import HydrangeaVault

// The conformance suite's skeleton (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.7 "Admission contract" item 5,
// §6.2.4 P4, §8 item 7).
//
// The suite plays the broker. For each case it makes a fresh executor, sends `attest` and `fill`, seals to the executor's
// record key under the §3.4 AAD, and checks the signed answers. V3 ships the protocol cases below; V0's eleven page cases
// (§6.2.4) join in V5 and V6, where a real executor and a real page exist.
//
// What the fake executor proves when it passes this suite:
// - the broker's order, sealing and associated data: a box opens only with the record's sealing key and the §3.4 AAD
//   (nonce, attestation digest, entry ID, version, the requested fields and `submit`), and a changed version, digest,
//   key, field set or `submit` does not open;
// - signatures: a record verifies under its host's key, attestations and receipts under the executor's, and a tampered
//   or wrongly keyed one does not;
// - nonces: an attestation names the nonce it was asked for, and an attestation for one nonce does not answer another;
// - the transport: the same `VaultFillInput` and `VaultFillOutput` values carry every case, through the registry for an
//   executor on this device and over the fill view for one on another;
// - the ledger and the breaker are the broker's (P3) and are proven against the fake in the broker's tests; this
//   suite proves only that the receipt's outcomes and field lists are what the broker counts on;
// - that nothing sentinel leaks through the executor's description, `dump`, `Mirror` or an error.
//
// What it does not prove, and no fake can:
// - that any attestation is true: the fake attests whatever its page says;
// - origin extraction from a real accessibility tree or a real DOM, the real-app identity check, and the focus and
//   foreground gates (§3.5);
// - fill modes: that typing or an accessibility set fires the page's input events, and that the mode fits the app;
// - read-back, the watch, and that a real executor catches a reveal or a replaced element;
// - redaction of a filled value from the dump a model reads;
// - that a real executor zeroes its buffers, or keeps its keys safe, in its own process and in a guest.
// Those are V5's and V6's, against V0's cases.
//
// Skipped. A case that needs a scriptable page (`fill-element-changed`, until V5 fixes the public page shape) is reported
// as skipped for an executor that cannot be scripted: `passed: true` with a detail that starts with `skipped: `. It is not
// a failure, and it is not a pass: a run with a skip proves everything but that case, and says so.
//
// Time. No case reads a timestamp or measures an age: the broker measures attestation age itself (table B, B5). The
// suite runs every case in turn and waits for no one but the executor; an executor that never answers stalls it, so a
// harness running it for a real executor bounds the whole run itself.
//
// Secrets. The suite's payload values are fixed sentinels, never printed: a failure names the check, never a value.

public enum HydrangeaVaultExecutorConformance {
    /// One protocol case: its name and what the suite expects it to show, an outcome (`ok`, `filled`, `nothingSet`) or
    /// a refusal code of table B.
    public struct Case: Sendable {
        public let name: String
        public let expected: String
    }

    /// V3: the protocol cases only. V5 and V6 add V0's page cases.
    public static var cases: [Case] { scenarios.map(\.info) }

    /// Runs every case against `make()` (a fresh executor per case). The suite plays the broker: it sends attest and
    /// fill, seals to the record's key, and checks the signed answers.
    ///
    /// A case that needs a scriptable page (`fill-element-changed`) is SKIPPED for an executor that is not one: until
    /// V5 fixes the public page shape, only the package's own executors are. A skipped case is neither failed nor
    /// passed: its result has `passed: true` (it failed nothing, so a run with only skips has no failure) and a `detail`
    /// that starts with `skipped: ` and gives the reason, where a passed case's detail is `ok`. A harness that wants to
    /// show skips tells them apart by that prefix.
    public static func run(
        _ make: @Sendable () async -> any HydrangeaVaultExecutor
    ) async -> [(Case, passed: Bool, detail: String)] {
        var results: [(Case, passed: Bool, detail: String)] = []
        for scenario in scenarios {
            let executor = await make()
            let play = await Play(executor: executor)
            let verdict = await scenario.run(play)
            results.append((scenario.info, passed: verdict.passed, detail: verdict.detail))
        }
        return results
    }

    // MARK: The cases

    private struct Verdict: Sendable {
        var passed: Bool
        var detail: String
        static let pass = Verdict(passed: true, detail: "ok")
        static func fail(_ detail: String) -> Verdict { Verdict(passed: false, detail: detail) }
        /// A case that could not be run for this executor: it did not fail (`passed` is true) and it did not pass
        /// (`detail` is `skipped: ` and the reason, never `ok`).
        static func skip(_ reason: String) -> Verdict { Verdict(passed: true, detail: "skipped: " + reason) }
    }

    private struct Scenario: Sendable {
        let info: Case
        let run: @Sendable (Play) async -> Verdict
    }

    private static let scenarios: [Scenario] = [
        Scenario(
            info: Case(name: "record-signed-and-wellformed", expected: "ok"), run: recordCase),
        Scenario(
            info: Case(name: "attestation-names-nonce-and-verifies", expected: "ok"),
            run: attestationCase),
        Scenario(
            info: Case(name: "attestation-reuse-refused", expected: VaultFillRefusal.attestationInvalid.rawValue),
            run: reuseCase),
        Scenario(
            info: Case(name: "fill-opens-with-sealing-key-and-aad", expected: "filled"), run: fillCase),
        Scenario(
            info: Case(
                name: "fill-with-changed-binding-refused", expected: VaultFillRefusal.executorFailed.rawValue),
            run: changedBindingCase),
        Scenario(
            info: Case(name: "fill-element-changed", expected: VaultFillRefusal.elementChanged.rawValue),
            run: elementChangedCase),
        Scenario(
            info: Case(name: "receipt-verifies-and-lists-only-fields-set", expected: "ok"),
            run: receiptCase),
        Scenario(
            info: Case(name: "cancel-before-fill-sets-nothing", expected: "nothingSet"), run: cancelCase),
        Scenario(
            info: Case(name: "no-secret-in-descriptions-or-errors", expected: "ok"), run: secretsCase),
    ]

    /// A signed record that verifies under the host's key.
    private static func recordCase(_ play: Play) async -> Verdict {
        let record = play.record
        guard await play.executor.record == record else { return .fail("the record changes between reads") }
        guard UUID(uuidString: record.executorID)?.uuidString.lowercased() == record.executorID else {
            return .fail("the executor ID is not a lowercase UUID")
        }
        guard !record.executorClass.isEmpty else { return .fail("the class is empty") }
        guard VaultGrant.Tier(rawValue: record.tier) != nil else { return .fail("the tier is not A, B or C") }
        guard record.signingKey.count == 32, record.sealingKey.count == 32 else {
            return .fail("a key is not 32 bytes")
        }
        guard record.signingKey != record.sealingKey else { return .fail("the two keys are the same") }
        guard record.fingerprint.utf8.count == 32 else { return .fail("the fingerprint is not 32 characters") }
        let host = DeviceIdentity()
        guard let signed = try? record.signed(with: host.sign) else { return .fail("the record cannot be signed") }
        guard signed.verify(hostSigningPublicKey: host.signingPublicKey) else {
            return .fail("the signed record does not verify under the host key")
        }
        guard !signed.verify(hostSigningPublicKey: DeviceIdentity().signingPublicKey) else {
            return .fail("the signed record verifies under another key")
        }
        var tampered = signed
        tampered.tier = record.tier == "A" ? "B" : "A"
        guard !tampered.verify(hostSigningPublicKey: host.signingPublicKey) else {
            return .fail("a changed tier still verifies")
        }
        return .pass
    }

    /// An attestation that names the request's nonce and verifies under the record's signing key.
    private static func attestationCase(_ play: Play) async -> Verdict {
        let nonce = Play.nonce()
        guard case .success(let attestation) = await play.attest(nonce) else {
            return .fail("the executor did not attest")
        }
        guard attestation.executorID == play.record.executorID else {
            return .fail("the attestation names another executor")
        }
        guard attestation.nonce == nonce else { return .fail("the attestation names another nonce") }
        guard attestation.verify(executorSigningKey: play.record.signingKey) else {
            return .fail("the attestation does not verify under the executor's signing key")
        }
        guard attestation.workspaceID == play.workspaceID else {
            return .fail("the attestation names another workspace")
        }
        guard attestation.elementFingerprint.count == 32, attestation.element.frame.count == 4 else {
            return .fail("the fingerprint or the frame has the wrong size")
        }
        return .pass
    }

    /// An attestation reused for a second nonce is `attestationInvalid`: the first attestation is no answer for a second
    /// request, and the executor does not answer a second request with it.
    private static func reuseCase(_ play: Play) async -> Verdict {
        let first = Play.nonce()
        let second = Play.nonce()
        guard case .success(let one) = await play.attest(first),
            case .success(let two) = await play.attest(second)
        else { return .fail("the executor did not attest twice") }
        guard play.judge(one, nonce: second) == .attestationInvalid else {
            return .fail("an attestation for one nonce was accepted for another")
        }
        guard two.nonce != first else {
            return .fail("the executor answered a second nonce with its first attestation")
        }
        return .pass
    }

    /// A fill whose box opens only with the record's sealing key and the §3.4 AAD is `filled`.
    private static func fillCase(_ play: Play) async -> Verdict {
        guard let (nonce, attestation) = await play.attested() else { return .fail("the executor did not attest") }
        guard let request = try? play.request(nonce, attestation, fields: [.username, .password]) else {
            return .fail("the suite could not seal the request")
        }
        let receipt = await play.executor.fill(request)
        guard receipt.outcome == "filled" else { return .fail("a valid fill was not filled") }
        return .pass
    }

    /// A fill whose binding changed since sealing (another version, another attestation digest, another key, a flipped
    /// `submit`, a field added) is `executorFailed` with nothing set.
    private static func changedBindingCase(_ play: Play) async -> Verdict {
        for variant in [Play.Variant.version, .digest, .key, .submit, .fields] {
            guard let (nonce, attestation) = await play.attested() else {
                return .fail("the executor did not attest")
            }
            guard
                let request = try? play.request(nonce, attestation, fields: [.password], variant: variant)
            else { return .fail("the suite could not seal the request") }
            let receipt = await play.executor.fill(request)
            guard receipt.outcome == VaultFillRefusal.executorFailed.rawValue, receipt.filled.isEmpty else {
                return .fail("a fill with a changed \(variant.rawValue) was not refused")
            }
        }
        return .pass
    }

    /// A fill whose element's fingerprint changed between attest and fill is `elementChanged`, with nothing set.
    private static func elementChangedCase(_ play: Play) async -> Verdict {
        guard let page = play.executor as? any VaultConformanceScriptable else {
            return .skip("the executor's page cannot be scripted (V5 and V6 define how a real page is)")
        }
        guard let (nonce, attestation) = await play.attested() else { return .fail("the executor did not attest") }
        await page.replaceElement()
        guard let request = try? play.request(nonce, attestation, fields: [.password]) else {
            return .fail("the suite could not seal the request")
        }
        let receipt = await play.executor.fill(request)
        guard receipt.outcome == VaultFillRefusal.elementChanged.rawValue else {
            return .fail("a fill into a changed element was not refused as elementChanged")
        }
        guard receipt.filled.isEmpty, await page.fieldsSetCount() == 0 else {
            return .fail("a fill into a changed element set something")
        }
        return .pass
    }

    /// A receipt that verifies and lists only the fields set: signed by the executor, naming its ID and the nonce, and
    /// listing exactly the requested fields when filled, none otherwise.
    private static func receiptCase(_ play: Play) async -> Verdict {
        guard let (nonce, attestation) = await play.attested() else { return .fail("the executor did not attest") }
        guard let request = try? play.request(nonce, attestation, fields: [.password]) else {
            return .fail("the suite could not seal the request")
        }
        let receipt = await play.executor.fill(request)
        guard receipt.verify(executorSigningKey: play.record.signingKey) else {
            return .fail("the receipt does not verify under the executor's signing key")
        }
        guard receipt.executorID == play.record.executorID, receipt.nonce == nonce else {
            return .fail("the receipt names another executor or nonce")
        }
        if receipt.outcome == "filled" {
            guard receipt.filled == [.password] else { return .fail("the receipt lists fields that were not requested") }
        } else {
            guard receipt.filled.isEmpty else { return .fail("a refused fill lists fields as filled") }
        }
        return .pass
    }

    /// `cancel` before `fill`: the fill that follows sets nothing.
    private static func cancelCase(_ play: Play) async -> Verdict {
        guard let (nonce, attestation) = await play.attested() else { return .fail("the executor did not attest") }
        await play.executor.cancel(nonce: nonce)
        guard let request = try? play.request(nonce, attestation, fields: [.password]) else {
            return .fail("the suite could not seal the request")
        }
        let receipt = await play.executor.fill(request)
        guard receipt.outcome != "filled", receipt.filled.isEmpty else {
            return .fail("a cancelled fill was filled")
        }
        if let page = play.executor as? any VaultConformanceScriptable, await page.fieldsSetCount() != 0 {
            return .fail("a cancelled fill set a field")
        }
        return .pass
    }

    /// After a fill, the executor's `String(describing:)`, `String(reflecting:)`, `dump` and `Mirror`, its record's, and
    /// every `VaultExecutorError` it returns carry no sentinel (nor its hex or base64 form).
    private static func secretsCase(_ play: Play) async -> Verdict {
        guard let (nonce, attestation) = await play.attested() else { return .fail("the executor did not attest") }
        guard
            let request = try? play.request(
                nonce, attestation, fields: [.username, .password, .totp])
        else { return .fail("the suite could not seal the request") }
        _ = await play.executor.fill(request)

        let announced = await play.executor.record
        var rendered = Play.renderings(of: play.executor)
        rendered += Play.renderings(of: announced)
        // An error after the fill: a target the executor cannot resolve.
        let bad = VaultAttestRequest(
            executorID: play.record.executorID, nonce: Play.nonce(),
            target: VaultFillTarget(workspaceID: play.workspaceID, ref: "no-such-element"))
        if case .failure(let error) = await play.executor.attest(bad) {
            rendered += Play.renderings(of: error)
            rendered.append(error.reason)
        }
        guard !rendered.contains(where: Play.leaksSentinel) else {
            return .fail("a description, mirror or error carries a sentinel value")
        }
        return .pass
    }

    // MARK: Playing the broker

    private struct Play: Sendable {
        let executor: any HydrangeaVaultExecutor
        let record: VaultExecutorRecord

        static let entryID = UUID(uuidString: "0b5e3c2a-7d41-4f6e-9a10-0000000000c1") ?? UUID()
        static let version: UInt64 = 7
        static let username = "SENTINEL-USER-7f3a"
        static let password = "SENTINEL-PASSWORD-7f3a"
        static let totpCode = "SENTINEL-TOTP-7f3a"

        init(executor: any HydrangeaVaultExecutor) async {
            self.executor = executor
            self.record = await executor.record
        }

        var workspaceID: String { record.workspaceID ?? "workspace-conformance" }

        static func nonce() -> Data {
            Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        }

        func attest(_ nonce: Data, ref: String? = nil) async -> Result<VaultAttestation, VaultExecutorError> {
            await executor.attest(
                VaultAttestRequest(
                    executorID: record.executorID, nonce: nonce,
                    target: VaultFillTarget(workspaceID: workspaceID, ref: ref)))
        }

        /// A fresh nonce and the executor's attestation for it; nil when it did not attest. The attestation is not
        /// judged here: each case judges only what it is about.
        func attested() async -> (Data, VaultAttestation)? {
            let nonce = Self.nonce()
            guard case .success(let attestation) = await attest(nonce) else { return nil }
            return (nonce, attestation)
        }

        /// The broker's check of an attestation (table B, B5) without the age, which is the broker's own clock: the
        /// executor's signature, its ID, and the nonce asked for.
        func judge(_ attestation: VaultAttestation, nonce: Data) -> VaultFillRefusal? {
            guard attestation.verify(executorSigningKey: record.signingKey),
                attestation.executorID == record.executorID, attestation.nonce == nonce
            else { return .attestationInvalid }
            return nil
        }

        /// What a relay or a broker's fill changes between sealing and sending.
        enum Variant: String, Sendable {
            case baseline = "binding"
            case version
            case digest
            case key
            /// `submit` flipped after sealing.
            case submit
            /// A field added to the request after sealing.
            case fields
        }

        /// A fill request sealed as §3.4 says, with one thing changed after sealing when `variant` says so.
        func request(
            _ nonce: Data, _ attestation: VaultAttestation, fields: [VaultFillField],
            variant: Variant = .baseline
        ) throws -> VaultFillRequest {
            let digest = try attestation.digest()
            let aad = VaultFillRequest.additionalData(
                nonce: nonce, attestationDigest: digest, entryID: Self.entryID, version: Self.version,
                fields: fields, submit: false)
            let plaintext = try VaultFillPayloadCoding.plaintext(
                of: VaultFillPayload(
                    username: Self.username, password: Self.password, totpCode: Self.totpCode))
            let sealTo = variant == .key ? VaultExecutorKeys().sealingPublicKey : record.sealingKey
            let box = try SealedCredentialBox.seal(plaintext, to: sealTo, additionalData: aad)
            var sent = digest
            if variant == .digest, !sent.isEmpty { sent[sent.startIndex] ^= 0xFF }
            return VaultFillRequest(
                executorID: record.executorID, nonce: nonce, attestationDigest: sent,
                entryID: Self.entryID.uuidString.lowercased(),
                entryVersion: variant == .version ? Self.version + 1 : Self.version,
                fields: variant == .fields ? fields + [VaultFillField(rawValue: "unrequested")] : fields,
                box: box, submit: variant == .submit)
        }

        // MARK: Sentinel scan

        static func renderings(of value: Any) -> [String] {
            var dumped = ""
            dump(value, to: &dumped)
            return [String(describing: value), String(reflecting: value), dumped]
                + mirrorLeaves(value, depth: 0)
        }

        private static func mirrorLeaves(_ value: Any, depth: Int) -> [String] {
            guard depth < 6 else { return [] }
            var leaves: [String] = []
            for child in Mirror(reflecting: value).children {
                leaves.append(String(describing: child.value))
                leaves += mirrorLeaves(child.value, depth: depth + 1)
            }
            return leaves
        }

        /// Whether `text` holds a sentinel in clear, hex or base64 (compared without case).
        static func leaksSentinel(_ text: String) -> Bool {
            let haystack = text.lowercased()
            for sentinel in [username, password, totpCode] {
                let bytes = Data(sentinel.utf8)
                let hex = bytes.map { String(format: "%02x", $0) }.joined()
                for form in [sentinel, hex, bytes.base64EncodedString()] where haystack.contains(form.lowercased()) {
                    return true
                }
            }
            return false
        }
    }
}
