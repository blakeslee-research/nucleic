import Foundation

// MARK: - Identifiers

public struct SessionID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public static func generate() -> SessionID { SessionID(rawValue: UUID().uuidString) }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    public var description: String { rawValue }
    /// Short prefix for logs — structural metadata only (OBSERVABILITY A.1).
    public var short: String { String(rawValue.prefix(8)) }
}

public struct ApprovalID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public static func generate() -> ApprovalID { ApprovalID(rawValue: UUID().uuidString) }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    public var description: String { rawValue }
}

public enum BackendID: String, Sendable, Codable {
    case claudeCode
    case codex
    case codexExec
}

public typealias WorktreePath = String

// MARK: - Capabilities (BACKEND_PROTOCOL §2.1)

public struct BackendCapabilities: Sendable {
    public var interactiveApprovals: Bool
    public var allowAlwaysScopes: Set<AlwaysScope>
    public var canModifyToolInput: Bool
    public var partialMessageStreaming: Bool
    public var emitsThinking: Bool
    public var emitsFileChangeEvents: Bool
    public var nativeResume: Bool
    public var sandboxModes: [SandboxMode]
    public var followUpWhileRunning: Bool

    public init(
        interactiveApprovals: Bool,
        allowAlwaysScopes: Set<AlwaysScope>,
        canModifyToolInput: Bool,
        partialMessageStreaming: Bool,
        emitsThinking: Bool,
        emitsFileChangeEvents: Bool,
        nativeResume: Bool,
        sandboxModes: [SandboxMode],
        followUpWhileRunning: Bool
    ) {
        self.interactiveApprovals = interactiveApprovals
        self.allowAlwaysScopes = allowAlwaysScopes
        self.canModifyToolInput = canModifyToolInput
        self.partialMessageStreaming = partialMessageStreaming
        self.emitsThinking = emitsThinking
        self.emitsFileChangeEvents = emitsFileChangeEvents
        self.nativeResume = nativeResume
        self.sandboxModes = sandboxModes
        self.followUpWhileRunning = followUpWhileRunning
    }
}

public enum SandboxMode: String, Sendable, Codable {
    case readOnly = "read-only"
    case workspaceWrite = "workspace-write"
    case fullAccess = "danger-full-access"
}

/// Request to run a session's `claude` process inside an Apple `container` (an isolated
/// Linux VM) instead of on the host. Built by `SessionController` from `Project.sandbox`
/// and carried on `RunSpec`/`ResumeSpec`; consumed by `ClaudeCodeBackend` (which wraps the
/// invocation in `container exec`) and `ContainerManager` (lifecycle). `nil` → host-spawned.
public struct ContainerSpec: Sendable, Equatable {
    /// One bind mount: a host path made visible inside the container.
    public struct Mount: Sendable, Equatable {
        public let host: String
        public let container: String
        public let readOnly: Bool
        public init(host: String, container: String, readOnly: Bool) {
            self.host = host
            self.container = container
            self.readOnly = readOnly
        }
    }

    /// Stable container name for this session (e.g. `nucleic-<sessionID.short>`).
    public let name: String
    /// Image reference to run (already resolved to the bundled default if no override).
    public let image: String
    /// Bind mounts. Repo root + worktree base are mounted at their identical host paths so
    /// git worktree links and the cwd-hash resolve; `~/.claude` is mounted read-only at a
    /// staging path and seeded into a writable claude-home.
    public let mounts: [Mount]
    /// Working directory inside the container (the session's worktree path).
    public let workdir: String
    /// Environment passed into the `claude` process (e.g. ANTHROPIC_API_KEY).
    public let env: [String: String]
    /// Stop the container after this much inactivity.
    public let idleTimeout: TimeInterval
    /// Read-only staging path where the host `~/.claude` is mounted inside the container.
    public let claudeHomeStaging: String
    /// Writable path seeded from the staging copy and used as the container's `~/.claude`.
    public let claudeHomeWritable: String

    public init(
        name: String,
        image: String,
        mounts: [Mount],
        workdir: String,
        env: [String: String],
        idleTimeout: TimeInterval,
        claudeHomeStaging: String,
        claudeHomeWritable: String
    ) {
        self.name = name
        self.image = image
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.claudeHomeStaging = claudeHomeStaging
        self.claudeHomeWritable = claudeHomeWritable
    }
}

// MARK: - Run / resume / input specs (BACKEND_PROTOCOL §2.2)

public enum ApprovalPolicy: Sendable {
    case interactive
    /// Non-interactive backends (Codex exec) or unattended runs: a fixed rule set,
    /// fail-closed for anything unmatched (BACKEND_PROTOCOL §4.2).
    case fixed(rules: [FixedRule])

    public struct FixedRule: Sendable {
        public enum Effect: Sendable { case allow, deny }
        public let toolName: String
        public let pattern: String?
        public let effect: Effect

        public init(toolName: String, pattern: String? = nil, effect: Effect) {
            self.toolName = toolName
            self.pattern = pattern
            self.effect = effect
        }
    }
}

public struct RunSpec: Sendable {
    public let sessionID: SessionID
    public let worktree: WorktreePath
    public let prompt: AgentInput
    public let model: String?
    public let effort: String?
    /// Run with Claude's auto permission mode (its classifier auto-approves safe
    /// actions; the rest still route to our approval tool).
    public let autoApprove: Bool
    public let approvalPolicy: ApprovalPolicy
    public let sandbox: SandboxMode?
    /// When set, run `claude` inside this Apple `container` instead of on the host.
    public let container: ContainerSpec?
    public let mcpConfigPath: URL?
    public let appendSystemPrompt: String?
    public let extraEnv: [String: String]
    public let extraArgs: [String]

    public init(
        sessionID: SessionID,
        worktree: WorktreePath,
        prompt: AgentInput,
        model: String? = nil,
        effort: String? = nil,
        autoApprove: Bool = false,
        approvalPolicy: ApprovalPolicy = .interactive,
        sandbox: SandboxMode? = nil,
        container: ContainerSpec? = nil,
        mcpConfigPath: URL? = nil,
        appendSystemPrompt: String? = nil,
        extraEnv: [String: String] = [:],
        extraArgs: [String] = []
    ) {
        self.sessionID = sessionID
        self.worktree = worktree
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.autoApprove = autoApprove
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
        self.container = container
        self.mcpConfigPath = mcpConfigPath
        self.appendSystemPrompt = appendSystemPrompt
        self.extraEnv = extraEnv
        self.extraArgs = extraArgs
    }
}

public struct ResumeSpec: Sendable {
    public let sessionID: SessionID
    public let backendSessionID: String
    public let worktree: WorktreePath
    /// The follow-up user message for this resumed turn (nil = re-attach only).
    public let prompt: AgentInput?
    public let model: String?
    public let effort: String?
    public let autoApprove: Bool
    public let fork: Bool
    /// When set, resume `claude` inside this Apple `container` instead of on the host.
    public let container: ContainerSpec?

    public init(
        sessionID: SessionID, backendSessionID: String, worktree: WorktreePath,
        prompt: AgentInput? = nil, model: String? = nil, effort: String? = nil,
        autoApprove: Bool = false, fork: Bool = false, container: ContainerSpec? = nil
    ) {
        self.sessionID = sessionID
        self.backendSessionID = backendSessionID
        self.worktree = worktree
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.autoApprove = autoApprove
        self.fork = fork
        self.container = container
    }
}

public struct AgentInput: Sendable {
    public enum Part: Sendable {
        case text(String)
        case context(label: String, body: String)
    }
    public let parts: [Part]

    public init(parts: [Part]) { self.parts = parts }
    public init(text: String) { self.parts = [.text(text)] }

    /// Flattened user-facing text (for the injected `userText` transcript event).
    public var plainText: String? {
        let pieces = parts.map { part -> String in
            switch part {
            case .text(let text): return text
            case .context(let label, let body): return "[\(label)]\n\(body)"
            }
        }
        let joined = pieces.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - The backend protocol (BACKEND_PROTOCOL §2)

public protocol AgentBackend: Sendable {
    static var id: BackendID { get }
    var capabilities: BackendCapabilities { get }

    /// Begin a fresh run in a prepared worktree. Returns the live event stream.
    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error>

    /// Reattach to an existing backend session (native resume).
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error>

    /// Queue a follow-up user turn on a running session.
    func send(_ input: AgentInput) async throws

    /// Answer an outstanding approval. Throws if the backend lacks interactive approvals.
    func respond(to approvalID: ApprovalID, _ decision: Decision) async throws

    /// Cooperative interrupt of the current turn (keeps session resumable).
    func interrupt() async

    /// Terminate the process/connection and release resources.
    func shutdown() async
}

public enum BackendError: Error, Sendable {
    case unsupported(String)
    case notRunning
    case spawnFailed(String)
    case protocolViolation(String)
}
