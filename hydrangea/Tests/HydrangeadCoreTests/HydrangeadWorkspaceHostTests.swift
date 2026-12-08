import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeadCore

/// An engine that records every lifecycle call the daemon's host makes of it.
private actor LifecycleEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = .linuxHostKernel
    private(set) var calls: [String] = []
    private(set) var running: Set<String>
    private(set) var keep: WorkspaceKeepSet?

    init(running: Set<String>) { self.running = running }

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {
        calls.append("reconcile")
        self.keep = keep
    }
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {
        calls.append("stopAll")
        running = []
    }
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        running.insert(spec.name)
        return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw WorkspaceExecError.unsupportedSpec(.sessionContainer)
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {
        calls.append("stop \(name)")
        running.remove(name)
    }
    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool {
        calls.append("remove \(name)")
        running.remove(name)
        return name != "stuck"
    }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { name == "stuck" || running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .probeFailed("fake") }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async { calls.append("prefetch") }
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

/// `HydrangeadWorkspaceHost`'s lifecycle requirements over the engine the daemon adopts (C1 X1).
@Suite(.serialized) struct HydrangeadWorkspaceHostLifecycleTests {
    let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")
    let b = SessionID(rawValue: "BBBBBBBB-2222-0000-0000-000000000002")

    private func host(_ sessions: HydrangeadSessionTable = HydrangeadSessionTable())
        -> HydrangeadWorkspaceHost
    {
        HydrangeadWorkspaceHost(
            configuration: HydrangeadConfiguration(naming: .init(prefix: "lab")), sessions: sessions,
            teardownDrainTimeout: .milliseconds(300))
    }

    @Test("adopted: teardown removes only the owner's containers and reports what survived")
    func teardownRemovesOwners() async {
        let sessions = HydrangeadSessionTable()
        await sessions.begin(a, backend: .codex)
        await sessions.attach(workspace: "stuck", to: a)
        let host = host(sessions)
        let mine = "lab-\(a.short.lowercased())"
        let scratch = "lab-scr-\(a.short.lowercased())-x"
        let theirs = "lab-\(b.short.lowercased())"
        let engine = LifecycleEngine(running: [mine, scratch, theirs])
        host.adopt(containers: engine, provider: HydrangeadContainerExecProvider(engine: engine))
        #expect(await host.teardown(owner: a, in: .vms, waitForActive: false).isEmpty)
        #expect(await engine.calls.isEmpty)
        let residue = await host.teardown(owner: a, in: .containers, waitForActive: true)
        #expect(residue.container == "stuck")
        #expect(await engine.calls == ["remove \(mine)", "remove \(scratch)", "remove stuck"])
        #expect(await engine.running == [theirs])
    }

}
