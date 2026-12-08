import Foundation
import HydrangeaWorkspaces
import Testing

/// The VM engine ports D4 added: the store layout under `vmStorageRoot` (the leaf names are an
/// on-disk contract, so they are pinned as literals), the base provisioner's defaults, and the VM
/// engine protocol's defaults, against fakes since the real engine needs a hypervisor.
@Suite("Workspace VM engine ports (D4)")
struct WorkspaceVMEngineTests {
    private static let root = URL(fileURLWithPath: "/tmp/vm-store", isDirectory: true)

    @Test("the layout's leaves are the names every existing store uses")
    func layoutLeavesArePinned() {
        let layout = VMStorageLayout(root: Self.root)
        #expect(layout.instances.path == "/tmp/vm-store/instances")
        #expect(layout.macOSBase.path == "/tmp/vm-store/base")
        #expect(layout.linuxBase.path == "/tmp/vm-store/linux-base")
        #expect(layout.linuxArtifacts.path == "/tmp/vm-store/linux-artifacts")
        #expect(layout.restoreImages.path == "/tmp/vm-store/restore")
        #expect(layout.credentials.path == "/tmp/vm-store/credentials")
        #expect(layout.instance(named: "probe-mac-abcdef12").path
            == "/tmp/vm-store/instances/probe-mac-abcdef12")
        #expect(layout.builtBase(for: .macOS) == layout.macOSBase)
        #expect(layout.builtBase(for: .linux) == layout.linuxBase)
        for url in [layout.instances, layout.macOSBase, layout.instance(named: "x")] {
            #expect(url.hasDirectoryPath)
        }
    }

    private struct FakeProvisioner: VMBaseImageProvisioner {
        struct Missing: Error, CustomStringConvertible {
            var description: String { "no base built" }
        }

        let ready: Set<WorkspaceGuestOS>

        func readyBase(for base: VMBaseImageRef) async throws -> VMBundleRef {
            guard ready.contains(base.guestOS), base.variant.isEmpty else { throw Missing() }
            return VMBundleRef(root: WorkspaceVMEngineTests.root.appendingPathComponent(base.guestOS.rawValue), guestOS: base.guestOS)
        }
    }

    private struct FakeHandle: ProcessHandle {
        var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var processID: Int32 { 0 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}
        func wait() async -> Int32 { 0 }
    }

    /// The smallest VM engine: only the requirements without defaults.
    private struct FakeVMEngine: VMWorkspaceEngine {
        var kind: WorkspaceEngineKind { .darwinVirtualization }
        func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
        func reconcileDisk(keep: WorkspaceKeepSet) async {}
        func reclaimMemoryNow() async {}
        func stopAllForRelocation() async {}
        func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
            WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 0)
        }
        func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
            -> any ProcessHandle
        {
            exec.report(.started)
            return FakeHandle()
        }
        func suspend(name: String) async throws {}
        func resume(name: String) async throws {}
        func stop(name: String) async {}
        func remove(name: String) async -> Bool { true }
        func runningVMs() async -> [VMEntry] { [] }
        func changes() async -> AsyncStream<[VMEntry]> { AsyncStream { $0.finish() } }
        func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
        func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus { .missing }
    }

}

private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [WorkspaceExecPhase] = []

    func append(_ phase: WorkspaceExecPhase) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(phase)
    }

    var values: [WorkspaceExecPhase] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
