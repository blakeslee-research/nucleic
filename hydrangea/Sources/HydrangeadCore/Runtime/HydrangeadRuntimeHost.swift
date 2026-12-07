import Foundation
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The daemon's approval policy: the SDK's generic classifier, then `.unknown`. No call needs an
/// explicit decision until the host registers tools that do (a question, a plan review).
public struct HydrangeadApprovalPolicy: HydrangeaApprovalPolicy {
    public var table: ToolRiskTable

    public init(table: ToolRiskTable = ToolRiskTable()) {
        self.table = table
    }

    public func risk(toolName: String, input: JSONValue) -> Risk {
        GenericRiskClassifier.classify(toolName: toolName, input: input, table: table)
    }

    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
}

/// One in-memory broker per session, and the daemon-wide view the control API answers from.
public final class HydrangeadApprovalBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var brokers: [SessionID: InMemoryApprovalBroker] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func broker(for session: SessionID) -> InMemoryApprovalBroker {
        lock.withLock {
            if let existing = brokers[session] { return existing }
            let created = InMemoryApprovalBroker(now: now)
            brokers[session] = created
            return created
        }
    }

    /// Every outstanding request, oldest first.
    public func outstanding() async -> [ApprovalRequest] {
        var all: [ApprovalRequest] = []
        for broker in lock.withLock({ Array(brokers.values) }) {
            all += await broker.outstandingRequests()
        }
        return all.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
    }

    /// Answer `id` on whichever session's broker holds it.
    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome
    {
        var outcome = ApprovalResolveOutcome.unknownID
        for broker in lock.withLock({ Array(brokers.values) }) {
            let result = await broker.resolve(id, decision, by: responder)
            if result != .unknownID { return result }
            outcome = result
        }
        return outcome
    }

    /// The session ended: deny what it still waits on and drop its broker.
    public func end(_ session: SessionID, reason: String) async {
        let broker = lock.withLock { brokers.removeValue(forKey: session) }
        await broker?.cancelOutstanding(reason: reason)
    }
}

/// Credentials a headless host holds, in the node's rooted secrets directory
/// (`HydrangeadConfiguration.secretsDirectory`, 0600 files in a 0700 directory), one file per kind
/// named `credential.<kind>` (see ``HydrangeadCredentialStore``):
///
/// - **Static provider keys** hold the key as UTF-8 text. A key outranks the subscription login of
///   its provider, as it does in the providers' own CLIs.
/// - **OAuth kinds** (the logins the linked plugins sign in: `hydrangead login <provider>`, D1
///   slice 5b) hold the provider's credential file, refreshed through the plugin's login flow by
///   ``HydrangeadOAuthCredentials`` before a run and on a timer. They are served as the provider's
///   CLI wants them: Claude's access token in `CLAUDE_CODE_OAUTH_TOKEN` (any placement), and for
///   a provider that keeps its login in a home directory (Codex, Grok) a daemon-kept home the
///   variable points at: on the host the daemon's own home, and in a session container the
///   session's copy the placement mounted at
///   ``HydrangeadSessionPlacement/credentialHomeGuestPath(_:)`` (a container created before the
///   login has no such mount and gets nothing until it is recreated). A kind that needs a new
///   sign-in is served as nothing, so the CLI says so itself.
///
/// With no directory, or no file, the port holds nothing and every backend reads its own ambient
/// environment and CLI login. A refresh token is never handed out: ``secret(_:)`` answers nil for an
/// OAuth kind, and the homes are files the daemon owns.
public struct HydrangeadCredentialPort: HydrangeaCredentialPort {
    /// The rooted secrets directory, or nil for a port that holds nothing.
    public let directory: URL?
    /// The OAuth logins, or nil for a port that serves static keys only.
    public let oauth: HydrangeadOAuthCredentials?

    public init(directory: URL? = nil, oauth: HydrangeadOAuthCredentials? = nil) {
        self.directory = directory
        self.oauth = oauth
    }

    /// The file a kind's key lives in.
    public func url(for kind: CredentialKind) -> URL? {
        directory.map { HydrangeadCredentialStore(directory: $0).credentialURL(kind) }
    }

    /// The kinds whose files hold a login rather than a key.
    static let oauthKinds: Set<String> = Set(HydrangeadLoginProvider.linked.map(\.kind.rawValue))

    /// The subscription logins' bearers: Claude's access token while it has not expired, and the
    /// access token of Grok's login. Codex keeps its login in a file its CLI reads.
    public func freshAccessToken(_ kind: CredentialKind) async -> String? {
        switch kind {
        case .claudeOAuth:
            guard let json = await oauth?.credential(for: kind) else { return nil }
            let file = ClaudeCredentialFile()
            guard let expiry = file.freshness(json), expiry > Date().timeIntervalSince1970 * 1000
            else { return nil }
            return file.accessToken(json)
        case .grokAuth:
            guard let json = await oauth?.credential(for: kind),
                let key = GrokCredentialFormat.reconciledEntry(json)?["key"] as? String,
                !key.isEmpty
            else { return nil }
            return key
        default:
            return nil
        }
    }

    public func secret(_ kind: CredentialKind) async -> String? {
        guard !Self.oauthKinds.contains(kind.rawValue), let url = url(for: kind),
            let text = HydrangeadCredentialStore.text(at: url)
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The provider's own variables for the backend: its API key when one is stored, else its
    /// subscription login. The variable names are the providers' (their CLIs read them), not the
    /// host's.
    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        let variable: (key: CredentialKind, name: String, login: CredentialKind?, home: String?)?
        switch backend {
        case .claudeCode: variable = (.anthropicAPIKey, "ANTHROPIC_API_KEY", .claudeOAuth, nil)
        case .codex, .codexExec: variable = (.openAIAPIKey, "OPENAI_API_KEY", .codexAuth, "CODEX_HOME")
        case .grok: variable = (.xaiAPIKey, "XAI_API_KEY", .grokAuth, "GROK_HOME")
        // Antigravity: never hand it a stored credential. Its terms forbid using its OAuth tokens
        // outside its own runtime, and `agy` reads its sign-in from the keyring itself.
        case .opencode, .hermes, .cursorAgent, .openclaw, .antigravity, .acp: variable = nil
        }
        guard let variable else { return [:] }
        if let key = await secret(variable.key) { return [variable.name: key] }
        guard let login = variable.login else { return [:] }
        if variable.home == nil {
            guard let token = await freshAccessToken(login) else { return [:] }
            return ["CLAUDE_CODE_OAUTH_TOKEN": token]
        }
        guard let name = variable.home else { return [:] }
        switch placement {
        case .host:
            // The CLI reads its login from the daemon's home directory on this machine.
            guard let home = await oauth?.home(for: login) else { return [:] }
            return [name: home.path]
        case .container(let spec):
            // The CLI reads the session's copy the placement mounted; asking for the login first
            // refreshes it when due, which rewrites the session homes too.
            let guest = HydrangeadSessionPlacement.credentialHomeGuestPath(login)
            guard spec.mounts.contains(where: { $0.container == guest }),
                await oauth?.credential(for: login) != nil
            else { return [:] }
            return [name: guest]
        case .vm:
            return [:]
        }
    }

    public func subscriptionPlan(_ kind: CredentialKind) async -> String? {
        guard kind == .codexAuth, let json = await oauth?.credential(for: kind) else { return nil }
        return CodexCredentialFile().subscriptionPlanType(json)
    }
}

/// Where the daemon's runtime host writes backend diagnostics: its standard error, one line each,
/// prefixed the way the rest of the daemon's lines are. `debug` lines are dropped.
public struct HydrangeadLogSink: HydrangeaLogSink {
    public init() {}

    public func log(_ level: HydrangeaLogLevel, _ message: String) {
        guard level != .debug else { return }
        FileHandle.standardError.write(Data("hydrangead: plugin: \(level.rawValue): \(message)\n".utf8))
    }
}

/// Termination with escalation. Stall detection is not run yet (it needs the process sampler A2
/// P11 moves into the SDK), so `supervise` registers and never reports.
public actor HydrangeadProcessSupervision: HydrangeaProcessSupervisionPort {
    private var watched: Set<String> = []

    public init() {}

    public func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken {
        let token = SupervisionToken(id: UUID().uuidString)
        watched.insert(token.id)
        return token
    }

    public func end(_ token: SupervisionToken) async {
        watched.remove(token.id)
    }

    public func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async {
        await escalate(handle, first: SIGTERM, graceNanos: graceNanos)
    }

    public func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async {
        await escalate(handle, first: SIGINT, graceNanos: graceNanos)
    }

    /// Signal, then SIGKILL once the grace passes without an exit. The exit wait cannot be
    /// cancelled, so it runs unstructured (a task group would wait for it) and the grace is polled.
    private func escalate(_ handle: any ProcessHandle, first: Int32, graceNanos: UInt64) async {
        let exited = ExitFlag()
        handle.sendSignal(first)
        Task {
            _ = await handle.wait()
            exited.set()
        }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ graceNanos
        while !exited.isSet, DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if !exited.isSet { handle.sendSignal(SIGKILL) }
    }
}

private final class ExitFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// `HydrangeaRuntimeHost` for the daemon: the ports a plugin backend reaches, all SDK-built.
public struct HydrangeadRuntimeHost: HydrangeaRuntimeHost {
    public let brokers: HydrangeadApprovalBrokers
    public let approvalPolicy: any HydrangeaApprovalPolicy
    public let credentials: any HydrangeaCredentialPort
    public let workspaces: any HydrangeaWorkspaceExecPort
    public let toolEndpoint: any HydrangeaToolEndpointPort
    public let supervision: any HydrangeaProcessSupervisionPort

    public init(
        brokers: HydrangeadApprovalBrokers, approvalPolicy: any HydrangeaApprovalPolicy,
        credentials: any HydrangeaCredentialPort, workspaces: any HydrangeaWorkspaceExecPort,
        toolEndpoint: any HydrangeaToolEndpointPort,
        supervision: any HydrangeaProcessSupervisionPort
    ) {
        self.brokers = brokers
        self.approvalPolicy = approvalPolicy
        self.credentials = credentials
        self.workspaces = workspaces
        self.toolEndpoint = toolEndpoint
        self.supervision = supervision
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        brokers.broker(for: session)
    }

    /// No lock system on the daemon yet: every edit goes through.
    public var editGate: (any HydrangeaEditGatePort)? { nil }
}
