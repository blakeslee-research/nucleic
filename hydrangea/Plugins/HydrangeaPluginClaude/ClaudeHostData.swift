import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// What only the Claude backend needs from its host, as data and ports (A2 P11b). Everything a host
/// names (its tool names, its wording, its file names, its proxy) arrives here; the defaults are a host
/// with none of its own: no pre-allowed host tools, no model proxy, no step-hook route, plain wording.
public struct ClaudeHostData: Sendable {
    /// The run a resumed turn runs as. The CLI persists none of the per-turn capabilities across
    /// `--resume`, so this is the resume path's whole contract with the launch. Default: the resume's
    /// own fields and extensions.
    public var resumeRun: @Sendable (ResumeSpec) -> RunSpec
    /// The CLI arguments that carry the host's context-window policy for a run: its model, and any
    /// host extension that changes the budget (a role that always needs the full window).
    public var contextWindowArguments: @Sendable (RunSpec) -> [String]
    /// Whether a run asks for Claude's fast mode (the same model served faster at a higher price). The
    /// host answers true only for a model that has a fast tier: the CLI silently runs any other at
    /// standard speed.
    public var fastMode: @Sendable (RunSpec) -> Bool
    /// The host tools a run pre-allows through `--allowedTools`, qualified, before the lease filters
    /// them to what it advertises (`ClaudeCommandLine.leasedAllowedTools`).
    public var preAllowedHostTools: @Sendable (RunSpec) -> [String]
    /// Retired spellings of a host tool, keyed by the spelling, valued by the current name: an alias
    /// is pre-allowed whenever its current name is advertised.
    public var preAllowAliases: [String: String]
    /// The `--permission-prompt-tool` value; nil derives it from the lease (the approval tool the SDK
    /// serves on the host's server).
    public var permissionPromptTool: String?
    /// The host's command tool, qualified: its tool calls get the run's working directory recorded
    /// (``ClaudeCodeBackend/recordingHostExecCwd(_:workdir:toolName:)``).
    public var hostExecToolName: String?
    /// The host tools whose calls carry a Skip affordance, qualified.
    public var skippableToolNames: Set<String>
    /// The refusal for a provider-native background callback (background Bash, scheduled wake-ups).
    public var backgroundCallbackDenial: String
    /// The refusal for the native `Monitor` tool when the host's own monitor tool is wired.
    public var monitorDenial: String
    /// The refusal for the native `Monitor` tool when it is not.
    public var monitorDenialWithoutSink: String
    /// The refusal for a native sub-agent spawn the lease blocks.
    public var subagentSpawnDenial: String
    /// Whether this host suspends an inert, prewarmed CLI ahead of a claim (B6). Read per prewarm.
    public var prewarmEnabled: @Sendable () -> Bool
    /// Filename prefix for the run's private `--mcp-config` document.
    public var mcpConfigFilePrefix: String
    /// Filename prefix for the run's private step-hook `--settings` document.
    public var stepHookFilePrefix: String
    /// The host's model proxy, or nil for a CLI that keeps its own credentials.
    public var modelProxy: (any AgentModelProxy)?
    /// Where the A4 step hook registers, or nil for a host whose endpoint carries no hook route.
    public var stepHooks: (any ClaudeStepHookHost)?
    /// Builds a per-run observer of the CLI's stdout lines (the host reads its MCP server statuses off
    /// the `system/init` line), from the run and the servers the lease skipped. Nil, or a nil
    /// observer, reads nothing.
    public var initLineObserver:
        (@Sendable (RunSpec, [SkippedServer]) -> (@Sendable (Data) async -> Void)?)?

    public init(
        resumeRun: @escaping @Sendable (ResumeSpec) -> RunSpec = { ClaudeHostData.plainResumeRun($0) },
        contextWindowArguments: @escaping @Sendable (RunSpec) -> [String] = { _ in [] },
        fastMode: @escaping @Sendable (RunSpec) -> Bool = { _ in false },
        preAllowedHostTools: @escaping @Sendable (RunSpec) -> [String] = { _ in [] },
        preAllowAliases: [String: String] = [:],
        permissionPromptTool: String? = nil,
        hostExecToolName: String? = nil,
        skippableToolNames: Set<String> = [],
        backgroundCallbackDenial: String = ClaudeHostData.plainBackgroundCallbackDenial,
        monitorDenial: String = ClaudeHostData.plainMonitorDenial,
        monitorDenialWithoutSink: String = ClaudeHostData.plainMonitorDenial,
        subagentSpawnDenial: String = ClaudeHostData.plainSubagentSpawnDenial,
        prewarmEnabled: @escaping @Sendable () -> Bool = { false },
        mcpConfigFilePrefix: String = "agent-mcp-",
        stepHookFilePrefix: String = "agent-step-hook-",
        modelProxy: (any AgentModelProxy)? = nil,
        stepHooks: (any ClaudeStepHookHost)? = nil,
        initLineObserver: (
            @Sendable (RunSpec, [SkippedServer]) -> (@Sendable (Data) async -> Void)?
        )? = nil
    ) {
        self.resumeRun = resumeRun
        self.contextWindowArguments = contextWindowArguments
        self.fastMode = fastMode
        self.preAllowedHostTools = preAllowedHostTools
        self.preAllowAliases = preAllowAliases
        self.permissionPromptTool = permissionPromptTool
        self.hostExecToolName = hostExecToolName
        self.skippableToolNames = skippableToolNames
        self.backgroundCallbackDenial = backgroundCallbackDenial
        self.monitorDenial = monitorDenial
        self.monitorDenialWithoutSink = monitorDenialWithoutSink
        self.subagentSpawnDenial = subagentSpawnDenial
        self.prewarmEnabled = prewarmEnabled
        self.mcpConfigFilePrefix = mcpConfigFilePrefix
        self.stepHookFilePrefix = stepHookFilePrefix
        self.modelProxy = modelProxy
        self.stepHooks = stepHooks
        self.initLineObserver = initLineObserver
    }

    /// A resumed turn as the plain resume: its fields, an empty prompt when it has none, and its
    /// extensions unchanged.
    public static func plainResumeRun(_ resume: ResumeSpec) -> RunSpec {
        RunSpec(
            sessionID: resume.sessionID, worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []), model: resume.model,
            effort: resume.effort, autoApprove: resume.autoApprove, container: resume.container,
            allowHostExec: resume.allowHostExec, allowMacVMExec: resume.allowMacVMExec,
            allowMacVMComputer: resume.allowMacVMComputer, allowLinuxVMExec: resume.allowLinuxVMExec,
            allowLinuxVMComputer: resume.allowLinuxVMComputer,
            allowAgentContainers: resume.allowAgentContainers, vmShareRoots: resume.vmShareRoots,
            appendSystemPrompt: resume.appendSystemPrompt, extensions: resume.extensions)
    }

    public static let plainBackgroundCallbackDenial =
        "Provider-native background callbacks are disabled here: a late completion can re-invoke the "
        + "model after it has answered. Keep the work in the foreground if this turn must wait for it."

    public static let plainMonitorDenial =
        "The native Monitor tool doesn't work here: each turn runs as a single foreground process, so "
        + "nothing re-invokes you when a monitor fires. Wait for the event within this turn instead."

    public static let plainSubagentSpawnDenial =
        "Native sub-agents are disabled for this run; delegate through the host's worker tool instead."
}

/// Where Claude's A4 step hook registers (A2 P11b): the host resolves the server a lease landed on as
/// a registrar for the plugin's `/claude-pre-tool-use` route.
public protocol ClaudeStepHookHost: Sendable {
    /// The server `lease` landed on as a hook registrar, or nil when that server cannot carry the route.
    func hookServer(
        for lease: ToolEndpointLease, on endpoint: any HydrangeaToolEndpointPort
    ) async -> (any ClaudeStepHookServer)?
}

/// A server that answers Claude's step-hook route for a bearer token.
public protocol ClaudeStepHookServer: Sendable {
    func registerClaudePreToolUse(token: String, handler: @escaping ClaudeStepBoundary.HookHandler) async
}
