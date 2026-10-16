import Foundation
import HydrangeaCore

// os.Logger on Darwin; the stderr shim (PortableLogging.swift) elsewhere.
#if canImport(os)
import os
#endif

// Kernel gate G3 (docs/HYDRANGEAOS_KERNEL_GATE.md): the app's side of the gate coordinator. The
// coordinator itself moved into the SDK in C1 W3 (hydrangea/Sources/HydrangeaWorkspaces/Gate/) with
// its process-wide `.shared` removed: the app's workspace host owns the instance, and every product
// input reaches it as a value (the scratch prefix from `WorkspaceNaming.nucleic`, the mode from the
// host's policy, the log below) or through the delegate `AppStore` installs
// (`NucleicGateDelegate`, HydrangeaGateDelegate.swift).

/// Gate tracing: policy pushes, availability verdicts and stream lifecycle. Prefixed `GATETRACE`
/// for grep, like the lock manager's `LOCKTRACE`.
let gateLog = Logger(subsystem: "com.nucleic", category: "gate")

extension HydrangeaGateLog {
    /// The coordinator's `GATETRACE` lines into the app's `com.nucleic` / `gate` log, each at the
    /// level the coordinator chose and wholly public, as the coordinator logged them before the move.
    public static let nucleic = HydrangeaGateLog { level, message in
        switch level {
        case .debug: gateLog.debug("\(message, privacy: .public)")
        case .info: gateLog.info("\(message, privacy: .public)")
        case .notice: gateLog.notice("\(message, privacy: .public)")
        case .error: gateLog.error("\(message, privacy: .public)")
        }
    }
}

extension HydrangeaGateCoordinator {
    /// A coordinator with the app's scratch-box prefix and log, its mode read from
    /// `nucleic.container.kernelGateMode` unless `mode` says otherwise. Tests build their own this
    /// way; the app's own is ``NucleicWorkspaceHost/gateCoordinator``.
    public init(
        sink: HydrangeaGateEventSink = HydrangeaGateEventSink(),
        lockDebounce: Duration = HydrangeaGateCoordinator.defaultLockDebounce,
        mode: @escaping @Sendable () -> HydrangeaGateMode = { ContainerServiceSettings.kernelGateMode }
    ) {
        self.init(
            scratchNamePrefix: ContainerManager.agentContainerNamePrefix, sink: sink,
            lockDebounce: lockDebounce, log: .nucleic, mode: mode)
    }
}

extension NucleicWorkspaceHost {
    /// The app's kernel gate coordinator: over `WorkspaceNaming.nucleic` and this host's live policy
    /// (whose `gate.mode` maps `nucleic.container.kernelGateMode`, observe by default), logging to
    /// the app's `gate` log. Every construction path builds its own `NucleicWorkspaceHost` value, and
    /// all of them must share one coordinator (the engine binds execs into it, `AppStore` installs
    /// its delegate into it), so it is a static here until D6 makes one host instance the owner
    /// (C1 plan §5.3, W3 row).
    public static let gateCoordinator = HydrangeaGateCoordinator(
        naming: .nucleic, policy: { NucleicWorkspaceHost.policy() }, log: .nucleic)

    /// This host's gate coordinator: the exec gate its container engine binds session execs
    /// through, and the coordinator its gate attachment hands started containers to.
    public var gateCoordinator: HydrangeaGateCoordinator { Self.gateCoordinator }
}
