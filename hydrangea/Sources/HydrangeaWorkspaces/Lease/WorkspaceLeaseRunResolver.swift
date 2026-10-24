import Foundation
import HydrangeaProtocol

// The run-capable half of a grantor's resolver (C5 §8.21, brief C3). A run lease puts the agent CLI
// itself in the leased container, so the spec must carry what a session container carries for a
// local run: the relayed `control` socket the in-guest bridge reaches the tool endpoint through, and
// the agent home paths the plugins stage their files under. `PolicyWorkspaceLeaseSpecResolver`
// builds neither (an exec lease needs neither), so a run lease on it is refused `noControlChannel`
// by the run factory. This wrapper adds them and changes nothing else.

/// Wraps a base resolver so a run lease gets a container that can host the agent CLI.
///
/// For an offer that is a run and resolves to a container, the resolved spec gains:
///
/// - the relayed `control` socket at `<socketDirectory>/<name>.sock`, `name` being the grantor's
///   hosted name for the guest (the same `sun_path` rule as the daemon's own session containers: a
///   short directory, never the application-support tree);
/// - `agentHomeStaging` and `agentHomeWritable` at the guest paths the plugins stage under, when
///   the base left them empty.
///
/// Everything else is the base's, **including the role**: `WorkspaceLeaseServer` refuses a
/// resolution whose class differs from the one the borrower asked for, so a run in a requested
/// `scratchContainer` stays one. A base that already relayed a `control` socket keeps it.
///
/// A run on a VM class is refused `unsupportedClass`: the VM providers relay no socket (P11 runs
/// are container-only). An offer that is not a run resolves exactly as the base resolves it, byte
/// for byte, which is what keeps exec leases unchanged.
///
/// The wire offer does not say whether the borrower means to run an agent or to exec commands (the
/// run payload rides the later exec request), so the host supplies ``isRun``. The default treats
/// every offer as a run, which suits a resolver installed only for run leases; a host that also
/// lends exec-only workspaces says which offers it wants a control channel for.
public struct RunWorkspaceLeaseSpecResolver: WorkspaceLeaseSpecResolver {
    /// Where the plugins stage the host's agent-home files inside the guest (read-only side).
    public static let agentHomeStagingPath = "/run/hydrangea/agent-home-staging"
    /// The guest's writable agent home, seeded from the staging copy.
    public static let agentHomeWritablePath = "/run/hydrangea/agent-home"
    /// A relayed socket's host path must be shorter than this many bytes: AF_UNIX `sun_path` is 104
    /// on Darwin (108 on Linux), and the lower bound keeps a spec valid on both.
    public static let maxSocketPathBytes = 104

    public typealias RunIntent = @Sendable (WorkspaceLeaseOffer) -> Bool

    public let base: any WorkspaceLeaseSpecResolver
    /// The short host directory the relayed sockets live in. The host makes it (0700).
    public let socketDirectory: String
    public let isRun: RunIntent

    public init(
        base: any WorkspaceLeaseSpecResolver, socketDirectory: String,
        isRun: @escaping RunIntent = { _ in true }
    ) {
        self.base = base
        self.socketDirectory = socketDirectory
        self.isRun = isRun
    }

    /// The host path of the control socket for a guest named `name`.
    public func controlSocketPath(forGuest name: String) -> String {
        (socketDirectory as NSString).appendingPathComponent(name + ".sock")
    }

    public func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution
    {
        let resolution = try await base.resolve(spec, for: offer)
        guard isRun(offer) else { return resolution }
        guard case .container(let container) = resolution.spec else {
            throw WorkspaceLeaseRefusalError(.unsupportedClass, detail: "a run needs a container")
        }
        var sockets = container.relayedSockets
        if container.relayedSocket(named: WorkspaceGuestContract.controlSocketName) == nil {
            let path = controlSocketPath(forGuest: container.name)
            guard path.utf8.count < Self.maxSocketPathBytes else {
                throw WorkspaceLeaseRefusalError(
                    .workspaceFailed,
                    detail: "the control socket path is \(path.utf8.count) bytes, over the limit")
            }
            sockets.append(.init(name: WorkspaceGuestContract.controlSocketName, hostPath: path))
        }
        let run = ContainerSpec(
            name: container.name, image: container.image, mounts: container.mounts,
            workdir: container.workdir, env: container.env, idleTimeout: container.idleTimeout,
            agentHomeStaging: container.agentHomeStaging.isEmpty
                ? Self.agentHomeStagingPath : container.agentHomeStaging,
            agentHomeWritable: container.agentHomeWritable.isEmpty
                ? Self.agentHomeWritablePath : container.agentHomeWritable,
            cpus: container.cpus, memoryGiB: container.memoryGiB, runAsUID: container.runAsUID,
            runAsGID: container.runAsGID, role: container.role, relayedSockets: sockets,
            extensions: container.extensions)
        return WorkspaceLeaseResolution(
            spec: .container(run), architecture: resolution.architecture,
            emulated: resolution.emulated, guestWorktreePath: resolution.guestWorktreePath)
    }
}
