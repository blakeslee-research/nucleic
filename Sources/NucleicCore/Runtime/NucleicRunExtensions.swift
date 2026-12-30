import Foundation
import HydrangeaContinuity

// Nucleic's per-run values on the SDK's `RunSpec`/`ResumeSpec` (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
// §2.2). The specs moved into `HydrangeaRuntime`, which must not name Orchestra, knowledge, Obsidian,
// PR review, mesh messaging, monitors or MCP launch, so those fields ride in the spec's typed
// `RunExtensions` bag under the keys below. The read accessors and the legacy-label initializers keep
// every backend, SessionController and test call site compiling unchanged. Platform plan A2 retires
// the bag's tool closures in favour of host-side registration behind the tool endpoint.
//
// Adding a field: add a key, add it to both initializers and to `NucleicRunExtensionReading`, and
// to `RunSpecCompatTests`, which enumerates every key.

// MARK: - Keys

public enum OrchestraActiveKey: RunExtensionKey {
    public static let defaultValue = false
}
public enum OrchestraWorkerSpawnerKey: RunExtensionKey {
    public static let defaultValue: OrchestraWorkerSpawner? = nil
}
public enum BlockingWorkerSpawnerKey: RunExtensionKey {
    public static let defaultValue: OrchestraWorkerSpawner? = nil
}
public enum OrchestraPlanHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraPlanHandler? = nil
}
public enum OrchestraSuperviseHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraSuperviseHandler? = nil
}
public enum OrchestraReplyToWorkerHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraReplyToWorkerHandler? = nil
}
public enum OrchestraArchiveSubsessionHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraArchiveSubsessionHandler? = nil
}
public enum OrchestraUpdateWorkerHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraUpdateWorkerHandler? = nil
}
public enum OrchestraLedgerHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraLedgerHandler? = nil
}
public enum OrchestraAskSupervisorHandlerKey: RunExtensionKey {
    public static let defaultValue: OrchestraAskSupervisorHandler? = nil
}
public enum MeshMessagingKey: RunExtensionKey {
    public static let defaultValue: MeshMessagingHandlers? = nil
}
public enum KnowledgeToolsKey: RunExtensionKey {
    public static let defaultValue: KnowledgeToolHandlers? = nil
}
public enum ObsidianToolsKey: RunExtensionKey {
    public static let defaultValue: ObsidianToolHandlers? = nil
}
public enum ObsidianEventsKey: RunExtensionKey {
    public static let defaultValue: MonitorEventSink? = nil
}
public enum PullRequestReviewKey: RunExtensionKey {
    public static let defaultValue: PullRequestReviewHandlers? = nil
}
public enum MonitorEventSinkKey: RunExtensionKey {
    public static let defaultValue: MonitorEventSink? = nil
}
/// The run asks for Claude's fast mode. Set only beside a model that has a fast tier (`FastMode`).
public enum FastModeKey: RunExtensionKey {
    public static let defaultValue = false
}
public enum MCPLaunchKey: RunExtensionKey {
    public static let defaultValue: MCPLaunchSpec? = nil
}

extension RunExtensions {
    /// The bag for Nucleic's legacy spec fields. Only keys whose value differs from the default are
    /// set, so a spec built without any product field carries an empty bag.
    static func nucleic(
        orchestraActive: Bool,
        orchestraWorkerSpawner: OrchestraWorkerSpawner?,
        blockingWorkerSpawner: OrchestraWorkerSpawner?,
        orchestraPlanHandler: OrchestraPlanHandler?,
        orchestraSuperviseHandler: OrchestraSuperviseHandler?,
        orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler?,
        orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler?,
        orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler?,
        orchestraLedgerHandler: OrchestraLedgerHandler? = nil,
        orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler?,
        meshMessaging: MeshMessagingHandlers?,
        knowledge: KnowledgeToolHandlers?,
        obsidian: ObsidianToolHandlers?,
        obsidianEvents: MonitorEventSink?,
        pullRequestReview: PullRequestReviewHandlers?,
        monitorEventSink: MonitorEventSink?,
        mcp: MCPLaunchSpec?,
        fastMode: Bool
    ) -> RunExtensions {
        var bag = RunExtensions()
        if orchestraActive { bag[OrchestraActiveKey.self] = true }
        if let orchestraWorkerSpawner { bag[OrchestraWorkerSpawnerKey.self] = orchestraWorkerSpawner }
        if let blockingWorkerSpawner { bag[BlockingWorkerSpawnerKey.self] = blockingWorkerSpawner }
        if let orchestraPlanHandler { bag[OrchestraPlanHandlerKey.self] = orchestraPlanHandler }
        if let orchestraSuperviseHandler {
            bag[OrchestraSuperviseHandlerKey.self] = orchestraSuperviseHandler
        }
        if let orchestraReplyToWorkerHandler {
            bag[OrchestraReplyToWorkerHandlerKey.self] = orchestraReplyToWorkerHandler
        }
        if let orchestraArchiveSubsessionHandler {
            bag[OrchestraArchiveSubsessionHandlerKey.self] = orchestraArchiveSubsessionHandler
        }
        if let orchestraUpdateWorkerHandler {
            bag[OrchestraUpdateWorkerHandlerKey.self] = orchestraUpdateWorkerHandler
        }
        if let orchestraLedgerHandler {
            bag[OrchestraLedgerHandlerKey.self] = orchestraLedgerHandler
        }
        if let orchestraAskSupervisorHandler {
            bag[OrchestraAskSupervisorHandlerKey.self] = orchestraAskSupervisorHandler
        }
        if let meshMessaging { bag[MeshMessagingKey.self] = meshMessaging }
        if let knowledge { bag[KnowledgeToolsKey.self] = knowledge }
        if let obsidian { bag[ObsidianToolsKey.self] = obsidian }
        if let obsidianEvents { bag[ObsidianEventsKey.self] = obsidianEvents }
        if let pullRequestReview { bag[PullRequestReviewKey.self] = pullRequestReview }
        if let monitorEventSink { bag[MonitorEventSinkKey.self] = monitorEventSink }
        if let mcp { bag[MCPLaunchKey.self] = mcp }
        if fastMode { bag[FastModeKey.self] = true }
        return bag
    }
}

// MARK: - Read accessors

/// The legacy field names, read out of `extensions`, shared by `RunSpec` and `ResumeSpec`.
public protocol NucleicRunExtensionReading {
    var extensions: RunExtensions { get }
}

extension NucleicRunExtensionReading {
    /// Orchestra (orchestration mode) is in effect for this run — the user selected it AND the
    /// project is under Nucleic Control (`SessionController.orchestraActive`). The Claude backend
    /// uses it to expose Nucleic's managed worker tool; other backends ignore it. The fan-out
    /// consent itself rides in separately on `appendSystemPrompt`. Re-applied every resumed turn.
    public var orchestraActive: Bool { extensions[OrchestraActiveKey.self] }
    /// Nucleic-managed worker spawner for Orchestra. When present, the backend exposes a
    /// Nucleic MCP tool whose calls create ordinary observed Nucleic sessions using the configured
    /// worker model, rather than letting the provider's opaque background subagent mechanism choose.
    public var orchestraWorkerSpawner: OrchestraWorkerSpawner? {
        extensions[OrchestraWorkerSpawnerKey.self]
    }
    /// Nucleic-managed **blocking** worker spawner, used outside Orchestra on Nucleic Control
    /// projects. When present, the backend exposes the same `nucleic_worker` MCP tool but in its
    /// blocking shape (the call runs a worker session to completion and returns its final reply
    /// inline) and blocks the provider-native `Task`/`Agent` tools — so every delegation is an
    /// observed Nucleic session that shows in the Workers panel. Mutually exclusive with
    /// `orchestraWorkerSpawner` (a run is either an Orchestra supervisor or a blocking-worker run).
    public var blockingWorkerSpawner: OrchestraWorkerSpawner? {
        extensions[BlockingWorkerSpawnerKey.self]
    }
    /// Supervisor-side Orchestra plan handler: exposes `nucleic_delegate_plan`, which takes the
    /// orchestrator's whole batched task list in one call and spawns a worker per task. Present
    /// alongside `orchestraWorkerSpawner` for a supervisor run.
    public var orchestraPlanHandler: OrchestraPlanHandler? {
        extensions[OrchestraPlanHandlerKey.self]
    }
    /// Supervisor-side Orchestra drive handler: exposes `nucleic_supervise` (drain worker events).
    /// Present alongside `orchestraWorkerSpawner` for a supervisor run.
    public var orchestraSuperviseHandler: OrchestraSuperviseHandler? {
        extensions[OrchestraSuperviseHandlerKey.self]
    }
    /// Supervisor-side Orchestra reply handler: exposes `nucleic_reply_to_worker`.
    public var orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler? {
        extensions[OrchestraReplyToWorkerHandlerKey.self]
    }
    /// Supervisor-side explicit worker retirement: exposes `archive_subsession`.
    public var orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler? {
        extensions[OrchestraArchiveSubsessionHandlerKey.self]
    }
    /// Supervisor-side live worker reconfiguration: exposes `nucleic_update_worker`.
    public var orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler? {
        extensions[OrchestraUpdateWorkerHandlerKey.self]
    }
    /// Supervisor-side write-scope ledger: exposes `nucleic_scope_ledger` (LOCKING §11.8).
    public var orchestraLedgerHandler: OrchestraLedgerHandler? {
        extensions[OrchestraLedgerHandlerKey.self]
    }
    /// Worker-side Orchestra handler: exposes `nucleic_ask_supervisor`. Present *only* for a
    /// machine-spawned worker run — its presence is what tells the backend this run is a worker.
    public var orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler? {
        extensions[OrchestraAskSupervisorHandlerKey.self]
    }
    /// Mesh messaging tool bridge (mesh casting "messages" channel). When present, the backend
    /// exposes `nucleic_send_message` + `nucleic_subscribe_topic` so this session can exchange
    /// app-level messages with sessions/devices across the mesh, host-mediated (provenance is
    /// stamped host-side). Present only when the user enabled agent messaging in Settings.
    public var meshMessaging: MeshMessagingHandlers? { extensions[MeshMessagingKey.self] }
    /// Project knowledge-graph bridge. When present, the backend exposes `nucleic_knowledge_search`
    /// / `_get` / `_add` / `_edit` and routes them to this project's store; nil means the session has
    /// no project-backed knowledge graph and sees none of the four tools.
    public var knowledge: KnowledgeToolHandlers? { extensions[KnowledgeToolsKey.self] }
    /// Obsidian vault bridge. Nil means no vault is configured for this session, so none of the
    /// `obsidian_*` tools are exposed.
    public var obsidian: ObsidianToolHandlers? { extensions[ObsidianToolsKey.self] }
    /// Delivers subscribed Obsidian vault events back into the session as fresh turns. Nil disables
    /// `obsidian_watch` delivery even when the other vault tools are available.
    public var obsidianEvents: MonitorEventSink? { extensions[ObsidianEventsKey.self] }
    /// Structured pull-request review bridge. When present, the backend exposes
    /// `nucleic_pull_request_review` and routes it to this chat's pull request; nil means the chat
    /// was not opened for a pull request and never sees the tool.
    public var pullRequestReview: PullRequestReviewHandlers? {
        extensions[PullRequestReviewKey.self]
    }
    /// Monitor event delivery bridge. When present, the backend exposes the `nucleic_monitor` tool
    /// (a working replacement for the provider-native `Monitor`, which is blocked) and calls this
    /// sink to re-invoke the session whenever an armed monitor fires. See `MonitorEventSink`.
    public var monitorEventSink: MonitorEventSink? { extensions[MonitorEventSinkKey.self] }
    /// The user-configured external MCP servers to launch alongside the agent.
    public var mcp: MCPLaunchSpec? { extensions[MCPLaunchKey.self] }
    /// Run in Claude's fast mode. Re-applied every resumed turn; other backends ignore it.
    public var fastMode: Bool { extensions[FastModeKey.self] }

    /// Whether this run is machine-driven Orchestra rather than a chat a human is watching: an
    /// active supervisor (`orchestraActive`), or a machine-spawned worker — the ask-supervisor
    /// handler is injected only for one, so its presence is the worker marker. Both sides run
    /// unattended, which is why hang handling keys off this: an in-transcript "looks hung" alert
    /// waiting on a Kill button nobody is looking at would hold the whole fan-out until the
    /// wall-clock ceiling, so a confirmed-wedged host command is reaped automatically instead
    /// (see `ClaudeCodeBackend.reportHostStall`).
    public var isUnattendedOrchestraRun: Bool {
        orchestraActive || orchestraAskSupervisorHandler != nil
    }
}

extension RunSpec: NucleicRunExtensionReading {}
extension ResumeSpec: NucleicRunExtensionReading {}

// MARK: - Legacy-label initializers

extension RunSpec {
    /// Today's exact labelled parameter list. Builds the extension bag from the product fields so
    /// every construction site compiles unchanged.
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
        orchestraActive: Bool = false,
        orchestraWorkerSpawner: OrchestraWorkerSpawner? = nil,
        blockingWorkerSpawner: OrchestraWorkerSpawner? = nil,
        orchestraPlanHandler: OrchestraPlanHandler? = nil,
        orchestraSuperviseHandler: OrchestraSuperviseHandler? = nil,
        orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler? = nil,
        orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler? = nil,
        orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler? = nil,
        orchestraLedgerHandler: OrchestraLedgerHandler? = nil,
        orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler? = nil,
        meshMessaging: MeshMessagingHandlers? = nil,
        knowledge: KnowledgeToolHandlers? = nil,
        obsidian: ObsidianToolHandlers? = nil,
        obsidianEvents: MonitorEventSink? = nil,
        pullRequestReview: PullRequestReviewHandlers? = nil,
        monitorEventSink: MonitorEventSink? = nil,
        mcp: MCPLaunchSpec? = nil,
        fastMode: Bool = false,
        appendSystemPrompt: String? = nil,
        extraEnv: [String: String] = [:],
        extraArgs: [String] = []
    ) {
        self.init(
            sessionID: sessionID, worktree: worktree, prompt: prompt, model: model, effort: effort,
            autoApprove: autoApprove, approvalPolicy: approvalPolicy, sandbox: sandbox,
            container: container, allowHostExec: allowHostExec, allowMacVMExec: allowMacVMExec,
            allowMacVMComputer: allowMacVMComputer, allowLinuxVMExec: allowLinuxVMExec,
            allowLinuxVMComputer: allowLinuxVMComputer, allowAgentContainers: allowAgentContainers,
            vmShareRoots: vmShareRoots, appendSystemPrompt: appendSystemPrompt, extraEnv: extraEnv,
            extraArgs: extraArgs,
            extensions: .nucleic(
                orchestraActive: orchestraActive,
                orchestraWorkerSpawner: orchestraWorkerSpawner,
                blockingWorkerSpawner: blockingWorkerSpawner,
                orchestraPlanHandler: orchestraPlanHandler,
                orchestraSuperviseHandler: orchestraSuperviseHandler,
                orchestraReplyToWorkerHandler: orchestraReplyToWorkerHandler,
                orchestraArchiveSubsessionHandler: orchestraArchiveSubsessionHandler,
                orchestraUpdateWorkerHandler: orchestraUpdateWorkerHandler,
                orchestraLedgerHandler: orchestraLedgerHandler,
                orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
                meshMessaging: meshMessaging, knowledge: knowledge, obsidian: obsidian,
                obsidianEvents: obsidianEvents, pullRequestReview: pullRequestReview,
                monitorEventSink: monitorEventSink, mcp: mcp, fastMode: fastMode))
    }
}

extension ResumeSpec {
    /// Today's exact labelled parameter list; see the `RunSpec` counterpart.
    public init(
        sessionID: SessionID, backendSessionID: String, worktree: WorktreePath,
        prompt: AgentInput? = nil, model: String? = nil, effort: String? = nil,
        autoApprove: Bool = false, fork: Bool = false, container: ContainerSpec? = nil,
        allowHostExec: Bool = false, allowMacVMExec: Bool = false,
        allowMacVMComputer: Bool = false, allowLinuxVMExec: Bool = false,
        allowLinuxVMComputer: Bool = false, allowAgentContainers: Bool = false,
        vmShareRoots: [String] = [],
        orchestraActive: Bool = false,
        orchestraWorkerSpawner: OrchestraWorkerSpawner? = nil,
        blockingWorkerSpawner: OrchestraWorkerSpawner? = nil,
        orchestraPlanHandler: OrchestraPlanHandler? = nil,
        orchestraSuperviseHandler: OrchestraSuperviseHandler? = nil,
        orchestraReplyToWorkerHandler: OrchestraReplyToWorkerHandler? = nil,
        orchestraArchiveSubsessionHandler: OrchestraArchiveSubsessionHandler? = nil,
        orchestraUpdateWorkerHandler: OrchestraUpdateWorkerHandler? = nil,
        orchestraLedgerHandler: OrchestraLedgerHandler? = nil,
        orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler? = nil,
        meshMessaging: MeshMessagingHandlers? = nil,
        knowledge: KnowledgeToolHandlers? = nil,
        obsidian: ObsidianToolHandlers? = nil,
        obsidianEvents: MonitorEventSink? = nil,
        pullRequestReview: PullRequestReviewHandlers? = nil,
        monitorEventSink: MonitorEventSink? = nil,
        mcp: MCPLaunchSpec? = nil,
        fastMode: Bool = false,
        appendSystemPrompt: String? = nil
    ) {
        self.init(
            sessionID: sessionID, backendSessionID: backendSessionID, worktree: worktree,
            prompt: prompt, model: model, effort: effort, autoApprove: autoApprove, fork: fork,
            container: container, allowHostExec: allowHostExec, allowMacVMExec: allowMacVMExec,
            allowMacVMComputer: allowMacVMComputer, allowLinuxVMExec: allowLinuxVMExec,
            allowLinuxVMComputer: allowLinuxVMComputer, allowAgentContainers: allowAgentContainers,
            vmShareRoots: vmShareRoots, appendSystemPrompt: appendSystemPrompt,
            extensions: .nucleic(
                orchestraActive: orchestraActive,
                orchestraWorkerSpawner: orchestraWorkerSpawner,
                blockingWorkerSpawner: blockingWorkerSpawner,
                orchestraPlanHandler: orchestraPlanHandler,
                orchestraSuperviseHandler: orchestraSuperviseHandler,
                orchestraReplyToWorkerHandler: orchestraReplyToWorkerHandler,
                orchestraArchiveSubsessionHandler: orchestraArchiveSubsessionHandler,
                orchestraUpdateWorkerHandler: orchestraUpdateWorkerHandler,
                orchestraLedgerHandler: orchestraLedgerHandler,
                orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
                meshMessaging: meshMessaging, knowledge: knowledge, obsidian: obsidian,
                obsidianEvents: obsidianEvents, pullRequestReview: pullRequestReview,
                monitorEventSink: monitorEventSink, mcp: mcp, fastMode: fastMode))
    }
}
