import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// What only the Codex backends (`codex app-server`, `codex exec`) need from their host, as data and
/// ports (A2 P11b). The defaults are a host with none of its own: a resumed turn carries the resume's
/// own extensions, no developer instructions beyond the run's appended prompt, no edit gate in the
/// `PreToolUse` hook, and no `max` effort.
public struct CodexHostData: Sendable {
    /// The run a resumed turn runs as (each turn is a fresh process, so every capability is rebuilt).
    public var resumeRun: @Sendable (ResumeSpec) -> RunSpec
    /// The CLI arguments that carry the host's context-window policy for `model`.
    public var contextWindowArguments: @Sendable (String?) -> [String]
    /// The host's developer instructions for a run, given whether it runs in the host's container.
    public var developerInstructions: @Sendable (RunSpec, Bool) -> String?
    /// The host's edit gate for the container's `PreToolUse` hook: the call, the session and the
    /// run's working directory.
    public var preToolUseGate: @Sendable (PreToolUseCall, SessionID, String?) async -> PreToolUseDecision
    /// Whether `model` accepts the `max` reasoning effort.
    public var supportsMaxEffort: @Sendable (String?) -> Bool
    /// The Codex login's subscription plan when no runtime host answers it (a hostless embedder).
    public var subscriptionPlanWithoutHost: @Sendable () -> String?
    /// Whether the host runs a lock system for this backend: `codex exec` merges the lease's
    /// interceptor environment (and the workspace's instrumentation) only then.
    public var joinsLockSystem: Bool
    /// Whether a host run takes a lease at all. A host run reaches the host's own tools natively, so
    /// it leases only for what the host proxies to it (the user's bridged servers).
    public var hostRunLeasesTools: @Sendable (RunSpec) -> Bool

    public init(
        resumeRun: @escaping @Sendable (ResumeSpec) -> RunSpec = { CodexHostData.plainResumeRun($0) },
        contextWindowArguments: @escaping @Sendable (String?) -> [String] = { _ in [] },
        developerInstructions: @escaping @Sendable (RunSpec, Bool) -> String? = { run, _ in
            run.appendSystemPrompt
        },
        preToolUseGate: @escaping @Sendable (PreToolUseCall, SessionID, String?) async
            -> PreToolUseDecision = { _, _, _ in .allow },
        supportsMaxEffort: @escaping @Sendable (String?) -> Bool = { _ in false },
        subscriptionPlanWithoutHost: @escaping @Sendable () -> String? = { nil },
        joinsLockSystem: Bool = true,
        hostRunLeasesTools: @escaping @Sendable (RunSpec) -> Bool = { _ in false }
    ) {
        self.resumeRun = resumeRun
        self.contextWindowArguments = contextWindowArguments
        self.developerInstructions = developerInstructions
        self.preToolUseGate = preToolUseGate
        self.supportsMaxEffort = supportsMaxEffort
        self.subscriptionPlanWithoutHost = subscriptionPlanWithoutHost
        self.joinsLockSystem = joinsLockSystem
        self.hostRunLeasesTools = hostRunLeasesTools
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
}

/// Codex's own isolation contract inside a host's container (A2 P11b, cut from the app's
/// `CodexRuntimeEnvironment`): the container is the isolation boundary, and Codex's nested
/// bwrap/landlock sandbox cannot run inside it.
public enum CodexSandbox {
    public static let externalSandboxFlag = "--dangerously-bypass-approvals-and-sandbox"

    /// Reassert the real isolation boundary for every app-server start *and resume*. Reapplying the
    /// value on resume also repairs threads created before the nested sandbox was disabled.
    public static func sandboxMode(containerized: Bool, requested: SandboxMode?) -> SandboxMode {
        containerized ? .fullAccess : (requested ?? .workspaceWrite)
    }

    /// Global CLI arguments for `codex exec`. A host's container is exactly the use case Codex's
    /// explicit externally-sandboxed flag exists for; unlike `--sandbox danger-full-access`, it cannot
    /// accidentally retain or reconstruct an inner bwrap policy when a session resumes.
    public static func execIsolationArgs(containerized: Bool, requested: SandboxMode?) -> [String] {
        if containerized { return [externalSandboxFlag] }
        return [
            "--sandbox", sandboxMode(containerized: false, requested: requested).rawValue,
            "--ask-for-approval", "never",
        ]
    }

    /// Codex exposes `spawn_agent`/collaboration tools through these feature gates. Disable both the
    /// stable implementation and its opt-in successor so user config cannot reintroduce either one.
    public static func nativeLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        roles.contains(.subagentSpawn)
            ? ["--disable", "multi_agent", "--disable", "multi_agent_v2"]
            : []
    }
}
