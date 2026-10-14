import Foundation
import Testing

@testable import NucleicCore

/// H5 / 1.6 / 2.4 — the gate every backend puts in front of a user-configured MCP server.
///
/// `readOnlyHint` is supplied by the very server being gated, so outside Auto mode it must not buy a
/// skipped prompt: the only shortcuts are the user's own `.autoAllow` on the server and a remembered
/// rule they created. These tests drive the backends' real handlers rather than the policy helper,
/// because the bug being guarded against was a backend short-circuiting *before* the policy ran.
@Suite("MCP backend approval", .serialized)
struct MCPBackendApprovalTests {
    private static func readOnlyCall(
        server: String = "linear",
        tool: String = "list_issues",
        approvalMode: MCPServerApprovalMode = .gated
    ) -> MCPBridgedToolCall {
        MCPBridgedToolCall(
            serverName: server, serverID: "\(server)-id", toolName: tool,
            arguments: ["query": "open"],
            annotations: MCPToolAnnotations(readOnlyHint: true),
            approvalMode: approvalMode)
    }

    /// The handler suspends on the coordinator, so the request only exists once it gets there.
    private static func pendingRequest(
        _ approvals: ApprovalCoordinator
    ) async -> ApprovalRequest? {
        for _ in 0..<600 {
            if let request = await approvals.outstandingRequests().first { return request }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }

    private actor CancelRecorder {
        private(set) var fired = false
        func fire() { fired = true }
    }

    @Test func claudeReadOnlyBridgedToolStillPrompts() async throws {
        let approvals = ApprovalCoordinator()
        let backend = ToolRuntimeHarness(approvals: approvals)
        let decision = Task { await backend.handleBridgedToolApproval(Self.readOnlyCall()) }

        let request = try #require(await Self.pendingRequest(approvals))
        #expect(request.toolName == "mcp__linear__list_issues")
        #expect(request.risk == .readOnly)
        #expect(request.title.hasPrefix("MCP linear: list_issues"))
        await approvals.resolve(request.id, .deny(reason: "not this time"), by: "test")

        #expect(await decision.value == .deny(reason: "not this time"))
        await backend.shutdown()
    }

    @Test func grokReadOnlyBridgedToolStillPrompts() async throws {
        let approvals = ApprovalCoordinator()
        let backend = GrokBuildBackend(approvals: approvals)
        let decision = Task {
            await backend.handleBridgedToolApproval(
                Self.readOnlyCall(server: "docs", tool: "search"))
        }

        let request = try #require(await Self.pendingRequest(approvals))
        #expect(request.toolName == "mcp__docs__search")
        #expect(request.risk == .readOnly)
        await approvals.resolve(request.id, .deny(reason: "no"), by: "test")

        #expect(await decision.value == .deny(reason: "no"))
        await backend.shutdown()
    }

    /// The user's own per-server trust knob is the one thing that does skip the prompt — otherwise
    /// `.autoAllow` would be a setting with no effect.
    @Test func autoAllowServerSkipsThePromptOnBothBackends() async {
        let claudeApprovals = ApprovalCoordinator()
        let claude = ToolRuntimeHarness(approvals: claudeApprovals)
        let claudeDecision = await claude.handleBridgedToolApproval(
            Self.readOnlyCall(approvalMode: .autoAllow))
        #expect(claudeDecision == .allow)
        #expect(await claudeApprovals.outstandingRequests().isEmpty)
        await claude.shutdown()

        let grokApprovals = ApprovalCoordinator()
        let grok = GrokBuildBackend(approvals: grokApprovals)
        let grokDecision = await grok.handleBridgedToolApproval(
            Self.readOnlyCall(approvalMode: .autoAllow))
        #expect(grokDecision == .allow)
        #expect(await grokApprovals.outstandingRequests().isEmpty)
        await grok.shutdown()
    }

    /// 2.6 — "cancel the run" has to stop the process that is actually running the agent. Codex and
    /// ACP nest this runtime for its Nucleic tool surface, so they pass their own `onCancel` and the
    /// shared prompt must call exactly that rather than interrupting the nested Claude actor.
    @Test func cancelRunInvokesTheCallersOwnCancelClosure() async throws {
        let approvals = ApprovalCoordinator()
        let backend = ToolRuntimeHarness(approvals: approvals)
        let recorder = CancelRecorder()
        let decision = Task {
            await backend.handleBridgedToolApproval(Self.readOnlyCall()) {
                await recorder.fire()
            }
        }

        let request = try #require(await Self.pendingRequest(approvals))
        await approvals.resolve(request.id, .cancelRun, by: "test")

        #expect(await decision.value == .deny(reason: "The user cancelled the run."))
        #expect(await recorder.fired)
        await backend.shutdown()
    }
}
