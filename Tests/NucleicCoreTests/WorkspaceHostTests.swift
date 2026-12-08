import Foundation
import Testing

@testable import NucleicCore
#if canImport(Containerization)
// The engine's nested types (`ContainerEngine.ControlPlaneProbe`, `.Configuration`) are declared in
// the SDK target it moved to (C1 W5 move), which a file must import to name them.
import HydrangeaWorkspacesDarwin
#endif

/// The app's `WorkspaceHost` (C1 D5): one policy provider whose container fields are the container
/// settings' own, one delegate both managers share (removals forwarded, the VM eviction ranking bound
/// late), the guest contract that replaced `ContainerSpec`'s four guest-path statics, and the
/// construction paths the app, headless and hostd use.
@Suite("Workspace host (C1 D5)")
struct WorkspaceHostTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func append(_ name: String) { lock.withLock { names.append(name) } }
        var values: [String] { lock.withLock { names } }
    }

    #if canImport(Containerization)
    @Test func containerConstructionGoesThroughTheHost() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NucleicWorkspaceHost()
        let engine = host.containerEngine(storageRoot: root)
        #expect(engine.localStorageRoot == root)
        #expect(host.gateAttachment(for: engine) is NucleicKernelGateAttachment)
        let configuration = ContainerEngine.Configuration.nucleic(storageRoot: root, host: host)
        #expect(configuration.naming == host.naming)
        #expect(configuration.guestContract == host.guestContract)
        #expect(configuration.policy() == host.currentPolicy())
        #expect(configuration.gate is HydrangeaGateCoordinator)
        let manager = host.containerManager(engine: engine)
        #expect(manager.naming == .nucleic)
    }
    #endif

    #if os(macOS)
    #endif

    #if os(Linux)
    #endif

    #if canImport(Containerization)
    /// The store's host adopts the delegate and gate coordinator of the managers a host built.
    @Test func hostOverManagersSharesTheirDelegateAndGate() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-managing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NucleicWorkspaceHost()
        let manager = host.containerManager(engine: host.containerEngine(storageRoot: root))
        let store = NucleicWorkspaceHost(managing: manager, macVMManager: nil)
        #expect(store.hostDelegate === host.hostDelegate)
        #expect(store.gateCoordinator === host.gateCoordinator)
        #expect(store.containerWorkspaces === manager)
    }
    #endif

    #if os(macOS)
    #endif
}
