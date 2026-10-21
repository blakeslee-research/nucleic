import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// What only the Grok Build backend needs from its host, as data (A2 P11b): how its files and
/// environment are named, the route its hook posts to, its effort vocabulary and its hook's denial
/// wording. The defaults are a host with none of its own.
public struct GrokHostData: Sendable {
    /// The run a resumed turn runs as (each turn is a fresh `grok -p`, so every capability is rebuilt).
    public var resumeRun: @Sendable (ResumeSpec) -> RunSpec
    /// The `--reasoning-effort` value for the host's effort setting, or nil for none.
    public var reasoningEffort: @Sendable (String?) -> String?
    /// How the per-turn hook files and their environment variable are named.
    public var hookNaming: GrokHookConfig.Naming
    /// The sentinel lines around the host's block in the project's `config.toml`.
    public var mcpMarkers: GrokMCPConfig.Markers
    /// The route the hook posts to, next to the leased MCP endpoint.
    public var preToolUsePath: String
    /// The hook's refusal when the user denies a call without a reason.
    public var deniedReason: String
    /// The hook's refusal when the user cancels the run.
    public var cancelledReason: String

    public init(
        resumeRun: @escaping @Sendable (ResumeSpec) -> RunSpec = { GrokHostData.plainResumeRun($0) },
        reasoningEffort: @escaping @Sendable (String?) -> String? = {
            GrokHostData.plainReasoningEffort($0)
        },
        hookNaming: GrokHookConfig.Naming = GrokHookConfig.Naming(
            filePrefix: "agent", configEnvironmentKey: "GROK_AGENT_HOOK_CONFIG", bridgeName: "the host"),
        mcpMarkers: GrokMCPConfig.Markers = GrokMCPConfig.Markers(
            begin: "# >>> host (managed; do not edit) >>>", end: "# <<< host <<<"),
        preToolUsePath: String = "/pre-tool-use",
        deniedReason: String = "Denied by the user",
        cancelledReason: String = "Run cancelled by the user"
    ) {
        self.resumeRun = resumeRun
        self.reasoningEffort = reasoningEffort
        self.hookNaming = hookNaming
        self.mcpMarkers = mcpMarkers
        self.preToolUsePath = preToolUsePath
        self.deniedReason = deniedReason
        self.cancelledReason = cancelledReason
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

    /// The plain effort mapping: an unset or empty effort is none, `auto` is `high`, anything else
    /// passes through.
    public static func plainReasoningEffort(_ effort: String?) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        if effort == "auto" { return "high" }
        return effort
    }
}
