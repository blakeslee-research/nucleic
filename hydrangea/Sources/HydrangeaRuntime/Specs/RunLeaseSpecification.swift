import Foundation
import HydrangeaProtocol

/// Portable turn data. The grantor supplies the workspace, session identity, credentials and
/// provisioned agent home; host-only RunExtensions remain with the owner's tool endpoint.
public struct RunLeaseSpecification: Sendable, Codable {
    public let prompt: AgentInput
    public let model: String?
    public let effort: String?
    public let autoApprove: Bool
    public let approvalPolicy: ApprovalPolicy
    public let sandbox: SandboxMode?
    public let appendSystemPrompt: String?
    public let extraEnv: [String: String]
    public let extraArgs: [String]
    public let backendSessionID: String?
    public let fork: Bool

    public init(_ run: RunSpec, backendSessionID: String? = nil, fork: Bool = false) {
        prompt = run.prompt; model = run.model; effort = run.effort
        autoApprove = run.autoApprove; approvalPolicy = run.approvalPolicy; sandbox = run.sandbox
        appendSystemPrompt = run.appendSystemPrompt; extraEnv = run.extraEnv; extraArgs = run.extraArgs
        self.backendSessionID = backendSessionID; self.fork = fork
    }
    public func request(backend: BackendID) throws -> LeaseRunRequest {
        LeaseRunRequest(backend: backend.rawValue, specification: try RunLeaseCoding.encode(self))
    }
    public func start(session: SessionID, workdir: String, container: ContainerSpec? = nil) -> RunSpec {
        RunSpec(sessionID: session, worktree: workdir, prompt: prompt,
                model: model, effort: effort, autoApprove: autoApprove,
                approvalPolicy: approvalPolicy, sandbox: sandbox, container: container,
                appendSystemPrompt: appendSystemPrompt, extraEnv: extraEnv, extraArgs: extraArgs,
                extensions: .init())
    }
    public func resume(session: SessionID, workdir: String, nativeID: String,
                       container: ContainerSpec? = nil) -> ResumeSpec {
        ResumeSpec(sessionID: session, backendSessionID: nativeID,
                   worktree: workdir, prompt: prompt, model: model,
                   effort: effort, autoApprove: autoApprove, fork: fork, container: container,
                   appendSystemPrompt: appendSystemPrompt, extensions: .init())
    }
}

extension ApprovalPolicy: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if (try? c.decode(String.self)) == "interactive" { self = .interactive; return }
        let rules = try c.decode([RunLeaseFixedRule].self)
        self = .fixed(rules: rules.map { .init(toolName: $0.toolName, pattern: $0.pattern,
                                              effect: $0.allow ? .allow : .deny) })
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .interactive: try c.encode("interactive")
        case .fixed(let rules):
            try c.encode(rules.map { rule in
                let allow: Bool
                switch rule.effect { case .allow: allow = true; case .deny: allow = false }
                return RunLeaseFixedRule(toolName: rule.toolName, pattern: rule.pattern, allow: allow)
            })
        }
    }
}
private struct RunLeaseFixedRule: Codable {
    let toolName: String
    let pattern: String?
    let allow: Bool
}
