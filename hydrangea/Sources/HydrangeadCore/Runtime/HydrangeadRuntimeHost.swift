import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The daemon's approval policy: the SDK's generic classifier, then `.unknown`. No call needs an
/// explicit decision until the host registers tools that do (a question, a plan review).
public struct HydrangeadApprovalPolicy: HydrangeaApprovalPolicy {
    public var table: ToolRiskTable

    public init(table: ToolRiskTable = ToolRiskTable()) {
        self.table = table
    }

    public func risk(toolName: String, input: JSONValue) -> Risk {
        GenericRiskClassifier.classify(toolName: toolName, input: input, table: table)
    }

    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
}

/// One in-memory broker per session, and the daemon-wide view the control API answers from.
public final class HydrangeadApprovalBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var brokers: [SessionID: InMemoryApprovalBroker] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func broker(for session: SessionID) -> InMemoryApprovalBroker {
        lock.withLock {
            if let existing = brokers[session] { return existing }
            let created = InMemoryApprovalBroker(now: now)
            brokers[session] = created
            return created
        }
    }

    /// Every outstanding request, oldest first.
    public func outstanding() async -> [ApprovalRequest] {
        var all: [ApprovalRequest] = []
        for broker in lock.withLock({ Array(brokers.values) }) {
            all += await broker.outstandingRequests()
        }
        return all.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
    }

    /// Answer `id` on whichever session's broker holds it.
    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome
    {
        var outcome = ApprovalResolveOutcome.unknownID
        for broker in lock.withLock({ Array(brokers.values) }) {
            let result = await broker.resolve(id, decision, by: responder)
            if result != .unknownID { return result }
            outcome = result
        }
        return outcome
    }

    /// The session ended: deny what it still waits on and drop its broker.
    public func end(_ session: SessionID, reason: String) async {
        let broker = lock.withLock { brokers.removeValue(forKey: session) }
        await broker?.cancelOutstanding(reason: reason)
    }
}

/// Credentials a headless host holds. Slice 1 holds none: provider login and OAuth refresh move
/// into the SDK later in D1 (A2 P10), so every backend reads its own ambient environment.
public struct HydrangeadCredentialPort: HydrangeaCredentialPort {
    public init() {}
    public func freshAccessToken(_ kind: CredentialKind) async -> String? { nil }
    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        [:]
    }
    public func subscriptionPlan(_ kind: CredentialKind) async -> String? { nil }
}

/// Termination with escalation. Stall detection is not run yet (it needs the process sampler A2
/// P11 moves into the SDK), so `supervise` registers and never reports.
public actor HydrangeadProcessSupervision: HydrangeaProcessSupervisionPort {
    private var watched: Set<String> = []

    public init() {}

    public func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken {
        let token = SupervisionToken(id: UUID().uuidString)
        watched.insert(token.id)
        return token
    }

    public func end(_ token: SupervisionToken) async {
        watched.remove(token.id)
    }

    public func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async {
        await escalate(handle, first: SIGTERM, graceNanos: graceNanos)
    }

    public func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async {
        await escalate(handle, first: SIGINT, graceNanos: graceNanos)
    }

    /// Signal, then SIGKILL once the grace passes without an exit. The exit wait cannot be
    /// cancelled, so it runs unstructured (a task group would wait for it) and the grace is polled.
    private func escalate(_ handle: any ProcessHandle, first: Int32, graceNanos: UInt64) async {
        let exited = ExitFlag()
        handle.sendSignal(first)
        Task {
            _ = await handle.wait()
            exited.set()
        }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ graceNanos
        while !exited.isSet, DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if !exited.isSet { handle.sendSignal(SIGKILL) }
    }
}

private final class ExitFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// `HydrangeaRuntimeHost` for the daemon: the ports a plugin backend reaches, all SDK-built.
public struct HydrangeadRuntimeHost: HydrangeaRuntimeHost {
    public let brokers: HydrangeadApprovalBrokers
    public let approvalPolicy: any HydrangeaApprovalPolicy
    public let credentials: any HydrangeaCredentialPort
    public let workspaces: any HydrangeaWorkspaceExecPort
    public let toolEndpoint: any HydrangeaToolEndpointPort
    public let supervision: any HydrangeaProcessSupervisionPort

    public init(
        brokers: HydrangeadApprovalBrokers, approvalPolicy: any HydrangeaApprovalPolicy,
        credentials: any HydrangeaCredentialPort, workspaces: any HydrangeaWorkspaceExecPort,
        toolEndpoint: any HydrangeaToolEndpointPort,
        supervision: any HydrangeaProcessSupervisionPort
    ) {
        self.brokers = brokers
        self.approvalPolicy = approvalPolicy
        self.credentials = credentials
        self.workspaces = workspaces
        self.toolEndpoint = toolEndpoint
        self.supervision = supervision
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        brokers.broker(for: session)
    }

    /// No lock system on the daemon yet: every edit goes through.
    public var editGate: (any HydrangeaEditGatePort)? { nil }
}
