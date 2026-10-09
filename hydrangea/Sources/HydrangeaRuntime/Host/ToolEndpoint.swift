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

/// One tool the host serves on a leased endpoint. Backends learn tool names only from here.
public struct AdvertisedTool: Sendable, Equatable {
    /// The bare tool name (e.g. "host_exec").
    public let name: String
    /// The provider-facing spelling (e.g. an MCP-qualified name).
    public let qualifiedName: String
    /// Every call is surfaced for approval.
    public let approvalGated: Bool
    /// Native provider tools this one supersedes, which the backend should block.
    public let replacesNative: [String]

    public init(name: String, qualifiedName: String, approvalGated: Bool, replacesNative: [String] = []) {
        self.name = name
        self.qualifiedName = qualifiedName
        self.approvalGated = approvalGated
        self.replacesNative = replacesNative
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

    public init(
        token: String, url: String, mcpConfigJSON: String, tools: [AdvertisedTool],
        hookEnv: [String: String] = [:]
    ) {
        self.token = token
        self.url = url
        self.mcpConfigJSON = mcpConfigJSON
        self.tools = tools
        self.hookEnv = hookEnv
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

    public init(
        permissionPrompt: (@Sendable (PermissionPromptCall) async -> PermissionPromptReply)? = nil,
        preToolUse: (@Sendable (PreToolUseCall) async -> PreToolUseDecision)? = nil,
        shellObserved: (@Sendable ([ShellObservation]) async -> Void)? = nil
    ) {
        self.permissionPrompt = permissionPrompt
        self.preToolUse = preToolUse
        self.shellObserved = shellObserved
    }
}

/// The host-owned endpoint agents reach the host's tools and gates through.
public protocol HydrangeaToolEndpointPort: Sendable {
    func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    func release(_ lease: ToolEndpointLease) async
    /// The user tapped Skip on an in-flight long-running platform tool call.
    func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async
}
