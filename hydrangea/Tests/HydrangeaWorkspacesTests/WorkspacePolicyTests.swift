import Foundation
import HydrangeaWorkspaces
import Testing

/// The defaults equal the embedding app's shipped defaults, so a host that sets nothing behaves as
/// the app does out of the box. The app pins its settings-to-policy mapping when its managers read
/// a policy (W4, D3).
@Suite("Workspace policy")
struct WorkspacePolicyTests {
    @Test("defaults match the app's shipped defaults")
    func defaults() {
        let policy = WorkspacePolicy()
        #expect(policy.lifecycle.defaultIdleTimeout == 900)
        #expect(policy.lifecycle.doneReapGrace == 300)
        #expect(policy.lifecycle.scratchRetention == 3600)
        #expect(policy.capacity.maxConcurrentVMsByOS == [.macOS: 2])
        #expect(policy.capacity.maxConcurrentVMs == 4)
        #expect(policy.capacity.queueTimeout == 180)
        #expect(policy.memory == .conservative)
        #expect(policy.gate.mode == .observe)
        #expect(policy.gate.observeScratchSharedMounts)
        #expect(policy.gate.execPushBudget == .milliseconds(1500))
        #expect(policy.gate.lockDebounce == .milliseconds(50))
        #expect(policy.privilege.dropAgentCapabilities && policy.privilege.scratchRunsAsRoot)
        #expect(policy.images.autoCheckUpdates && policy.images.prefetchOnLaunch)
        #expect(policy.resources.size(for: .sessionContainer)?.cpus == ContainerSpec.defaultCPUs)
        #expect(policy.resources.size(for: .controlContainer)?.memoryGiB == 8)
        #expect(policy.resources.size(for: .macOSVM)?.diskGiB == 96)
        #expect(policy.resources.size(for: .host) == nil)
    }

    @Test("per-class idle timeouts fall back to the default")
    func idleTimeouts() {
        let lifecycle = WorkspacePolicy.Lifecycle(idleTimeouts: [.macOSVM: 120], defaultIdleTimeout: 600)
        #expect(lifecycle.idleTimeout(for: .macOSVM) == 120)
        #expect(lifecycle.idleTimeout(for: .sessionContainer) == 600)
    }

    @Test("admission honours the total ceiling and the per-OS one")
    func admission() {
        let capacity = WorkspacePolicy.Capacity()
        #expect(capacity.admits(.macOS, occupied: [:]))
        #expect(capacity.admits(.macOS, occupied: [.macOS: 1, .linux: 2]))
        #expect(!capacity.admits(.macOS, occupied: [.macOS: 2]))
        // Linux guests are bounded only by the total.
        #expect(capacity.admits(.linux, occupied: [.macOS: 2, .linux: 1]))
        #expect(!capacity.admits(.linux, occupied: [.macOS: 2, .linux: 2]))
    }

    @Test("memory levels keep the app's balloon parameters and clamp headroom")
    func memoryLevels() {
        #expect(WorkspacePolicy.MemoryReclaim.balanced.headroom == 1.5)
        #expect(WorkspacePolicy.MemoryReclaim.aggressive.floorBytes == 512 * 1_048_576)
        #expect(WorkspacePolicy.MemoryReclaim.conservative.reserveBytes == 3 * 1_073_741_824 / 2)
        let clamped = WorkspacePolicy.MemoryReclaim(
            enabled: true, headroom: 0.5, reserveBytes: 0, floorBytes: 0, cadenceSeconds: 0,
            hysteresisBytes: 0)
        #expect(clamped.headroom == 1)
        #expect(clamped.cadenceSeconds == 1)
    }
}
