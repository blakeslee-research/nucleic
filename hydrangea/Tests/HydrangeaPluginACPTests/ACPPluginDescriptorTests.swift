import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginACP

/// The ACP plugin's manifest and its handshake, prompt and permission rendering (A2 P9c). One plugin
/// serves the six ACP ids (Antigravity joined in December 2026). Placement is a property of the
/// host-side agent profiles (`supportsContainerizedRuns`; only Antigravity sets it among the
/// built-ins) and is pinned in `ACPHostDataTests`.
@Suite struct ACPPluginDescriptorTests {
    @Test func oneManifestServesTheSixACPIds() {
        #expect(ACPPlugin.manifest.name == "acp")
        #expect(
            ACPPlugin.manifest.backends == [.opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp])
        #expect(Set(ACPPlugin.manifest.backends).count == 6)
        #expect(!ACPPlugin.manifest.backends.contains(.grok))
    }

    @Test func initializeAdvertisesNoClientFileSystemOrTerminal() {
        #expect(ACPProtocol.protocolVersion == 1)
        #expect(ACPProtocol.initializeParams(clientName: "host", clientVersion: "1.2")
            == .object([
                "protocolVersion": .number(1),
                "clientCapabilities": .object([
                    "fs": .object(["readTextFile": .bool(false), "writeTextFile": .bool(false)]),
                    "terminal": .bool(false),
                ]),
                "clientInfo": .object(["name": .string("host"), "version": .string("1.2")]),
            ]))
    }

    @Test func sessionParamsCarryCwdAndServers() {
        let servers = JSONValue.array([.object(["name": .string("host")])])
        #expect(ACPProtocol.sessionNewParams(cwd: "/repo", mcpServers: servers)
            == .object(["cwd": .string("/repo"), "mcpServers": servers]))
        #expect(ACPProtocol.sessionLoadParams(sessionId: "s-1", cwd: "/repo", mcpServers: servers)
            == .object([
                "sessionId": .string("s-1"), "cwd": .string("/repo"), "mcpServers": servers,
            ]))
    }

    @Test func promptContentLeadsWithTheHostLabel() {
        let input = AgentInput(parts: [.text("go"), .context(label: "diff", body: "+x")])
        #expect(ACPProtocol.promptContent(for: input, systemPrompt: "rules", instructionsLabel: "Host")
            == .array([
                .object(["type": .string("text"), "text": .string("[Host]\nrules")]),
                .object(["type": .string("text"), "text": .string("go")]),
                .object(["type": .string("text"), "text": .string("[diff]\n+x")]),
            ]))
        #expect(ACPProtocol.promptContent(for: input, systemPrompt: nil, instructionsLabel: "Host")
            .arrayValue?.count == 2)
    }

    @Test func stopReasons() {
        #expect(ACPProtocol.outcome(forStopReason: "end_turn", interrupted: false) == .completed)
        #expect(ACPProtocol.outcome(forStopReason: "cancelled", interrupted: false) == .interrupted)
        #expect(ACPProtocol.outcome(forStopReason: "max_tokens", interrupted: false) == .maxTurns)
        #expect(ACPProtocol.outcome(forStopReason: "max_turn_requests", interrupted: false) == .maxTurns)
        #expect(ACPProtocol.outcome(forStopReason: "refusal", interrupted: false) == .completed)
        #expect(ACPProtocol.outcome(forStopReason: "end_turn", interrupted: true) == .interrupted)
    }

    @Test func gatedServerMatchingIsNarrow() {
        let names: Set<String> = ["host", "git"]
        #expect(ACPProtocol.concernsGatedServer(.object(["serverName": .string("host")]), serverNames: names))
        #expect(ACPProtocol.concernsGatedServer(.object(["toolName": .string("git__push")]), serverNames: names))
        #expect(ACPProtocol.concernsGatedServer(.object(["title": .string("mcp__git__push")]), serverNames: names))
        #expect(!ACPProtocol.concernsGatedServer(.object(["title": .string("git__push")]), serverNames: names))
        #expect(!ACPProtocol.concernsGatedServer(.object(["title": .string("git: push")]), serverNames: names))
        #expect(!ACPProtocol.concernsGatedServer(.object(["name": .string("git.push")]), serverNames: names))
    }

    @Test func permissionOutcomeNeverSelectsAllowAlways() {
        let options: [JSONValue] = [
            .object(["optionId": .string("a1"), "kind": .string("allow_always")]),
            .object(["optionId": .string("a0"), "kind": .string("allow_once")]),
            .object(["optionId": .string("r0"), "kind": .string("reject_once")]),
        ]
        #expect(ACPDecisionMapping.permissionOutcome(for: .allowAlways(.session), options: options)
            == .object(["outcome": .string("selected"), "optionId": .string("a0")]))
        #expect(ACPDecisionMapping.permissionOutcome(for: .cancelRun, options: options)
            == .object(["outcome": .string("cancelled")]))
    }
}
