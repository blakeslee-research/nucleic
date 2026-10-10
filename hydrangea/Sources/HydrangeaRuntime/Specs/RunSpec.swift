import Foundation
import HydrangeaProtocol

// MARK: - Run / resume specs (BACKEND_PROTOCOL §2.2)

/// Everything a backend needs to begin a fresh run. Provider-neutral: a host's own per-run values
/// (its tool bridges and session callbacks) ride in `extensions`, keyed by types the host defines.
public struct RunSpec: Sendable {
    public let sessionID: SessionID
    public let worktree: WorktreePath
    public let prompt: AgentInput
    public let model: String?
    public let effort: String?
    /// Run with the backend's auto-approval mode. Claude and Codex use their native
    /// classifiers; backends without one may implement equivalent local policy.
    public let autoApprove: Bool
    public let approvalPolicy: ApprovalPolicy
    public let sandbox: SandboxMode?
    /// When set, run the agent inside this container instead of on the host.
    public let container: ContainerSpec?
    /// Expose the `host_exec` tool so the (sandboxed) agent can request to build/run on the
    /// host, each call approval-gated and never auto-approved (HOST_EXEC).
    public let allowHostExec: Bool
    /// Expose the `mac_vm_exec` tool so the agent can run Mac-only work (xcodebuild, simulators,
    /// codesign) inside this session's isolated macOS VM instead of on the shared host. Each call is
    /// approval-gated and never auto-approved. See docs/MACOS_VM.md.
    public let allowMacVMExec: Bool
    /// Expose the `mac_vm_computer` tool so the agent can drive the macOS VM's GUI (screenshots +
    /// mouse/keyboard) as a Mac dev simulator. Actions run in the VM sandbox and are NOT individually
    /// approval-gated. Needs a computer-use-provisioned base image. See docs/MACOS_VM.md.
    public let allowMacVMComputer: Bool
    /// Expose the `linux_vm_exec` tool so the agent can run desktop/GUI-adjacent dev work inside this
    /// session's isolated Linux VM — the lighter, faster-booting sibling of the macOS VM. Each call is
    /// approval-gated and never auto-approved. See docs/LINUX_VM.md.
    public let allowLinuxVMExec: Bool
    /// Expose the `linux_vm_computer` tool so the agent can drive the Linux VM's GUI (screenshots +
    /// mouse/keyboard). Actions run in the VM sandbox and are NOT individually approval-gated. See
    /// docs/LINUX_VM.md.
    public let allowLinuxVMComputer: Bool
    /// Expose the `linux_container` tool so the agent can spin up its own throwaway Linux containers
    /// for lightweight work (create/exec/stop/remove) — the lightest rung below a VM.
    public let allowAgentContainers: Bool
    /// Project directories (root and worktree base) the session's macOS/Linux VM shares at their
    /// host paths alongside the worktree, so its git metadata resolves in the guest. Empty shares the
    /// worktree alone.
    public let vmShareRoots: [String]
    public let appendSystemPrompt: String?
    public let extraEnv: [String: String]
    public let extraArgs: [String]
    /// Host-defined per-run values (see `RunExtensions`). Empty for a host with none.
    public var extensions: RunExtensions

    /// `extensions` has no default on purpose: a host that defines its own convenience
    /// initializer (with its extension values as defaulted labels) would otherwise make every
    /// call that omits them ambiguous between the two.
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
        allowMacVMExec: Bool = false,
        allowMacVMComputer: Bool = false,
        allowLinuxVMExec: Bool = false,
        allowLinuxVMComputer: Bool = false,
        allowAgentContainers: Bool = false,
        vmShareRoots: [String] = [],
        appendSystemPrompt: String? = nil,
        extraEnv: [String: String] = [:],
        extraArgs: [String] = [],
        extensions: RunExtensions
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
        self.allowMacVMExec = allowMacVMExec
        self.allowMacVMComputer = allowMacVMComputer
        self.allowLinuxVMExec = allowLinuxVMExec
        self.allowLinuxVMComputer = allowLinuxVMComputer
        self.allowAgentContainers = allowAgentContainers
        self.vmShareRoots = vmShareRoots
        self.appendSystemPrompt = appendSystemPrompt
        self.extraEnv = extraEnv
        self.extraArgs = extraArgs
        self.extensions = extensions
    }
}

/// Everything a backend needs to reattach to an existing backend session (native resume).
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
    /// When set, resume the agent inside this container instead of on the host.
    public let container: ContainerSpec?
    /// Expose the `host_exec` tool on this resumed turn (HOST_EXEC). See `RunSpec`.
    public let allowHostExec: Bool
    /// Expose the `mac_vm_exec` tool on this resumed turn. Re-applied each turn (the CLI doesn't
    /// persist `--allowedTools` across `--resume`). See `RunSpec`.
    public let allowMacVMExec: Bool
    /// Expose the `mac_vm_computer` tool on this resumed turn (re-applied each turn). See `RunSpec`.
    public let allowMacVMComputer: Bool
    /// Expose the `linux_vm_exec` tool on this resumed turn (re-applied each turn). See `RunSpec`.
    public let allowLinuxVMExec: Bool
    /// Expose the `linux_vm_computer` tool on this resumed turn (re-applied each turn). See `RunSpec`.
    public let allowLinuxVMComputer: Bool
    /// Expose the `linux_container` tool on this resumed turn (re-applied each turn). See `RunSpec`.
    public let allowAgentContainers: Bool
    /// Project directories the session VM shares alongside the worktree. See `RunSpec`.
    public let vmShareRoots: [String]
    /// Re-applied every resumed turn (the CLI doesn't persist it across `--resume`), so
    /// environment guidance like the sandbox build instructions stays in effect. See `RunSpec`.
    public let appendSystemPrompt: String?
    /// Host-defined per-run values, re-applied every resumed turn. See `RunSpec.extensions`.
    public var extensions: RunExtensions

    /// `extensions` has no default for the reason given on `RunSpec.init`.
    public init(
        sessionID: SessionID, backendSessionID: String, worktree: WorktreePath,
        prompt: AgentInput? = nil, model: String? = nil, effort: String? = nil,
        autoApprove: Bool = false, fork: Bool = false, container: ContainerSpec? = nil,
        allowHostExec: Bool = false, allowMacVMExec: Bool = false,
        allowMacVMComputer: Bool = false, allowLinuxVMExec: Bool = false,
        allowLinuxVMComputer: Bool = false, allowAgentContainers: Bool = false,
        vmShareRoots: [String] = [],
        appendSystemPrompt: String? = nil,
        extensions: RunExtensions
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
        self.allowMacVMExec = allowMacVMExec
        self.allowMacVMComputer = allowMacVMComputer
        self.allowLinuxVMExec = allowLinuxVMExec
        self.allowLinuxVMComputer = allowLinuxVMComputer
        self.allowAgentContainers = allowAgentContainers
        self.vmShareRoots = vmShareRoots
        self.appendSystemPrompt = appendSystemPrompt
        self.extensions = extensions
    }
}
