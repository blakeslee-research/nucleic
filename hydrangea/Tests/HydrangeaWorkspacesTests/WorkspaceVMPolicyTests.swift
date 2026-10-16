import Foundation
import HydrangeaWorkspaces
import Testing

/// The VM ports the D3 seams added: the per-OS ceiling lookup the engine's admission reads, the
/// guest credentials value, the VM host delegate, and the base-maintenance surface a base pipeline
/// drives (exercised against a fake, since the real engine needs a hypervisor).
@Suite("Workspace VM policy and ports (D3)")
struct WorkspaceVMPolicyTests {
    @Test("limit(for:) is the per-OS cap, else the all-guests ceiling")
    func capacityLimitPerOS() {
        let defaults = WorkspacePolicy.Capacity()
        #expect(defaults.limit(for: .macOS) == 2)
        #expect(defaults.limit(for: .linux) == 4)

        let custom = WorkspacePolicy.Capacity(
            maxConcurrentVMsByOS: [.macOS: 1, .linux: 3], maxConcurrentVMs: 6, queueTimeout: 10)
        #expect(custom.limit(for: .macOS) == 1)
        #expect(custom.limit(for: .linux) == 3)

        let uncapped = WorkspacePolicy.Capacity(maxConcurrentVMsByOS: [:], maxConcurrentVMs: 5)
        for os in WorkspaceGuestOS.allCases { #expect(uncapped.limit(for: os) == 5) }
    }

    @Test("the VM defaults the app's settings builder overrides")
    func vmPolicyDefaults() {
        let policy = WorkspacePolicy()
        #expect(policy.lifecycle.idleTimeout(for: .macOSVM) == 900)
        #expect(policy.lifecycle.idleTimeout(for: .linuxVM) == 900)
        #expect(policy.lifecycle.doneReapGrace == 300)
        #expect(policy.capacity.queueTimeout == 180)
        #expect(policy.resources.size(for: .macOSVM)
            == WorkspacePolicy.Resources.Size(cpus: 4, memoryGiB: 8, diskGiB: 96))
    }

    @Test("guest credentials default to no password")
    func guestCredentials() {
        #expect(VMGuestCredentials(user: "agent").password == nil)
        #expect(VMGuestCredentials(user: "agent", password: "pw") != VMGuestCredentials(user: "agent"))
    }

    private struct RankingDelegate: WorkspaceHostDelegate {
        var ranksEvictableVMs: Bool { true }
        func rankEvictableVMs(_ occupying: [String]) async -> [String] {
            occupying.filter { $0.hasPrefix("done-") }
        }
    }

    @Test("a ranking delegate ranks and inherits the workspace delegate's defaults")
    func vmDelegate() async {
        let delegate: any WorkspaceHostDelegate = RankingDelegate()
        #expect(delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["busy-a", "done-b", "done-c"]) == ["done-b", "done-c"])
        await delegate.sharedWorkspaceRemoved("anything")
    }

    @Test("a maintenance boot request clamps its size")
    func maintenanceBootClamps() {
        let boot = VMMaintenanceBoot(
            bundle: URL(fileURLWithPath: "/base"), guestOS: .linux, cpus: 0, memoryGiB: -2,
            label: "pass")
        #expect(boot.cpus == 1)
        #expect(boot.memoryGiB == 1)
        let a = VMMaintenanceHandle(label: "pass", guestOS: .macOS)
        let b = VMMaintenanceHandle(label: "pass", guestOS: .macOS)
        #expect(a != b)
    }

    /// A pipeline written against the port: boot, wait, run, shut down, with the activity note
    /// published around it. The fake records the calls so the sequence is pinned.
    private actor FakeMaintenance: VMBaseMaintenance {
        var calls: [String] = []
        var live: Set<UUID> = []

        func bootMaintenance(_ request: VMMaintenanceBoot) async throws -> VMMaintenanceHandle {
            calls.append("boot \(request.label) \(request.guestOS.rawValue)")
            let handle = VMMaintenanceHandle(label: request.label, guestOS: request.guestOS)
            live.insert(handle.id)
            return handle
        }
        func awaitMaintenanceReady(_ handle: VMMaintenanceHandle, timeout: TimeInterval) async throws {
            guard live.contains(handle.id) else { throw CancellationError() }
            calls.append("ready \(Int(timeout))")
        }
        func runMaintenance(
            _ handle: VMMaintenanceHandle, command: String, workdir: String?, env: [String: String]
        ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
            guard live.contains(handle.id) else { throw CancellationError() }
            calls.append("run \(command)")
            return (0, "ok", "")
        }
        func shutdownMaintenance(_ handle: VMMaintenanceHandle) async {
            if live.remove(handle.id) != nil { calls.append("shutdown") }
        }
        func stopMaintenance(_ handle: VMMaintenanceHandle) async {
            if live.remove(handle.id) != nil { calls.append("stop") }
        }
    }

    @Test("a pipeline drives the maintenance port end to end")
    func maintenanceSequence() async throws {
        let engine = FakeMaintenance()
        let port: any VMBaseMaintenance = engine
        await port.setMaintenanceActivity(VMMaintenanceActivity(
            name: "base", guestOS: .linux, activity: "Starting", booting: true))
        let handle = try await port.bootMaintenance(VMMaintenanceBoot(
            bundle: URL(fileURLWithPath: "/base"), guestOS: .linux, cpus: 2, memoryGiB: 4,
            label: "pass"))
        try await port.awaitMaintenanceReady(handle, timeout: 30)
        let result = try await port.runMaintenance(handle, command: "true", workdir: nil, env: [:])
        #expect(result.exitCode == 0)
        await port.shutdownMaintenance(handle)
        await port.stopMaintenance(handle)  // already released: no-op
        await port.setMaintenanceActivity(nil)
        #expect(await engine.calls == ["boot pass linux", "ready 30", "run true", "shutdown"])
        await #expect(throws: CancellationError.self) {
            try await port.awaitMaintenanceReady(handle, timeout: 1)
        }
    }
}
