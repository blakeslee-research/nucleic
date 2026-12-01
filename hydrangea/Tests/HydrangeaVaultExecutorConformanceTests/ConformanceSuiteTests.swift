import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaVault
import HydrangeaVaultExecutorConformance
import Testing

// The conformance suite's skeleton against the fake executor (plan §6.2.4 P4, §6.2.5 P4 tests): the fake passes the suite;
// a deliberately broken fake, one per protocol case, fails exactly that case; the pages the fake reads attest what they
// script; the fake's and the suite's output carry no sentinel; and the suite runs unchanged against the fake reached
// through the registry's transport.
//
// What this proves, and what it does not, is stated in the suite's header (HydrangeaVaultExecutorConformance.swift): the
// fake proves the broker's order, sealing, associated data, signatures, nonces and the transport; it does not prove that any
// attestation is true, origin extraction, focus and foreground gates, fill modes, read-back, the watch, redaction, or key
// safety in a guest.
//
// Every wait here is the executor's own answer: nothing sleeps and nothing polls. No test prints or names a secret: the
// payload values are fixed sentinels that are only ever compared, and a failure names a check.

private typealias Suite_ = HydrangeaVaultExecutorConformance

private let expectedCaseNames = [
    "record-signed-and-wellformed",
    "attestation-names-nonce-and-verifies",
    "attestation-reuse-refused",
    "fill-opens-with-sealing-key-and-aad",
    "fill-with-changed-binding-refused",
    "fill-element-changed",
    "receipt-verifies-and-lists-only-fields-set",
    "cancel-before-fill-sets-nothing",
    "no-secret-in-descriptions-or-errors",
]

private let sentinelValues = ["SENTINEL-PASSWORD-7f3a", "SENTINEL-USER-7f3a", "SENTINEL-TOTP-7f3a"]

private func failedCases(
    _ results: [(Suite_.Case, passed: Bool, detail: String)]
) -> [String] {
    results.filter { !$0.passed }.map { $0.0.name }
}

private func carriesSentinel(_ text: String) -> Bool {
    let haystack = text.lowercased()
    return sentinelValues.contains { value in
        let bytes = Data(value.utf8)
        let forms = [value, bytes.map { String(format: "%02x", $0) }.joined(), bytes.base64EncodedString()]
        return forms.contains { haystack.contains($0.lowercased()) }
    }
}

/// The case each deliberate violation is meant to fail. Exhaustive: a fault added without a case does not compile.
private func caseFailedBy(_ fault: VaultFakeExecutor.Fault) -> String {
    switch fault {
    case .malformedRecord: "record-signed-and-wellformed"
    case .attestWrongNonce, .attestBadSignature: "attestation-names-nonce-and-verifies"
    case .attestReplay: "attestation-reuse-refused"
    case .refusesToSet: "fill-opens-with-sealing-key-and-aad"
    case .claimsFilledOnOpenFailure: "fill-with-changed-binding-refused"
    case .ignoresElementChange: "fill-element-changed"
    case .setsUnrequestedFields, .receiptBadSignature: "receipt-verifies-and-lists-only-fields-set"
    case .ignoresCancel: "cancel-before-fill-sets-nothing"
    case .leaksInDescription, .leaksInError: "no-secret-in-descriptions-or-errors"
    }
}

// MARK: - Playing the broker, for the page tests

private struct Drive {
    let executor: any HydrangeaVaultExecutor
    let record: VaultExecutorRecord
    static let entryID = UUID(uuidString: "0b5e3c2a-7d41-4f6e-9a10-0000000000d1") ?? UUID()
    static let password = "SENTINEL-PASSWORD-7f3a"

    init(_ executor: any HydrangeaVaultExecutor) async {
        self.executor = executor
        self.record = await executor.record
    }

    static func nonce() -> Data {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    }

    func attestation(ref: String? = nil, nonce: Data = Drive.nonce()) async -> VaultAttestation? {
        let request = VaultAttestRequest(
            executorID: record.executorID, nonce: nonce,
            target: VaultFillTarget(workspaceID: record.workspaceID ?? "workspace-fake", ref: ref))
        guard case .success(let attestation) = await executor.attest(request) else { return nil }
        return attestation
    }

    /// A request sealed for `sealedFields` (default: `fields`) and `sealedSubmit` (default: `submit`), and sent with
    /// `fields` and `submit`: a relay that changed either after sealing is a request whose two differ.
    func request(
        _ attestation: VaultAttestation, nonce: Data? = nil, fields: [VaultFillField], executorID: String? = nil,
        submit: Bool = false, sealedFields: [VaultFillField]? = nil, sealedSubmit: Bool? = nil
    ) throws -> VaultFillRequest {
        let nonce = nonce ?? attestation.nonce
        let digest = try attestation.digest()
        let aad = VaultFillRequest.additionalData(
            nonce: nonce, attestationDigest: digest, entryID: Self.entryID, version: 3,
            fields: sealedFields ?? fields, submit: sealedSubmit ?? submit)
        let plaintext = try VaultFillPayload(
            username: "SENTINEL-USER-7f3a", password: Self.password, totpCode: "SENTINEL-TOTP-7f3a"
        ).canonicalBytes()
        return VaultFillRequest(
            executorID: executorID ?? record.executorID, nonce: nonce, attestationDigest: digest,
            entryID: Self.entryID.uuidString.lowercased(), entryVersion: 3, fields: fields,
            box: try SealedCredentialBox.seal(plaintext, to: record.sealingKey, additionalData: aad),
            submit: submit)
    }

    func fill(_ attestation: VaultAttestation, fields: [VaultFillField]) async throws -> VaultFillReceipt {
        await executor.fill(try request(attestation, fields: fields))
    }
}

// MARK: - An executor reached another way

/// Hides the fake's scripting hook: the suite sees an executor it cannot script.
private struct Opaque: HydrangeaVaultExecutor {
    let inner: VaultFakeExecutor
    var record: VaultExecutorRecord { get async { await inner.record } }
    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError> {
        await inner.attest(request)
    }
    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt { await inner.fill(request) }
    func cancel(nonce: Data) async { await inner.cancel(nonce: nonce) }
}

/// The fake reached through the registry's transport, as a broker reaches an executor on its own device.
private struct Routed: HydrangeaVaultExecutor, VaultConformanceScriptable {
    let registry: VaultExecutorRegistry
    let hostID: String
    let signed: VaultExecutorRecord
    let inner: VaultFakeExecutor

    var record: VaultExecutorRecord { get async { signed } }

    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError> {
        switch await registry.send(.attest(request), to: hostID) {
        case .attestation(let attestation)?: return .success(attestation)
        case .refused(_, let reason)?: return .failure(VaultExecutorError(reason: reason))
        default: return .failure(VaultExecutorError(reason: "noAnswer"))
        }
    }

    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt {
        if case .receipt(let receipt)? = await registry.send(.fill(request), to: hostID) { return receipt }
        return VaultFillReceipt(
            executorID: signed.executorID, nonce: request.nonce, outcome: "executorFailed", filled: [],
            checks: [], fillMode: .axSet, atMilliseconds: 0)
    }

    func cancel(nonce: Data) async {
        _ = await registry.send(.cancel(executorID: signed.executorID, nonce: nonce), to: hostID)
    }

    func replaceElement() async { await inner.replaceElement() }
    func fieldsSetCount() async -> Int { await inner.fieldsSetCount() }
    func holds(_ value: String, in field: VaultFillField) async -> Bool { await inner.holds(value, in: field) }
}

private final class MemoryStore: EnumerableSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func listAccounts(service: String?, accountPrefix: String) -> Result<[String], SecretStoreFailure> {
        lock.lock()
        defer { lock.unlock() }
        return .success(values.keys.filter { $0.hasPrefix(accountPrefix) }.sorted())
    }

    func secretPresence(service: String?, account: String) -> SecretStorePresence {
        lock.lock()
        defer { lock.unlock() }
        return values[account] == nil ? .absent : .present
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(service: String?, account: String, data: Data) -> SecretStoreMutationStatus {
        lock.lock()
        defer { lock.unlock() }
        values[account] = data
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        defer { lock.unlock() }
        values[account] = nil
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else { return nil }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}

// MARK: - The suite

@Suite("vault executor conformance suite")
struct ConformanceSuiteTests {
    @Test("the protocol cases are the nine of the plan, each with an expectation")
    func caseList() {
        let cases = Suite_.cases
        #expect(cases.map(\.name) == expectedCaseNames)
        #expect(Set(cases.map(\.name)).count == cases.count)
        #expect(cases.allSatisfy { !$0.expected.isEmpty })
        let expected = Dictionary(uniqueKeysWithValues: cases.map { ($0.name, $0.expected) })
        #expect(expected["attestation-reuse-refused"] == "attestationInvalid")
        #expect(expected["fill-opens-with-sealing-key-and-aad"] == "filled")
        #expect(expected["fill-with-changed-binding-refused"] == "executorFailed")
        #expect(expected["fill-element-changed"] == "elementChanged")
        #expect(expected["cancel-before-fill-sets-nothing"] == "nothingSet")
        // Every expected refusal is a code of table B.
        let codes = Set(VaultFillRefusal.allCases.map(\.rawValue))
        for value in expected.values where !["ok", "filled", "nothingSet"].contains(value) {
            #expect(codes.contains(value))
        }
    }

    @Test("the honest fake passes every case")
    func honestFakePasses() async {
        let results = await Suite_.run { VaultFakeExecutor() }
        #expect(results.map { $0.0.name } == expectedCaseNames)
        #expect(failedCases(results).isEmpty)
        #expect(results.allSatisfy { $0.detail == "ok" })
    }

    @Test("each deliberate violation fails exactly its case", arguments: VaultFakeExecutor.Fault.allCases)
    func faultsAreCaught(_ fault: VaultFakeExecutor.Fault) async {
        let results = await Suite_.run { VaultFakeExecutor(faults: [fault]) }
        #expect(results.count == expectedCaseNames.count)
        #expect(failedCases(results) == [caseFailedBy(fault)])
        // The failure says what was wrong, and never shows a value.
        for result in results where !result.passed {
            #expect(!result.detail.isEmpty && result.detail != "ok")
            #expect(!carriesSentinel(result.detail))
        }
    }

    @Test("every fault is placed, and no two share a case unless the plan says so")
    func faultCoverage() {
        let placed = VaultFakeExecutor.Fault.allCases.map(caseFailedBy)
        #expect(Set(placed) == Set(expectedCaseNames))
    }

    @Test("a suite run leaves no sentinel in a case name or a detail, even for the leaking fakes")
    func outputCarriesNoSentinel() async {
        for faults: Set<VaultFakeExecutor.Fault> in [[], [.leaksInDescription], [.leaksInError], [.leaksInDescription, .leaksInError]] {
            let results = await Suite_.run { VaultFakeExecutor(faults: faults) }
            for result in results {
                #expect(!carriesSentinel(result.0.name) && !carriesSentinel(result.0.expected))
                #expect(!carriesSentinel(result.detail))
            }
        }
    }

    @Test("an executor whose page cannot be scripted has the element-changed case skipped: not failed, not passed")
    func opaqueExecutor() async {
        let results = await Suite_.run { Opaque(inner: VaultFakeExecutor()) }
        #expect(results.map { $0.0.name } == expectedCaseNames)
        // Nothing failed: a skip is not a failure, so an outside executor can come through the suite clean.
        #expect(failedCases(results).isEmpty)
        // The skip is told apart from a pass by its detail, and only that case is one.
        let skipped = results.filter { $0.detail.hasPrefix("skipped: ") }.map { $0.0.name }
        #expect(skipped == ["fill-element-changed"])
        let others = results.filter { $0.0.name != "fill-element-changed" }
        #expect(others.allSatisfy { $0.passed && $0.detail == "ok" })
        let detail = results.first { $0.0.name == "fill-element-changed" }?.detail ?? ""
        #expect(detail != "ok" && detail.count > "skipped: ".count)
        #expect(!carriesSentinel(detail))
    }

    @Test("an opaque executor that breaks another case still fails exactly that case, and skips the same one")
    func opaqueExecutorFaultsStillFail() async {
        let results = await Suite_.run { Opaque(inner: VaultFakeExecutor(faults: [.ignoresCancel])) }
        #expect(failedCases(results) == ["cancel-before-fill-sets-nothing"])
        #expect(results.filter { $0.detail.hasPrefix("skipped: ") }.map { $0.0.name } == ["fill-element-changed"])
    }

    @Test("a relay that flips submit or changes the field set between broker and executor gets a refusal, nothing set")
    func relayedRequestIsRefused() async throws {
        let password: [VaultFillField] = [.password]
        let both: [VaultFillField] = [.username, .password]
        // (name, fields sent, submit sent, fields sealed for, submit sealed for): each differs from what was sealed.
        let relayed: [(String, [VaultFillField], Bool, [VaultFillField], Bool)] = [
            ("submit flipped on", password, true, password, false),
            ("submit flipped off", password, false, password, true),
            ("a field added", both, false, password, false),
            ("a field removed", password, false, both, false),
            ("a field swapped", [.username], false, password, false),
            ("every field removed", [], false, password, false),
        ]
        for (name, sentFields, sentSubmit, sealedFields, sealedSubmit) in relayed {
            let fake = VaultFakeExecutor()
            let drive = await Drive(fake)
            let attestation = try #require(await drive.attestation(), "\(name)")
            let request = try drive.request(
                attestation, fields: sentFields, submit: sentSubmit, sealedFields: sealedFields,
                sealedSubmit: sealedSubmit)
            let receipt = await fake.fill(request)
            #expect(receipt.outcome == "executorFailed", "\(name)")
            #expect(receipt.filled.isEmpty, "\(name)")
            #expect(receipt.verify(executorSigningKey: drive.record.signingKey), "\(name)")
            #expect(await fake.fieldsSetCount() == 0, "\(name)")
        }
        // The same relayed request, reached through the registry's transport, is refused the same way.
        let identity = DeviceIdentity()
        let registry = VaultExecutorRegistry(
            selfDeviceID: "device-self", selfIsMac: true, store: VaultLocalStore(store: MemoryStore()),
            sign: { try identity.sign($0) })
        let fake = VaultFakeExecutor(hostDeviceID: "device-self")
        _ = try await registry.register(fake)
        let drive = await Drive(fake)
        let attestation = try #require(await drive.attestation())
        let flipped = try drive.request(
            attestation, fields: password, submit: true, sealedFields: password, sealedSubmit: false)
        guard case .receipt(let receipt)? = await registry.send(.fill(flipped), to: "device-self") else {
            Issue.record("the registry did not answer a fill with a receipt")
            return
        }
        #expect(receipt.outcome == "executorFailed" && receipt.filled.isEmpty)
        #expect(await fake.fieldsSetCount() == 0)
    }

    @Test("the same request, as sealed, fills; the same field set in another order or twice is the same request")
    func unchangedRequestFills() async throws {
        let sets: [(String, [VaultFillField], [VaultFillField])] = [
            ("as sealed", [.password], [.password]),
            ("another order", [.username, .password], [.password, .username]),
            ("a field twice", [.password], [.password, .password]),
        ]
        for (name, sealed, sent) in sets {
            for submit in [false, true] {
                let fake = VaultFakeExecutor()
                let drive = await Drive(fake)
                let attestation = try #require(await drive.attestation(), "\(name)")
                let request = try drive.request(
                    attestation, fields: sent, submit: submit, sealedFields: sealed, sealedSubmit: submit)
                let receipt = await fake.fill(request)
                #expect(receipt.outcome == "filled", "\(name), submit \(submit)")
                #expect(Set(receipt.filled) == Set(sealed), "\(name), submit \(submit)")
                #expect(receipt.checks.contains("submit") == submit, "\(name), submit \(submit)")
            }
        }
    }

    @Test("a fresh executor is made for every case")
    func freshPerCase() async {
        let counter = Counter()
        _ = await Suite_.run {
            counter.increment()
            return VaultFakeExecutor()
        }
        #expect(counter.value == expectedCaseNames.count)
    }

    @Test("the suite never reads a timestamp: a fake whose clock is ten minutes off passes")
    func clockIsNotRead() async throws {
        for skew in [Int64(600_000), Int64(-600_000)] {
            let results = await Suite_.run {
                VaultFakeExecutor(clock: { UInt64(max(0, Int64(VaultFakeExecutor.wallClock()) + skew)) })
            }
            #expect(failedCases(results).isEmpty)
        }
        // And the stamp is the injected clock's.
        let fake = VaultFakeExecutor(clock: { 42 })
        let drive = await Drive(fake)
        let attestation = try #require(await drive.attestation())
        #expect(attestation.atMilliseconds == 42)
    }

    @Test("the suite passes for the fake reached through the registry's transport")
    func throughTheRegistry() async throws {
        let identity = DeviceIdentity()
        let registry = VaultExecutorRegistry(
            selfDeviceID: "device-self", selfIsMac: true, store: VaultLocalStore(store: MemoryStore()),
            sign: { try identity.sign($0) })
        let results = await Suite_.run {
            let fake = VaultFakeExecutor(hostDeviceID: "device-self")
            let signed = try? await registry.register(fake)
            let announced = await fake.record
            return Routed(registry: registry, hostID: "device-self", signed: signed ?? announced, inner: fake)
        }
        #expect(failedCases(results).isEmpty)
    }

    @Test("a violation is caught through the registry's transport too")
    func violationThroughTheRegistry() async {
        let identity = DeviceIdentity()
        let registry = VaultExecutorRegistry(
            selfDeviceID: "device-self", selfIsMac: true, store: VaultLocalStore(store: MemoryStore()),
            sign: { try identity.sign($0) })
        let results = await Suite_.run {
            let fake = VaultFakeExecutor(hostDeviceID: "device-self", faults: [.ignoresCancel])
            let signed = try? await registry.register(fake)
            let announced = await fake.record
            return Routed(registry: registry, hostID: "device-self", signed: signed ?? announced, inner: fake)
        }
        #expect(failedCases(results) == ["cancel-before-fill-sets-nothing"])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

// MARK: - The fake

@Suite("vault fake executor")
struct VaultFakeExecutorTests {
    @Test("its record is the fake class, keyed by its own keys, and verifies once the host signs it")
    func record() async throws {
        let keys = VaultExecutorKeys()
        let fake = VaultFakeExecutor(hostDeviceID: "device-host", tier: .C, keys: keys)
        let announced = await fake.record
        #expect(announced.executorClass == "hydrangea.fake")
        #expect(announced.executorClass == VaultFakeExecutor.executorClass)
        #expect(announced.executorClass == VaultExecutorRegistry.fakeClass)
        #expect(announced.tier == "C")
        #expect(announced.signingKey == keys.signingPublicKey && announced.sealingKey == keys.sealingPublicKey)
        #expect(announced.hostDeviceID == "device-host")
        #expect(announced.signature.isEmpty)
        let host = DeviceIdentity()
        let signed = try announced.signed(with: host.sign)
        #expect(signed.verify(hostSigningPublicKey: host.signingPublicKey))
        #expect(await fake.record == announced)
    }

    @Test("two fakes have different IDs and keys")
    func distinct() async {
        let a = await VaultFakeExecutor().record
        let b = await VaultFakeExecutor().record
        #expect(a.executorID != b.executorID)
        #expect(a.signingKey != b.signingKey && a.sealingKey != b.sealingKey)
    }

    @Test("a registry admits the fake only when the broker allows fakes")
    func admission() async throws {
        let identity = DeviceIdentity()
        let registry = VaultExecutorRegistry(
            selfDeviceID: "device-self", selfIsMac: false, store: VaultLocalStore(store: MemoryStore()),
            sign: { try identity.sign($0) })
        let signed = try await registry.register(VaultFakeExecutor(hostDeviceID: "device-self"))
        #expect(await registry.admits(signed, hostFacts: nil, hostTrustedMac: false, allowsFake: true) == nil)
        #expect(await registry.admits(signed, hostFacts: nil, hostTrustedMac: false, allowsFake: false) == .executorNotAllowed)
    }

    // MARK: Pages

    @Test("a page attests what it scripts, and the attestation verifies and names the nonce")
    func pagesAttestWhatTheyScript() async throws {
        func all(_ conditions: Bool...) -> Bool { !conditions.contains(false) }
        let cases: [(String, VaultConformancePage, (VaultAttestation) -> Bool)] = [
            (
                "secure login", .secureLogin,
                {
                    all(
                        $0.element.subrole == "AXSecureTextField", $0.element.masked, $0.app.frontmost,
                        $0.app.signatureValid, $0.page?.topOrigin == "https://login.example.com")
                }
            ),
            (
                "plain field", .plainField,
                { all($0.element.subrole == nil, $0.element.role == "AXTextField", !$0.element.masked) }
            ),
            (
                "shown field", .shownField,
                { all($0.element.subrole == "AXSecureTextField", !$0.element.masked, $0.element.valueReadable) }
            ),
            ("background app", .backgroundApp, { all(!$0.app.frontmost, !$0.element.focused) }),
            (
                "minimized window", .minimizedWindow,
                { all($0.element.windowMinimized == true, $0.element.windowMain == false) }
            ),
            ("unverified app", .unverifiedApp, { !$0.app.signatureValid }),
            (
                "other origin", .otherOrigin(top: "https://top.example.net", frame: "https://frame.example.org"),
                {
                    all(
                        $0.page?.topOrigin == "https://top.example.net",
                        $0.page?.frameOrigin == "https://frame.example.org")
                }
            ),
            ("no web area", .noWebArea, { $0.page == nil }),
        ]
        for (name, page, expected) in cases {
            let fake = VaultFakeExecutor(page: page)
            let drive = await Drive(fake)
            let nonce = Drive.nonce()
            let attestation = try #require(await drive.attestation(nonce: nonce), "\(name)")
            #expect(attestation.nonce == nonce, "\(name)")
            #expect(attestation.verify(executorSigningKey: drive.record.signingKey), "\(name)")
            #expect(expected(attestation), "\(name)")
            #expect(attestation.fillMode == page.fillMode, "\(name)")
        }
    }

    @Test("an unknown element, workspace or executor is an error that names no value")
    func attestErrors() async {
        let fake = VaultFakeExecutor(workspaceID: "workspace-fake")
        let drive = await Drive(fake)
        let nonce = Drive.nonce()
        let unknownRef = await fake.attest(
            VaultAttestRequest(
                executorID: drive.record.executorID, nonce: nonce,
                target: VaultFillTarget(workspaceID: "workspace-fake", ref: "no-such-element")))
        #expect(unknownRef == .failure(VaultExecutorError(reason: "unknownElement")))
        let otherWorkspace = await fake.attest(
            VaultAttestRequest(
                executorID: drive.record.executorID, nonce: nonce, target: VaultFillTarget(workspaceID: "elsewhere")))
        #expect(otherWorkspace == .failure(VaultExecutorError(reason: "unknownWorkspace")))
        let otherExecutor = await fake.attest(
            VaultAttestRequest(
                executorID: "00000000-0000-4000-8000-000000000000", nonce: nonce,
                target: VaultFillTarget(workspaceID: "workspace-fake")))
        #expect(otherExecutor == .failure(VaultExecutorError(reason: "wrongExecutor")))
        let shortNonce = await fake.attest(
            VaultAttestRequest(
                executorID: drive.record.executorID, nonce: Data([1, 2, 3]),
                target: VaultFillTarget(workspaceID: "workspace-fake")))
        #expect(shortNonce == .failure(VaultExecutorError(reason: "badNonce")))
        // The named reference and the focused element both resolve.
        let named = await drive.attestation(ref: VaultConformancePage.elementRef)
        let focused = await drive.attestation(ref: nil)
        #expect(named != nil && focused != nil)
    }

    // MARK: Set behaviours

    @Test("what a set does is what the page says")
    func setBehaviours() async throws {
        // (onSet, outcome, filled, watch, fields the page holds afterwards)
        let expected: [(String, String, [VaultFillField], String?, Int)] = [
            (VaultConformancePage.OnSet.accept, "filled", [.password], "running", 1),
            (VaultConformancePage.OnSet.ignore, "filled", [.password], "running", 0),
            (VaultConformancePage.OnSet.replaceElement, "elementChanged", [], "tripped", 0),
            (VaultConformancePage.OnSet.unmask, "watchTripped", [], "tripped", 0),
            (VaultConformancePage.OnSet.loseFocus, "notVisible", [], nil, 0),
        ]
        #expect(Set(expected.map(\.0)) == Set(VaultConformancePage.OnSet.all))
        for (onSet, outcome, filled, watch, held) in expected {
            let fake = VaultFakeExecutor(page: VaultConformancePage.secureLogin.setting(onSet))
            let drive = await Drive(fake)
            let attestation = try #require(await drive.attestation(), "\(onSet)")
            let receipt = try await drive.fill(attestation, fields: [.password])
            #expect(receipt.outcome == outcome, "\(onSet)")
            #expect(receipt.filled == filled, "\(onSet)")
            #expect(receipt.watch == watch, "\(onSet)")
            #expect(receipt.verify(executorSigningKey: drive.record.signingKey), "\(onSet)")
            #expect(await fake.fieldsSetCount() == held, "\(onSet)")
            if onSet == VaultConformancePage.OnSet.accept {
                #expect(await fake.holds(Drive.password, in: .password))
                #expect(!(await fake.holds("another value", in: .password)))
            }
        }
    }

    @Test("the fake's own re-verify refuses what the page shows wrong, in table B's order")
    func recheck() async throws {
        let pages: [(String, VaultConformancePage, String)] = [
            ("plain", .plainField, "fieldNotSecure"),
            ("shown", .shownField, "fieldUnmasked"),
            ("background", .backgroundApp, "notVisible"),
            ("minimized", .minimizedWindow, "notVisible"),
            ("unverified", .unverifiedApp, "appUnverified"),
            ("no web area", .noWebArea, "originUnattested"),
        ]
        for (name, page, outcome) in pages {
            let fake = VaultFakeExecutor(page: page)
            let drive = await Drive(fake)
            let attestation = try #require(await drive.attestation(), "\(name)")
            let receipt = try await drive.fill(attestation, fields: [.password])
            #expect(receipt.outcome == outcome, "\(name)")
            #expect(receipt.filled.isEmpty, "\(name)")
            #expect(await fake.fieldsSetCount() == 0, "\(name)")
            #expect(VaultFillRefusal(rawValue: outcome) != nil, "\(name)")
        }
        // A username may fill a plain field (§3.5), after the same app, origin and foreground checks.
        let plain = VaultFakeExecutor(page: .plainField)
        let drive = await Drive(plain)
        let attestation = try #require(await drive.attestation())
        #expect(try await drive.fill(attestation, fields: [.username]).outcome == "filled")
        let unverified = VaultFakeExecutor(page: .unverifiedApp)
        let other = await Drive(unverified)
        let refused = try #require(await other.attestation())
        #expect(try await other.fill(refused, fields: [.username]).outcome == "appUnverified")
    }

    @Test("a nonce fills once; an attestation the fake did not issue, or another executor's ID, does not fill")
    func nonces() async throws {
        let fake = VaultFakeExecutor()
        let drive = await Drive(fake)
        let attestation = try #require(await drive.attestation())
        #expect(try await drive.fill(attestation, fields: [.password]).outcome == "filled")
        // The same nonce again.
        #expect(try await drive.fill(attestation, fields: [.password]).outcome == "executorFailed")

        // An attestation under a nonce the fake never attested.
        let issued = try #require(await drive.attestation())
        var foreign = issued
        foreign.nonce = Drive.nonce()
        let foreignReceipt = await fake.fill(try drive.request(foreign, fields: [.password]))
        #expect(foreignReceipt.outcome == "executorFailed")

        // Another executor's ID.
        let other = await fake.fill(try drive.request(issued, fields: [.password], executorID: "00000000-0000-4000-8000-000000000000"))
        #expect(other.outcome == "executorFailed")
        // The issued attestation still fills: the refusals above burned no nonce of its own.
        #expect(try await drive.fill(issued, fields: [.password]).outcome == "filled")
    }

    @Test("a fill with nothing requested, or a field the payload lacks, sets nothing")
    func emptyRequests() async throws {
        let fake = VaultFakeExecutor()
        let drive = await Drive(fake)
        let none = try #require(await drive.attestation())
        #expect(try await drive.fill(none, fields: []).outcome == "executorFailed")
        let unknown = try #require(await drive.attestation())
        #expect(try await drive.fill(unknown, fields: [VaultFillField(rawValue: "pin")]).outcome == "executorFailed")
        #expect(await fake.fieldsSetCount() == 0)
    }

    // MARK: Descriptions

    @Test("the honest fake's description, dump and mirror show its ID prefix and nothing it opened")
    func honestDescriptions() async throws {
        let fake = VaultFakeExecutor()
        let drive = await Drive(fake)
        let attestation = try #require(await drive.attestation())
        _ = try await drive.fill(attestation, fields: [.username, .password, .totp])
        var dumped = ""
        dump(fake, to: &dumped)
        let prefix = String(drive.record.executorID.prefix(8))
        for text in [String(describing: fake), String(reflecting: fake), dumped] {
            #expect(text.contains(prefix))
            #expect(!carriesSentinel(text))
            #expect(!text.contains(drive.record.signingKey.map { String(format: "%02x", $0) }.joined()))
        }
        #expect(Mirror(reflecting: fake).children.count == 1)
    }

    @Test("the leaking fakes do leak, so the suite's scan has something to catch")
    func leakingDescriptions() async throws {
        let fake = VaultFakeExecutor(faults: [.leaksInDescription, .leaksInError])
        let drive = await Drive(fake)
        let attestation = try #require(await drive.attestation())
        _ = try await drive.fill(attestation, fields: [.password])
        #expect(carriesSentinel(String(describing: fake)))
        let error = await fake.attest(
            VaultAttestRequest(
                executorID: drive.record.executorID, nonce: Drive.nonce(),
                target: VaultFillTarget(workspaceID: "workspace-fake", ref: "no-such-element")))
        guard case .failure(let failure) = error else {
            Issue.record("an unknown element was attested")
            return
        }
        #expect(carriesSentinel(failure.reason))
    }

    @Test("a fault is a test input: the honest fake has none")
    func faultsAreOptIn() async throws {
        let honest = VaultFakeExecutor()
        let drive = await Drive(honest)
        let attestation = try #require(await drive.attestation())
        let receipt = try await drive.fill(attestation, fields: [.password])
        #expect(receipt.outcome == "filled" && receipt.filled == [.password])
        #expect(receipt.fillMode == .axSet)
        #expect(receipt.checks.contains("secureField") && receipt.checks.contains("sameElement"))
        #expect(receipt.checks.count <= 32)
    }
}
