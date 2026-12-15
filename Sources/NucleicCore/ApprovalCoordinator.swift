import Foundation

/// The single seam that unifies the two backends' approval mechanisms
/// (RUNTIME §5): the backend's blocked waiter (Claude MCP call / Codex JSON-RPC
/// request) suspends on `waitForDecision`; UI/iPhone resolve via `resolve` —
/// first responder wins, others learn `.alreadyResolved`.
public actor ApprovalCoordinator {
    /// The SDK's outcome type (`HydrangeaRuntime`), so this actor is the runtime port's approval
    /// broker as-is (`Runtime/NucleicRuntimeAdapters.swift`).
    public typealias ResolveOutcome = ApprovalResolveOutcome

    private struct AlwaysRule {
        let scope: AlwaysScope
        let toolName: String
        /// Canonical input fingerprint (scope .session) or substring pattern
        /// (scope .toolNameWithPattern).
        let pattern: String?

        func matches(toolName: String, input: JSONValue) -> Bool {
            guard self.toolName == toolName else { return false }
            switch scope {
            case .toolName:
                return true
            case .session:
                return pattern == input.canonicalString()
            case .toolNameWithPattern:
                guard let pattern else { return false }
                return input.canonicalString().contains(pattern)
            }
        }
    }

    private var pending: [ApprovalID: CheckedContinuation<ApprovalResolved, Never>] = [:]
    private var pendingRequests: [ApprovalID: ApprovalRequest] = [:]
    private var resolvedIDs: Set<ApprovalID> = []
    private var alwaysRules: [AlwaysRule] = []
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Consulted *before* surfacing a request: a matching always-rule
    /// auto-resolves without ever emitting `approvalRequested` to humans.
    ///
    /// A destructive call (rm, force-push, reset --hard, …) is never satisfied by a
    /// remembered allow, even if a broader `.toolName` rule for the same tool exists:
    /// every destructive action must be a deliberate, one-off approval. This mirrors the
    /// UI, which offers no "Allow Always" on destructive requests.
    ///
    /// The same is true, for a different reason, of anything ``forbidsRememberedAllow(toolName:input:)``
    /// names — above all a call that would commit, push, or post to GitHub. Those put the user's
    /// name on something their colleagues read, and a rule remembered from an unrelated
    /// `git status` must not stand in for their consent. The check lives here — rather than only at
    /// the backends' call sites — because two of the four never compute it.
    public func cachedDecision(toolName: String, input: JSONValue) -> ApprovalResolved? {
        guard RiskClassifier.classify(toolName: toolName, input: input) != .destructive
        else { return nil }
        guard !Self.forbidsRememberedAllow(toolName: toolName, input: input) else { return nil }
        guard alwaysRules.contains(where: { $0.matches(toolName: toolName, input: input) })
        else { return nil }
        return ApprovalResolved(
            id: .generate(), decision: .allow(), decidedBy: "always-rule", decidedAt: now())
    }

    /// Suspends until a human (or rule recorded mid-flight) resolves the request.
    public func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved {
        await withCheckedContinuation { continuation in
            pending[request.id] = continuation
            pendingRequests[request.id] = request
        }
    }

    public func outstandingRequests() -> [ApprovalRequest] {
        Array(pendingRequests.values).sorted { $0.createdAt < $1.createdAt }
    }

    @discardableResult
    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) -> ResolveOutcome {
        if resolvedIDs.contains(id) { return .alreadyResolved }
        guard let continuation = pending.removeValue(forKey: id) else { return .unknownID }
        let request = pendingRequests.removeValue(forKey: id)
        resolvedIDs.insert(id)

        if case .allowAlways(let scope) = decision, let request {
            let pattern: String? =
                switch scope {
                case .session: request.input.canonicalString()
                case .toolName: nil
                case .toolNameWithPattern: request.input.canonicalString()
                }
            alwaysRules.append(AlwaysRule(scope: scope, toolName: request.toolName, pattern: pattern))
        }

        continuation.resume(
            returning: ApprovalResolved(id: id, decision: decision, decidedBy: responder, decidedAt: now()))
        return .resolved
    }

    /// Session teardown: deny everything still suspended so the backend's blocked
    /// waiter returns and the CLI can exit cleanly (ADAPTERS §1.2 timeout/abandon).
    public func cancelOutstanding(reason: String) {
        for (id, continuation) in pending {
            resolvedIDs.insert(id)
            pendingRequests.removeValue(forKey: id)
            continuation.resume(
                returning: ApprovalResolved(
                    id: id, decision: .deny(reason: reason), decidedBy: "system", decidedAt: now()))
        }
        pending.removeAll()
    }
}

extension ApprovalCoordinator {
    /// Whether a call may never be answered from — or turned into — a remembered allow.
    ///
    /// One rule, read from two ends: ``cachedDecision(toolName:input:)`` refuses to answer such a
    /// call from an existing rule, and the approval card hides "Allow Always" / "Allow for Session"
    /// so the user is never offered the button that would create one. They have to agree, or the
    /// two drift and the UI starts promising a grant the runtime ignores.
    ///
    /// The cases: a host-file import (every source path is a different file), a GitHub publish
    /// (every post is different words), a commit or push (every one puts the user's name on
    /// something a colleague reads), and any shell command that does one of the latter two — which
    /// arrives as an ordinary `Bash` request, so only its *content* gives it away.
    public static func forbidsRememberedAllow(toolName: String, input: JSONValue) -> Bool {
        if toolName == MCPApprovalServer.qualifiedCopyArtifactToolName { return true }
        // Running code the agent wrote on the host is decided one call at a time, by a person.
        if HostExecPolicy.isAgentCodeRequest(toolName: toolName, input: input) { return true }
        if toolName == GitHubPublishGate.qualifiedToolName { return true }
        if toolName == GitPublishGate.qualifiedToolName { return true }
        if (toolName == MCPApprovalServer.obsidianCommandToolName
                || toolName == MCPApprovalServer.qualifiedObsidianCommandToolName)
            && input["action"]?.stringValue == ObsidianCommandAction.execute.rawValue
        {
            return true
        }
        if toolName == MCPApprovalServer.obsidianPluginsToolName
            || toolName == MCPApprovalServer.qualifiedObsidianPluginsToolName
        {
            return true
        }
        if (toolName == MCPApprovalServer.obsidianDeleteToolName
                || toolName == MCPApprovalServer.qualifiedObsidianDeleteToolName)
            && input["permanent"]?.boolValue == true
        {
            return true
        }
        return NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: toolName, input: input)
            || NucleicApprovalPolicy.mustBeSeenIndividually(toolName: toolName, input: input)
    }
}

extension ApprovalRequest {
    /// This request's answer to ``ApprovalCoordinator/forbidsRememberedAllow(toolName:input:)`` —
    /// what the approval card reads to decide whether to offer a remembered allow at all.
    public var forbidsRememberedAllow: Bool {
        ApprovalCoordinator.forbidsRememberedAllow(toolName: toolName, input: input)
    }
}
