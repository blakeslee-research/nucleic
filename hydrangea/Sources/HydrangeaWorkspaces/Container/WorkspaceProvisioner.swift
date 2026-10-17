import Foundation
import HydrangeaProtocol

// The ports a container engine and its manager call for what the host decides (C1 plan §2.2):
// what goes into a fresh rootfs clone, what runs once a workspace is up, which credentials a
// registry pull carries, and the kernel gate's exec hooks. Engines run what these return; they
// never hold the host's scripts, secrets or gate state themselves.

/// What a fresh (or stale) rootfs clone is seeded with.
public struct WorkspaceSeed: Sendable, Equatable {
    /// The recipe the clone is keyed on. An engine records it beside the clone after seeding and
    /// re-seeds a reused clone whose recorded recipe differs, so a host bumps it whenever the
    /// seeded content changes in a way an existing clone must pick up.
    public var recipe: String
    /// The shell script the engine runs as root (`sh -c`) in the workspace once it is up.
    public var script: String

    public init(recipe: String, script: String) {
        self.recipe = recipe
        self.script = script
    }
}

/// Runs one command to completion in a live workspace, as `user`, returning its exit code and
/// tail-capped output; `nil` when the workspace is not live.
public typealias WorkspaceCapturingRun = @Sendable (
    _ argv: [String], _ env: [String: String], _ user: WorkspaceUser
) async -> (exitCode: Int32, output: String)?

/// The host's provisioning of Linux container workspaces.
public protocol WorkspaceProvisioner: Sendable {
    /// What to seed a fresh or stale clone of `spec` with. Called once per start.
    func seed(for spec: ContainerSpec) -> WorkspaceSeed

    /// Steps to run each time the workspace is ready, before its first exec (tools installed on
    /// demand, say). `done` names the steps already settled for this workspace since its rootfs was
    /// created; return the steps settled now. The manager remembers them until the rootfs goes away
    /// (removal or recreation; an idle stop or in-place restart keeps them), so a settled step costs
    /// nothing on later turns, and an unsettled one is retried on the next start.
    func onReady(_ spec: ContainerSpec, done: Set<String>, run: WorkspaceCapturingRun) async
        -> Set<String>
}

extension WorkspaceProvisioner {
    /// Default: nothing runs on ready.
    public func onReady(_ spec: ContainerSpec, done: Set<String>, run: WorkspaceCapturingRun) async
        -> Set<String>
    { [] }
}

/// HTTP Basic credentials for one registry pull.
public struct WorkspaceRegistryCredential: Sendable, Equatable {
    public let username: String
    public let token: String

    public init(username: String, token: String) {
        self.username = username
        self.token = token
    }
}

/// Which credentials, if any, a pull of an image reference carries. `nil` pulls anonymously; a
/// host scopes its credentials to its own registry so public bases elsewhere stay anonymous.
public protocol WorkspaceRegistryCredentials: Sendable {
    func credential(for reference: String) -> WorkspaceRegistryCredential?
}

/// The kernel-gate hooks an engine calls around a container's execs and stops. The host's gate
/// coordinator implements them; an engine without a gate is given none.
public protocol WorkspaceExecGate: Sendable {
    /// Bind the exec about to start to its session's gate subject. Bounded and fail-open.
    func willStartExec(container name: String, execID: String, session: SessionID) async
    /// The container stopped; drop its gate state.
    func containerStopped(_ name: String) async
}
