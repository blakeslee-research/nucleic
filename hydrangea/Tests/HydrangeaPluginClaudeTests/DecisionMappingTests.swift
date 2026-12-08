import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

/// Tier-0 decision mapping (OBSERVABILITY B.3): every Decision → the exact
/// native reply bytes (BACKEND_PROTOCOL §4.1, source-confirmed shapes).
@Suite struct DecisionMappingTests {
    let originalInput: JSONValue = ["command": "rm -rf build/"]

    @Test func allowWithRewrittenInput() {
        let reply = ClaudeDecisionMapping.reply(
            for: .allow(updatedInput: ["command": "rm -rf build/tmp"]),
            originalInput: originalInput)
        #expect(reply.wireJSON() == #"{"behavior":"allow","updatedInput":{"command":"rm -rf build/tmp"}}"#)
    }
}

/// The bytes Claude reads, through the plugin's encoding (the host's endpoint answers the same).
private extension PermissionPromptReply {
    func wireJSON() -> String { ClaudeDecisionMapping.wireJSON(self) }
}
