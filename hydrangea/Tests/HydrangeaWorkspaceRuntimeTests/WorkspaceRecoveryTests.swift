import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

/// Host launches are not under test here.
private struct NoLauncher: WorkspaceProcessLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { FakeProcessHandle() }
}

/// A container provider that probes and recovers its workspaces and records the execs it gets.
private actor RecoveringProvider: WorkspaceRecoveringProvider {
    private(set) var calls: [String] = []
    private(set) var execs: [WorkspaceExec] = []
    var probe: WorkspaceControlPlaneProbe? = .unresponsive

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys", generation: 1, owner: owner, ownerGeneration: ownerGeneration,
            kind: kind, acquiredAt: Date())
    }
    func release(_ lease: WorkspaceLease) async { calls.append("release") }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    { nil }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        execs.append(exec)
        return FakeProcessHandle()
    }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }

    func probeControlPlane(of workspace: WorkspaceID) async -> WorkspaceControlPlaneProbe? {
        calls.append("probe \(workspace.name)")
        return probe
    }
    func requestRecovery(of workspace: WorkspaceID, _ recovery: WorkspaceRecovery) async {
        calls.append("recover \(workspace.name) \(recovery)")
    }
}

/// A provider with no probe or recovery of its own.
private actor PlainProvider: WorkspaceExecProvider {
    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys", generation: 1, owner: owner, ownerGeneration: ownerGeneration,
            kind: kind, acquiredAt: Date())
    }
    func release(_ lease: WorkspaceLease) async {}
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    { nil }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        FakeProcessHandle()
    }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}

/// Phase reports an observer received, in order.
private final class Phases: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [WorkspaceExecPhaseReport] = []
    func append(_ report: WorkspaceExecPhaseReport) { lock.withLock { seen.append(report) } }
    var all: [WorkspaceExecPhaseReport] { lock.withLock { seen } }
}

/// A2 P9 prerequisites on the SDK adapter: the capability query, the observed launch and the
/// probe/recovery forwarding a plugin reaches instead of the host's container service.
@Suite struct WorkspaceRecoveryTests {
    private let session = SessionID(rawValue: "recovery-session")

    private func container(_ name: String = "box") -> ContainerSpec {
        ContainerSpec(
            name: name, image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", role: .sessionContainer)
    }

    @Test func servesContainersFollowsTheContainerProvider() {
        #expect(!WorkspaceExecAdapter(launcher: NoLauncher()).servesContainers)
        let vmOnly = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(vms: PlainProvider()))
        #expect(!vmOnly.servesContainers)
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(containers: PlainProvider()))
        #expect(adapter.servesContainers)
        let port: any HydrangeaWorkspaceExecPort = adapter
        #expect(port.servesContainers)
    }

    /// The observed launch puts the attempt on the lease-owner attribution and the observer on the
    /// exec; a plain launch carries neither, and the attribution is the owner's either way.
    @Test func observedLaunchCarriesAttemptAndObserver() async throws {
        let provider = RecoveringProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(containers: provider))
        let workspace = try await adapter.prepare(
            .container(container()), session: session, endpoint: nil)
        let phases = Phases()
        let port: any HydrangeaWorkspaceExecPort = adapter
        _ = try await port.launch(
            ProcessSpec(executable: "agent", args: ["-x"], cwd: "/ignored", env: ["K": "v"]),
            in: workspace, as: nil,
            observing: WorkspaceSpawnObservation(attemptID: "attempt-9") { phases.append($0) })
        _ = try await adapter.launch(
            ProcessSpec(executable: "agent", args: [], cwd: "/ignored"), in: workspace, as: nil)
        let execs = await provider.execs
        #expect(execs.count == 2)
        guard execs.count == 2 else { return }
        #expect(execs[0].attribution == WorkspaceExecAttribution(sessionID: session, spawnAttemptID: "attempt-9"))
        #expect(execs[0].env == ["K": "v"])
        #expect(execs[0].argv == ["agent", "-x"])
        #expect(execs[0].workdir == "/w")
        execs[0].report(.starting, generation: 4)
        #expect(phases.all == [WorkspaceExecPhaseReport(phase: .starting, generation: 4)])
        #expect(execs[1].attribution == WorkspaceExecAttribution(sessionID: session))
        #expect(execs[1].onPhaseReport == nil)
        // A host launch has no phases and still runs.
        let local = try await adapter.prepare(.host, session: session, endpoint: nil)
        _ = try await adapter.launch(
            ProcessSpec(executable: "true", args: [], cwd: "/"), in: local, as: nil,
            observing: WorkspaceSpawnObservation(attemptID: "a") { phases.append($0) })
        #expect(phases.all.count == 1)
    }

    /// Probe and recovery reach a recovering provider by workspace identity, before and after
    /// release; a host workspace and a provider without recovery answer nothing.
    @Test func probeAndRecoveryForwardByIdentity() async throws {
        let provider = RecoveringProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(containers: provider))
        let workspace = try await adapter.prepare(
            .container(container("probe-box")), session: session, endpoint: nil)
        #expect(await adapter.probeControlPlane(workspace) == .unresponsive)
        await adapter.requestRecovery(workspace, .controlPlane)
        await adapter.release(workspace, attachment: nil)
        #expect(await adapter.probeControlPlane(workspace) == .unresponsive)
        await adapter.requestRecovery(workspace, .network(hostname: "chatgpt.com"))
        #expect(await provider.calls == [
            "probe probe-box", "recover probe-box controlPlane", "release", "probe probe-box",
            "recover probe-box network(hostname: \"chatgpt.com\")",
        ])

        let local = try await adapter.prepare(.host, session: session, endpoint: nil)
        #expect(await adapter.probeControlPlane(local) == nil)
        await adapter.requestRecovery(local, .controlPlane)

        let plain = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(containers: PlainProvider()))
        let plainWorkspace = try await plain.prepare(
            .container(container()), session: session, endpoint: nil)
        #expect(await plain.probeControlPlane(plainWorkspace) == nil)
        await plain.requestRecovery(plainWorkspace, .controlPlane)
        #expect(await provider.calls.count == 5)
    }
}
