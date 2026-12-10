import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspaceRuntime

// OPT-0.7.4: a workspace the adapter leased from the remote provider (the local one was full or
// absent) is probed, recovered and diagnosed by the remote provider, and still so after its
// release: the adapter remembers released remote lease ids (256 at most, for 10 minutes).

/// A provider that records every lifecycle call it gets; `refuse` makes it a full local host.
private actor LifecycleProvider: WorkspaceRecoveringProvider {
    let name: String
    let refuse: Bool
    private(set) var calls: [String] = []

    init(_ name: String, refuse: Bool = false) {
        self.name = name
        self.refuse = refuse
    }

    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
                 kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
        if refuse { throw WorkspaceLeaseRefusalError(.capacity) }
        calls.append("acquire")
        return WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "box", workspaceClass: spec.workspaceClass),
            physicalName: "\(name)-box", generation: 1, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: Date())
    }
    func release(_ lease: WorkspaceLease) async { calls.append("release") }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment? { nil }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        calls.append("exec")
        return FakeProcessHandle()
    }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        calls.append("diagnose")
        return WorkspaceExitDiagnosis(running: false, oomKills: name == "remote" ? 7 : 0, sample: nil)
    }
    func probeControlPlane(of workspace: WorkspaceID) async -> WorkspaceControlPlaneProbe? {
        calls.append("probe")
        return .responsive
    }
    func requestRecovery(of workspace: WorkspaceID, _ recovery: WorkspaceRecovery) async {
        calls.append("recover")
    }

    func lifecycle() -> [String] { calls.filter { ["diagnose", "probe", "recover"].contains($0) } }
}

/// A clock the test moves.
private final class TombstoneClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

private struct NoLauncher: WorkspaceProcessLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { FakeProcessHandle() }
}

@Suite("Workspace exec adapter: lifecycle calls for a remote lease go to the remote provider (OPT-0.7.4)")
struct WorkspaceExecAdapterRemoteRoutingTests {
    private let session = SessionID(rawValue: "aaaaaaaa-0000-0000-0000-000000000074")

    private func container(_ name: String = "box") -> ContainerSpec {
        ContainerSpec(
            name: name, image: "img", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
    }

    private func setup() -> (WorkspaceExecAdapter, local: LifecycleProvider, remote: LifecycleProvider, TombstoneClock) {
        let local = LifecycleProvider("local", refuse: true)
        let remote = LifecycleProvider("remote")
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(),
            providers: .init(containers: local, remote: remote))
        let clock = TombstoneClock()
        adapter.tombstoneClock = { clock.now() }
        return (adapter, local, remote, clock)
    }

    @Test("Probe, recovery and diagnosis of a held remote lease reach the remote provider")
    func heldRemoteLease() async throws {
        let (adapter, local, remote, _) = setup()
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        #expect(await remote.calls.first == "acquire", "the full local host fell back to the remote one")
        #expect(await adapter.probeControlPlane(workspace) == .responsive)
        await adapter.requestRecovery(workspace, .controlPlane)
        #expect(await adapter.diagnoseAbnormalExit(workspace)?.oomKills == 7)
        #expect(await remote.lifecycle() == ["probe", "recover", "diagnose"])
        #expect(await local.lifecycle().isEmpty)
    }

    @Test("Diagnosis after the release of a remote lease still goes to the remote provider")
    func remoteDiagnosisAfterReleaseGoesToTheRemoteProvider() async throws {
        let (adapter, local, remote, _) = setup()
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        await adapter.release(workspace, attachment: nil)
        #expect(await remote.calls.contains("release"))
        #expect(await adapter.diagnoseAbnormalExit(workspace)?.oomKills == 7)
        #expect(await adapter.probeControlPlane(workspace) == .responsive)
        #expect(await remote.lifecycle() == ["diagnose", "probe"])
        #expect(await local.lifecycle().isEmpty)
    }

    @Test("The released-remote memory is bounded: 256 ids, 10 minutes")
    func theTombstonesAreBounded() async throws {
        let (adapter, local, remote, clock) = setup()
        let first = try await adapter.prepare(.container(container("first")), session: session, endpoint: nil)
        await adapter.release(first, attachment: nil)
        for index in 0..<WorkspaceExecAdapter.releasedRemoteLimit {
            let next = try await adapter.prepare(
                .container(container("box-\(index)")), session: session, endpoint: nil)
            await adapter.release(next, attachment: nil)
        }
        #expect(adapter.releasedRemoteCount == WorkspaceExecAdapter.releasedRemoteLimit)
        // The oldest was forgotten: its diagnosis goes back to the placement's provider.
        _ = await adapter.diagnoseAbnormalExit(first)
        #expect(await local.lifecycle() == ["diagnose"])

        let late = try await adapter.prepare(.container(container("late")), session: session, endpoint: nil)
        await adapter.release(late, attachment: nil)
        clock.advance(WorkspaceExecAdapter.releasedRemoteLifetime - 1)
        _ = await adapter.diagnoseAbnormalExit(late)
        #expect(await remote.lifecycle() == ["diagnose"])
        clock.advance(1)
        _ = await adapter.diagnoseAbnormalExit(late)
        #expect(await local.lifecycle() == ["diagnose", "diagnose"])
        #expect(adapter.releasedRemoteCount == 0)
    }

    @Test("A local lease is diagnosed by the local provider (unchanged)")
    func localLeaseStaysLocal() async throws {
        let local = LifecycleProvider("local")
        let remote = LifecycleProvider("remote")
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: .init(containers: local, remote: remote))
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        await adapter.release(workspace, attachment: nil)
        #expect(await adapter.diagnoseAbnormalExit(workspace)?.oomKills == 0)
        #expect(await local.lifecycle() == ["diagnose"])
        #expect(await remote.lifecycle().isEmpty)
        #expect(adapter.releasedRemoteCount == 0)
    }
}
