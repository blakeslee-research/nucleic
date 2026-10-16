import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// An in-memory `HydrangeaRuntimeHost` for backend and port tests: every concern is a recording
/// fake with the port's documented semantics and no real process, socket or lock behind it.
public struct FakeRuntimeHost: HydrangeaRuntimeHost {
    public let brokers: FakeApprovalBrokers
    public let policy: FakeApprovalPolicy
    public let credentialStore: FakeCredentialPort
    public let workspaceExec: FakeWorkspaceExec
    public let endpoint: FakeToolEndpoint
    public let supervisor: FakeProcessSupervision
    public let gate: FakeEditGate?

    public init(
        policy: FakeApprovalPolicy = FakeApprovalPolicy(),
        credentials: FakeCredentialPort = FakeCredentialPort(),
        gate: FakeEditGate? = nil
    ) {
        self.brokers = FakeApprovalBrokers()
        self.policy = policy
        self.credentialStore = credentials
        self.workspaceExec = FakeWorkspaceExec()
        self.endpoint = FakeToolEndpoint()
        self.supervisor = FakeProcessSupervision()
        self.gate = gate
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        brokers.broker(for: session)
    }
    public var approvalPolicy: any HydrangeaApprovalPolicy { policy }
    public var credentials: any HydrangeaCredentialPort { credentialStore }
    public var workspaces: any HydrangeaWorkspaceExecPort { workspaceExec }
    public var toolEndpoint: any HydrangeaToolEndpointPort { endpoint }
    public var supervision: any HydrangeaProcessSupervisionPort { supervisor }
    public var editGate: (any HydrangeaEditGatePort)? { gate }
}

// MARK: - Approvals

/// One broker per session, created on first use.
public final class FakeApprovalBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var bySession: [SessionID: FakeApprovalBroker] = [:]

    public init() {}

    public func broker(for session: SessionID) -> FakeApprovalBroker {
        lock.lock()
        defer { lock.unlock() }
        if let existing = bySession[session] { return existing }
        let broker = FakeApprovalBroker()
        bySession[session] = broker
        return broker
    }
}

/// First responder wins; `cancelOutstanding` denies every waiter; nothing is remembered unless a
/// test seeds `remembered`.
public actor FakeApprovalBroker: HydrangeaApprovalBroker {
    private var pending: [ApprovalID: CheckedContinuation<ApprovalResolved, Never>] = [:]
    private var requests: [ApprovalID: ApprovalRequest] = [:]
    private var resolved: Set<ApprovalID> = []
    /// Tool names answered from memory with an allow.
    public var remembered: Set<String> = []

    public init() {}

    public func remember(toolName: String) { remembered.insert(toolName) }

    public func cachedDecision(toolName: String, input: JSONValue) -> ApprovalResolved? {
        guard remembered.contains(toolName) else { return nil }
        return ApprovalResolved(
            id: .generate(), decision: .allow(), decidedBy: "always-rule", decidedAt: Date())
    }

    public func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved {
        await withCheckedContinuation { continuation in
            pending[request.id] = continuation
            requests[request.id] = request
        }
    }

    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String)
        -> ApprovalResolveOutcome
    {
        if resolved.contains(id) { return .alreadyResolved }
        guard let continuation = pending.removeValue(forKey: id) else { return .unknownID }
        requests.removeValue(forKey: id)
        resolved.insert(id)
        continuation.resume(
            returning: ApprovalResolved(
                id: id, decision: decision, decidedBy: responder, decidedAt: Date()))
        return .resolved
    }

    public func cancelOutstanding(reason: String) {
        for (id, continuation) in pending {
            resolved.insert(id)
            requests.removeValue(forKey: id)
            continuation.resume(
                returning: ApprovalResolved(
                    id: id, decision: .deny(reason: reason), decidedBy: "system", decidedAt: Date()))
        }
        pending.removeAll()
    }

    public func outstandingRequests() -> [ApprovalRequest] {
        requests.values.sorted { $0.createdAt < $1.createdAt }
    }
}

/// A table-driven policy: unlisted tools are `.unknown` and need no explicit decision.
public struct FakeApprovalPolicy: HydrangeaApprovalPolicy {
    public var risks: [String: Risk]
    public var explicit: Set<String>

    public init(risks: [String: Risk] = [:], explicit: Set<String> = []) {
        self.risks = risks
        self.explicit = explicit
    }

    public func risk(toolName: String, input: JSONValue) -> Risk { risks[toolName] ?? .unknown }
    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool {
        explicit.contains(toolName)
    }
}

// MARK: - Credentials

public struct FakeCredentialPort: HydrangeaCredentialPort {
    public var tokens: [CredentialKind: String]
    public var environment: [BackendID: [String: String]]
    public var plans: [CredentialKind: String]

    public init(
        tokens: [CredentialKind: String] = [:], environment: [BackendID: [String: String]] = [:],
        plans: [CredentialKind: String] = [:]
    ) {
        self.tokens = tokens
        self.environment = environment
        self.plans = plans
    }

    public func freshAccessToken(_ kind: CredentialKind) async -> String? { tokens[kind] }
    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        environment[backend] ?? [:]
    }
    public func subscriptionPlan(_ kind: CredentialKind) async -> String? { plans[kind] }
}

// MARK: - Workspaces

/// Records every prepare/launch/release; `launch` returns a handle that exits 0 with no output.
public actor FakeWorkspaceExec: HydrangeaWorkspaceExecPort {
    public private(set) var prepared: [(SessionID, WorkspacePlacement)] = []
    public private(set) var launched: [ProcessSpec] = []
    public private(set) var released: [WorkspaceRunAttachment?] = []
    private var lostHandlers: [WorkspaceRunAttachment: @Sendable () async -> Void] = [:]
    private var nextAttachment = 0

    public init() {}

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        prepared.append((session, placement))
        let workdir: String
        let name: String?
        switch placement {
        case .host:
            workdir = FileManager.default.currentDirectoryPath
            name = nil
        case .container(let spec):
            workdir = spec.workdir
            name = spec.name
        case .vm(let spec):
            workdir = spec.workdir ?? "/"
            name = nil
        }
        return PreparedWorkspace(
            placement: placement, workdir: workdir, containerName: name,
            instrumentationEnv: endpoint?.hookEnv ?? [:])
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        launched.append(spec)
        return FakeProcessHandle()
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        guard case .container = workspace.placement else { return nil }
        nextAttachment += 1
        let attachment = WorkspaceRunAttachment(id: "attachment-\(nextAttachment)")
        lostHandlers[attachment] = onLost
        return attachment
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        released.append(attachment)
        if let attachment { lostHandlers.removeValue(forKey: attachment) }
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        nil
    }

    /// Simulate losing the workspace: every still-attached run hears about it.
    public func loseWorkspace() async {
        let handlers = Array(lostHandlers.values)
        lostHandlers.removeAll()
        for handler in handlers { await handler() }
    }
}

/// A process that has already exited 0 with no output.
public struct FakeProcessHandle: ProcessHandle {
    public init() {}
    public var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    public var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    public var processID: Int32 { 0 }
    public func writeLine(_ data: Data) throws {}
    public func closeStdin() {}
    public func sendSignal(_ sig: Int32) {}
    public func wait() async -> Int32 { 0 }
}

// MARK: - Tool endpoint

/// Leases are bookkept by token; `callbacks(for:)` lets a test play the agent's side of a gate.
public actor FakeToolEndpoint: HydrangeaToolEndpointPort {
    public private(set) var active: [String: ToolEndpointRequest] = [:]
    public private(set) var skipped: [ToolCall] = []
    private var registered: [String: ToolEndpointCallbacks] = [:]
    private var nextToken = 0
    /// What every lease advertises.
    public var tools: [AdvertisedTool] = []

    public init() {}

    public func advertise(_ tools: [AdvertisedTool]) { self.tools = tools }

    public func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    {
        nextToken += 1
        let token = "lease-\(nextToken)"
        active[token] = request
        registered[token] = callbacks
        return ToolEndpointLease(
            token: token, url: "http://127.0.0.1:0/mcp", mcpConfigJSON: "{}", tools: tools,
            hookEnv: ["HYDRANGEA_HOOK_TOKEN": token])
    }

    public func release(_ lease: ToolEndpointLease) async {
        active.removeValue(forKey: lease.token)
        registered.removeValue(forKey: lease.token)
    }

    public func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {
        guard active[lease.token] != nil else { return }
        skipped.append(call)
    }

    /// The callbacks a still-active lease registered, or nil once released.
    public func callbacks(for token: String) -> ToolEndpointCallbacks? { registered[token] }
}

// MARK: - Supervision

/// Records supervision; `reportStall(_:idleNanos:)` plays the stall detector.
public actor FakeProcessSupervision: HydrangeaProcessSupervisionPort {
    private var watchers: [SupervisionToken: (label: String, onStall: @Sendable (ProcessStallReport) async -> Void)] = [:]
    private var next = 0
    public private(set) var terminated: [Int32] = []
    public private(set) var interrupted: [Int32] = []

    public init() {}

    public var activeCount: Int { watchers.count }

    public func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken {
        next += 1
        let token = SupervisionToken(id: "watch-\(next)")
        watchers[token] = (label, onStall)
        return token
    }

    public func end(_ token: SupervisionToken) async { watchers.removeValue(forKey: token) }

    public func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async {
        terminated.append(handle.processID)
    }

    public func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async {
        interrupted.append(handle.processID)
    }

    /// Fire a stall report for `token`; returns false (and reports nothing) once it has ended.
    @discardableResult
    public func reportStall(_ token: SupervisionToken, idleNanos: UInt64) async -> Bool {
        guard let watcher = watchers[token] else { return false }
        await watcher.onStall(
            ProcessStallReport(stallID: token.id, label: watcher.label, idleNanos: idleNanos))
        return true
    }
}

// MARK: - Edit gate

/// Clears everything except the files and commands a test marks as contended.
public actor FakeEditGate: HydrangeaEditGatePort {
    public var contendedFiles: Set<String>
    public var outOfScope: Set<String>
    public private(set) var observations: [WorkspaceObservation] = []

    public init(contendedFiles: Set<String> = [], outOfScope: Set<String> = []) {
        self.contendedFiles = contendedFiles
        self.outOfScope = outOfScope
    }

    public func clearEdit(session: SessionID, task: String, files: [String], toolCallID: String?)
        async -> EditClearance
    {
        let contended = files.filter(contendedFiles.contains)
        return contended.isEmpty ? .clear : .wait(note: "held: \(contended.joined(separator: ", "))")
    }

    public func clearShellWrites(
        session: SessionID, command: String, workdir: String?, toolCallID: String?
    ) async -> EditClearance {
        .clear
    }

    public func checkScope(session: SessionID, paths: [String]) async -> ScopeMismatch? {
        let outside = paths.filter(outOfScope.contains)
        return outside.isEmpty ? nil : ScopeMismatch(message: "outside this project", paths: outside)
    }

    public func observe(_ observation: WorkspaceObservation, session: SessionID) async {
        observations.append(observation)
    }
}
