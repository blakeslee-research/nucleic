import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// A backend that implements only the required surface. Everything optional on `AgentBackend`
/// must fall back to an inert default, so a minimal plugin compiles and behaves.
private struct MinimalBackend: AgentBackend {
    static let id: BackendID = .acp

    var capabilities: BackendCapabilities {
        BackendCapabilities(
            interactiveApprovals: false, allowAlwaysScopes: [], canModifyToolInput: false,
            partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
            nativeResume: false, sandboxModes: [.readOnly], followUpWhileRunning: false)
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: BackendError.unsupported("resume")) }
    }

    func send(_ input: AgentInput) async throws { throw BackendError.notRunning }

    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String)
        async throws
    {
        throw BackendError.unsupported("approvals")
    }

    func interrupt() async {}
    func shutdown() async {}
}

@Suite struct AgentBackendDefaultsTests {
    @Test func optionalRequirementsAreInertByDefault() async {
        let backend = MinimalBackend()
        #expect(await backend.stopArmedMonitors().isEmpty)
        await backend.resolveProcessStall(stallID: "nope", kill: true)
        let call = ToolCall(toolCallID: "t1", name: "Bash", input: .object([:]))
        await backend.skipToolCall(call)
        #expect(MinimalBackend.id == .acp)
        #expect(backend.capabilities.sandboxModes == [.readOnly])
    }

    @Test func startStreamsFromAProviderNeutralSpec() async throws {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "s"), worktree: "/tmp/wt",
            prompt: AgentInput(text: "go"), extensions: RunExtensions())
        var count = 0
        for try await _ in MinimalBackend().start(run) { count += 1 }
        #expect(count == 0)
    }

    @Test func backendErrorsCarryTheirReason() {
        let error = BackendError.spawnFailed("no binary")
        guard case .spawnFailed(let reason) = error else {
            Issue.record("wrong case")
            return
        }
        #expect(reason == "no binary")
    }

    @Test func fixedApprovalRulesDefaultToAnyPattern() {
        let rule = ApprovalPolicy.FixedRule(toolName: "Read", effect: .allow)
        #expect(rule.pattern == nil)
        guard case .fixed(let rules) = ApprovalPolicy.fixed(rules: [rule]) else {
            Issue.record("wrong case")
            return
        }
        #expect(rules.count == 1)
    }
}
