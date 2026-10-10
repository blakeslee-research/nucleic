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

    private static let readToolNames: Set<String> = [
        MCPApprovalServer.obsidianStatusToolName,
        MCPApprovalServer.obsidianListToolName,
        MCPApprovalServer.obsidianReadToolName,
        MCPApprovalServer.obsidianSearchToolName,
        MCPApprovalServer.obsidianGraphToolName,
        MCPApprovalServer.obsidianWatchToolName,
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

    @Test func registeredFamilyIsAdvertisedWithReadOnlyHints() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.registerObsidian(token: "obsidian", handlers: Self.handlers())

        let response = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "obsidian")
        #expect(response.status == 200)
        let tools = response.body?["result"]?["tools"]?.arrayValue ?? []
        #expect(Set(tools.compactMap { $0["name"]?.stringValue }) == Set(Self.toolNames))
        for tool in tools {
            guard let name = tool["name"]?.stringValue else { continue }
            let hinted = tool["annotations"]?["readOnlyHint"]?.boolValue == true
            #expect(hinted == Self.readToolNames.contains(name))
        }
        let listDescription = tools.first {
            $0["name"]?.stringValue == MCPApprovalServer.obsidianListToolName
        }?["description"]?.stringValue ?? ""
        #expect(listDescription.contains("BEFORE guessing"))
        let permanentDeleteDescription = tools.first {
            $0["name"]?.stringValue == MCPApprovalServer.obsidianDeleteToolName
        }?["description"]?.stringValue ?? ""
        #expect(permanentDeleteDescription.contains("always prompts"))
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

    @Test func argumentParsersAreTotalAndUseSafeDefaults() {
        let malformed: JSONValue = [
            "vault_id": 7, "path": false, "kind": "unknown", "recursive": "yes",
            "query": [], "limit": "many", "action": "unknown", "event_types": [1, false],
            "content": 9, "mode": "unknown", "permanent": "yes", "patch": nil,
        ]
        #expect(MCPApprovalServer.parseObsidianStatusRequest(malformed).vaultID == nil)
        let list = MCPApprovalServer.parseObsidianListRequest(malformed)
        #expect(list.kind == .notes)
        #expect(list.path == nil)
        #expect(list.recursive)
        #expect(MCPApprovalServer.parseObsidianReadRequest(malformed).path == "")
        let search = MCPApprovalServer.parseObsidianSearchRequest(malformed)
        #expect(search.query == "")
        #expect(search.limit == 50)
        #expect(MCPApprovalServer.parseObsidianGraphRequest(malformed).kind == .graph)
        let watch = MCPApprovalServer.parseObsidianWatchRequest(malformed)
        #expect(watch.action == .subscribe)
        #expect(watch.eventTypes.isEmpty)
        let write = MCPApprovalServer.parseObsidianWriteRequest(malformed)
        #expect(write.path == "")
        #expect(write.content == "")
        #expect(write.mode == .create)
        #expect(!write.createDirs && !write.daily)
        let patch = MCPApprovalServer.parseObsidianPatchRequest(nil)
        #expect(patch.path == "")
        #expect(patch.patch == .object([:]))
        let move = MCPApprovalServer.parseObsidianMoveRequest(nil)
        #expect(move.from == "" && move.to == "")
        #expect(!MCPApprovalServer.parseObsidianDeleteRequest(malformed).permanent)
        #expect(MCPApprovalServer.parseObsidianOpenRequest(malformed).path == nil)
        #expect(MCPApprovalServer.parseObsidianCommandRequest(malformed).action == .list)
        #expect(MCPApprovalServer.parseObsidianPluginsRequest(malformed).action == .list)
    }

    @Test func allowlistContainsOnlyUnattendedReadsAndSurvivesResumeMapping() {
        let handlers = Self.handlers()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "obsidian-run"), worktree: "/repo",
            prompt: AgentInput(parts: []), obsidian: handlers)
        let expected = [
            MCPApprovalServer.qualifiedObsidianStatusToolName,
            MCPApprovalServer.qualifiedObsidianListToolName,
            MCPApprovalServer.qualifiedObsidianReadToolName,
            MCPApprovalServer.qualifiedObsidianSearchToolName,
            MCPApprovalServer.qualifiedObsidianGraphToolName,
            MCPApprovalServer.qualifiedObsidianWatchToolName,
        ]
        #expect(ClaudeCodeBackend.obsidianAllowedToolNames(for: run) == expected)

        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "obsidian-resume"), backendSessionID: "be-1",
            worktree: "/repo", obsidian: handlers)
        let resumed = ClaudeCodeBackend.runSpec(forResume: resume)
        #expect(resumed.obsidian != nil)
        #expect(ClaudeCodeBackend.obsidianAllowedToolNames(for: resumed) == expected)

        let absent = RunSpec(
            sessionID: SessionID(rawValue: "no-obsidian"), worktree: "/repo",
            prompt: AgentInput(parts: []))
        #expect(ClaudeCodeBackend.obsidianAllowedToolNames(for: absent).isEmpty)
    }

    @Test func irreversibleAndExtensionActionsAlwaysRequireOneOffApproval() {
        func explicit(_ tool: String, _ input: JSONValue) -> Bool {
            NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: tool, input: input)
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
