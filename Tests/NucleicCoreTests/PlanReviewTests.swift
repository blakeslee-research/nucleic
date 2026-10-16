import Foundation
import Testing

@testable import NucleicCore

@Suite struct PlanReviewTests {
    @Test func recognizesLegacyAndProviderNeutralToolNames() {
        #expect(PlanReview.isPlanTool(ExitPlanMode.toolName))
        #expect(PlanReview.isPlanTool(PlanReview.toolName))
        #expect(PlanReview.isPlanTool(PlanReview.qualifiedToolName))
        #expect(!PlanReview.isPlanTool("nucleic_delegate_plan"))
    }

    @Test func revisionFeedbackRoundTrips() throws {
        let reason = try #require(PlanReview.revisionReason(feedback: "  Add rollback steps. \n"))
        #expect(PlanReview.revisionFeedback(from: reason) == "Add rollback steps.")
        #expect(PlanReview.revisionFeedback(from: PlanReview.rejectionReason) == nil)
        #expect(PlanReview.revisionReason(feedback: "  \n") == nil)
    }

    @Test func resultWireDistinguishesAllThreeDecisions() {
        #expect(PlanReviewResult.approved.wireJSON().contains(#""decision":"approved""#))
        let revise = PlanReviewResult.revise(feedback: "Show tests").wireJSON()
        #expect(revise.contains(#""decision":"revise""#))
        #expect(revise.contains(#""feedback":"Show tests""#))
        #expect(PlanReviewResult.denied(message: "No").wireJSON()
            .contains(#""decision":"denied""#))
    }

    @Test func managedWorkersAlsoReceivePlanReviewTool() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let runtime = ToolRuntimeHarness()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "worker-plans"), worktree: "/repo",
            prompt: AgentInput(parts: []),
            orchestraAskSupervisorHandler: { _ in .answered("continue") })
        await runtime.registerNucleicTools(on: server, token: "worker-token", run: run)

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "worker-token")
        let names = listed["result"]?["tools"]?.arrayValue?.compactMap {
            $0["name"]?.stringValue
        } ?? []
        #expect(names.contains(PlanReview.toolName))
        #expect(!names.contains(MCPApprovalServer.askUserToolName))
    }

    /// Drives the provider-neutral runtime the way Codex/Grok do: the MCP call becomes a
    /// normalized plan approval, revision feedback resolves it, and the explicit result returns
    /// to the agent.
    @Test func planReviewRoundTripsThroughSharedApprovals() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let approvals = ApprovalCoordinator()
        let runtime = ToolRuntimeHarness(approvals: approvals)
        let requests = RequestLog()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "codex-plans"), worktree: "/repo",
            prompt: AgentInput(parts: []), autoApprove: true)
        await runtime.configurePlatformToolRuntime(for: run) { kind, _ in
            if case .approvalRequested(let request) = kind {
                Task { await requests.record(request) }
            }
        }
        await runtime.registerNucleicTools(on: server, token: "plan-token", run: run)

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "plan-token")
        let names = listed["result"]?["tools"]?.arrayValue?.compactMap {
            $0["name"]?.stringValue
        } ?? []
        #expect(names.contains(PlanReview.toolName))

        let call = Task {
            try await self.post(
                [
                    "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                    "params": [
                        "name": .string(PlanReview.toolName),
                        "arguments": ["plan": "# Ship\n\n- Build\n- Test"],
                    ],
                ], port: port, token: "plan-token")
        }

        let request = try #require(await requests.first(within: .seconds(5)))
        #expect(request.toolName == PlanReview.toolName)
        #expect(request.risk == .readOnly)
        #expect(PlanReview.plan(from: request.input)?.markdown.contains("- Test") == true)

        let reason = try #require(PlanReview.revisionReason(feedback: "Add rollback."))
        _ = await approvals.resolve(request.id, .deny(reason: reason), by: "test-device")

        let response = try await call.value
        let text = response["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains(#""decision":"revise""#) == true)
        #expect(text?.contains(#""feedback":"Add rollback.""#) == true)
    }

    private func post(
        _ body: JSONValue, port: UInt16, token: String
    ) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.encodedData()
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONValue(parsing: data)
    }

    private actor RequestLog {
        private var requests: [ApprovalRequest] = []
        func record(_ request: ApprovalRequest) { requests.append(request) }
        func first(within timeout: Duration) async -> ApprovalRequest? {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while requests.isEmpty, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return requests.first
        }
    }
}
