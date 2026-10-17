import Foundation
import HydrangeaProtocol

// MARK: - Tool endpoint (HYDRANGEA_RUNTIME_PORT §3.4)

/// The six platform-tool grants on a run, plus the directories a session VM shares.
public struct PlatformToolGrants: Sendable, Equatable {
    public var hostExec: Bool
    public var macVMExec: Bool
    public var macVMComputer: Bool
    public var linuxVMExec: Bool
    public var linuxVMComputer: Bool
    public var agentContainers: Bool
    public var vmShareRoots: [String]

    public init(
        hostExec: Bool = false, macVMExec: Bool = false, macVMComputer: Bool = false,
        linuxVMExec: Bool = false, linuxVMComputer: Bool = false, agentContainers: Bool = false,
        vmShareRoots: [String] = []
    ) {
        self.hostExec = hostExec
        self.macVMExec = macVMExec
        self.macVMComputer = macVMComputer
        self.linuxVMExec = linuxVMExec
        self.linuxVMComputer = linuxVMComputer
        self.agentContainers = agentContainers
        self.vmShareRoots = vmShareRoots
    }

    public init(_ run: RunSpec) {
        self.init(
            hostExec: run.allowHostExec, macVMExec: run.allowMacVMExec,
            macVMComputer: run.allowMacVMComputer, linuxVMExec: run.allowLinuxVMExec,
            linuxVMComputer: run.allowLinuxVMComputer, agentContainers: run.allowAgentContainers,
            vmShareRoots: run.vmShareRoots)
    }

    public init(_ resume: ResumeSpec) {
        self.init(
            hostExec: resume.allowHostExec, macVMExec: resume.allowMacVMExec,
            macVMComputer: resume.allowMacVMComputer, linuxVMExec: resume.allowLinuxVMExec,
            linuxVMComputer: resume.allowLinuxVMComputer,
            agentContainers: resume.allowAgentContainers, vmShareRoots: resume.vmShareRoots)
    }
}

/// What a backend asks for when it leases a per-run endpoint. The host resolves its own tools
/// (platform and product) from the grants and from its keys in `extensions`.
public struct ToolEndpointRequest: Sendable {
    public let sessionID: SessionID
    public let backend: BackendID
    public let placement: WorkspacePlacement
    public let grants: PlatformToolGrants
    public let extensions: RunExtensions

    public init(
        sessionID: SessionID, backend: BackendID, placement: WorkspacePlacement,
        grants: PlatformToolGrants, extensions: RunExtensions
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.placement = placement
        self.grants = grants
        self.extensions = extensions
    }
}

/// Provider-neutral roles a host tool can supersede (platform plan A2 §2.3). A plugin maps a role
/// to its provider's native spelling (Claude: `subagentSpawn` → `--disallowedTools Task,Agent`;
/// Codex: `--disable multi_agent`; Grok: `--no-subagents`) and never names a host tool to do it.
/// An open `RawRepresentable`, like ``CredentialKind``, so a host can add a role without an SDK edit.
public struct NativeToolRole: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A plain JSON string, so a role a newer host adds still decodes on an older one.
    public init(from decoder: Decoder) throws {
        self.rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// A native sub-agent / task spawn the host's managed worker tool replaces.
    public static let subagentSpawn = NativeToolRole(rawValue: "subagent-spawn")
    /// A native background-watch tool the host's monitor tool replaces.
    public static let monitor = NativeToolRole(rawValue: "monitor")
    /// A native "ask the user a question" tool the host's interaction tool replaces.
    public static let askUser = NativeToolRole(rawValue: "ask-user")
    /// A native "exit plan mode" tool the host's plan-review tool replaces.
    public static let planExit = NativeToolRole(rawValue: "plan-exit")
}

/// One tool the host serves on a leased endpoint. Backends learn tool names only from here.
public struct AdvertisedTool: Sendable, Equatable {
    /// The bare tool name (e.g. "host_exec").
    public let name: String
    /// The provider-facing spelling (e.g. an MCP-qualified name).
    public let qualifiedName: String
    /// Every call is surfaced for approval.
    public let approvalGated: Bool
    /// Native provider roles this tool supersedes, which the backend should block.
    public let replacesNative: [NativeToolRole]
    /// A call can run long enough that the user may Skip it or be alerted to a stall.
    public let longRunning: Bool
    /// The host's default card risk for a call to this tool, when it has one. `nil` leaves the choice
    /// to `HydrangeaApprovalPolicy.risk` at call time.
    public let risk: Risk?

    public init(
        name: String, qualifiedName: String, approvalGated: Bool,
        replacesNative: [NativeToolRole] = [], longRunning: Bool = false, risk: Risk? = nil
    ) {
        self.name = name
        self.qualifiedName = qualifiedName
        self.approvalGated = approvalGated
        self.replacesNative = replacesNative
        self.longRunning = longRunning
        self.risk = risk
    }
}

/// An MCP server the agent's client must connect to, beyond the host endpoint itself (the user's
/// bridged servers, and servers that run inside the workspace).
public struct AdvertisedServer: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        /// A server the host serves on the lease's endpoint, reached with the lease's bearer token.
        /// `bearerEnv` names an env var the client reads the token from, when it takes one.
        case http(url: String, bearerEnv: String?)
        /// A server the agent launches itself, inside its workspace. `env` is what the agent's own
        /// process environment must carry for the server's launch wrapper to read (secrets travel
        /// there, never in argv or in a file); the server's literal env is in `mcpConfigJSON`.
        case stdio(command: String, args: [String], env: [String: String])
    }

    public let name: String
    public let transport: Transport
    /// The host gates this server's calls itself, so the client should not prompt again.
    public let autoApprove: Bool
    /// For a `.stdio` server: the server as the run defined it, before any launch wrapper. A client
    /// that can set a working directory and environment itself renders this instead of the wrapped
    /// `command`/`args` in `transport`. `nil` when the host did not describe it.
    public let workspace: WorkspaceServerLaunch?

    public init(
        name: String, transport: Transport, autoApprove: Bool = false,
        workspace: WorkspaceServerLaunch? = nil
    ) {
        self.name = name
        self.transport = transport
        self.autoApprove = autoApprove
        self.workspace = workspace
    }
}

/// A workspace (stdio) MCP server as the run defined it. Secrets are never here: a server that has
/// them is launched through `.stdio`'s wrapper, which reads each value from a holder variable in the
/// agent's own environment, and `secretsPresent` tells a renderer that the wrapper is required.
public struct WorkspaceServerLaunch: Sendable, Equatable {
    public let command: String
    public let args: [String]
    public let cwd: String?
    /// Literal, non-secret environment values. Safe to write into a client's config file.
    public let env: [String: String]
    /// The server carries secret values, so the client must launch it through the `.stdio` wrapper
    /// (and the lease's holder variables must be in the agent's environment), never directly.
    public let secretsPresent: Bool

    public init(
        command: String, args: [String] = [], cwd: String? = nil, env: [String: String] = [:],
        secretsPresent: Bool = false
    ) {
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.secretsPresent = secretsPresent
    }
}

/// A server the run asked for that the host could not wire up, with the host's reason.
public struct SkippedServer: Sendable, Equatable {
    public let name: String
    /// A fragment that reads inside a parenthetical, e.g. "the host bridge is not running".
    public let reason: String?

    public init(name: String, reason: String? = nil) {
        self.name = name
        self.reason = reason
    }
}

/// A leased per-run endpoint.
public struct ToolEndpointLease: Sendable, Equatable {
    /// The bearer token this run's calls authenticate with.
    public let token: String
    /// Where the agent's MCP client reaches the endpoint.
    public let url: String
    /// Ready-to-pass MCP client config JSON; plugins render other client formats from `url` and
    /// `token`.
    public let mcpConfigJSON: String
    public let tools: [AdvertisedTool]
    /// Env for hook/interceptor shims (same shape as `PreparedWorkspace.instrumentationEnv`).
    public let hookEnv: [String: String]
    /// The MCP server name the host's tools live under. Data, never spelled by a plugin: it is
    /// persisted in transcripts as the `mcp__<serverName>__<tool>` prefix.
    public let serverName: String
    /// The env var a plugin exports the lease's bearer token under for its hook shims.
    public let tokenEnvVar: String
    /// The other MCP servers the client must connect to, already limited to the ones the host wired up.
    public let servers: [AdvertisedServer]
    /// The servers the run asked for that the host left out, so the plugin can say why.
    public let skipped: [SkippedServer]
    /// Nobody is watching this run's transcript (an Orchestra supervisor or worker), so a plugin
    /// must not wait on a person: no "looks hung" alert, no question that only a user can answer.
    public let unattended: Bool
    /// The native tool roles the plugin must block for this run. It names a role whose replacement is
    /// missing when the mode demands the block anyway: an Orchestra supervisor whose spawner is
    /// unavailable still has `subagentSpawn` here, so the run fails closed instead of falling back to
    /// the provider's own sub-agents. Roles that advertised tools replace are included as well; see
    /// ``nativeRolesToBlock``.
    public let blockedNatives: [NativeToolRole]

    public init(
        token: String, url: String, mcpConfigJSON: String, tools: [AdvertisedTool],
        hookEnv: [String: String] = [:], serverName: String = "", tokenEnvVar: String = "",
        servers: [AdvertisedServer] = [], skipped: [SkippedServer] = [], unattended: Bool = false,
        blockedNatives: [NativeToolRole] = []
    ) {
        self.token = token
        self.url = url
        self.mcpConfigJSON = mcpConfigJSON
        self.tools = tools
        self.hookEnv = hookEnv
        self.serverName = serverName
        self.tokenEnvVar = tokenEnvVar
        self.servers = servers
        self.skipped = skipped
        self.unattended = unattended
        self.blockedNatives = blockedNatives
    }

    /// Every role the plugin blocks: the explicit list plus whatever the advertised tools replace.
    public var nativeRolesToBlock: Set<NativeToolRole> {
        Set(blockedNatives).union(tools.flatMap(\.replacesNative))
    }
}

/// One event an instrumented shell reported, carried in its wire shape. A later item types it.
public struct ShellObservation: Sendable, Equatable {
    public let event: JSONValue
    public init(event: JSONValue) { self.event = event }
}

/// The calls a backend contributes to its leased endpoint: its own native gates and observation
/// hooks, nothing else.
public struct ToolEndpointCallbacks: Sendable {
    public var permissionPrompt: (@Sendable (PermissionPromptCall) async -> PermissionPromptReply)?
    public var preToolUse: (@Sendable (PreToolUseCall) async -> PreToolUseDecision)?
    public var shellObserved: (@Sendable ([ShellObservation]) async -> Void)?
    /// Host tools report transcript activity (approval cards, activity lines, stall notes) through the
    /// plugin's stream. The plugin owns sequence numbering, so the host never emits directly. It is a
    /// synchronous hand-off so a tool's events reach the stream in the order the tool produced them.
    public var emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?
    /// A host tool decided the run must stop (the user picked "cancel the run" on one of its approval
    /// cards). The plugin interrupts its agent process.
    public var cancelRun: (@Sendable () async -> Void)?

    public init(
        permissionPrompt: (@Sendable (PermissionPromptCall) async -> PermissionPromptReply)? = nil,
        preToolUse: (@Sendable (PreToolUseCall) async -> PreToolUseDecision)? = nil,
        shellObserved: (@Sendable ([ShellObservation]) async -> Void)? = nil,
        emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)? = nil,
        cancelRun: (@Sendable () async -> Void)? = nil
    ) {
        self.permissionPrompt = permissionPrompt
        self.preToolUse = preToolUse
        self.shellObserved = shellObserved
        self.emit = emit
        self.cancelRun = cancelRun
    }
}

/// The server a lease is registered on, as an opaque handle. Only host-side code that shares the
/// lease's transport (a workspace adapter binding a container's relayed control socket to it) looks
/// inside; a plugin passes it through and never inspects it.
public protocol ToolEndpointServerHandle: AnyObject, Sendable {}

/// The host-owned endpoint agents reach the host's tools and gates through.
public protocol HydrangeaToolEndpointPort: Sendable {
    func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    func release(_ lease: ToolEndpointLease) async
    /// The user tapped Skip on an in-flight long-running platform tool call.
    func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async
    /// The user resolved a "looks hung" alert a host tool raised: kill the command or dismiss it.
    func resolveProcessStall(_ lease: ToolEndpointLease, stallID: String, kill: Bool) async
    /// Stop reaps the commands the host's tools are running for this lease's session.
    func interruptTools(_ lease: ToolEndpointLease) async
    /// Stop the session's armed background watches, returning their descriptions.
    func stopMonitors(_ lease: ToolEndpointLease) async -> [String]

    /// The server `lease` is registered on, for the host's own workspace step; `nil` once released or
    /// when the host hands out no handle.
    func leasedServer(_ lease: ToolEndpointLease) async -> (any ToolEndpointServerHandle)?
    /// The workspace bound `lease`'s relayed control socket at `path` (`nil` when it has none), so
    /// host shells the session's tools spawn can report there.
    func noteHostShellSocket(_ lease: ToolEndpointLease, path: String?) async

    // Session-keyed control. A lease ends with its run, but the host's tools for a session (armed
    // watches, in-flight commands) outlive it, so Stop, a stall alert's Kill and "is a watch still
    // armed" reach them by session, including between turns.

    /// The user asked to stop: a command the stop kills is then not reported as a failure. Call it
    /// before interrupting the agent, so its own exit cannot race the note.
    func noteStopRequested(session: SessionID) async
    /// Reap the commands the host's tools are running for the session.
    func interruptProcesses(session: SessionID) async
    func resolveProcessStall(session: SessionID, stallID: String, kill: Bool) async
    /// Stop the session's armed background watches, returning their descriptions.
    func stopArmedMonitors(session: SessionID) async -> [String]
    func hasArmedMonitors(session: SessionID) async -> Bool
    /// Whether the session's monitor tool has an event sink wired.
    func hasMonitorSink(session: SessionID) async -> Bool
    /// The session ended: end every host tool held for it (watches, scratch containers, in-flight
    /// commands, subscriptions).
    func endSession(_ session: SessionID) async
}

/// A host with no long-running tools has nothing to resolve, interrupt or stop, and a host whose
/// tools are all per-lease holds nothing for a session.
extension HydrangeaToolEndpointPort {
    public func resolveProcessStall(_ lease: ToolEndpointLease, stallID: String, kill: Bool) async {}
    public func interruptTools(_ lease: ToolEndpointLease) async {}
    public func stopMonitors(_ lease: ToolEndpointLease) async -> [String] { [] }
    public func leasedServer(_ lease: ToolEndpointLease) async -> (any ToolEndpointServerHandle)? {
        nil
    }
    public func noteHostShellSocket(_ lease: ToolEndpointLease, path: String?) async {}
    public func noteStopRequested(session: SessionID) async {}
    public func interruptProcesses(session: SessionID) async {}
    public func resolveProcessStall(session: SessionID, stallID: String, kill: Bool) async {}
    public func stopArmedMonitors(session: SessionID) async -> [String] { [] }
    public func hasArmedMonitors(session: SessionID) async -> Bool { false }
    public func hasMonitorSink(session: SessionID) async -> Bool { false }
    public func endSession(_ session: SessionID) async {}
}
