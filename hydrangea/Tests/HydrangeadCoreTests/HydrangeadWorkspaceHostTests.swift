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

    @Test("without adopt (shell-only), every lifecycle call keeps the do-nothing default")
    func shellOnlyKeepsDefaults() async {
        let host = host()
        let engine = LifecycleEngine(running: ["lab-aaaaaaaa"])
        await host.reconcile(keep: WorkspaceOwnerKeep(containers: [a]))
        #expect(await host.teardown(owner: a, in: .all, waitForActive: true).isEmpty)
        await host.stopAllForRelocation(.all)
        await host.reclaim(.all, keep: [], scratchRetention: nil)
        await host.prefetch()
        #expect(await host.inventory(.all) == WorkspaceInventory())
        #expect(await host.pin(a).kind == .pin)
        await host.releasePins(of: a)
        #expect(await engine.calls.isEmpty)
    }

    @Test("adopted: reconcile keeps the listed owners' containers; a nil family is skipped")
    func reconcileKeepsOwners() async {
        let sessions = HydrangeadSessionTable()
        await sessions.begin(a, backend: .codex)
        await sessions.attach(workspace: "extra-a", to: a)
        let host = host(sessions)
        let engine = LifecycleEngine(running: [])
        host.adopt(containers: engine, provider: HydrangeadContainerExecProvider(engine: engine))
        await host.reconcile(keep: WorkspaceOwnerKeep(containers: nil))
        #expect(await engine.calls.isEmpty)
        await host.reconcile(keep: WorkspaceOwnerKeep(containers: [a]))
        let keep = await engine.keep
        #expect(keep?.names == ["lab-\(a.short.lowercased())", "extra-a"])
        #expect(keep?.prefixes == ["lab-scr-\(a.short.lowercased())-"])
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

    @Test("adopted: reclaim stops unheld containers of unkept, unpinned owners only")
    func reclaimHonoursKeepAndPins() async {
        let host = host()
        let mine = "lab-\(a.short.lowercased())"
        let theirs = "lab-\(b.short.lowercased())"
        let scratch = "lab-scr-\(b.short.lowercased())-x"
        let engine = LifecycleEngine(running: [mine, theirs, scratch])
        host.adopt(containers: engine, provider: HydrangeadContainerExecProvider(engine: engine))
        _ = await host.pin(b, ownerGeneration: 3)
        await host.reclaim(.containers, keep: [a], scratchRetention: 60)
        #expect(await engine.calls.isEmpty)
        await host.releasePins(of: b)
        await host.reclaim(.vms, keep: [a], scratchRetention: 60)
        #expect(await engine.calls.isEmpty)
        await host.reclaim(.containers, keep: [a], scratchRetention: 60)
        #expect(await engine.calls == ["stop \(theirs)"])
    }

    @Test("adopted: relocation, prefetch and inventory reach the engine")
    func relocationPrefetchInventory() async {
        let host = host()
        let engine = LifecycleEngine(running: ["lab-b", "lab-a"])
        host.adopt(containers: engine, provider: HydrangeadContainerExecProvider(engine: engine))
        #expect(await host.inventory(.vms) == WorkspaceInventory())
        #expect(await host.inventory(.all).containers.map(\.logicalName) == ["lab-a", "lab-b"])
        #expect(await host.inventory(.all).containers.allSatisfy { $0.running && $0.physicalName == $0.logicalName })
        await host.prefetch()
        await host.stopAllForRelocation(.vms)
        await host.stopAllForRelocation(.containers)
        #expect(await engine.calls == ["prefetch", "stopAll"])
        #expect(await host.inventory(.containers).containers.isEmpty)
    }
}
