import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import Testing

@Suite("P11 owner endpoint tunnel", .serialized, .timeLimit(.minutes(1)))
struct RunLeaseToolTunnelTests {
    @Test func unixListenerProbesOwnerAndProxiesPermissionCard() async throws {
        let broker = InMemoryApprovalBroker()
        let server = try ToolServerFixtures.server(tools: [
            HostTool(name: "owner_tool", description: "registered on owner") { _ in .text("owner result") }
        ])
        let (toOwner, sendOwner) = AsyncStream<Data>.makeStream()
        let (toGuest, sendGuest) = AsyncStream<Data>.makeStream()
        let ownerPeer = RunLeasePeer(send: { sendGuest.yield($0) })
        let guestPeer = RunLeasePeer(send: { sendOwner.yield($0) })
        let owner = RunLeaseToolOwner(endpoint: server, request: ToolServerFixtures.request(), broker: broker,
            accept: { lease, path, body in await server.acceptRunLease(lease, path: path, body: body) })
        await ownerPeer.install { method, value in try await owner.handle(peer: ownerPeer, method: method, value: value) }
        let ownerTask = Task { for await bytes in toOwner { try await ownerPeer.receive(bytes) } }
        let guestTask = Task { for await bytes in toGuest { try await guestPeer.receive(bytes) } }
        defer { sendOwner.finish(); sendGuest.finish(); ownerTask.cancel(); guestTask.cancel() }
        let path = ToolServerFixtures.socketPath()
        let endpoint = RunLeaseToolEndpoint(peer: guestPeer, unixSocket: path, guestPort: 19999)
        let lease = try await endpoint.lease(ToolServerFixtures.request(), callbacks: .init(
            permissionPrompt: ToolServerApprovals.permissionPrompt(session: ToolServerFixtures.session,
                broker: RunLeaseApprovalProxy(peer: guestPeer), policy: TestPolicy())))
        #expect(await endpoint.isListening())
        let client = TestHTTPClient(target: .unix(path))
        let ping = try await client.post("/mcp", json: ToolServerFixtures.rpc("ping"), bearer: lease.token)
        #expect(ping.status == 200, "end-to-end: guest socket → lease peer → owner endpoint")
        #expect(try await client.post("/mcp", json: ToolServerFixtures.rpc("ping"), bearer: "wrong").status == 401)
        let tool = try await client.post("/mcp", json: ToolServerFixtures.rpc("tools/call",
            params: #"{"name":"owner_tool","arguments":{}}"#), bearer: lease.token)
        #expect(String(decoding: tool.body, as: UTF8.self).contains("owner result"))
        let approval = Task { try await client.post("/mcp", json: ToolServerFixtures.rpc("tools/call",
            params: #"{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"make"}}}"#), bearer: lease.token) }
        #expect(await ToolServerFixtures.eventually { await broker.outstandingRequests().count == 1 })
        let card = try #require(await broker.outstandingRequests().first)
        #expect(await broker.resolve(card.id, .allow(), by: "owner") == .resolved)
        #expect(try await approval.value.status == 200)
        await endpoint.release(lease)
        #expect(await server.activeLeaseCount == 0)
        #expect(!(await endpoint.isListening()))
        await server.stop(); await ownerPeer.close(); await guestPeer.close()
    }
}
