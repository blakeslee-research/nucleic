import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

/// Records host launches.
private actor RecordingLauncher: WorkspaceProcessLauncher {
    private(set) var launched: [ProcessSpec] = []
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle {
        launched.append(spec)
        return FakeProcessHandle()
    }
}

/// A container provider over the protocol's default acquire: records the call order.
private actor RecordingProvider: WorkspaceExecProvider {
    private(set) var calls: [String] = []
    private(set) var execs: [WorkspaceExec] = []
    private var lostHandlers: [String: @Sendable () async -> Void] = [:]

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        calls.append("acquire \(spec.logicalName ?? "host")")
        return WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys-\(spec.logicalName ?? "host")", generation: 3, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: Date())
    }

    func release(_ lease: WorkspaceLease) async { calls.append("release \(lease.workspace.name)") }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        calls.append("attach \(lease.workspace.name)")
        lostHandlers["run-1"] = onLost
        return WorkspaceRunAttachment(id: "run-1")
    }

    func detach(_ attachment: WorkspaceRunAttachment) async {
        calls.append("detach \(attachment.id)")
        lostHandlers[attachment.id] = nil
    }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        calls.append("exec \(lease.physicalName)")
        execs.append(exec)
        return FakeProcessHandle()
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        calls.append("diagnose \(workspace)")
        return WorkspaceExitDiagnosis(running: true, oomKills: 2, sample: nil)
    }

    func loseWorkspace() async {
        for handler in lostHandlers.values { await handler() }
    }
}

@Suite("Workspace exec adapter (C1 D5)")
struct WorkspaceExecAdapterTests {
    private let session = SessionID(rawValue: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    private let lease = ToolEndpointLease(
        token: "lease-1", url: "http://127.0.0.1:1/mcp", mcpConfigJSON: "{}", tools: [],
        hookEnv: ["HOOK": "workspace", "SHARED": "workspace"])

    private func container(uid: Int? = 1000, gid: Int? = 1000) -> ContainerSpec {
        ContainerSpec(
            name: "box", image: "img", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", runAsUID: uid, runAsGID: gid,
            relayedSockets: [
                ContainerSpec.RelayedSocket(
                    name: WorkspaceGuestContract.controlSocketName, hostPath: "/tmp/box.sock")
            ])
    }

    private let vm = VMSpec(
        name: "guest", guestOS: .linux, cpus: 2, memoryGiB: 4, idleTimeout: 60, guestUser: "agent")

    @Test("launch execs with the lease owner's attribution and the spec's user")
    func containerLaunch() async throws {
        let provider = RecordingProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: provider))
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: lease)
        _ = try await adapter.launch(
            ProcessSpec(executable: "claude", args: ["-p"], cwd: "/ignored", env: ["SHARED": "spec"]),
            in: workspace, as: nil)
        _ = try await adapter.launch(
            ProcessSpec(executable: "id", args: [], cwd: "/"), in: workspace,
            as: WorkspaceUser(uid: 0, gid: 0))
        let execs = await provider.execs
        #expect(execs.count == 2)
        #expect(execs[0].argv == ["claude", "-p"])
        #expect(execs[0].env == ["HOOK": "workspace", "SHARED": "spec"])
        #expect(execs[0].workdir == "/wt")
        #expect(execs[0].user == WorkspaceUser(uid: 1000, gid: 1000))
        #expect(execs[0].attribution == WorkspaceExecAttribution(sessionID: session))
        #expect(execs[1].user == WorkspaceUser(uid: 0, gid: 0))
        #expect(await provider.calls.contains("exec phys-box"))

        let rootless = try await adapter.prepare(
            .container(container(uid: nil, gid: nil)), session: session, endpoint: nil)
        _ = try await adapter.launch(ProcessSpec(executable: "x", args: [], cwd: "/"), in: rootless, as: nil)
        #expect(await provider.execs.last?.user == nil)
        let uidOnly = try await adapter.prepare(
            .container(container(uid: 7, gid: nil)), session: session, endpoint: nil)
        _ = try await adapter.launch(ProcessSpec(executable: "x", args: [], cwd: "/"), in: uidOnly, as: nil)
        #expect(await provider.execs.last?.user == WorkspaceUser(uid: 7, gid: 0))
    }

}
