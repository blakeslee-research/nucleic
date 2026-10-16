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

// MARK: - Workspace launch recording (A2 P6)

#if !os(Linux)
/// An in-memory SDK container engine that records the execs it receives and answers each with a
/// process that exits at once with no output.
actor RecordingContainerEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = "test.recording"
    private var running: Set<String> = []
    private(set) var execs: [(String, WorkspaceExec)] = []

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        running.insert(spec.name)
        return WorkspaceStarted(name: spec.name, hostGateway: "192.168.64.1", generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        execs.append((name, exec))
        return InertProcessHandle()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { running.contains(name) ? (0, "") : nil }
    func stop(name: String) async { running.remove(name) }
    func restart(name: String) async -> Bool { running.contains(name) }
    func remove(name: String) async -> Bool { running.remove(name) != nil }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: 3, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}
#endif

/// A process that has already exited 0 with no output.
struct InertProcessHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// The app's workspace port with every call recorded on the way through, so a test sees exactly what
/// a backend handed the port (the spec env and argv, the workspace it launched in) beside what the
/// engine finally received.
final class RecordingWorkspaces: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    struct Launch {
        let spec: ProcessSpec
        let workspace: PreparedWorkspace
        let user: WorkspaceUser?
    }

    let base: NucleicWorkspaceExec
    private let lock = NSLock()
    private var _prepared: [PreparedWorkspace] = []
    private var _launches: [Launch] = []
    private var _attached: [WorkspaceRunAttachment] = []
    private var _detached: [WorkspaceRunAttachment] = []
    private var _released: [(PreparedWorkspace, WorkspaceRunAttachment?)] = []

    init(base: NucleicWorkspaceExec) { self.base = base }

    var prepared: [PreparedWorkspace] { lock.withLock { _prepared } }
    var launches: [Launch] { lock.withLock { _launches } }
    var attached: [WorkspaceRunAttachment] { lock.withLock { _attached } }
    var detached: [WorkspaceRunAttachment] { lock.withLock { _detached } }
    var released: [(PreparedWorkspace, WorkspaceRunAttachment?)] { lock.withLock { _released } }

    func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        let workspace = try await base.prepare(placement, session: session, endpoint: endpoint)
        lock.withLock { _prepared.append(workspace) }
        return workspace
    }

    func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        lock.withLock { _launches.append(Launch(spec: spec, workspace: workspace, user: user)) }
        return try await base.launch(spec, in: workspace, as: user)
    }

    func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment?
    {
        let attachment = await base.attachRun(workspace, onLost: onLost)
        if let attachment { lock.withLock { _attached.append(attachment) } }
        return attachment
    }

    func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        let attachment = await base.attachRun(workspace, onLoss: onLoss)
        if let attachment { lock.withLock { _attached.append(attachment) } }
        return attachment
    }

    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        base.noteRunActivity(
            attachment, kind, atUptimeNanos: atUptimeNanos, expectsActivity: expectsActivity)
    }

    func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async {
        lock.withLock { _detached.append(attachment) }
        await base.detachRun(workspace, attachment: attachment)
    }

    func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        lock.withLock { _released.append((workspace, attachment)) }
        await base.release(workspace, attachment: attachment)
    }

    func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        await base.diagnoseAbnormalExit(workspace)
    }

    var servesContainers: Bool { base.servesContainers }

    /// Recorded like a plain launch; the observer goes through to the engine.
    func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle {
        lock.withLock { _launches.append(Launch(spec: spec, workspace: workspace, user: user)) }
        return try await base.launch(spec, in: workspace, as: user, observing: observation)
    }

    func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe? {
        await base.probeControlPlane(workspace)
    }

    func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async {
        await base.requestRecovery(workspace, recovery)
    }
}

/// Nucleic's composed host with its workspace port recorded; every other concern is the base host's,
/// so the recorder's binder is the very endpoint the backends lease from.
struct RecordingRuntimeHost: HydrangeaRuntimeHost {
    let base: NucleicRuntimeHost
    let recorder: RecordingWorkspaces

    init(base: NucleicRuntimeHost) {
        self.base = base
        self.recorder = RecordingWorkspaces(base: base.workspaceExecAdapter)
    }

    func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        base.approvals(for: session)
    }
    var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
    var credentials: any HydrangeaCredentialPort { base.credentials }
    var workspaces: any HydrangeaWorkspaceExecPort { recorder }
    var toolEndpoint: any HydrangeaToolEndpointPort { base.toolEndpoint }
    var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
    var editGate: (any HydrangeaEditGatePort)? { base.editGate }
}
