import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing
@testable import HydrangeaToolServer

@Suite struct MCPServerCoreTests {
    private func core() -> MCPServerCore {
        MCPServerCore(identity: .init(serverName: "test", tokenEnvVar: "TEST_TOKEN"))
    }

    @Test func tokenBindingAndRevocationFailClosed() async throws {
        var server = core()
        let session = SessionID.generate()
        server.bindSession(session, token: "first")
        server.registerApproval(token: "first") { .allow(updatedInput: $0.input) }
        server.registerApproval(token: "second") { _ in .deny(message: "second session") }
        #expect(server.session(for: "first") == session)
        let body = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Write","input":{"path":"a"},"tool_use_id":"u"}}}"#.utf8)
        let allowed = try JSONValue(parsing: await server.respond(body: body, token: "first").body)
        #expect(allowed["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
            == #"{"behavior":"allow","updatedInput":{"path":"a"}}"#)
        let denied = try JSONValue(parsing: await server.respond(body: body, token: "second").body)
        #expect(denied["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
            == #"{"behavior":"deny","message":"second session"}"#)
        #expect(await server.respond(body: body, token: "missing").status == 401)
        server.unregister(token: "first")
        #expect(await server.respond(body: body, token: "first").status == 401)
        #expect(server.hasApproval(token: "second"))
    }

    @Test func hostToolsAreRegisteredAndApprovalIsTheOnlyBuiltin() async throws {
        var server = core()
        server.registerHost(token: "host", surface: .init(
            tools: { [.object(["name": .string("custom"), "inputSchema": .object([:])])] },
            call: { id, name, args in
                .json(ToolServerWire.rpcResult(id: id, result: .object([
                    "name": .string(name ?? ""), "arguments": args ?? .null,
                ])))
            }))
        let list = Data(#"{"id":1,"method":"tools/list"}"#.utf8)
        var reply = try JSONValue(parsing: await server.respond(body: list, token: "host").body)
        #expect(reply["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["custom"])
        server.registerApproval(token: "host") { _ in .deny(message: "no") }
        reply = try JSONValue(parsing: await server.respond(body: list, token: "host").body)
        #expect(reply["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["approve", "custom"])
        let call = Data(#"{"id":2,"method":"tools/call","params":{"name":"custom","arguments":{"x":1}}}"#.utf8)
        reply = try JSONValue(parsing: await server.respond(body: call, token: "host").body)
        #expect(reply["result"]?["arguments"]?["x"]?.intValue == 1)
    }

    @Test func framingAndBearerParsing() async throws {
        var server = core()
        server.registerApproval(token: "token") { _ in .deny(message: "no") }
        #expect(MCPServerCore.bearerToken(headers: ["authorization": "Bearer token"]) == "token")
        #expect(MCPServerCore.bearerToken(headers: ["authorization": "Basic token"]).isEmpty)
        let malformed = try JSONValue(parsing: await server.respond(body: Data("{".utf8), token: "token").body)
        #expect(malformed["error"]?["code"]?.intValue == -32700)
        let notification = await server.respond(body: Data(#"{"method":"notifications/initialized"}"#.utf8), token: "token")
        #expect(notification.status == 202)
        #expect(notification.body.isEmpty)
        let initialize = try JSONValue(parsing: await server.respond(
            body: Data(#"{"id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8),
            token: "token").body)
        #expect(initialize["result"]?["protocolVersion"]?.stringValue == "2025-03-26")
        #expect(initialize["result"]?["serverInfo"]?["name"]?.stringValue == "test-approval")
    }
}
