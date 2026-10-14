import Foundation
import Testing

@testable import NucleicCore

/// H5 / 1.6 / 2.4 — the gate every backend puts in front of a user-configured MCP server.
///
/// `readOnlyHint` is supplied by the very server being gated, so outside Auto mode it must not buy a
/// skipped prompt: the only shortcuts are the user's own `.autoAllow` on the server and a remembered
/// rule they created. These tests drive the real handler rather than the policy helper, because the
/// bug being guarded against was a backend short-circuiting *before* the policy ran.
///
/// Every backend (Claude, Codex, Grok build, ACP) now leases its tools from the host, so there is one
/// gate: ``NucleicProductTools/handleBridgedToolApproval(_:)``, reached here through
/// ``ToolRuntimeHarness``. Grok build's private copy of it is gone (platform plan A2).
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

    @Test func readOnlyBridgedToolStillPrompts() async throws {
        let approvals = ApprovalCoordinator()
        let gate = ToolRuntimeHarness(approvals: approvals)
        let decision = Task { await gate.handleBridgedToolApproval(Self.readOnlyCall()) }

        let request = try #require(await Self.pendingRequest(approvals))
        #expect(request.toolName == "mcp__linear__list_issues")
        #expect(request.risk == .readOnly)
        #expect(request.title.hasPrefix("MCP linear: list_issues"))
        await approvals.resolve(request.id, .deny(reason: "not this time"), by: "test")

        #expect(await decision.value == .deny(reason: "not this time"))
        await gate.shutdown()
    }

    /// What Grok build's own gate used to pin, on the shared one: a leased session's card names that
    /// session, a server-claimed `readOnlyHint` still prompts, and a denial carries the user's reason.
    @Test func leasedSessionsReadOnlyBridgedToolStillPrompts() async throws {
        let approvals = ApprovalCoordinator()
        let gate = ToolRuntimeHarness(approvals: approvals)
        let session = SessionID(rawValue: "grok-session")
        await gate.configureProductTools(sessionID: session)
        let decision = Task {
            await gate.handleBridgedToolApproval(Self.readOnlyCall(server: "docs", tool: "search"))
        }

        let request = try #require(await Self.pendingRequest(approvals))
        #expect(request.toolName == "mcp__docs__search")
        #expect(request.risk == .readOnly)
        #expect(request.sessionID == session)
        await approvals.resolve(request.id, .deny(reason: "no"), by: "test")

        #expect(await decision.value == .deny(reason: "no"))
        await gate.shutdown()
    }

    /// The user's own per-server trust knob is the one thing that does skip the prompt — otherwise
    /// `.autoAllow` would be a setting with no effect. Both shapes of the gate honour it: the one a
    /// lease registers (cancelling through the bound `cancelRun`) and the one with a caller's `onCancel`.
    @Test func autoAllowServerSkipsThePromptInBothGateShapes() async {
        let leasedApprovals = ApprovalCoordinator()
        let leased = ToolRuntimeHarness(approvals: leasedApprovals)
        await leased.configureProductTools(sessionID: SessionID(rawValue: "leased"))
        let leasedDecision = await leased.handleBridgedToolApproval(
            Self.readOnlyCall(approvalMode: .autoAllow))
        #expect(leasedDecision == .allow)
        #expect(await leasedApprovals.outstandingRequests().isEmpty)
        await leased.shutdown()

        let callerApprovals = ApprovalCoordinator()
        let caller = ToolRuntimeHarness(approvals: callerApprovals)
        let recorder = CancelRecorder()
        let callerDecision = await caller.handleBridgedToolApproval(
            Self.readOnlyCall(server: "docs", tool: "search", approvalMode: .autoAllow)
        ) {
            await recorder.fire()
        }
        #expect(callerDecision == .allow)
        #expect(await callerApprovals.outstandingRequests().isEmpty)
        #expect(await !recorder.fired)
        await caller.shutdown()
    }

    /// 2.6 — "cancel the run" has to stop the process that is actually running the agent. A caller that
    /// passes its own `onCancel` gets exactly that called.
    @Test func cancelRunInvokesTheCallersOwnCancelClosure() async throws {
        let approvals = ApprovalCoordinator()
        let gate = ToolRuntimeHarness(approvals: approvals)
        let recorder = CancelRecorder()
        let decision = Task {
            await gate.handleBridgedToolApproval(Self.readOnlyCall()) {
                await recorder.fire()
            }
        }

        let request = try #require(await Self.pendingRequest(approvals))
        await approvals.resolve(request.id, .cancelRun, by: "test")

        #expect(await decision.value == .deny(reason: "The user cancelled the run."))
        #expect(await recorder.fired)
        await gate.shutdown()
    }

    /// 2.6 on a leased run: the gate a lease registers cancels through the `cancelRun` the lease bound,
    /// which is the plugin's own "stop my agent" (Grok build's gate used to interrupt its own process
    /// directly).
    @Test func cancelRunOnALeasedGateCallsTheBoundCancel() async throws {
        let approvals = ApprovalCoordinator()
        let gate = ToolRuntimeHarness(approvals: approvals)
        let recorder = CancelRecorder()
        await gate.configureProductTools(
            sessionID: SessionID(rawValue: "leased"), cancelRun: { await recorder.fire() })
        let decision = Task { await gate.handleBridgedToolApproval(Self.readOnlyCall()) }

        let request = try #require(await Self.pendingRequest(approvals))
        await approvals.resolve(request.id, .cancelRun, by: "test")

        #expect(await decision.value == .deny(reason: "The user cancelled the run."))
        #expect(await recorder.fired)
        await gate.shutdown()
    }
}
