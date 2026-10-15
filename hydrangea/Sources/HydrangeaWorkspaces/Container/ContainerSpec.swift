import Foundation

/// Request to run a session's agent process inside an isolated Linux container VM instead of on
/// the host. Built by the host from its project's sandbox settings and carried on
/// `RunSpec`/`ResumeSpec`; consumed by the backend (which `exec`s the invocation inside the running
/// container) and the host's container lifecycle manager. `nil` → host-spawned.
public struct ContainerSpec: Sendable, Equatable {
    /// One bind mount: a host path made visible inside the container.
    public struct Mount: Sendable, Equatable {
        public let host: String
        public let container: String
        public let readOnly: Bool
        public init(host: String, container: String, readOnly: Bool) {
            self.host = host
            self.container = container
            self.readOnly = readOnly
        }
    }

    /// One host socket relayed into the guest. The guest side (path, bridge port, bridge env) is
    /// the host's `WorkspaceGuestContract` socket of the same ``name``.
    public struct RelayedSocket: Sendable, Equatable {
        /// The contract's key for the socket (`WorkspaceGuestContract.controlSocketName`, ...).
        public let name: String
        /// Where the socket is bound on the host.
        public let hostPath: String
        public init(name: String, hostPath: String) {
            self.name = name
            self.hostPath = hostPath
        }
    }

    /// Default CPU count for a session container VM when the host passes none. The embedding app's
    /// settings default must stay equal to this (the app pins the pair in a test).
    public static let defaultCPUs = 4
    /// Default memory for a session container VM in GiB when the host passes none. Same pin as
    /// ``defaultCPUs``.
    public static let defaultMemoryGiB = 4

    /// Stable container name for this session (e.g. `nucleic-<sessionID.short>`).
    public let name: String
    /// Image reference to run (already resolved to the bundled default if no override).
    public let image: String
    /// Bind mounts. Repo root + worktree base are mounted at their identical host paths so
    /// git worktree links and the cwd-hash resolve; `~/.claude` is mounted read-only at a
    /// staging path and seeded into a writable claude-home.
    public let mounts: [Mount]
    /// Working directory inside the container (the session's worktree path).
    public let workdir: String
    /// Environment passed into the agent process (e.g. ANTHROPIC_API_KEY).
    public let env: [String: String]
    /// Stop the container after this much inactivity.
    public let idleTimeout: TimeInterval
    /// Read-only staging path where the host `~/.claude` is mounted inside the container.
    public let agentHomeStaging: String
    /// Writable path seeded from the staging copy and used as the container's `~/.claude`.
    public let agentHomeWritable: String
    /// CPU count for the container VM (`container run --cpus`).
    public let cpus: Int
    /// Memory for the container VM in GiB (`container run --memory Ng`).
    public let memoryGiB: Int
    /// UID the agent (and its subprocesses) runs as inside the container, set on the exec's
    /// `process.user`. `nil` → root (uid 0). Set to the *host* uid for a sandboxed session so the
    /// agent owns the bind-mounted repo/worktree/claude-home (virtiofs presents the host owner on
    /// the shared mounts) while the root-installed instrumentation (the git + command shims, the
    /// bash tracer, `/etc/gitconfig`) stays read-only to it — the agent can run it but not tamper
    /// with it. The container's own root process (`sleep infinity`) and the admin execs that install
    /// the instrumentation still run as root; only the agent drops down.
    public let runAsUID: Int?
    /// GID paired with `runAsUID` (the host gid). `nil` → root's group.
    public let runAsGID: Int?
    /// What kind of container this is (C1 plan §1.4): a session's own sandbox, a shared control
    /// container, or an agent's scratch box. Privilege and gate policy are to derive from it rather
    /// than from `runAsUID != nil`; until a consumer reads it, hosts state it for their builders.
    public let role: WorkspaceClass
    /// Host sockets the engine relays into the guest (C1 plan §1.4, A2 §3.2). Each is matched by
    /// ``RelayedSocket/name`` to a socket of the host's `WorkspaceGuestContract`, which says where it
    /// appears inside the guest and which loopback port the in-guest bridge forwards to it. The
    /// control socket (`WorkspaceGuestContract.controlSocketName`: the tool endpoint and the
    /// interceptors) is MANDATORY for session containers, so the agent reaches the host with **no IP
    /// listener**; agent scratch boxes run no control plane and relay nothing. Host paths MUST be
    /// short: AF_UNIX `sun_path` caps at ~104 bytes, so they live under a short directory, never a
    /// long per-session application-support path.
    public let relayedSockets: [RelayedSocket]
    /// The host's provisioning flags for this container, keyed by types the host defines (C1 plan
    /// §1.4, §2.2). Read by the host's `WorkspaceProvisioner`; engines never interpret them.
    public let extensions: WorkspaceExtensions

    // The guest-ABI statics `controlSocketGuestPath`, `controlBridgePort`, `proxySocketGuestPath`
    // and `proxyBridgePort` stay in HydrangeaRuntime as an extension until a later slice replaces
    // their last readers with `WorkspaceGuestContract` values (C1 plan §1.4, §1.8): their bytes are
    // the embedding product's guest contract, not SDK vocabulary.

    /// The uid the hydrangeaOS agent image bakes for its `agent` user (HYDRANGEAOS.md §6.1) — chosen to equal
    /// `getuid()` on a default single-user Mac, the value the host passes as `runAsUID`,
    /// so the baked passwd entry and host-side seeding agree without an appended entry. Keep in
    /// lockstep with `hydrangea/os/images/agent/Dockerfile`'s `useradd --uid` (CI smoke asserts the image
    /// side; the app's `ContainerSpecTests` assert this side). A host uid that differs (a second
    /// macOS user account) still works — seeding appends a passwd entry for it, as it always has.
    public static let hydrangeaosAgentUID = 501

    public init(
        name: String,
        image: String,
        mounts: [Mount],
        workdir: String,
        env: [String: String],
        idleTimeout: TimeInterval,
        agentHomeStaging: String,
        agentHomeWritable: String,
        cpus: Int = ContainerSpec.defaultCPUs,
        memoryGiB: Int = ContainerSpec.defaultMemoryGiB,
        runAsUID: Int? = nil,
        runAsGID: Int? = nil,
        role: WorkspaceClass = .sessionContainer,
        relayedSockets: [RelayedSocket] = [],
        extensions: WorkspaceExtensions = WorkspaceExtensions()
    ) {
        self.name = name
        self.image = image
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.agentHomeStaging = agentHomeStaging
        self.agentHomeWritable = agentHomeWritable
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.runAsUID = runAsUID
        self.runAsGID = runAsGID
        self.role = role
        self.relayedSockets = relayedSockets
        self.extensions = extensions
    }

    /// The relayed socket with `name`, if this spec relays one.
    public func relayedSocket(named name: String) -> RelayedSocket? {
        relayedSockets.first { $0.name == name }
    }

    /// A copy with additional environment values. Used by the credential broker after the base
    /// spec has already established mounts and the per-session home.
    public func mergingEnvironment(_ additional: [String: String]) -> ContainerSpec {
        copy(name: name, env: env.merging(additional) { _, new in new })
    }

    /// A copy of this spec under a different container `name`. The host's container manager runs
    /// shared control containers under a randomized **physical** name (so an agent can't recognize or
    /// target a sibling sandbox) while keeping the stable logical name as its public key — this
    /// renames the spec at the engine boundary.
    public func renamed(_ newName: String) -> ContainerSpec {
        copy(name: newName, env: env)
    }

    /// A copy with `extra` merged over `env` (new keys win). The Windows control plane uses
    /// this to bake the gateway-TCP endpoint (`NUCLEIC_CONTROL_HOST`/`NUCLEIC_CONTROL_PORT`)
    /// into the spec BEFORE `ensureRunning` — the in-guest bridge reads it at container
    /// create, where macOS relays a unix socket instead (docs/WINDOWS_PORT.md §5).
    public func withEnvironment(merging extra: [String: String]) -> ContainerSpec {
        copy(name: name, env: env.merging(extra) { _, new in new })
    }

    /// The one memberwise copy the helpers above share: `name` and `env` replaced, every other
    /// field (role, relayed sockets, extensions included) carried over.
    private func copy(name: String, env: [String: String]) -> ContainerSpec {
        ContainerSpec(
            name: name, image: image, mounts: mounts, workdir: workdir, env: env,
            idleTimeout: idleTimeout, agentHomeStaging: agentHomeStaging,
            agentHomeWritable: agentHomeWritable, cpus: cpus, memoryGiB: memoryGiB,
            runAsUID: runAsUID, runAsGID: runAsGID, role: role, relayedSockets: relayedSockets,
            extensions: extensions)
    }
}
