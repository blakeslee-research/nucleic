import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The ports the W4 and D1 seams added: phase reports with a generation, the provisioner's
/// defaults, per-socket bridge env, and the balloon target math the engine now reads from policy.
@Suite("Workspace seams (W4, D1)")
struct WorkspaceSeamTests {
    private final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [T] = []
        func append(_ value: T) { lock.withLock { storage.append(value) } }
        var values: [T] { lock.withLock { storage } }
    }

    @Test("report(_:generation:) reaches both phase observers")
    func phaseReports() {
        let phases = Box<WorkspaceExecPhase>()
        let reports = Box<WorkspaceExecPhaseReport>()
        let exec = WorkspaceExec(
            argv: ["true"], workdir: "/", onPhase: { phases.append($0) },
            onPhaseReport: { reports.append($0) })
        exec.report(.reserving, generation: 3)
        exec.report(.starting)
        #expect(phases.values == [.reserving, .starting])
        #expect(reports.values == [
            WorkspaceExecPhaseReport(phase: .reserving, generation: 3),
            WorkspaceExecPhaseReport(phase: .starting, generation: nil),
        ])
        // A maintenance exec has neither observer; reporting is a no-op.
        WorkspaceExec.maintenance(argv: ["true"]).report(.started)
    }

    private struct SeedOnly: WorkspaceProvisioner {
        func seed(for spec: ContainerSpec) -> WorkspaceSeed {
            WorkspaceSeed(recipe: "1", script: "true")
        }
    }

    @Test("a provisioner with no ready steps settles nothing and runs nothing")
    func provisionerDefault() async {
        let ran = Box<[String]>()
        let settled = await SeedOnly().onReady(
            ContainerSpec(
                name: "box", image: "img", mounts: [], workdir: "/", env: [:], idleTimeout: 60,
                agentHomeStaging: "/tmp/s", agentHomeWritable: "/tmp/w"),
            done: [],
            run: { argv, _, _ in
                ran.append(argv)
                return (0, "")
            })
        #expect(settled.isEmpty)
        #expect(ran.values.isEmpty)
    }

    @Test("bridge env renders sorted, each assignment followed by a space")
    func bridgeEnvPrefix() {
        let socket = WorkspaceGuestContract.RelayedSocket(
            name: WorkspaceGuestContract.proxySocketName, guestPath: "/run/x/proxy.sock",
            bridgePort: 9098, bridgeEnv: ["B_SOCKET": "/run/x/proxy.sock", "A_PORT": "9098"])
        #expect(socket.bridgeEnvPrefix == "A_PORT=9098 B_SOCKET=/run/x/proxy.sock ")
        let control = WorkspaceGuestContract.RelayedSocket(
            name: WorkspaceGuestContract.controlSocketName, guestPath: "/run/x/control.sock",
            bridgePort: 9099)
        #expect(control.bridgeEnvPrefix.isEmpty)
        let contract = WorkspaceGuestContract(
            relayedSockets: [control, socket], controlBridgeGuestPath: "/opt/x/bridge.js",
            vmAgentPort: 2035)
        #expect(contract.proxy == socket)
        #expect(contract.control == control)
    }

    @Test("balloon target: headroom, reserve, floor and ceiling")
    func balloonTarget() {
        let gib: UInt64 = 1_073_741_824
        let policy = WorkspacePolicy.MemoryReclaim.conservative
        // Small working set: the additive reserve wins over the multiplier, and the floor over both.
        #expect(policy.target(workingSetBytes: 0, ceilingBytes: 8 * gib) == 2 * gib)
        #expect(policy.target(workingSetBytes: gib, ceilingBytes: 8 * gib) == 5 * gib / 2)
        // Large working set: the multiplier wins, clamped to the ceiling.
        #expect(policy.target(workingSetBytes: 3 * gib, ceilingBytes: 8 * gib) == 6 * gib)
        #expect(policy.target(workingSetBytes: 6 * gib, ceilingBytes: 8 * gib) == 8 * gib)
        #expect(policy.target(workingSetBytes: .max, ceilingBytes: 8 * gib) == 8 * gib)
        // Reclaimable cache is discounted, saturating at zero.
        #expect(policy.workingSet(usageBytes: 5 * gib, reclaimableBytes: 2 * gib) == 3 * gib)
        #expect(policy.workingSet(usageBytes: gib, reclaimableBytes: 2 * gib) == 0)
        #expect(
            policy.target(usageBytes: 5 * gib, reclaimableBytes: 2 * gib, ceilingBytes: 8 * gib)
                == 6 * gib)
    }
}
