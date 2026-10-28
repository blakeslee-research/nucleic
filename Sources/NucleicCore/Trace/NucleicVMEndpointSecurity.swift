import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The app's half of the macOS guest's Endpoint Security trace slice (C4,
/// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6): the extension identity the host expects, and what
/// `VMGuestEndpointSecurityPump` needs from the store.
///
/// The pump decorates the macOS VM engine's observation sink (`AppStore.installHydrangeaTraceEngineSink`).
/// Until the guest agent speaks `es-events` there is no source, so every VM a session touches
/// declares a truthful shell-only `environment` with gate `es:absent` instead of reading `unknown`.
enum NucleicVMEndpointSecurity {
    /// The bundle identifier of the guest's Endpoint Security system extension. The SDK takes it as
    /// data: the guest's reply must name this extension before any facet turns on.
    static let extensionID = "xyz.blakeslee.hydrangea.vmagent.es"

    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var pump: VMGuestEndpointSecurityPump?

        func swap(_ new: VMGuestEndpointSecurityPump?) -> VMGuestEndpointSecurityPump? {
            lock.withLock {
                defer { pump = new }
                return pump
            }
        }

        var value: VMGuestEndpointSecurityPump? { lock.withLock { pump } }
    }

    private static let current = Current()

    /// The process's one pump, if any: the macOS VM engine's.
    static var currentPump: VMGuestEndpointSecurityPump? { current.value }

    /// The pump over `downstream` for the macOS VM engine. It replaces, and closes, its
    /// predecessor, so a re-created node never leaves two polling.
    ///
    /// - Parameters:
    ///   - roots: a session's roots in a VM (``Roots/roots(for:vm:)``).
    ///   - leaseTap: the tap that hosts leased guests, so a leased VM's evidence goes to the lease's
    ///     owner instead of this Mac's trace.
    static func makePump(
        downstream: any WorkspaceObservationSink, roots: @escaping VMGuestEndpointSecurityPump.Roots,
        leaseTap: LeaseGuestTraceTap?
    ) -> VMGuestEndpointSecurityPump {
        let pump = VMGuestEndpointSecurityPump(
            downstream: downstream, source: nil,
            capability: .init(expectedExtensionID: extensionID), roots: roots, leaseTap: leaseTap)
        current.swap(pump)?.close()
        return pump
    }

    /// Stop the current pump's polls and forget it. Observations it still receives go downstream.
    static func closeCurrentPump() {
        current.swap(nil)?.close()
    }

    /// Where a session's checkout is, for the pump's `roots`.
    ///
    /// The pump asks synchronously, from the engine's thread, while the store keeps its sessions on
    /// the main actor. So the lookup is awaited off the caller with a short bound: past it (or when
    /// the caller is itself the main thread, which would wait on itself) the member has no roots,
    /// which the trace reads as an unclassified scope rather than a wrong one. The guest mounts the
    /// checkout at its host path, so the host path is the guest's.
    final class Roots: @unchecked Sendable {
        /// The session's canonical worktree path, or nil when it has none or is unknown.
        typealias Lookup = @Sendable (SessionID) async -> String?

        private final class Slot: @unchecked Sendable {
            private let lock = NSLock()
            private var path: String?
            func set(_ new: String?) { lock.withLock { path = new } }
            var value: String? { lock.withLock { path } }
        }

        static let defaultWait: TimeInterval = 0.25

        private let lookup: Lookup
        private let wait: TimeInterval

        init(wait: TimeInterval = Roots.defaultWait, lookup: @escaping Lookup) {
            self.lookup = lookup
            self.wait = wait
        }

        func roots(for session: SessionID, vm: String) -> [HydrangeaTraceEnvironment.Root] {
            guard let path = worktree(of: session) else { return [] }
            return [.init(path: path, scope: .known(.worktree))]
        }

        var closure: VMGuestEndpointSecurityPump.Roots {
            { [self] session, vm in roots(for: session, vm: vm) }
        }

        private func worktree(of session: SessionID) -> String? {
            guard !Thread.isMainThread else { return nil }
            let slot = Slot()
            let done = DispatchSemaphore(value: 0)
            let lookup = lookup
            Task {
                slot.set(await lookup(session))
                done.signal()
            }
            guard done.wait(timeout: .now() + wait) == .success else { return nil }
            return slot.value.flatMap { $0.hasPrefix("/") ? $0 : nil }
        }
    }
}
