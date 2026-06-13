import Foundation
import Testing

@testable import NucleicCore

/// Exercises the in-process MCP server over real HTTP (URLSession ↔ NWListener),
/// the same path the claude CLI uses (ADAPTERS §1.2).
@Suite struct MCPApprovalServerTests {
    func post(_ body: JSONValue, port: UInt16, token: String?) async throws -> (
        status: Int, body: JSONValue?
    ) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (status, try? JSONValue(parsing: data))
    }

    @Test func fullHandshakeAndApprovalCall() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        #expect(port > 0)

        await server.register(token: "tok-1") { call in
            #expect(call.toolName == "Bash")
            #expect(call.input == ["command": "rm -rf build/"])
            #expect(call.toolUseID == "toolu_42")
            return .allow(updatedInput: call.input)
        }

        let initialize = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-06-18"],
            ], port: port, token: "tok-1")
        #expect(initialize.status == 200)
        #expect(initialize.body?["result"]?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(initialize.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval")

        let notification = try await post(
            ["jsonrpc": "2.0", "method": "notifications/initialized"], port: port, token: "tok-1")
        #expect(notification.status == 202)

        let toolsList = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "tok-1")
        #expect(
            toolsList.body?["result"]?["tools"]?[0]?["name"]?.stringValue == "approve")

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "approve",
                    "arguments": [
                        "tool_name": "Bash",
                        "input": ["command": "rm -rf build/"],
                        "tool_use_id": "toolu_42",
                    ],
                ],
            ], port: port, token: "tok-1")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"behavior":"allow","updatedInput":{"command":"rm -rf build/"}}"#)
    }

    @Test func advertisesAndServesCheckConflict() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Both handlers register under the same token (auth keys off the approve handler).
        await server.register(token: "tok-1") { _ in .deny(message: "n/a") }
        await server.registerConflict(token: "tok-1") { call in
            #expect(call.task == "rework auth")
            #expect(call.files == ["src/auth/Login.swift"])
            return MCPApprovalServer.ConflictReply(resolution: .deferred)
        }

        let toolsList = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "tok-1")
        let names = (toolsList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(names.contains("approve"))
        #expect(names.contains("check_conflict"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "check_conflict",
                    "arguments": [
                        "task": "rework auth",
                        "files": ["src/auth/Login.swift"],
                    ],
                ],
            ], port: port, token: "tok-1")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"action":"deferred","conflict":true,"message":"This task was added to the Nucleic to-do list because it conflicts with another active agent. Stop now and do NOT work on it."}"#)
    }

    @Test func advertisesAndServesHostExecOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Token without a host-exec handler: tool is hidden, and a direct call is refused.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("host_exec"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "host_exec", "arguments": ["command": "echo hi"]],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"Host execution is not enabled."}"#)

        // Token with a host-exec handler: tool is advertised and routed to the handler.
        await server.register(token: "host") { _ in .deny(message: "n/a") }
        await server.registerHostExec(token: "host") { call in
            #expect(call.command == "swift build && swift run Tool")
            return .ran(exitCode: 0, stdout: "built\n", stderr: "")
        }
        let hostList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "host")
        let hostNames = (hostList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(hostNames.contains("host_exec"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "host_exec",
                    "arguments": ["command": "swift build && swift run Tool"],
                ],
            ], port: port, token: "host")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"exit_code":0,"stderr":"","stdout":"built\n"}"#)
    }

    @Test func rejectsBadBearerToken() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "real-token") { _ in .deny(message: "n/a") }

        let wrong = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "initialize"], port: port, token: "wrong")
        #expect(wrong.status == 401)
        let missing = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "initialize"], port: port, token: nil)
        #expect(missing.status == 401)
    }

    @Test func unknownMethodIsRPCError() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "t") { _ in .deny(message: "n/a") }

        let response = try await post(
            ["jsonrpc": "2.0", "id": 9, "method": "resources/list"], port: port, token: "t")
        #expect(response.status == 200)
        #expect(response.body?["error"]?["code"]?.intValue == -32601)
    }
}
