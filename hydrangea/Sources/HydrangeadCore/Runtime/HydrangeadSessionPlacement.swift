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
///
/// A backend whose CLI reads its login from a home directory (Codex, Grok) gets the session's own
/// copy of that home mounted read-write at ``credentialHomeGuestPath(_:)``, so the CLI can refresh
/// in place and no session reads another's rollouts. A Claude session gets no home mount (its login
/// travels as a variable).
public struct HydrangeadSessionPlacement: Sendable {
    /// The session's own copy of a login kind's CLI home on the host, written now, or nil when the
    /// kind has no usable login (``HydrangeadOAuthCredentials/home(for:session:)``).
    public typealias CredentialHome = @Sendable (CredentialKind, SessionID) async -> URL?
    /// Deletes every login home a session was given.
    public typealias DiscardCredentialHomes = @Sendable (SessionID) -> Void

    public let naming: WorkspaceNaming
    public let image: String
    public let idleTimeout: TimeInterval
    /// A short directory the relayed sockets' host paths live in.
    public let socketDirectory: String
    private let credentialHome: CredentialHome?
    private let discardCredentialHomes: DiscardCredentialHomes?

    public init(
        naming: WorkspaceNaming, image: String, idleTimeout: TimeInterval, socketDirectory: String,
        credentialHome: CredentialHome? = nil,
        discardCredentialHomes: DiscardCredentialHomes? = nil
    ) {
        self.naming = naming
        self.image = image
        self.idleTimeout = idleTimeout
        self.socketDirectory = socketDirectory
        self.credentialHome = credentialHome
        self.discardCredentialHomes = discardCredentialHomes
    }

    /// The placement a configuration describes.
    public init(
        configuration: HydrangeadConfiguration, credentialHome: CredentialHome? = nil,
        discardCredentialHomes: DiscardCredentialHomes? = nil
    ) {
        self.init(
            naming: configuration.naming.workspaceNaming, image: configuration.workspaces.image,
            idleTimeout: configuration.policy.defaultIdleTimeoutSeconds,
            socketDirectory: (configuration.runtimeDirectory as NSString)
                .appendingPathComponent("ws"),
            credentialHome: credentialHome, discardCredentialHomes: discardCredentialHomes)
    }

    // MARK: Login homes

    /// Where a login kind's home is mounted inside a session container. The credential port points
    /// the provider's variable (`CODEX_HOME`, `GROK_HOME`) here when the spec carries the mount.
    public static func credentialHomeGuestPath(_ kind: CredentialKind) -> String {
        "/run/hydrangea/credentials/" + HydrangeadCredentialStore.stem(kind)
    }

    /// The login kind whose CLI reads its login from a home directory, for the backends that have
    /// one. Claude's login travels as a variable and needs no home.
    public static func credentialHomeKind(for backend: BackendID) -> CredentialKind? {
        switch backend {
        case .codex, .codexExec: return .codexAuth
        case .grok: return .grokAuth
        case .claudeCode, .opencode, .hermes, .cursorAgent, .openclaw, .antigravity, .acp: return nil
        }
    }

    /// The session's login home for `backend`, written now: nil for a backend without one, a kind
    /// with no usable login, or a placement built with no OAuth store.
    public func credentialHome(for backend: BackendID, session: SessionID) async -> String? {
        guard let kind = Self.credentialHomeKind(for: backend), let credentialHome else {
            return nil
        }
        return await credentialHome(kind, session)?.path
    }

    /// Delete the session's login homes (it was stopped; its container is gone).
    public func discardCredentialHomes(of session: SessionID) {
        discardCredentialHomes?(session)
    }

    /// The session's container. `home` is the session's login home for `backend`
    /// (``credentialHome(for:session:)``), mounted read-write at the kind's guest path so the CLI
    /// can refresh its login in place and the daemon adopts what it wrote. Mounts are fixed when the
    /// container is created: a login made after that reaches the session only once it is stopped
    /// and started again.
    public func containerSpec(
        for session: SessionID, worktree: String, backend: BackendID, home: String?
    ) -> ContainerSpec {
        let name = naming.sessionContainer(for: session)
        var mounts: [ContainerSpec.Mount] = [.init(host: worktree, container: worktree, readOnly: false)]
        if let home, let kind = Self.credentialHomeKind(for: backend) {
            mounts.append(
                .init(host: home, container: Self.credentialHomeGuestPath(kind), readOnly: false))
        }
        return ContainerSpec(
            name: name, image: image,
            mounts: mounts,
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
