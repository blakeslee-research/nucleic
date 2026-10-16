import Foundation
import HydrangeaProtocol

// What a kernel gate coordinator needs from the host that embeds it (C1 plan §5.3, slice W3): the
// product state it projects, read at each push, and where its trace lines go. The coordinator owns
// the mechanism; nothing here names a product.

/// The host's state the gate projects, read at each push. A host installs it once it can answer
/// (``HydrangeaGateCoordinator/install(_:)``); until then the coordinator pushes nothing but the
/// `off` kill switch. The last three requirements have defaults, so a host that reports nothing
/// beyond locks and sessions implements only the first three.
public protocol HydrangeaGateDelegate: Sendable {
    /// The whole lock table (held + fenced) across every domain.
    func lockState() async -> [HydrangeaGateLockHold]
    /// What the gate needs about a session, or nil when it is unknown here.
    func session(_ id: SessionID) async -> HydrangeaGateSessionInfo?
    /// The session whose lowercased short id names a scratch box.
    func scratchOwner(short: String) async -> SessionID?
    /// Paths whose reads are credential reads for a session (C3 A3), reported by the kernel as
    /// report-only rules. Default: none, so nothing is reported.
    func credentialPaths(for session: SessionID) async -> [String]
    /// The writable shared mounts of a session container to report ordinary writes under (C3
    /// A3). Default: none, so a plan's roots stay the members' worktrees and git dirs.
    func sharedRoots(of container: HydrangeaGateContainerDescriptor) async -> [String]
    /// A container's gate status or projected roots changed (C3 A3): the trace's `environment`
    /// observation. Not called for an unchanged plan. Default: ignored.
    func environmentChanged(_ change: HydrangeaGateEnvironmentChange) async
}

extension HydrangeaGateDelegate {
    public func credentialPaths(for session: SessionID) async -> [String] { [] }
    public func sharedRoots(of container: HydrangeaGateContainerDescriptor) async -> [String] { [] }
    public func environmentChanged(_ change: HydrangeaGateEnvironmentChange) async {}
}

/// A ``HydrangeaGateDelegate`` made of closures, for hosts and tests that wire the gate inline.
public struct HydrangeaGateProviders: HydrangeaGateDelegate {
    private let lockStateProvider: @Sendable () async -> [HydrangeaGateLockHold]
    private let sessionProvider: @Sendable (SessionID) async -> HydrangeaGateSessionInfo?
    private let scratchOwnerProvider: @Sendable (String) async -> SessionID?
    private let credentialPathsProvider: @Sendable (SessionID) async -> [String]
    private let sharedRootsProvider: @Sendable (HydrangeaGateContainerDescriptor) async -> [String]
    private let environmentChangedHandler: @Sendable (HydrangeaGateEnvironmentChange) async -> Void

    public init(
        lockState: @escaping @Sendable () async -> [HydrangeaGateLockHold],
        session: @escaping @Sendable (SessionID) async -> HydrangeaGateSessionInfo?,
        scratchOwner: @escaping @Sendable (String) async -> SessionID?,
        credentialPaths: @escaping @Sendable (SessionID) async -> [String] = { _ in [] },
        sharedRoots: @escaping @Sendable (HydrangeaGateContainerDescriptor) async -> [String] = { _ in [] },
        environmentChanged: @escaping @Sendable (HydrangeaGateEnvironmentChange) async -> Void = { _ in }
    ) {
        self.lockStateProvider = lockState
        self.sessionProvider = session
        self.scratchOwnerProvider = scratchOwner
        self.credentialPathsProvider = credentialPaths
        self.sharedRootsProvider = sharedRoots
        self.environmentChangedHandler = environmentChanged
    }

    public func lockState() async -> [HydrangeaGateLockHold] { await lockStateProvider() }
    public func session(_ id: SessionID) async -> HydrangeaGateSessionInfo? { await sessionProvider(id) }
    public func scratchOwner(short: String) async -> SessionID? { await scratchOwnerProvider(short) }
    public func credentialPaths(for session: SessionID) async -> [String] {
        await credentialPathsProvider(session)
    }
    public func sharedRoots(of container: HydrangeaGateContainerDescriptor) async -> [String] {
        await sharedRootsProvider(container)
    }
    public func environmentChanged(_ change: HydrangeaGateEnvironmentChange) async {
        await environmentChangedHandler(change)
    }
}

/// Where a gate coordinator writes its `GATETRACE` lines: policy pushes, availability verdicts and
/// stream lifecycle. A host routes them into its own log under its own subsystem; the default
/// drops them.
public struct HydrangeaGateLog: Sendable {
    public enum Level: Sendable, Hashable { case debug, info, notice, error }

    private let write: @Sendable (Level, String) -> Void

    public init(_ write: @escaping @Sendable (Level, String) -> Void) {
        self.write = write
    }

    /// Drops every line.
    public static let silent = HydrangeaGateLog { _, _ in }

    func info(_ message: String) { write(.info, message) }
    func notice(_ message: String) { write(.notice, message) }
    func error(_ message: String) { write(.error, message) }
}
