import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

/// Where a session's agent runs once the daemon is on the host-kernel rung (D1 slice 5, rung-2
/// placement): in its own session container, through the container provider, with the session as
/// the lease owner (the workspace adapter attributes every exec to the session that prepared the
/// workspace, which is what binds the exec to the session's subject in the kernel gate).
///
/// The daemon builds one placement only when the ladder chose rung 2; on the shell-only rung there
/// is none and a session runs on the host. The spec is the contract the plugins read:
///
/// - the name is the host's naming for the session's container, so reconcile, teardown and the gate
///   delegate recognise it as the session's;
/// - the worktree is mounted at its identical path and is the working directory, so paths the agent
///   prints are paths the host can open;
/// - the control socket is the one relayed socket, its host path short enough for `sun_path`
///   (under the runtime directory, never under the worktree), and its guest side is the daemon's
///   guest contract. A plugin containerizes a run only when the spec carries it;
/// - the role is `.sessionContainer`, the agent runs as the image's default user (the daemon's
///   engine runs crun as root with no user namespace), and the idle timer is the policy's default.
public struct HydrangeadSessionPlacement: Sendable {
    public let naming: WorkspaceNaming
    public let image: String
    public let idleTimeout: TimeInterval
    /// A short directory the relayed sockets' host paths live in.
    public let socketDirectory: String

    public init(
        naming: WorkspaceNaming, image: String, idleTimeout: TimeInterval, socketDirectory: String
    ) {
        self.naming = naming
        self.image = image
        self.idleTimeout = idleTimeout
        self.socketDirectory = socketDirectory
    }

    /// The placement a configuration describes.
    public init(configuration: HydrangeadConfiguration) {
        self.init(
            naming: configuration.naming.workspaceNaming, image: configuration.workspaces.image,
            idleTimeout: configuration.policy.defaultIdleTimeoutSeconds,
            socketDirectory: (configuration.runtimeDirectory as NSString)
                .appendingPathComponent("ws"))
    }

    /// The session's container.
    public func containerSpec(for session: SessionID, worktree: String) -> ContainerSpec {
        let name = naming.sessionContainer(for: session)
        return ContainerSpec(
            name: name, image: image,
            mounts: [.init(host: worktree, container: worktree, readOnly: false)],
            workdir: worktree, env: [:], idleTimeout: idleTimeout,
            agentHomeStaging: "/run/hydrangea/agent-home-staging",
            agentHomeWritable: "/run/hydrangea/agent-home",
            role: .sessionContainer,
            relayedSockets: [
                .init(
                    name: WorkspaceGuestContract.controlSocketName,
                    hostPath: (socketDirectory as NSString).appendingPathComponent(name + ".sock"))
            ])
    }

    /// Make the socket directory (0700: the sockets in it are the agent's way to the tool server).
    public func prepareSocketDirectory() throws {
        try FileManager.default.createDirectory(
            atPath: socketDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
}
