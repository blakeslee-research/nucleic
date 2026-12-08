import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// A2 P11b: what a plugin's backend is built from. A host built from a `BackendHostFactory` resolves
/// every port to the factory's; a hostless embedder's fallbacks stand in only where no runtime host
/// supplies one; `leaseRun` lets the host adopt first and carries the host's run scope.
@Suite struct AgentBackendHostTests {
    private let session = SessionID(rawValue: "host-session")

    /// Counts how often the embedder's fallbacks are built.
    final class Builds: @unchecked Sendable {
        private let lock = NSLock()
        private var endpoints = 0
        private var workspaces = 0
        func endpoint() { lock.withLock { endpoints += 1 } }
        func workspace() { lock.withLock { workspaces += 1 } }
        var endpointBuilds: Int { lock.withLock { endpoints } }
        var workspaceBuilds: Int { lock.withLock { workspaces } }
    }

    private func hostless(
        builds: Builds, endpoint: FakeToolEndpoint, gate: FakeEditGate? = nil,
        policy: FakeApprovalPolicy = FakeApprovalPolicy(), adoption: (any AgentLeaseAdoption)? = nil,
        hostPolicy: AgentHostPolicy = AgentHostPolicy()
    ) -> AgentBackendHost {
        let workspace = FakeWorkspaceExec()
        return AgentBackendHost(
            runtime: nil, hostRuns: AgentProcessHost(), approvals: FakeApprovalBroker(),
            adoption: adoption, policy: hostPolicy,
            toolEndpoint: {
                builds.endpoint()
                return endpoint
            },
            workspaces: { _ in
                builds.workspace()
                return workspace
            },
            editGate: gate, approvalPolicy: policy)
    }

    private func run(_ extensions: RunExtensions = RunExtensions(), hostExec: Bool = false) -> RunSpec {
        RunSpec(
            sessionID: session, worktree: "/tmp/w", prompt: AgentInput(parts: []),
            allowHostExec: hostExec, extensions: extensions)
    }

    // MARK: Resolution

    // MARK: Leasing

    // MARK: Small kit values

    @Test func anEditClearanceRefusesEverythingButClear() {
        #expect(EditClearance.clear.agentRefusal == nil)
        #expect(EditClearance.wait(note: "held by w2").agentRefusal == "held by w2")
        #expect(EditClearance.deny(reason: "outside the project").agentRefusal == "outside the project")
    }

    // MARK: The host's product policy

    @Test func autoModeAnswersEverythingButExplicitDecisions() {
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .readOnly))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .write))
        #expect(!AgentHostPolicy.shouldAutoApprove(autoApprove: false, risk: .readOnly))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .destructive))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .unknown))
        #expect(!AgentHostPolicy.shouldAutoApprove(autoApprove: false, risk: .destructive))
        #expect(!AgentHostPolicy.shouldAutoApprove(
            autoApprove: true, risk: .readOnly, requiresExplicitUserDecision: true))
    }

    // MARK: The step-boundary switch

    private func scratchDefaults() -> UserDefaults {
        let name = "AgentBackendHostTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: The event port
}
