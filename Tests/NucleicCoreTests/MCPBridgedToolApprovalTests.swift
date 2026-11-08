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

    @Test func autoAllowServerAlwaysAllowsIncludingDestructiveTools() {
        let decision = MCPBridgedToolPolicy.preDecision(
            call: call(
                approvalMode: .autoAllow,
                annotations: MCPToolAnnotations(destructiveHint: true)),
            autoApprove: false,
            remembered: { _, _ in false })

        #expect(decision == .allow)
    }

    @Test func rememberedRuleUsesQualifiedNameAndArguments() {
        let expectedArguments: JSONValue = ["title": "Fix it"]
        var observedName: String?
        var observedArguments: JSONValue?
        let decision = MCPBridgedToolPolicy.preDecision(
            call: call(), autoApprove: false,
            remembered: { name, arguments in
                observedName = name
                observedArguments = arguments
                return true
            })

        #expect(decision == .allow)
        #expect(observedName == "mcp__linear__create_issue")
        #expect(observedArguments == expectedArguments)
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

    @Test func autoModeAllowsEveryRisk() {
        let readOnly = MCPBridgedToolPolicy.preDecision(
            call: call(annotations: MCPToolAnnotations(readOnlyHint: true)),
            autoApprove: true, remembered: { _, _ in false })
        let write = MCPBridgedToolPolicy.preDecision(
            call: call(annotations: MCPToolAnnotations(readOnlyHint: false)),
            autoApprove: true, remembered: { _, _ in false })
        let destructive = MCPBridgedToolPolicy.preDecision(
            call: call(annotations: MCPToolAnnotations(destructiveHint: true)),
            autoApprove: true, remembered: { _, _ in false })
        let unannotated = MCPBridgedToolPolicy.preDecision(
            call: call(), autoApprove: true, remembered: { _, _ in false })

        #expect(readOnly == .allow)
        #expect(write == .allow)
        #expect(destructive == .allow)
        #expect(unannotated == .allow)
    }

    @Test func gatedCallWithoutRuleRequiresHuman() {
        let decision = MCPBridgedToolPolicy.preDecision(
            call: call(), autoApprove: false, remembered: { _, _ in false })
        #expect(decision == nil)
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

    /// Only the user's own standing decisions — per-server `.autoAllow`, or the chat's Auto — carry
    /// a destructive tool. A remembered rule never does.
    @Test func onlyUserStandingDecisionsCarryADestructiveTool() {
        let annotations = MCPToolAnnotations(destructiveHint: true)
        #expect(MCPBridgedToolPolicy.preDecision(
            call: call(approvalMode: .autoAllow, annotations: annotations),
            autoApprove: false, remembered: { _, _ in false }) == .allow)
        #expect(MCPBridgedToolPolicy.preDecision(
            call: call(annotations: annotations),
            autoApprove: true, remembered: { _, _ in false }) == .allow)
        #expect(MCPBridgedToolPolicy.preDecision(
            call: call(annotations: annotations),
            autoApprove: false, remembered: { _, _ in true }) == nil)
    }
}
