import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// The port semantics every runtime host owes a backend, exercised against `FakeRuntimeHost`.
@Suite struct RuntimeHostPortTests {
    private let session = SessionID(rawValue: "port-session")

    private func request(_ id: String, at seconds: TimeInterval) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: session, toolCallID: nil, toolName: "Bash",
            input: .object(["command": .string("ls")]), title: "Run ls", risk: .execute,
            createdAt: Date(timeIntervalSince1970: seconds))
    }

    /// Wait until the broker has `count` requests parked (the waiters suspend asynchronously).
    private func awaitOutstanding(_ broker: any HydrangeaApprovalBroker, count: Int) async {
        for _ in 0..<2_000 {
            if await broker.outstandingRequests().count == count { return }
            await Task.yield()
        }
        Issue.record("broker never reached \(count) outstanding requests")
    }

    // MARK: Approvals

    @Test func approvalFirstResponderWins() async {
        let host = FakeRuntimeHost()
        let broker = host.approvals(for: session)
        let req = request("a1", at: 1)
        let waiter = Task { await broker.waitForDecision(req) }
        await awaitOutstanding(broker, count: 1)

        #expect(await broker.resolve(req.id, .allow(), by: "phone") == .resolved)
        #expect(await broker.resolve(req.id, .deny(reason: "late"), by: "mac") == .alreadyResolved)
        #expect(await broker.resolve(ApprovalID(rawValue: "nope"), .allow(), by: "mac") == .unknownID)

        let resolved = await waiter.value
        #expect(resolved.decidedBy == "phone")
        #expect(resolved.decision == .allow())
        #expect(await broker.outstandingRequests().isEmpty)
    }

    @Test func autoApprovalRespectsRiskAndExplicitDecisions() {
        let policy = FakeApprovalPolicy(
            risks: ["Read": .readOnly, "Bash": .execute, "rm": .destructive],
            explicit: ["AskUserQuestion"])
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Read", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Bash", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: false, toolName: "Read", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "rm", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Mystery", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: false, toolName: "rm", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: true, toolName: "AskUserQuestion", input: .null))
    }

    // MARK: Tool endpoint

    // MARK: Supervision

    // MARK: Workspaces, credentials, edit gate

}
