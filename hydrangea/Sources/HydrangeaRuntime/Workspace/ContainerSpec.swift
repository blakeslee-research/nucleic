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
    public let claudeHomeStaging: String
    /// Writable path seeded from the staging copy and used as the container's `~/.claude`.
    public let claudeHomeWritable: String
    /// Install the host's `git` interceptor shim ahead of real git on PATH (host-controlled
    /// containers). The shim execs real git and reports each invocation back to the host so
    /// merges and other git ops are observed with certainty. The runtime callback URL + token
    /// are injected into the exec env by the backend (gateway/port/token aren't known until the
    /// container and approval server are up), so the spec only carries the flag.
    public let installGitInterceptor: Bool
    /// Install the `cloudflared` client into the container before the turn runs — set when the
    /// project has "SSH over cloudflared" on, so the `ProxyCommand` written into the session's ssh
    /// configs has a binary to run. Installed at start rather than baked into the image so flipping
    /// the checkbox works on the already-built shared control container; idempotent, and a no-op
    /// for every project that leaves it off.
    public let installCloudflared: Bool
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
    /// Host path of the per-**container** control socket — the token-multiplexed approval server +
    /// interceptor endpoint. When set, the container engine relays it into the guest over vsock,
    /// where it appears at ``controlSocketGuestPath``, so the agent's MCP bridge and the git/gh/
    /// command shims reach the host with **no IP listener** (hence no incoming-connection / local-
    /// network prompts). The vsock control plane is MANDATORY for session containers — the host sets
    /// this on every session spec (shared and per-session), and backends refuse a containerized run
    /// without it. `nil` only for agent-created throwaway containers, which run no control plane.
    /// MUST be short: AF_UNIX `sun_path` caps at ~104 bytes, so it lives under a short dir, never a
    /// long per-session application-support path.
    public let controlSocketHostPath: String?

    /// Fixed in-guest path the relayed control socket appears at; the in-container control bridge
    /// forwards to it. Paired with ``controlSocketHostPath`` on the host side.
    public static let controlSocketGuestPath = "/run/nucleic/control.sock"

    /// Fixed in-guest loopback port the control bridge listens on. The agent's MCP client and the
    /// git/gh/command interceptor shims target `http://127.0.0.1:<this>` (loopback, inside the VM
    /// netns — invisible to the host); the bridge forwards to ``controlSocketGuestPath``. Must match
    /// the default in `containers/nucleic-sandbox/control-bridge.js`.
    public static let controlBridgePort: UInt16 = 9099

    /// Host path of the per-container **Claude token proxy** socket. When set, the container engine
    /// relays it into the guest at ``proxySocketGuestPath`` and the in-guest bridge forwards
    /// ``proxyBridgePort`` to it, so `claude` — pointed at `http://127.0.0.1:<proxyBridgePort>` via
    /// `ANTHROPIC_BASE_URL` — reaches the host proxy, which rewrites `Authorization` with a fresh
    /// token per request. A `nil` field leaves that container spec without a proxy relay. Same
    /// short-path constraint as ``controlSocketHostPath`` (AF_UNIX `sun_path` cap).
    public let proxySocketHostPath: String?

    /// Fixed in-guest path the relayed proxy socket appears at; the bridge forwards to it. Paired
    /// with ``proxySocketHostPath`` on the host side.
    public static let proxySocketGuestPath = "/run/nucleic/proxy.sock"

    /// Fixed in-guest loopback port the bridge exposes for the token proxy (distinct from
    /// ``controlBridgePort``). `ANTHROPIC_BASE_URL` points `claude` at `http://127.0.0.1:<this>`.
    /// Must match the `NUCLEIC_PROXY_BRIDGE_PORT` default in `control-bridge.js`.
    public static let proxyBridgePort: UInt16 = 9098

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
        claudeHomeStaging: String,
        claudeHomeWritable: String,
        installGitInterceptor: Bool = false,
        installCloudflared: Bool = false,
        cpus: Int = ContainerSpec.defaultCPUs,
        memoryGiB: Int = ContainerSpec.defaultMemoryGiB,
        runAsUID: Int? = nil,
        runAsGID: Int? = nil,
        controlSocketHostPath: String? = nil,
        proxySocketHostPath: String? = nil
    ) {
        self.name = name
        self.image = image
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.claudeHomeStaging = claudeHomeStaging
        self.claudeHomeWritable = claudeHomeWritable
        self.installGitInterceptor = installGitInterceptor
        self.installCloudflared = installCloudflared
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.runAsUID = runAsUID
        self.runAsGID = runAsGID
        self.controlSocketHostPath = controlSocketHostPath
        self.proxySocketHostPath = proxySocketHostPath
    }

    /// A copy with additional environment values. Used by the credential broker after the base
    /// spec has already established mounts and the per-session home.
    public func mergingEnvironment(_ additional: [String: String]) -> ContainerSpec {
        ContainerSpec(
            name: name, image: image, mounts: mounts, workdir: workdir,
            env: env.merging(additional) { _, new in new },
            idleTimeout: idleTimeout, claudeHomeStaging: claudeHomeStaging,
            claudeHomeWritable: claudeHomeWritable, installGitInterceptor: installGitInterceptor,
            installCloudflared: installCloudflared,
            cpus: cpus, memoryGiB: memoryGiB, runAsUID: runAsUID, runAsGID: runAsGID,
            controlSocketHostPath: controlSocketHostPath,
            proxySocketHostPath: proxySocketHostPath)
    }

    /// A copy of this spec under a different container `name`. The host's container manager runs
    /// shared control containers under a randomized **physical** name (so an agent can't recognize or
    /// target a sibling sandbox) while keeping the stable logical name as its public key — this
    /// renames the spec at the engine boundary.
    public func renamed(_ newName: String) -> ContainerSpec {
        ContainerSpec(
            name: newName, image: image, mounts: mounts, workdir: workdir, env: env,
            idleTimeout: idleTimeout, claudeHomeStaging: claudeHomeStaging,
            claudeHomeWritable: claudeHomeWritable, installGitInterceptor: installGitInterceptor,
            installCloudflared: installCloudflared,
            cpus: cpus, memoryGiB: memoryGiB, runAsUID: runAsUID, runAsGID: runAsGID,
            controlSocketHostPath: controlSocketHostPath,
            proxySocketHostPath: proxySocketHostPath)
    }

    /// A copy with `extra` merged over `env` (new keys win). The Windows control plane uses
    /// this to bake the gateway-TCP endpoint (`NUCLEIC_CONTROL_HOST`/`NUCLEIC_CONTROL_PORT`)
    /// into the spec BEFORE `ensureRunning` — the in-guest bridge reads it at container
    /// create, where macOS relays a unix socket instead (docs/WINDOWS_PORT.md §5).
    public func withEnvironment(merging extra: [String: String]) -> ContainerSpec {
        ContainerSpec(
            name: name, image: image, mounts: mounts, workdir: workdir,
            env: env.merging(extra) { _, new in new },
            idleTimeout: idleTimeout, claudeHomeStaging: claudeHomeStaging,
            claudeHomeWritable: claudeHomeWritable, installGitInterceptor: installGitInterceptor,
            installCloudflared: installCloudflared,
            cpus: cpus, memoryGiB: memoryGiB, runAsUID: runAsUID, runAsGID: runAsGID,
            controlSocketHostPath: controlSocketHostPath,
            proxySocketHostPath: proxySocketHostPath)
    }
}
