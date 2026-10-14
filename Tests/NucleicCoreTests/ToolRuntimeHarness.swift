import Foundation

@testable import NucleicCore

/// The host's tool surface on a server the test owns, for the tests that exercise one registration
/// step on a server and token of their own.
///
/// Codex, Grok and ACP used to get their tools by nesting a whole `ClaudeCodeBackend` and calling
/// `registerNucleicTools` on it. They now lease from the host's endpoint (platform plan A2 P6), so that
/// helper is gone; this builds the same two registrars the endpoint builds for a lease
/// (``NucleicPlatformTools`` and ``NucleicProductTools``) the way the retired helper built them, and
/// exposes the same calls the tests used. Whole-lease behavior is pinned separately by
/// `RegisteredToolListGoldenTests` and `LeasedClaudeRunTests`.
actor ToolRuntimeHarness {
    private let platformTools: NucleicPlatformTools
    private let productTools: NucleicProductTools
    private var activeContainerName: String?

    init(
        processHost: ProcessHost = ProcessHost(), approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil, macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
        configuration: ClaudeCodeBackend.Configuration = ClaudeCodeBackend.Configuration()
    ) {
        let now = configuration.now
        platformTools = NucleicPlatformTools(
            configuration: NucleicPlatformToolConfiguration(configuration),
            processHost: processHost, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvals: approvals, emit: { _, _ in }, cancelRun: {}, shellReport: { _ in })
        productTools = NucleicProductTools(
            approvals: approvals, now: now, emit: { _, _ in }, cancelRun: {})
    }

    /// Route the tools' transcript events to `eventSink`, as a nested runtime's stream did.
    func configurePlatformToolRuntime(
        for run: RunSpec, eventSink: @escaping @Sendable (AgentEvent.Kind, String?) -> Void
    ) async {
        await platformTools.configure(
            sessionID: run.sessionID, autoApprove: run.autoApprove, eventSink: eventSink)
        await productTools.configure(
            sessionID: run.sessionID, autoApprove: run.autoApprove, eventSink: eventSink)
    }

    func registerPlatformTools(on server: MCPApprovalServer, token: String, run: RunSpec) async {
        await platformTools.register(
            on: server, token: token, run: NucleicPlatformToolRun(run),
            link: NucleicPlatformToolRunLink())
    }

    @discardableResult
    func registerNucleicTools(
        on server: MCPApprovalServer, token: String, run: RunSpec,
        bridge: (any MCPBridgeProviding)? = MCPBridgeLocator.current,
        bridgedApproval: MCPBridgedToolApprovalHandler? = nil
    ) async -> MCPBridgedRegistration {
        await registerPlatformTools(on: server, token: token, run: run)
        let registration = await productTools.register(
            on: server, token: token, run: NucleicProductToolRun(run), bridge: bridge,
            bridgedApproval: bridgedApproval)
        await platformTools.registerMonitor(
            on: server, token: token,
            run: NucleicPlatformToolRun(run, activeContainerName: activeContainerName))
        return registration
    }

    /// Configure the product tools for one session the way a lease does (`configure`, then `bind`):
    /// the bridged gate's cards carry `sessionID`, and "cancel the run" calls `cancelRun`.
    func configureProductTools(
        sessionID: SessionID, autoApprove: Bool = false,
        cancelRun: @escaping @Sendable () async -> Void = {}
    ) async {
        await productTools.configure(sessionID: sessionID, autoApprove: autoApprove, eventSink: nil)
        await productTools.bind(cancelRun: cancelRun)
    }

    func handleBridgedToolApproval(_ call: MCPBridgedToolCall) async -> MCPBridgedToolDecision {
        await productTools.handleBridgedToolApproval(call)
    }

    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall, onCancel: @Sendable () async -> Void
    ) async -> MCPBridgedToolDecision {
        await productTools.handleBridgedToolApproval(call, onCancel: onCancel)
    }

    func shutdown() async {
        await productTools.teardownObsidianWatches()
        await platformTools.teardownMonitors()
        await platformTools.stopVMShellDrain()
        await platformTools.reapInFlightPlatformCommands()
    }
}
