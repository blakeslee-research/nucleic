import Testing

@testable import NucleicCore

@Suite("MCP bridged tool approval policy")
struct MCPBridgedToolApprovalTests {
    private func call(
        approvalMode: MCPServerApprovalMode = .gated,
        annotations: MCPToolAnnotations? = nil
    ) -> MCPBridgedToolCall {
        MCPBridgedToolCall(
            serverName: "linear", serverID: "server-1", toolName: "create_issue",
            arguments: ["title": "Fix it"], annotations: annotations,
            approvalMode: approvalMode)
    }

    @Test func destructiveToolNeverUsesRememberedRule() {
        var consulted = false
        let decision = MCPBridgedToolPolicy.preDecision(
            call: call(annotations: MCPToolAnnotations(destructiveHint: true)),
            autoApprove: false,
            remembered: { _, _ in consulted = true; return true })

        #expect(decision == nil)
        #expect(!consulted)
    }

    /// H4: the risk a bridged tool is gated at comes entirely from hints the server itself supplies,
    /// so the mapping has to fail towards asking rather than towards allowing.
    @Test func riskMappingFailsTowardsAsking() {
        // Nothing said at all — and an annotations object that says nothing either — is `.unknown`,
        // which Auto mode does not skip.
        #expect(MCPToolRisk.risk(for: nil) == .unknown)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations()) == .unknown)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(title: "Create issue")) == .unknown)

        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(readOnlyHint: true)) == .readOnly)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(readOnlyHint: false)) == .write)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(destructiveHint: true)) == .destructive)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(destructiveHint: false)) == .write)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(idempotentHint: true)) == .write)
        #expect(MCPToolRisk.risk(for: MCPToolAnnotations(openWorldHint: true)) == .write)

        // A tool claiming to be both read-only and destructive is treated as destructive.
        #expect(MCPToolRisk.risk(
            for: MCPToolAnnotations(readOnlyHint: true, destructiveHint: true)) == .destructive)
    }

}
