import Foundation
import HydrangeaProtocol
import Testing

import HydrangeaRuntime

/// The lease's additive fields (platform plan A2, P5): every one defaults, so a host that fills none
/// of them (the fake host) is unchanged, and the new value types are plain data.
@Suite struct ToolEndpointLeaseTests {
    @Test func newLeaseFieldsDefaultToEmpty() {
        let lease = ToolEndpointLease(token: "t", url: "http://127.0.0.1:1/mcp", mcpConfigJSON: "{}", tools: [])
        #expect(lease.servers.isEmpty)
        #expect(lease.skipped.isEmpty)
        #expect(!lease.unattended)
        #expect(lease.blockedNatives.isEmpty)
        #expect(lease.nativeRolesToBlock.isEmpty)
        #expect(AdvertisedTool(name: "a", qualifiedName: "b", approvalGated: false).risk == nil)
    }

    @Test func rolesToBlockUnionTheExplicitListWithWhatToolsReplace() {
        let tool = AdvertisedTool(
            name: "nucleic_monitor", qualifiedName: "mcp__nucleic__nucleic_monitor",
            approvalGated: false, replacesNative: [.monitor])
        let lease = ToolEndpointLease(
            token: "t", url: "u", mcpConfigJSON: "{}", tools: [tool], blockedNatives: [.subagentSpawn])
        #expect(lease.nativeRolesToBlock == [.monitor, .subagentSpawn])
    }

    @Test func advertisedServersCompareByTransport() {
        let http = AdvertisedServer(
            name: "linear", transport: .http(url: "http://127.0.0.1:9/mcp/servers/linear", bearerEnv: nil),
            autoApprove: true)
        #expect(http == AdvertisedServer(
            name: "linear", transport: .http(url: "http://127.0.0.1:9/mcp/servers/linear", bearerEnv: nil),
            autoApprove: true))
        let stdio = AdvertisedServer(
            name: "fs", transport: .stdio(command: "/bin/fs", args: ["--root", "/w"], env: ["K": "v"]))
        #expect(!stdio.autoApprove)
        #expect(stdio != http)
        #expect(SkippedServer(name: "x").reason == nil)
        let lease = ToolEndpointLease(
            token: "t", url: "u", mcpConfigJSON: "{}", tools: [], servers: [http, stdio],
            skipped: [SkippedServer(name: "gone", reason: "the host bridge is not running")],
            unattended: true)
        #expect(lease.servers.count == 2)
        #expect(lease.skipped.first?.reason == "the host bridge is not running")
        #expect(lease.unattended)
    }

    @Test func toolRiskIsOptionalHostData() {
        let tool = AdvertisedTool(
            name: "host_exec", qualifiedName: "mcp__nucleic__host_exec", approvalGated: true,
            risk: .hostExec)
        #expect(tool.risk == .hostExec)
    }
}
