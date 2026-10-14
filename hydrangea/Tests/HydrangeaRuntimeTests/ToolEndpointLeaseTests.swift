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

    /// A server without a `workspace` description is exactly the server every lease described before the
    /// field existed: it defaults to nil and takes no part in equality when absent on both sides.
    @Test func workspaceDescriptionDefaultsToNilAndLeavesOldServersUnchanged() {
        let stdio = AdvertisedServer(
            name: "fs", transport: .stdio(command: "/bin/fs", args: ["--root", "/w"], env: ["K": "v"]))
        #expect(stdio.workspace == nil)
        #expect(stdio == AdvertisedServer(
            name: "fs", transport: .stdio(command: "/bin/fs", args: ["--root", "/w"], env: ["K": "v"]),
            autoApprove: false, workspace: nil))
        let described = AdvertisedServer(
            name: "fs", transport: .stdio(command: "/bin/fs", args: ["--root", "/w"], env: ["K": "v"]),
            workspace: WorkspaceServerLaunch(command: "/bin/fs", args: ["--root", "/w"], cwd: "/w"))
        #expect(described != stdio)
        #expect(described.workspace?.cwd == "/w")
    }

    @Test func workspaceLaunchCarriesOnlyLiteralEnvAndSaysWhetherSecretsExist() {
        let bare = WorkspaceServerLaunch(command: "server")
        #expect(bare.args.isEmpty && bare.cwd == nil && bare.env.isEmpty && !bare.secretsPresent)
        let secretive = WorkspaceServerLaunch(
            command: "server", args: ["--go"], cwd: "/w", env: ["PLAIN": "visible"], secretsPresent: true)
        #expect(secretive.env == ["PLAIN": "visible"])
        #expect(secretive.secretsPresent)
        #expect(secretive != bare)
    }

    @Test func toolRiskIsOptionalHostData() {
        let tool = AdvertisedTool(
            name: "host_exec", qualifiedName: "mcp__nucleic__host_exec", approvalGated: true,
            risk: .hostExec)
        #expect(tool.risk == .hostExec)
    }

    /// The server handle and the session-keyed controls are protocol requirements, not extension-only
    /// helpers, so a backend holding `any HydrangeaToolEndpointPort` reaches the host's own versions.
    @Test func controlRequirementsDispatchThroughTheExistential() async throws {
        let recording = RecordingEndpoint()
        let port: any HydrangeaToolEndpointPort = recording
        let session = SessionID(rawValue: "s1")
        let lease = try await port.lease(
            ToolEndpointRequest(
                sessionID: session, backend: .grok, placement: .host, grants: PlatformToolGrants(),
                extensions: RunExtensions()),
            callbacks: ToolEndpointCallbacks())

        let handle = try #require(await port.leasedServer(lease))
        #expect(handle === recording.server)
        await port.noteHostShellSocket(lease, path: "/relay/shell.sock")
        await port.noteStopRequested(session: session)
        await port.interruptProcesses(session: session)
        await port.resolveProcessStall(session: session, stallID: "stall-1", kill: true)
        #expect(await port.stopArmedMonitors(session: session) == ["watch"])
        #expect(await port.hasArmedMonitors(session: session))
        #expect(await port.hasMonitorSink(session: session))
        await port.endSession(session)

        #expect(await recording.calls == [
            "socket lease-1 /relay/shell.sock", "stop s1", "interrupt s1", "stall s1 stall-1 kill",
            "monitors s1", "end s1",
        ])
    }
}

private final class RecordedServer: ToolEndpointServerHandle {}

/// An endpoint that implements every A2 control requirement and records what reached it.
private actor RecordingEndpoint: HydrangeaToolEndpointPort {
    nonisolated let server = RecordedServer()
    private(set) var calls: [String] = []

    func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    {
        ToolEndpointLease(token: "lease-1", url: "http://127.0.0.1:1/mcp", mcpConfigJSON: "{}", tools: [])
    }
    func release(_ lease: ToolEndpointLease) async {}
    func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {}

    func leasedServer(_ lease: ToolEndpointLease) async -> (any ToolEndpointServerHandle)? { server }
    func noteHostShellSocket(_ lease: ToolEndpointLease, path: String?) async {
        calls.append("socket \(lease.token) \(path ?? "-")")
    }
    func noteStopRequested(session: SessionID) async { calls.append("stop \(session.rawValue)") }
    func interruptProcesses(session: SessionID) async { calls.append("interrupt \(session.rawValue)") }
    func resolveProcessStall(session: SessionID, stallID: String, kill: Bool) async {
        calls.append("stall \(session.rawValue) \(stallID) \(kill ? "kill" : "dismiss")")
    }
    func stopArmedMonitors(session: SessionID) async -> [String] {
        calls.append("monitors \(session.rawValue)")
        return ["watch"]
    }
    func hasArmedMonitors(session: SessionID) async -> Bool { true }
    func hasMonitorSink(session: SessionID) async -> Bool { true }
    func endSession(_ session: SessionID) async { calls.append("end \(session.rawValue)") }
}
