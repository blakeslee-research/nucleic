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

}
