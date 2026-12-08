import Foundation
import HydrangeaWorkspaces
import Testing

/// The VM ports the D3 seams added: the per-OS ceiling lookup the engine's admission reads, the
/// guest credentials value, the VM host delegate, and the base-maintenance surface a base pipeline
/// drives (exercised against a fake, since the real engine needs a hypervisor).
@Suite("Workspace VM policy and ports (D3)")
struct WorkspaceVMPolicyTests {
    private struct RankingDelegate: WorkspaceHostDelegate {
        var ranksEvictableVMs: Bool { true }
        func rankEvictableVMs(_ occupying: [String]) async -> [String] {
            occupying.filter { $0.hasPrefix("done-") }
        }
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
