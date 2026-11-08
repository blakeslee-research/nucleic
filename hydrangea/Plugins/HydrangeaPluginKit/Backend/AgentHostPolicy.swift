import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// What a provider call reaches into, for the host's project-scope guard: a shell command run in a
/// working directory, or the paths a named tool's arguments reference.
public enum AgentScopeProbe: Sendable, Equatable {
    case command(String, workdir: String?)
    case paths([String])
}

/// The host lock system's verdict on an edit a provider asks permission for (a Codex file change, an
/// ACP edit): let it land, or refuse it with the reason the agent reads (`nil` is a bare refusal, for a
/// verdict whose text the provider could not carry anyway).
public enum AgentEditArbitration: Sendable, Equatable {
    case proceed
    case deny(reason: String?)
}

/// The host's product policy as data (A2 P11b): every guard, wording and run-scope decision a backend
/// applies on the host's behalf but must not spell itself. The defaults are a host with no product
/// policy of its own: no project-scope guard, no lock system for ask-time edits, the backend's own
/// wording, and a lease request that carries the run's extensions unchanged.
public struct AgentHostPolicy: Sendable {
    /// The extensions a run's lease request carries: the host's per-run scope over the run's own bag.
    public var leaseExtensions: @Sendable (RunSpec) -> RunExtensions
    /// The native roles a run that takes no lease must still have blocked (the lease's own fail-closed
    /// rule, evaluated without a lease).
    public var nativeRolesWithoutLease: @Sendable (RunSpec, BackendID) -> Set<NativeToolRole>
    /// The project-scope guard: the refusal for a call that reaches outside the session's project, or
    /// nil to let it through. A nil guard is a host without one.
    public var scopeDenial: (@Sendable (SessionID, AgentScopeProbe) async -> String?)?
    /// The refusal for a raw-shell write when the host has no edit gate to lock it (a target too
    /// dynamic to name), or nil.
    public var shellWriteDenialWithoutGate: @Sendable (String) -> String?
    /// Arbitrates an edit a provider asks permission for, on the host's lock system. Nil when the host
    /// runs no lock system for ask-time edits.
    public var arbitrateEdit: (@Sendable (SessionID, [String], String?) async -> AgentEditArbitration)?
    /// Calls that bypass remembered allows and auto mode. Nil asks the backend's approval policy.
    public var requiresExplicitUserDecision: (@Sendable (String, JSONValue) -> Bool)?
    /// Whether the user lets `model` reach its own (non-host) MCP servers.
    public var allowsExternalMCP: @Sendable (String?) -> Bool
    /// The environment a host run adds for its lifetime (the host's managed git credentials) and the
    /// cleanup that shreds it once the run's process has exited.
    public var hostRunEnvironment: @Sendable () -> (environment: [String: String], cleanup: @Sendable () -> Void)
    /// An environment variable that, when set in this process, makes a backend echo its agent's stderr.
    public var debugStderrKey: String?
    /// The wording for an agent CLI's abnormal exit.
    public var abnormalExitMessage:
        @Sendable (_ tool: String, _ exitCode: Int32, _ stderrTail: String, _ containerized: Bool) -> String
    /// The wording for a container agent killed by SIGKILL, from the workspace's post-mortem.
    public var containerKillMessage:
        @Sendable (_ tool: String, _ diagnosis: WorkspaceExitDiagnosis, _ stderrTail: String) -> String
    /// The name of the host's own MCP server. The host gates its tools itself, so a provider approval
    /// that names this server is allowed rather than prompted twice.
    public var gatedServerName: String
    /// The client name an agent's handshake reports (Codex app-server, ACP).
    public var clientName: String
    /// The label a provider's prompt puts the host's environment instructions under.
    public var instructionsLabel: String
    /// The refusal a provider's edit hook gets once its session has ended.
    public var endedSessionEditDenial: String
    /// The launch value of the host's A4 step-boundary switch, for a configuration that leaves it to
    /// the host.
    public var stepBoundaries: Bool

    public init(
        leaseExtensions: @escaping @Sendable (RunSpec) -> RunExtensions = { $0.extensions },
        nativeRolesWithoutLease: @escaping @Sendable (RunSpec, BackendID) -> Set<NativeToolRole> = {
            _, _ in []
        },
        scopeDenial: (@Sendable (SessionID, AgentScopeProbe) async -> String?)? = nil,
        shellWriteDenialWithoutGate: @escaping @Sendable (String) -> String? = { _ in nil },
        arbitrateEdit: (@Sendable (SessionID, [String], String?) async -> AgentEditArbitration)? = nil,
        requiresExplicitUserDecision: (@Sendable (String, JSONValue) -> Bool)? = nil,
        allowsExternalMCP: @escaping @Sendable (String?) -> Bool = { _ in false },
        hostRunEnvironment: @escaping @Sendable () -> (
            environment: [String: String], cleanup: @Sendable () -> Void
        ) = { ([:], {}) },
        debugStderrKey: String? = nil,
        abnormalExitMessage: @escaping @Sendable (String, Int32, String, Bool) -> String = {
            AgentHostPolicy.plainAbnormalExitMessage(
                tool: $0, exitCode: $1, stderrTail: $2, containerized: $3)
        },
        containerKillMessage: @escaping @Sendable (String, WorkspaceExitDiagnosis, String) -> String = {
            AgentHostPolicy.plainContainerKillMessage(tool: $0, diagnosis: $1, stderrTail: $2)
        },
        gatedServerName: String = "host",
        clientName: String = "hydrangea",
        instructionsLabel: String = "Environment instructions",
        endedSessionEditDenial: String = "This session has ended; stop editing.",
        stepBoundaries: Bool = false
    ) {
        self.leaseExtensions = leaseExtensions
        self.nativeRolesWithoutLease = nativeRolesWithoutLease
        self.scopeDenial = scopeDenial
        self.shellWriteDenialWithoutGate = shellWriteDenialWithoutGate
        self.arbitrateEdit = arbitrateEdit
        self.requiresExplicitUserDecision = requiresExplicitUserDecision
        self.allowsExternalMCP = allowsExternalMCP
        self.hostRunEnvironment = hostRunEnvironment
        self.debugStderrKey = debugStderrKey
        self.abnormalExitMessage = abnormalExitMessage
        self.containerKillMessage = containerKillMessage
        self.gatedServerName = gatedServerName
        self.clientName = clientName
        self.instructionsLabel = instructionsLabel
        self.endedSessionEditDenial = endedSessionEditDenial
        self.stepBoundaries = stepBoundaries
    }

    /// Whether `call` needs a deliberate user decision: the host's rule when it supplies one, else
    /// `fallback`'s (the backend's approval policy).
    public func requiresExplicitUserDecision(
        toolName: String, input: JSONValue, fallback: any HydrangeaApprovalPolicy
    ) -> Bool {
        if let requiresExplicitUserDecision { return requiresExplicitUserDecision(toolName, input) }
        return fallback.requiresExplicitUserDecision(toolName: toolName, input: input)
    }

    /// Whether auto mode may answer a call itself: whenever it is on and the call needs no explicit
    /// decision. Auto allows everything, whatever the risk. Only calls that collect a decision (a
    /// question, a plan review) still reach a person. `risk` stays in the signature for the call
    /// sites, which already compute it for the card.
    public static func shouldAutoApprove(
        autoApprove: Bool, risk: Risk, requiresExplicitUserDecision: Bool = false
    ) -> Bool {
        autoApprove && !requiresExplicitUserDecision
    }

    /// True for the exit codes that mean "killed by SIGKILL": `137 = 128 + 9`, or a bare `-9` (a
    /// process killed by signal N reports `-N` when the wrapper itself is signalled).
    public static func isSIGKILL(_ exitCode: Int32) -> Bool { exitCode == 137 || exitCode == -9 }

    /// The default abnormal-exit wording: the tool, its status and the stderr tail.
    public static func plainAbnormalExitMessage(
        tool: String, exitCode: Int32, stderrTail: String, containerized: Bool
    ) -> String {
        let tail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = tail.isEmpty ? "" : ": \(tail)"
        if isSIGKILL(exitCode) { return "\(tool) was killed (SIGKILL)\(suffix)" }
        return "\(tool) exited with status \(exitCode)\(suffix)"
    }

    /// The default container-kill wording: the tool, and whether the workspace was still up.
    public static func plainContainerKillMessage(
        tool: String, diagnosis: WorkspaceExitDiagnosis, stderrTail: String
    ) -> String {
        let tail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = diagnosis.running ? "the workspace is still running" : "the workspace is down"
        return "\(tool) was killed (SIGKILL); \(state)" + (tail.isEmpty ? "." : ": \(tail)")
    }
}
