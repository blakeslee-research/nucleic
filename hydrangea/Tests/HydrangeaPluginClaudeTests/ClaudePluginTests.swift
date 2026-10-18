import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

/// The Claude plugin's manifest and the command-line pieces cut from the backend (A2 P9d). The host's
/// `LeasedClaudeRunTests`/`ProcessHostTests` pin the same behaviour through the backend's forwarders.
@Suite struct ClaudePluginTests {
    @Test func theManifestServesClaudeCodeOnly() {
        #expect(ClaudePlugin.manifest.name == "claude")
        #expect(ClaudePlugin.manifest.backends == [.claudeCode])
    }

    @Test func theUserMessageIsOneStreamJSONEnvelope() throws {
        let input = AgentInput(parts: [
            .text("fix it"), .context(label: "Environment", body: "macOS"),
        ])
        let line = ClaudeCommandLine.userMessageLine(for: input)
        #expect(!line.contains(0x0A))
        let root = try JSONValue(parsing: line)
        #expect(root == .object([
            "type": .string("user"),
            "message": .object([
                "role": .string("user"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("fix it")]),
                    .object(["type": .string("text"), "text": .string("[Environment]\nmacOS")]),
                ]),
            ]),
        ]))
    }

    @Test func onlyTheSubagentRoleRemovesNativeTools() {
        #expect(ClaudeCommandLine.nativeLaunchArguments(blocking: []) == [])
        #expect(ClaudeCommandLine.nativeLaunchArguments(blocking: [.subagentSpawn])
            == ["--disallowedTools", "Task,Agent"])
    }

    @Test func allowedToolsFollowTheLeaseAndItsAliases() {
        let advertised = [
            AdvertisedTool(name: "a", qualifiedName: "mcp__host__a", approvalGated: false),
            AdvertisedTool(name: "worker", qualifiedName: "mcp__host__worker", approvalGated: false),
        ]
        let candidates = [
            "Read", "mcp__host__a", "mcp__host__b", "mcp__host__old_worker", "mcp__other__x",
        ]
        #expect(ClaudeCommandLine.leasedAllowedTools(
            candidates, advertised: advertised, serverName: "host")
            == ["Read", "mcp__host__a", "mcp__other__x"])
        #expect(ClaudeCommandLine.leasedAllowedTools(
            candidates, advertised: advertised, serverName: "host",
            aliases: ["mcp__host__old_worker": "mcp__host__worker"])
            == ["Read", "mcp__host__a", "mcp__host__old_worker", "mcp__other__x"])
        // An alias rides along only while its current spelling is served.
        #expect(ClaudeCommandLine.leasedAllowedTools(
            ["mcp__host__old_worker"], advertised: [], serverName: "host",
            aliases: ["mcp__host__old_worker": "mcp__host__worker"]) == [])
    }

    @Test func theBackgroundWaitCutoffNeedsBothFragments() {
        #expect(ClaudeCommandLine.isBackgroundWaitCutoff(
            "Background tasks still running after 0s; terminating."))
        #expect(!ClaudeCommandLine.isBackgroundWaitCutoff("Background tasks still running"))
        #expect(!ClaudeCommandLine.isBackgroundWaitCutoff("terminating the process"))
    }
}
