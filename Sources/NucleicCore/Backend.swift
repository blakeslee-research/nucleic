import Foundation

// Identifiers (SessionID/ApprovalID/BackendID/WorktreePath) and AgentInput now live in
// NucleicProtocol/CoreIdentifiers.swift so the sync wire layer shares them with iOS.
// NucleicCore re-exports NucleicProtocol (ProtocolExports.swift), so they stay in scope here.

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
    /// Install Nucleic's `git` interceptor shim ahead of real git on PATH (Nucleic Control
    /// containers). The shim execs real git and reports each invocation back to the host so
    /// merges and other git ops are observed with certainty. The runtime callback URL + token
    /// are injected into the exec env by `ClaudeCodeBackend` (gateway/port/token aren't known
    /// until the container and approval server are up), so the spec only carries the flag.
    public let installGitInterceptor: Bool
    /// CPU count for the container VM (`container run --cpus`).
    public let cpus: Int
    /// Memory for the container VM in GiB (`container run --memory Ng`).
    public let memoryGiB: Int
    /// UID the agent (`claude` + its subprocesses) runs as inside the container, via
    /// `container exec --user`. `nil` → root (uid 0). Set to the *host* uid for a sandboxed
    /// session so the agent owns the bind-mounted repo/worktree/claude-home (Apple's `container`
    /// maps the host owner onto the mounts) while the root-installed instrumentation (the git +
    /// command shims, the bash tracer, `/etc/gitconfig`) stays read-only to it — the agent can run
    /// it but not tamper with it. The container's own root process (`sleep infinity`) and the
    /// admin execs that install the instrumentation still run as root; only the agent drops down.
    public let runAsUID: Int?
    /// GID paired with `runAsUID` (the host gid). `nil` → root's group.
    public let runAsGID: Int?

    public init(
        name: String,
        image: String,
        mounts: [Mount],
        workdir: String,
        env: [String: String],
        idleTimeout: TimeInterval,
        claudeHomeStaging: String,
        claudeHomeWritable: String,
        installGitInterceptor: Bool = false,
        cpus: Int = ContainerServiceSettings.defaultContainerCPUs,
        memoryGiB: Int = ContainerServiceSettings.defaultContainerMemoryGiB,
        runAsUID: Int? = nil,
        runAsGID: Int? = nil
    ) {
        self.name = name
        self.image = image
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.claudeHomeStaging = claudeHomeStaging
        self.claudeHomeWritable = claudeHomeWritable
        self.installGitInterceptor = installGitInterceptor
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.runAsUID = runAsUID
        self.runAsGID = runAsGID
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
    /// Expose the `host_exec` tool so the (sandboxed) agent can request to build/run on the
    /// host, each call approval-gated and never auto-approved (HOST_EXEC).
    public let allowHostExec: Bool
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
        allowHostExec: Bool = false,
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
        self.allowHostExec = allowHostExec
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
    /// Expose the `host_exec` tool on this resumed turn (HOST_EXEC). See `RunSpec`.
    public let allowHostExec: Bool
    /// Re-applied every resumed turn (the CLI doesn't persist it across `--resume`), so
    /// environment guidance like the sandbox build instructions stays in effect. See `RunSpec`.
    public let appendSystemPrompt: String?

    public init(
        sessionID: SessionID, backendSessionID: String, worktree: WorktreePath,
        prompt: AgentInput? = nil, model: String? = nil, effort: String? = nil,
        autoApprove: Bool = false, fork: Bool = false, container: ContainerSpec? = nil,
        allowHostExec: Bool = false, appendSystemPrompt: String? = nil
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
        self.allowHostExec = allowHostExec
        self.appendSystemPrompt = appendSystemPrompt
    }
}

// AgentInput moved to NucleicProtocol/CoreIdentifiers.swift (now Codable for the wire).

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

/// Shared diagnostics for the agent backends (Claude/Codex), so an abnormal CLI exit reads the
/// same way no matter which backend spawned it.
public enum BackendDiagnostics {
    /// Build the user-facing message for an abnormal (non-zero) CLI exit. The status-137 case is
    /// called out explicitly: `137 = 128 + 9` (SIGKILL). When the agent runs inside a sandbox
    /// container that almost always means the container hit its `--memory` ceiling and the in-VM
    /// Linux OOM-killer killed it — nothing on the host is killing the process (in a *shared*
    /// sandbox a competing agent's process can also be the killer). Both point at the same lever:
    /// more container memory (Settings → Sandbox) or fewer concurrent sessions. Without the
    /// container context (host-spawned) we still name the SIGKILL so "status 137" isn't a dead end.
    public static func abnormalExitMessage(
        tool: String, exitCode: Int32, stderrTail: String, containerized: Bool
    ) -> String {
        let tail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = tail.isEmpty ? "" : ": \(tail)"
        // 137 = 128 + SIGKILL(9). A bare `Process.terminationStatus` of -9 (when the wrapper itself
        // is signalled rather than its child) means the same thing; treat both as an OOM kill.
        if exitCode == 137 || exitCode == -9 {
            if containerized {
                return "\(tool) was killed (SIGKILL, status 137) — the sandbox container ran out of "
                    + "memory. Raise the container's memory in Settings → Sandbox, or run fewer "
                    + "sessions at once\(suffix.isEmpty ? "." : suffix)"
            }
            return "\(tool) was killed (SIGKILL, status 137) — most likely out of memory\(suffix.isEmpty ? "." : suffix)"
        }
        return "\(tool) exited with status \(exitCode)\(suffix)"
    }
}
