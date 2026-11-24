import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaVaultExecutorConformance

@testable import HydrangeaVault
@testable import HydrangeaVaultTools

// The rig for the vault tools' tests (credential vault plan §6.2.5 P5 "Tests"): a real replicator holding one entry, a real
// executor registry, P4's fake executor, and a real broker over them, with the three tools registered on top. Every fill goes
// through the broker to the fake and back through a signed receipt; no outcome is built by hand.
//
// Secrets never appear (plan §6.2.7): the secret, the username and the TOTP seed below are recognisable sentinels that are
// only ever compared, never printed, and a failed check names the path, not the value. `Sentinels.leaks(in:)` is the scan
// every test applies to what it holds.

/// Collects values handed over from another task. Only appended to and read; every read is of a finished call.
final class ToolsRecorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.withLock { stored.append(value) } }
    var values: [Value] { lock.withLock { stored } }
}

/// What the tools' session resolver answers, changeable by a test.
final class ToolsSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var context: VaultSessionContext?
    init(_ context: VaultSessionContext?) { self.context = context }
    func set(_ context: VaultSessionContext?) { lock.withLock { self.context = context } }
    /// The configured session, with the lease token the call arrived on (handles are derived from it).
    func resolve(for call: HostToolContext) -> VaultSessionContext? {
        lock.withLock {
            guard var session = context else { return nil }
            session.leaseToken = call.token
            return session
        }
    }
}

final class ToolsMemoryStore: EnumerableSecretStore, @unchecked Sendable {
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

/// Directory and transport of a node with no peers: nothing is pinned and nothing is sent.
struct ToolsNoMesh: VaultReplicatorDirectory, VaultReplicatorTransport {
    func facts(for deviceID: String) async -> VaultDeviceFacts? { nil }
    func advertisesVaultEntries(_ deviceID: String, over link: VaultLink?) async -> Bool { false }
    func push(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool { false }
    func sendNeed(_ need: WireCredentialNeed, to deviceID: String) async -> Bool { false }
}

/// The values no result, log line, audit event, description or error may carry.
enum Sentinels {
    static let password = "SENTINEL-PASSWORD-7f3a"
    static let username = "SENTINEL-USER-7f3a@example.com"
    static let totpSeed = "JBSWY3DPEHPK3PXP"
    static let reason = "SENTINEL-REASON-7f3a"

    /// RFC 4648 base32 without padding, upper case.
    static func base32(_ bytes: [UInt8]) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = ""
        var buffer = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    /// Every spelling of `value` the scan looks for: as written, lower case, hex, base64 and base32.
    static func forms(of value: String) -> [String] {
        let bytes = Array(value.utf8)
        return [
            value, value.lowercased(), bytes.map { String(format: "%02x", $0) }.joined(),
            Data(bytes).base64EncodedString(), base32(bytes),
        ]
    }

    /// The sentinels (not the reason, which the operator's own prompt carries by design) and the current TOTP code.
    static func secretForms(totpCode: String?) -> [String] {
        var forms = [password, username, totpSeed].flatMap(Self.forms(of:))
        // The username's local part alone: the hint must be masked.
        forms.append("SENTINEL-USER-7f3a")
        forms.append("sentinel-user-7f3a")
        if let totpCode { forms.append(totpCode) }
        return forms
    }

    /// The names (never the values) of the sentinel forms found in `text`.
    static func leaks(in text: String, totpCode: String? = nil) -> [Int] {
        let haystack = text
        return secretForms(totpCode: totpCode).enumerated().compactMap { index, form in
            haystack.contains(form) ? index : nil
        }
    }
}

struct ToolsRig {
    static let selfID = "device-self"
    static let workspace = "workspace-fake"
    static let entryID = UUID(uuidString: "0b5e3c2a-7d41-4f6e-9a10-0000000000a1")!
    static let leaseToken = "tool-lease-token-1"

    let identity = DeviceIdentity()
    let backing = ToolsMemoryStore()
    let replicator: VaultReplicator
    let registry: VaultExecutorRegistry
    let fake: VaultFakeExecutor
    let broker: VaultBroker
    let audits = ToolsRecorder<VaultAuditDraft>()
    let logs = ToolsRecorder<String>()
    let operatorPrompts = ToolsRecorder<String>()
    let operatorWorkspaces = ToolsRecorder<String>()
    let session: ToolsSessionBox
    let tools: [HostTool]
    let totp = VaultTOTP(seedBase32: Sentinels.totpSeed)

    static var nowMilliseconds: Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

    /// - Parameters:
    ///   - label: the entry's label, as authored (the broker cleans what the list shows).
    ///   - page: what the fake executor attests.
    ///   - mode: the entry's grant mode.
    init(
        label: String = "Sentinel Bank", page: VaultConformancePage = .secureLogin,
        mode: VaultGrant.Mode = .standing, approvals: VaultApprovalPort? = nil
    ) async throws {
        let identity = self.identity
        let audits = self.audits
        let logs = self.logs
        let totp = self.totp
        let facts = VaultDeviceFacts(
            deviceID: Self.selfID, kind: .mac, isGuest: false, scope: .control,
            signingPublicKey: identity.signingPublicKey)
        let store = VaultLocalStore(store: backing)
        let mesh = ToolsNoMesh()
        let replicator = VaultReplicator(
            selfFacts: facts, sealingPublicKey: identity.staticPublicKey, store: store, directory: mesh,
            transport: mesh, open: { _, _ in nil }, keepsRecentlyDeleted: false,
            audit: { audits.append($0) }, log: { _, line in logs.append(line) })
        let registry = VaultExecutorRegistry(
            selfDeviceID: Self.selfID, selfIsMac: true, store: store,
            sign: { try identity.sign($0) }, log: { logs.append($0) })
        let fake = VaultFakeExecutor(hostDeviceID: Self.selfID, workspaceID: Self.workspace, page: page)
        _ = try await registry.register(fake)

        let now = Self.nowMilliseconds
        let entry = VaultEntry(
            id: Self.entryID, version: 1,
            clock: VaultEntryClock(ms: now - 60_000, deviceID: Self.selfID),
            lineage: Date(timeIntervalSince1970: Double(now - 3_600_000) / 1000),
            label: label, kind: .webLogin, username: Sentinels.username, revealUsername: false,
            secret: .password(Sentinels.password), totp: totp,
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            delivery: [VaultDelivery(deviceID: Self.selfID)],
            grant: VaultGrant(
                mode: mode, devices: [Self.selfID], executors: [VaultFakeExecutor.executorClass], minTier: .B),
            limits: VaultLimits(),
            grantLease: VaultGrantLease(
                expiresAt: Date(timeIntervalSince1970: Double(now) / 1000 + 86_400), renewedBy: "device-renewer"))
        try await replicator.commitAuthored(entry)

        let prompts = operatorPrompts
        let workspaces = operatorWorkspaces
        let broker = VaultBroker(
            replicator: replicator, registry: registry, transport: registry, approvals: approvals,
            operatorHandoff: { workspace, prompt in
                workspaces.append(workspace)
                prompts.append(prompt)
                return true
            },
            macTrust: { _ in true },
            audit: { draft in
                audits.append(draft)
                return UInt64(audits.values.count)
            },
            log: { logs.append($0) },
            nowMilliseconds: { Self.nowMilliseconds },
            monotonicNanoseconds: { DispatchTime.now().uptimeNanoseconds },
            allowsFakeExecutor: true,
            // B6 (Q22): the fake executor's page is in a browser production does not allow; tests add it, as the
            // broker's own harness does (`BrokerFixture.fakeBrowser`).
            browsers: VaultBrowserAllowlist.production.adding(
                .macOS(bundleID: "com.example.fakebrowser", teamID: "FAKETEAM01")))

        let box = ToolsSessionBox(
            VaultSessionContext(
                sessionID: "tool-session-1", requesterDeviceID: Self.selfID, product: nil,
                leaseToken: Self.leaseToken, workspaceIDs: [Self.workspace]))
        self.replicator = replicator
        self.registry = registry
        self.fake = fake
        self.broker = broker
        self.session = box
        self.tools = VaultHostTools.make(broker: broker, session: { box.resolve(for: $0) })
    }

    func tool(_ name: String) -> HostTool? { tools.first { $0.name == name } }

    func context(token: String = ToolsRig.leaseToken, session: String = "tool-session-1") -> HostToolContext {
        HostToolContext(sessionID: SessionID(rawValue: session), backend: .claudeCode, placement: .host, token: token)
    }

    /// Calls the named tool as the agent does, with `arguments` as the model wrote them.
    func call(_ name: String, _ arguments: JSONValue, token: String = ToolsRig.leaseToken) async -> HostToolResult {
        guard let tool = tool(name) else { return HostToolResult.text("no such tool", isError: true) }
        return await tool.handler(HostToolCall(arguments: arguments, context: context(token: token)))
    }

    /// The handle `credentials_list` gives this lease for the entry.
    func handle(token: String = ToolsRig.leaseToken) async -> String? {
        let result = await call(VaultHostTools.listName, [:], token: token)
        return ToolOutput(result)?.credentials.first?.handle
    }

    /// The current TOTP code of the entry, for the scan.
    var currentTOTPCode: String? {
        VaultTOTPGenerator.code(totp, atMilliseconds: Self.nowMilliseconds)
    }

    /// Everything the rig captured, as one text for the scan: log lines, audit drafts (their description and dump) and the
    /// prompts handed to the operator port. The prompts carry the cleaned operator reason by design, never a secret, so
    /// they are scanned for the secret forms only (`Sentinels.reason` is not among them).
    func captured() -> String {
        var text = logs.values.joined(separator: "\n")
        text += "\n" + audits.values.map { String(describing: $0) + String(reflecting: $0) }.joined(separator: "\n")
        text += "\n" + operatorPrompts.values.joined(separator: "\n")
        return text
    }
}

/// One tool result, read back as the agent's JSON, with the marker checked on the way.
struct ToolOutput {
    struct Credential {
        var handle: String
        var label: String?
        var kind: String
        var origins: [String]
        var usernameHint: String?
        var grant: String
        var fillable: Bool
        var notFillableReason: String?
    }

    let text: String
    let isError: Bool
    let json: JSONValue
    let isMarked: Bool

    /// nil when the result is not one text block of JSON.
    init?(_ result: HostToolResult) {
        guard result.content.count == 1, case .object(let block) = result.content[0],
            block["type"] == JSONValue.string("text"), case .string(let text)? = block["text"],
            let json = try? JSONValue(parsing: text)
        else { return nil }
        self.text = text
        self.isError = result.isError
        self.json = json
        self.isMarked = VaultPrivateResult.isMarked(.array(result.content))
    }

    var outcome: String? { json["outcome"]?.stringValue }
    var reason: String? { json["reason"]?.stringValue }
    var filled: [String] { json["filled"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
    var auditID: Int? { json["auditID"]?.intValue }
    var suspended: Bool { json["suspended"]?.boolValue ?? false }
    var count: Int? { json["count"]?.intValue }

    var credentials: [Credential] {
        (json["credentials"]?.arrayValue ?? []).compactMap { value in
            guard let handle = value["handle"]?.stringValue, let kind = value["kind"]?.stringValue,
                let grant = value["grant"]?.stringValue, let fillable = value["fillable"]?.boolValue
            else { return nil }
            return Credential(
                handle: handle, label: value["label"]?.stringValue, kind: kind,
                origins: (value["origins"]?.arrayValue ?? []).compactMap(\.stringValue),
                usernameHint: value["usernameHint"]?.stringValue, grant: grant, fillable: fillable,
                notFillableReason: value["notFillableReason"]?.stringValue)
        }
    }
}
