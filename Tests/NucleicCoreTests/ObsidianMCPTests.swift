import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("Obsidian MCP exposure and policy", .serialized)
struct ObsidianMCPTests {
    private static let toolNames = [
        MCPApprovalServer.obsidianStatusToolName,
        MCPApprovalServer.obsidianListToolName,
        MCPApprovalServer.obsidianReadToolName,
        MCPApprovalServer.obsidianSearchToolName,
        MCPApprovalServer.obsidianGraphToolName,
        MCPApprovalServer.obsidianWatchToolName,
        MCPApprovalServer.obsidianWriteToolName,
        MCPApprovalServer.obsidianPatchToolName,
        MCPApprovalServer.obsidianMoveToolName,
        MCPApprovalServer.obsidianDeleteToolName,
        MCPApprovalServer.obsidianOpenToolName,
        MCPApprovalServer.obsidianCommandToolName,
        MCPApprovalServer.obsidianPluginsToolName,
    ]

    private func post(_ body: JSONValue, port: UInt16, token: String) async throws -> (
        status: Int, body: JSONValue?
    ) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        return (
            (response as? HTTPURLResponse)?.statusCode ?? -1,
            try? JSONValue(parsing: data))
    }

    private static func handlers() -> ObsidianToolHandlers {
        ObsidianToolHandlers(
            status: { _ in .denied(message: "stub") },
            list: { _ in .result(.array([])) },
            read: { _ in .result(.object([:])) },
            search: { _ in .result(.array([])) },
            graph: { _ in .result(.object([:])) },
            watch: { _ in .result(.object([:])) },
            write: { _ in .ran(.object([:])) },
            patch: { _ in .ran(.object([:])) },
            move: { _ in .ran(.object([:])) },
            delete: { _ in .ran(.object([:])) },
            open: { _ in .ran(.object([:])) },
            command: { _ in .ran(.object([:])) },
            plugins: { _ in .ran(.object([:])) })
    }

    @Test func unregisteredFamilyIsHiddenAndDirectCallsReturnDenialPayload() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "plain") { _ in .deny(message: "unused") }

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "plain")
        let names = Set((listed.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue })
        #expect(names.isDisjoint(with: Self.toolNames))

        let called = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "obsidian_read", "arguments": ["path": "Notes/A.md"]],
            ], port: port, token: "plain")
        #expect(called.status == 200)
        #expect(
            called.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == ObsidianWire.denied("Obsidian tools are not enabled in this session."))
    }

    @Test func irreversibleAndExtensionActionsAlwaysRequireOneOffApproval() {
        func explicit(_ tool: String, _ input: JSONValue) -> Bool {
            NucleicApprovalPolicy.mustBeSeenIndividually(toolName: tool, input: input)
        }
        func noRemember(_ tool: String, _ input: JSONValue) -> Bool {
            ApprovalCoordinator.forbidsRememberedAllow(toolName: tool, input: input)
        }

        let permanent: JSONValue = ["path": "Old.md", "permanent": true]
        let trash: JSONValue = ["path": "Old.md", "permanent": false]
        #expect(explicit(MCPApprovalServer.qualifiedObsidianDeleteToolName, permanent))
        #expect(noRemember(MCPApprovalServer.qualifiedObsidianDeleteToolName, permanent))
        #expect(!explicit(MCPApprovalServer.qualifiedObsidianDeleteToolName, trash))
        #expect(!noRemember(MCPApprovalServer.qualifiedObsidianDeleteToolName, trash))

        let execute: JSONValue = ["action": "execute", "id": "workspace:close"]
        let list: JSONValue = ["action": "list"]
        #expect(explicit(MCPApprovalServer.qualifiedObsidianCommandToolName, execute))
        #expect(noRemember(MCPApprovalServer.qualifiedObsidianCommandToolName, execute))
        #expect(!explicit(MCPApprovalServer.qualifiedObsidianCommandToolName, list))

        for action in ["enable", "disable", "install", "uninstall", "reload", "restrict"] {
            let input: JSONValue = ["action": .string(action), "id": "example"]
            #expect(explicit(MCPApprovalServer.qualifiedObsidianPluginsToolName, input))
            #expect(noRemember(MCPApprovalServer.qualifiedObsidianPluginsToolName, input))
        }
        // The whole plugins tool is intentionally one-off, including settings reads/list.
        #expect(explicit(MCPApprovalServer.qualifiedObsidianPluginsToolName, ["action": "list"]))
    }
}
