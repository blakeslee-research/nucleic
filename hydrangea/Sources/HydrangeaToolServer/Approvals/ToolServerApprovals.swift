import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// A per-session approval broker held in memory: first responder wins, `cancelOutstanding` denies
/// every waiter, and nothing is remembered across a restart. A headless host's default; a host with
/// remembered allow rules supplies its own `HydrangeaApprovalBroker`.
public actor InMemoryApprovalBroker: HydrangeaApprovalBroker {
    private var pending: [ApprovalID: CheckedContinuation<ApprovalResolved, Never>] = [:]
    private var requests: [ApprovalID: ApprovalRequest] = [:]
    private var resolved: Set<ApprovalID> = []
    private let now: @Sendable () -> Date
    private var observers: [UUID: @Sendable (ApprovalRequest) -> Void] = [:]

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Hear every request as it starts waiting (a daemon's control API lists them; a log tails them).
    @discardableResult
    public func observeRequests(_ observer: @escaping @Sendable (ApprovalRequest) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    public func cachedDecision(toolName: String, input: JSONValue) -> ApprovalResolved? { nil }

    public func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved {
        await withCheckedContinuation { continuation in
            pending[request.id] = continuation
            requests[request.id] = request
            for observer in observers.values { observer(request) }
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
                id: id, decision: decision, decidedBy: responder, decidedAt: now()))
        return .resolved
    }

    public func cancelOutstanding(reason: String) {
        for (id, continuation) in pending {
            resolved.insert(id)
            continuation.resume(
                returning: ApprovalResolved(
                    id: id, decision: .deny(reason: reason), decidedBy: "system", decidedAt: now()))
        }
        pending.removeAll()
        requests.removeAll()
    }

    public func outstandingRequests() -> [ApprovalRequest] {
        requests.values.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
    }
}

/// The approval round-trip, in both directions a lease needs it.
public enum ToolServerApprovals {
    /// A `permissionPrompt` callback over a broker: the agent's permission-prompt call becomes a
    /// card on `broker` (announced through `emit`), and the decision becomes the prompt's reply. A
    /// plugin whose CLI routes its permission prompt through the endpoint can lease with this
    /// instead of carrying its own coordinator.
    ///
    /// - `autoApprove`: the session's auto mode; the policy decides which calls it may answer.
    /// - `onCancelRun`: a `cancelRun` decision denies the call and then stops the run.
    public static func permissionPrompt(
        session: SessionID, broker: any HydrangeaApprovalBroker,
        policy: any HydrangeaApprovalPolicy, autoApprove: Bool = false,
        emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)? = nil,
        onCancelRun: (@Sendable () async -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> @Sendable (PermissionPromptCall) async -> PermissionPromptReply {
        { call in
            if policy.shouldAutoApprove(
                autoApprove: autoApprove, toolName: call.toolName, input: call.input)
            {
                return .allow(updatedInput: call.input)
            }
            let resolved = await decide(
                toolName: call.toolName, input: call.input, toolCallID: call.toolUseID,
                session: session, broker: broker, policy: policy, risk: nil, emit: emit,
                now: now)
            switch resolved.decision {
            case .allow(let updated): return .allow(updatedInput: updated ?? call.input)
            case .allowAlways: return .allow(updatedInput: call.input)
            case .deny(let reason): return .deny(message: reason ?? "Denied by the user.")
            case .cancelRun:
                await onCancelRun?()
                return .deny(message: "The user cancelled the run.")
            }
        }
    }

    /// Raise a card for one call and wait for its answer: a remembered decision first, else a fresh
    /// request announced through `emit`, then its resolution announced the same way.
    public static func decide(
        toolName: String, input: JSONValue, toolCallID: String?, session: SessionID,
        broker: any HydrangeaApprovalBroker, policy: any HydrangeaApprovalPolicy, risk: Risk?,
        emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?,
        now: @escaping @Sendable () -> Date
    ) async -> ApprovalResolved {
        if !policy.requiresExplicitUserDecision(toolName: toolName, input: input),
            let cached = await broker.cachedDecision(toolName: toolName, input: input)
        {
            return cached
        }
        let request = ApprovalRequest(
            id: .generate(), sessionID: session, toolCallID: toolCallID, toolName: toolName,
            input: input, title: policy.title(toolName: toolName, input: input),
            risk: risk ?? policy.risk(toolName: toolName, input: input), createdAt: now())
        emit?(.approvalRequested(request), nil)
        let resolved = await broker.waitForDecision(request)
        emit?(.approvalResolved(resolved), nil)
        return resolved
    }
}
