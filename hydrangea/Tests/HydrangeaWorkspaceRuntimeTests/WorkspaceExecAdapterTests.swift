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

/// Records binds and host-shell notes; serves every endpoint and always listens.
private actor RecordingBinder: WorkspaceEndpointBinder {
    private(set) var bound: [WorkspaceControlChannel] = []
    private(set) var notes: [String?] = []
    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        bound.append(channel)
        return channel
    }
    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    { true }
    func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {
        notes.append(path)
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

/// An exec-only VM engine with one running guest.
private struct OneGuestEngine: VMWorkspaceEngine {
    let kind: WorkspaceEngineKind = .linuxCloudHypervisor
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
        -> any ProcessHandle
    { FakeProcessHandle() }
    func suspend(name: String) async throws {}
    func resume(name: String) async throws {}
    func stop(name: String) async {}
    func remove(name: String) async -> Bool { true }
    func runningVMs() async -> [VMEntry] { [VMEntry(name: "guest", guestOS: .linux, state: .running)] }
    func changes() async -> AsyncStream<[VMEntry]> { AsyncStream { _ in } }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus { .ready }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func raise() { lock.withLock { count += 1 } }
    var raised: Int { lock.withLock { count } }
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

    @Test("the host placement meets the shared port contract")
    func hostContract() async {
        let failures = await RuntimePortContract.checkWorkspaceExec(
            { WorkspaceExecAdapter(launcher: RecordingLauncher()) }, runsRealProcesses: false)
        #expect(failures == [])
    }

    @Test("a host launch merges the workspace env under the spec's")
    func hostLaunch() async throws {
        let launcher = RecordingLauncher()
        let adapter = WorkspaceExecAdapter(launcher: launcher, hostWorkdir: { "/here" })
        let workspace = try await adapter.prepare(.host, session: session, endpoint: lease)
        #expect(workspace.workdir == "/here")
        #expect(workspace.leaseID == nil)
        _ = try await adapter.launch(
            ProcessSpec(
                executable: "/bin/echo", args: ["x"], cwd: "/c", env: ["SHARED": "spec"],
                stdinMode: .closed, removeFromEnvironment: ["DROP"]),
            in: workspace, as: nil)
        let spec = try #require(await launcher.launched.first)
        #expect(spec.env == ["HOOK": "workspace", "SHARED": "spec"])
        #expect(spec.cwd == "/c")
        #expect(spec.stdinMode == .closed)
        #expect(spec.removeFromEnvironment == ["DROP"])
    }

    @Test("prepare takes a lease, binds the endpoint and notes the host shell socket")
    func containerPrepare() async throws {
        let provider = RecordingProvider()
        let binder = RecordingBinder()
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: provider), binder: binder)
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: lease)
        #expect(workspace.containerName == "box")
        #expect(workspace.workdir == "/wt")
        #expect(workspace.hostShellSocketPath == "/tmp/box.sock")
        #expect(workspace.instrumentationEnv == lease.hookEnv)
        let held = try #require(adapter.lease(for: workspace))
        #expect(workspace.leaseID == held.id)
        #expect(held.owner == session)
        #expect(held.kind == .run)
        #expect(adapter.heldLeaseCount == 1)
        #expect(await binder.bound == [.unixSocket(hostPath: "/tmp/box.sock")])
        #expect(await binder.notes == ["/tmp/box.sock"])
        #expect(lease.workspaceEndpoint == WorkspaceEndpointRef(token: "lease-1"))
    }

    @Test("without an endpoint or a binder, nothing is bound or noted")
    func containerWithoutEndpoint() async throws {
        let binder = RecordingBinder()
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: RecordingProvider()), binder: binder)
        let bare = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        #expect(bare.hostShellSocketPath == nil)
        #expect(bare.instrumentationEnv.isEmpty)
        #expect(await binder.bound.isEmpty)
        #expect(await binder.notes.isEmpty)

        let unbound = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: RecordingProvider()))
        let workspace = try await unbound.prepare(.container(container()), session: session, endpoint: lease)
        #expect(workspace.hostShellSocketPath == nil)
        #expect(workspace.instrumentationEnv == lease.hookEnv)
    }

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

    @Test("attach carries the lease id; release detaches, then releases, once")
    func attachAndRelease() async throws {
        let provider = RecordingProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: provider))
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        let lost = Flag()
        let attachment = try #require(await adapter.attachRun(workspace) { lost.raise() })
        #expect(attachment.id == "run-1")
        #expect(attachment.leaseID == workspace.leaseID)
        await provider.loseWorkspace()
        #expect(lost.raised == 1)

        await adapter.release(workspace, attachment: attachment)
        await adapter.release(workspace, attachment: attachment)
        #expect(adapter.heldLeaseCount == 0)
        #expect(await provider.calls == ["acquire box", "attach box", "detach run-1", "release box"])
        await #expect(throws: WorkspaceExecError.unknownLease) {
            _ = try await adapter.launch(ProcessSpec(executable: "x", args: [], cwd: "/"), in: workspace, as: nil)
        }
        #expect(await adapter.attachRun(workspace, onLost: {}) == nil)
    }

    @Test("the post-mortem answers by identity, after release too")
    func diagnosis() async throws {
        let provider = RecordingProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(),
            providers: WorkspaceExecAdapter.Providers(containers: provider))
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        await adapter.release(workspace, attachment: nil)
        let diagnosis = await adapter.diagnoseAbnormalExit(workspace)
        #expect(diagnosis?.oomKills == 2)
        #expect(await provider.calls.last == "diagnose sessionContainer:box")
    }

    @Test("a placement the host does not serve fails as a missing service")
    func missingProviders() async {
        let adapter = WorkspaceExecAdapter(launcher: RecordingLauncher())
        await #expect(throws: WorkspaceExecError.noProvider(.sessionContainer)) {
            _ = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        }
        await #expect(throws: WorkspaceExecError.noProvider(.linuxVM)) {
            _ = try await adapter.prepare(.vm(vm), session: session, endpoint: nil)
        }
        let orphan = PreparedWorkspace(placement: .vm(vm), workdir: "")
        await #expect(throws: WorkspaceExecError.noProvider(.linuxVM)) {
            _ = try await adapter.launch(ProcessSpec(executable: "x", args: [], cwd: "/"), in: orphan, as: nil)
        }
        #expect(await adapter.attachRun(orphan, onLost: {}) == nil)
        await adapter.release(orphan, attachment: nil)
        #expect(await adapter.diagnoseAbnormalExit(orphan) == nil)
    }

    @Test("the VM placement runs over the VM engine provider")
    func vmPlacement() async throws {
        let provider = VMEngineExecProvider(engine: OneGuestEngine())
        let adapter = WorkspaceExecAdapter(
            launcher: RecordingLauncher(), providers: WorkspaceExecAdapter.Providers(vms: provider),
            binder: RecordingBinder())
        let workspace = try await adapter.prepare(.vm(vm), session: session, endpoint: nil)
        #expect(workspace.placement == .vm(vm))
        #expect(workspace.workdir == "")
        #expect(workspace.containerName == nil)
        #expect(workspace.leaseID != nil)
        #expect(await provider.holdCount("guest") == 1)
        _ = try await adapter.launch(ProcessSpec(executable: "uname", args: [], cwd: "/"), in: workspace, as: nil)
        let attachment = try #require(await adapter.attachRun(workspace, onLost: {}))
        #expect(attachment.leaseID == workspace.leaseID)
        #expect(await adapter.diagnoseAbnormalExit(workspace)?.running == true)
        await adapter.release(workspace, attachment: attachment)
        #expect(await provider.holdCount("guest") == 0)

        // C1's VM placements are exec-only: an endpoint has no channel into the guest, and the
        // failed bind gives the hold back.
        await #expect(throws: WorkspaceExecError.noControlChannel(.linuxVM)) {
            _ = try await adapter.prepare(.vm(vm), session: session, endpoint: lease)
        }
        #expect(await provider.holdCount("guest") == 0)
        #expect(adapter.heldLeaseCount == 0)
        #expect(WorkspacePlacement.vm(vm).workspaceClass == .linuxVM)
    }
}
