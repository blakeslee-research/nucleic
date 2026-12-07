import Foundation
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The daemon's configuration file (JSON, version 1). Every field but `version` is optional; an
/// absent field takes the default shown on it, so `{"version": 1}` is a complete file.
///
/// ```json
/// {
///   "version": 1,
///   "hostName": "build-01",
///   "stateDirectory": "/var/lib/hydrangead",
///   "runtimeDirectory": "/run/hydrangead",
///   "workdir": "/srv/work",
///   "naming": { "prefix": "hydrangea", "channelSuffix": "", "nonReleaseSuffixes": [] },
///   "policy": { "gateMode": "observe", "defaultIdleTimeoutSeconds": 900 },
///   "toolEndpoint": { "serverName": "hydrangea", "tokenEnvVar": "HYDRANGEA_MCP_TOKEN" },
///   "node": { "kind": "headless", "transports": [], "inboundPairingPolicy": "requireApproval" },
///   "control": { "allowedGroups": ["hydrangead"], "legacyV0": false },
///   "sessions": { "defaultBackend": "claudeCode", "maxUnavailable": 32, "eventBacklog": 2048 },
///   "plugins": { "executables": { "codexExec": "/opt/codex/bin/codex" }, "acp": { "executable": "my-agent", "arguments": "--stdio" } },
///   "workspaces": { "cgroupParent": "/hydrangea.workspaces", "writerCgroup": "/system.slice/hydrangead.service" }
/// }
/// ```
public struct HydrangeadConfiguration: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    /// How the daemon names its workspaces (C1 plan §1.8). A daemon starts with its own prefix and
    /// a fresh store, so its names never collide with an embedding app's.
    public struct Naming: Codable, Sendable, Equatable {
        public var prefix: String = "hydrangea"
        public var channelSuffix: String = ""
        public var nonReleaseSuffixes: [String] = []

        public init(prefix: String = "hydrangea", channelSuffix: String = "",
                    nonReleaseSuffixes: [String] = []) {
            self.prefix = prefix
            self.channelSuffix = channelSuffix
            self.nonReleaseSuffixes = nonReleaseSuffixes
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? "hydrangea"
            channelSuffix = try c.decodeIfPresent(String.self, forKey: .channelSuffix) ?? ""
            nonReleaseSuffixes =
                try c.decodeIfPresent([String].self, forKey: .nonReleaseSuffixes) ?? []
        }

        public var workspaceNaming: WorkspaceNaming {
            WorkspaceNaming(
                prefix: prefix, channelSuffix: channelSuffix,
                nonReleaseSuffixes: nonReleaseSuffixes)
        }
    }

    /// The plain-value half of `WorkspacePolicy` a daemon operator sets. Fields left out keep the
    /// SDK's defaults.
    public struct Policy: Codable, Sendable, Equatable {
        public var gateMode: WorkspaceGateMode = .observe
        public var defaultIdleTimeoutSeconds: TimeInterval = 900
        public var doneReapGraceSeconds: TimeInterval = 300
        /// `null` keeps a scratch box's clone for its chat's lifetime.
        public var scratchRetentionSeconds: TimeInterval? = 3600
        public var maxConcurrentVMs: Int = 4
        public var queueTimeoutSeconds: TimeInterval = 180

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Policy()
            gateMode = try c.decodeIfPresent(WorkspaceGateMode.self, forKey: .gateMode)
                ?? defaults.gateMode
            defaultIdleTimeoutSeconds = try c.decodeIfPresent(
                TimeInterval.self, forKey: .defaultIdleTimeoutSeconds)
                ?? defaults.defaultIdleTimeoutSeconds
            doneReapGraceSeconds = try c.decodeIfPresent(
                TimeInterval.self, forKey: .doneReapGraceSeconds) ?? defaults.doneReapGraceSeconds
            // Present-and-null means "keep for the chat's lifetime"; absent means the default.
            if c.contains(.scratchRetentionSeconds) {
                scratchRetentionSeconds = try c.decodeIfPresent(
                    TimeInterval.self, forKey: .scratchRetentionSeconds)
            } else {
                scratchRetentionSeconds = defaults.scratchRetentionSeconds
            }
            maxConcurrentVMs = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentVMs)
                ?? defaults.maxConcurrentVMs
            queueTimeoutSeconds = try c.decodeIfPresent(
                TimeInterval.self, forKey: .queueTimeoutSeconds) ?? defaults.queueTimeoutSeconds
        }

        public var workspacePolicy: WorkspacePolicy {
            WorkspacePolicy(
                lifecycle: .init(
                    defaultIdleTimeout: defaultIdleTimeoutSeconds,
                    doneReapGrace: doneReapGraceSeconds,
                    scratchRetention: scratchRetentionSeconds),
                capacity: .init(maxConcurrentVMs: maxConcurrentVMs, queueTimeout: queueTimeoutSeconds),
                gate: WorkspaceGatePolicy(mode: gateMode))
        }
    }

    /// The SDK tool endpoint's identity and listeners.
    public struct ToolEndpoint: Codable, Sendable, Equatable {
        /// The MCP server name the host's tools live under (`mcp__<serverName>__<tool>`).
        public var serverName: String = "hydrangea"
        public var tokenEnvVar: String = "HYDRANGEA_MCP_TOKEN"
        public var loopbackHost: String = "127.0.0.1"
        /// The endpoint's Unix socket, inside `runtimeDirectory`.
        public var socketName: String = "tools.sock"

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = ToolEndpoint()
            serverName = try c.decodeIfPresent(String.self, forKey: .serverName)
                ?? defaults.serverName
            tokenEnvVar = try c.decodeIfPresent(String.self, forKey: .tokenEnvVar)
                ?? defaults.tokenEnvVar
            loopbackHost = try c.decodeIfPresent(String.self, forKey: .loopbackHost)
                ?? defaults.loopbackHost
            socketName = try c.decodeIfPresent(String.self, forKey: .socketName)
                ?? defaults.socketName
        }
    }

    /// The daemon's mesh node. Slice 1 starts it with no listeners unless some are named.
    public struct Node: Codable, Sendable, Equatable {
        /// The peer kind presence reports. The default is `headless`: a daemon is not a runner
        /// and holds no project keys or sessions of its own unless an operator says so. A runner
        /// box sets `"kind": "cloud"` explicitly. An install that already has an identity and no
        /// `kind` keeps `cloud` (``HydrangeadNodeKindResolution``), so taking this default never
        /// silently rewrites the kind its peers have pinned.
        public var kind: String = Node.defaultKind {
            didSet { kindIsExplicit = true }
        }
        /// The kind a daemon advertises when the configuration names none and the state
        /// directory holds no earlier identity.
        public static let defaultKind = PeerKind.headless.rawValue
        /// Whether the configuration set `kind` (the file named it, or code assigned it). Not
        /// part of the file: it tells the kind resolution an absent key from a configured one.
        public private(set) var kindIsExplicit: Bool = false
        public var transports: [ListenerTransport] = []
        public var inboundPairingPolicy: InboundPairingPolicy = .requireApproval
        public var traceEnabled: Bool = false
        /// The LAN listener's port, bound strictly: a busy port fails the LAN transport rather
        /// than moving to another, so peers find the daemon where they last saw it (node tenancy
        /// §3.11 "Ports"). `0` asks for an ephemeral port. Absent takes
        /// ``platformDefaultLANPort``: on Darwin a fixed port outside the app's channel-scoped set
        /// (43760-43764) and the tailnet's 43753, so a daemon beside the app never contends for
        /// the app's port; elsewhere today's channel-stable ladder (there is no app on Linux).
        public var lanPort: UInt16?
        /// The Bonjour instance name the LAN listener advertises (Darwin only; NIO advertises
        /// nothing). Absent takes `<host> (hydrangead)`, so the app and the daemon on one Mac
        /// show as two named services; peers match by key fingerprint either way.
        public var serviceName: String?

        /// The strict port a Darwin daemon binds when `lanPort` is absent.
        public static let darwinDefaultLANPort: UInt16 = 43_770

        public static var platformDefaultLANPort: UInt16? {
            #if canImport(Darwin)
            return darwinDefaultLANPort
            #else
            return nil
            #endif
        }

        public init() {}

        private enum CodingKeys: String, CodingKey {
            case kind, transports, inboundPairingPolicy, traceEnabled, lanPort, serviceName
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Node()
            if let configured = try c.decodeIfPresent(String.self, forKey: .kind) {
                kind = configured
                kindIsExplicit = true
            } else {
                kind = defaults.kind
                kindIsExplicit = false
            }
            transports = try c.decodeIfPresent([ListenerTransport].self, forKey: .transports)
                ?? defaults.transports
            inboundPairingPolicy = try c.decodeIfPresent(
                InboundPairingPolicy.self, forKey: .inboundPairingPolicy)
                ?? defaults.inboundPairingPolicy
            traceEnabled = try c.decodeIfPresent(Bool.self, forKey: .traceEnabled)
                ?? defaults.traceEnabled
            lanPort = try c.decodeIfPresent(UInt16.self, forKey: .lanPort)
            serviceName = try c.decodeIfPresent(String.self, forKey: .serviceName)
        }

        /// Writes `kind` only when it is explicit, so an encoded configuration decodes back to
        /// itself: an implicit kind stays implicit and the sticky resolution still applies.
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if kindIsExplicit { try c.encode(kind, forKey: .kind) }
            try c.encode(transports, forKey: .transports)
            try c.encode(inboundPairingPolicy, forKey: .inboundPairingPolicy)
            try c.encode(traceEnabled, forKey: .traceEnabled)
            try c.encodeIfPresent(lanPort, forKey: .lanPort)
            try c.encodeIfPresent(serviceName, forKey: .serviceName)
        }
    }

    /// Git children on a host shared with other Hydrangea processes (node tenancy §3.11 "Git").
    /// Every field is optional.
    public struct Git: Codable, Sendable, Equatable {
        /// `GitRunner.maxConcurrentSpawns`, the in-process gate's size.
        public static let defaultHostCapLimit = 6

        /// Share a host-wide cap on gated git children with every same-user Hydrangea process
        /// that uses the same directory (the app included, once it opts in). Absent is off, so a
        /// daemon under test never touches the user's slot directory; the agent-mode
        /// configuration `hydrangead install --user` writes turns it on.
        public var hostCap: Bool?
        /// How many gated git children all participants together may run. Each process keeps its
        /// own in-process gate as well, and a failed or slow cap falls back to it.
        public var hostCapLimit: Int = Git.defaultHostCapLimit
        /// The slot directory; absent takes `<home>/.hydrangea/run/git-slots`, the one the app
        /// uses.
        public var hostCapDirectory: String?

        public init(hostCap: Bool? = nil, hostCapLimit: Int = Git.defaultHostCapLimit,
                    hostCapDirectory: String? = nil) {
            self.hostCap = hostCap
            self.hostCapLimit = hostCapLimit
            self.hostCapDirectory = hostCapDirectory
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hostCap = try c.decodeIfPresent(Bool.self, forKey: .hostCap)
            hostCapLimit = try c.decodeIfPresent(Int.self, forKey: .hostCapLimit)
                ?? Git.defaultHostCapLimit
            hostCapDirectory = try c.decodeIfPresent(String.self, forKey: .hostCapDirectory)
        }

        /// Whether the host cap is on.
        public var hostCapEnabled: Bool { hostCap ?? false }
    }

    /// The local control socket (D1 slice 2).
    public struct Control: Codable, Sendable, Equatable {
        /// Groups (names or numeric ids) whose members may use the control socket besides the
        /// daemon's own user. Non-empty opens the runtime directory to the first group for traverse
        /// (0710) and the socket to it for read/write (0660); the peer-credential check is what
        /// admits a connection either way.
        public var allowedGroups: [String] = []
        /// Serve the slice-1 JSON-over-HTTP API (`hydrangead-control/v0`) on `control-v0.sock`, with
        /// filesystem auth only. Off by default; kept for one release, then removed.
        public var legacyV0: Bool = false

        public init(allowedGroups: [String] = [], legacyV0: Bool = false) {
            self.allowedGroups = allowedGroups
            self.legacyV0 = legacyV0
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            allowedGroups = try c.decodeIfPresent([String].self, forKey: .allowedGroups) ?? []
            legacyV0 = try c.decodeIfPresent(Bool.self, forKey: .legacyV0) ?? false
        }
    }

    /// Sessions a peer or the control socket starts.
    public struct Sessions: Codable, Sendable, Equatable {
        public static let defaultMaxUnavailable = 32
        public static let defaultEventBacklog = 2048

        /// The backend a peer's start runs on when its model names none.
        public var defaultBackend: BackendID = .claudeCode
        /// How many `unavailable` records (a start whose backend this host does not hold) the
        /// daemon keeps; past it the oldest are reaped, so a start loop cannot grow the table.
        public var maxUnavailable: Int = Sessions.defaultMaxUnavailable
        /// How many of a running session's most recent events the daemon keeps for control clients
        /// (`sessionEvents`); a client that falls further behind is told the cursor it resumes at.
        public var eventBacklog: Int = Sessions.defaultEventBacklog

        public init(
            defaultBackend: BackendID = .claudeCode,
            maxUnavailable: Int = Sessions.defaultMaxUnavailable,
            eventBacklog: Int = Sessions.defaultEventBacklog
        ) {
            self.defaultBackend = defaultBackend
            self.maxUnavailable = maxUnavailable
            self.eventBacklog = eventBacklog
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            defaultBackend = try c.decodeIfPresent(BackendID.self, forKey: .defaultBackend)
                ?? .claudeCode
            maxUnavailable = try c.decodeIfPresent(Int.self, forKey: .maxUnavailable)
                ?? Sessions.defaultMaxUnavailable
            eventBacklog = try c.decodeIfPresent(Int.self, forKey: .eventBacklog)
                ?? Sessions.defaultEventBacklog
        }
    }

    /// The agent plugins' host data: the values a plugin's backend needs from its host that the
    /// daemon does not know (D1 slice 4b). The daemon carries no product data, so this is all there
    /// is, and every field is optional.
    public struct Plugins: Codable, Sendable, Equatable {
        /// The catch-all ACP agent (backend id `acp`): its executable and argument string
        /// (shell-style quoting, handed to the process directly).
        public struct ACPAgentSettings: Codable, Sendable, Equatable {
            public var executable: String?
            public var arguments: String = ""

            public init(executable: String? = nil, arguments: String = "") {
                self.executable = executable
                self.arguments = arguments
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                executable = try c.decodeIfPresent(String.self, forKey: .executable)
                arguments = try c.decodeIfPresent(String.self, forKey: .arguments) ?? ""
            }
        }

        /// Executable (a name on `PATH` or an absolute path) per backend id (`claudeCode`, `codex`,
        /// `codexExec`, `grok`, `opencode`, `openclaw`, `hermes`, `cursorAgent`, `antigravity`, `acp`). A backend
        /// with no entry runs its plugin's default command.
        public var executables: [String: String] = [:]
        public var acp: ACPAgentSettings = ACPAgentSettings()

        public init(executables: [String: String] = [:], acp: ACPAgentSettings = ACPAgentSettings()) {
            self.executables = executables
            self.acp = acp
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            executables = try c.decodeIfPresent([String: String].self, forKey: .executables) ?? [:]
            acp = try c.decodeIfPresent(ACPAgentSettings.self, forKey: .acp) ?? ACPAgentSettings()
        }
    }

    /// How the daemon keeps provider logins fresh (D1 slice 5b). A login is refreshed through its
    /// plugin before a run when it is older than `refreshAfterSeconds`, and every
    /// `refreshCheckSeconds` for a daemon with no runs. Every field is optional.
    public struct Credentials: Codable, Sendable, Equatable {
        public static let defaultRefreshAfterSeconds: TimeInterval = 3600
        public static let defaultRefreshCheckSeconds: TimeInterval = 600

        public var refreshAfterSeconds: TimeInterval = Credentials.defaultRefreshAfterSeconds
        public var refreshCheckSeconds: TimeInterval = Credentials.defaultRefreshCheckSeconds
        /// A test knob: `scheme://host[:port]` that replaces the origin of every login and refresh
        /// request, so the daemon talks to a stand-in token server. Absent in production.
        public var endpointOverride: String?

        public init(
            refreshAfterSeconds: TimeInterval = Credentials.defaultRefreshAfterSeconds,
            refreshCheckSeconds: TimeInterval = Credentials.defaultRefreshCheckSeconds,
            endpointOverride: String? = nil
        ) {
            self.refreshAfterSeconds = refreshAfterSeconds
            self.refreshCheckSeconds = refreshCheckSeconds
            self.endpointOverride = endpointOverride
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            refreshAfterSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .refreshAfterSeconds)
                ?? Credentials.defaultRefreshAfterSeconds
            refreshCheckSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .refreshCheckSeconds)
                ?? Credentials.defaultRefreshCheckSeconds
            endpointOverride = try c.decodeIfPresent(String.self, forKey: .endpointOverride)
        }
    }

    /// What this daemon lends to other devices of the mesh (C5 workspace leases). Off by default: a
    /// daemon lends nothing until an operator names the classes, and a lent workspace runs only
    /// commands unless `servesRuns` also lets it host an agent. The classes are `WorkspaceClass`
    /// raw values (`sessionContainer`, `scratchContainer`, ...); `host` is never lendable, and a
    /// class this host has no provider for (any VM, or a container without the host-kernel rung)
    /// is not served. The section is optional and so is every field in it.
    public struct Leases: Codable, Sendable, Equatable {
        /// The classes lent. Empty: nothing is lent and no lease server is built.
        public var serve: [WorkspaceClass] = []
        /// The loopback port the guest's bridge forwards the control socket to for a run lease;
        /// nil takes `workspaces.controlBridgePort`.
        public var guestBridgePort: UInt16?
        /// Whether a lent container may host an agent run (the borrower's agent CLI runs in it; its
        /// tools and approvals stay on the borrower). Needs a non-empty `serve`.
        public var servesRuns: Bool = false

        public init(
            serve: [WorkspaceClass] = [], guestBridgePort: UInt16? = nil, servesRuns: Bool = false
        ) {
            self.serve = serve
            self.guestBridgePort = guestBridgePort
            self.servesRuns = servesRuns
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            serve = try c.decodeIfPresent([WorkspaceClass].self, forKey: .serve) ?? []
            guestBridgePort = try c.decodeIfPresent(UInt16.self, forKey: .guestBridgePort)
            servesRuns = try c.decodeIfPresent(Bool.self, forKey: .servesRuns) ?? false
            if serve.contains(.host) {
                throw HydrangeadConfigurationError.invalid(
                    "leases.serve", WorkspaceClass.host.rawValue)
            }
            if guestBridgePort == 0 {
                throw HydrangeadConfigurationError.invalid("leases.guestBridgePort", "0")
            }
        }
    }

    /// The host-kernel rung's knobs (D1 slice 3, C1 plan §4.3.1). All of them are inert on a host
    /// that stays on the shell-only rung; rung 2 needs uid 0 with `CAP_MAC_ADMIN`, so a daemon
    /// running as an ordinary user never acts on them.
    public struct Workspaces: Codable, Sendable, Equatable {
        public static let defaultCgroupParent = "/hydrangea.workspaces"

        /// Where the engine puts container cgroups (`<parent>/<container>/exec-<id>`), relative to
        /// the cgroup2 mount. It must be outside the daemon's own service cgroup and the kernel's
        /// writer cgroup, so no container process sits in the subtree the kernel trusts, and the
        /// service must be allowed to create cgroups under it (a top-level or delegated group).
        public var cgroupParent: String = Workspaces.defaultCgroupParent
        /// The cgroup this daemon's service runs in, as the host kernel was booted with
        /// `hydrangeaos_gate.writer=`. When set it must equal the kernel's (trimmed) value or
        /// rung 2 is refused with both spelled out; `null` skips the comparison (the kernel still
        /// checks the daemon's real cgroup).
        public var writerCgroup: String?
        public var cgroupMount: String = "/sys/fs/cgroup"
        /// The OCI runtime binary (`crun`), by name or absolute path.
        public var runtime: String = "crun"
        /// The image a container starts from unless its spec names another.
        public var image: String = "hydrangea-agent"
        /// Unpacked root filesystems by image name.
        public var rootfsDirectories: [String: String] = [:]
        /// Local OCI image layouts by image name, unpacked per manifest digest under
        /// `stateDirectory/workspaces/rootfs`.
        public var imageLayouts: [String: String] = [:]
        /// `host` (the default: the agent reaches model APIs directly and the daemon's endpoint
        /// arrives as a bind-mounted socket) or `none` (loopback only).
        public var network: String = "host"
        /// The guest side of the relayed control socket: where it appears in the container and the
        /// loopback port the image's bridge forwards to it. These are the image's ABI.
        public var controlSocketGuestPath: String = "/run/hydrangea/control.sock"
        public var controlBridgePort: UInt16 = 9099
        /// Test and chroot knob: the root every host fact (procfs, sysfs, securityfs) is read
        /// under. `/` is the real host.
        public var hostRoot: String = "/"

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Workspaces()
            cgroupParent = try c.decodeIfPresent(String.self, forKey: .cgroupParent)
                ?? defaults.cgroupParent
            writerCgroup = try c.decodeIfPresent(String.self, forKey: .writerCgroup)
            cgroupMount = try c.decodeIfPresent(String.self, forKey: .cgroupMount)
                ?? defaults.cgroupMount
            runtime = try c.decodeIfPresent(String.self, forKey: .runtime) ?? defaults.runtime
            image = try c.decodeIfPresent(String.self, forKey: .image) ?? defaults.image
            rootfsDirectories = try c.decodeIfPresent(
                [String: String].self, forKey: .rootfsDirectories) ?? [:]
            imageLayouts = try c.decodeIfPresent([String: String].self, forKey: .imageLayouts)
                ?? [:]
            network = try c.decodeIfPresent(String.self, forKey: .network) ?? defaults.network
            controlSocketGuestPath = try c.decodeIfPresent(
                String.self, forKey: .controlSocketGuestPath) ?? defaults.controlSocketGuestPath
            controlBridgePort = try c.decodeIfPresent(UInt16.self, forKey: .controlBridgePort)
                ?? defaults.controlBridgePort
            hostRoot = try c.decodeIfPresent(String.self, forKey: .hostRoot) ?? defaults.hostRoot
        }
    }

    public var version: Int
    public var hostName: String
    /// A stable host id; absent = generated once and kept in `stateDirectory/host-id`.
    public var hostID: String?
    /// Durable state: the node's store, the host id.
    public var stateDirectory: String
    /// Sockets (`control.sock`, the tool endpoint's socket). Created mode 0700.
    public var runtimeDirectory: String
    /// Where host-placed runs start.
    public var workdir: String
    public var naming: Naming
    public var policy: Policy
    public var toolEndpoint: ToolEndpoint
    public var node: Node
    public var control: Control
    public var sessions: Sessions
    public var workspaces: Workspaces
    public var plugins: Plugins
    public var credentials: Credentials
    public var leases: Leases
    public var git: Git

    public init(
        hostName: String = ProcessInfo.processInfo.hostName, hostID: String? = nil,
        stateDirectory: String = "/var/lib/hydrangead",
        runtimeDirectory: String = "/run/hydrangead", workdir: String? = nil,
        naming: Naming = Naming(), policy: Policy = Policy(),
        toolEndpoint: ToolEndpoint = ToolEndpoint(), node: Node = Node(),
        control: Control = Control(), sessions: Sessions = Sessions(),
        workspaces: Workspaces = Workspaces(), plugins: Plugins = Plugins(),
        credentials: Credentials = Credentials(), leases: Leases = Leases(),
        git: Git = Git()
    ) {
        self.git = git
        self.version = Self.currentVersion
        self.hostName = hostName
        self.hostID = hostID
        self.stateDirectory = stateDirectory
        self.runtimeDirectory = runtimeDirectory
        self.workdir = workdir ?? (stateDirectory as NSString).appendingPathComponent("work")
        self.naming = naming
        self.policy = policy
        self.toolEndpoint = toolEndpoint
        self.node = node
        self.control = control
        self.sessions = sessions
        self.workspaces = workspaces
        self.plugins = plugins
        self.credentials = credentials
        self.leases = leases
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw HydrangeadConfigurationError.unsupportedVersion(version)
        }
        let stateDirectory = try c.decodeIfPresent(String.self, forKey: .stateDirectory)
            ?? "/var/lib/hydrangead"
        self.init(
            hostName: try c.decodeIfPresent(String.self, forKey: .hostName)
                ?? ProcessInfo.processInfo.hostName,
            hostID: try c.decodeIfPresent(String.self, forKey: .hostID),
            stateDirectory: stateDirectory,
            runtimeDirectory: try c.decodeIfPresent(String.self, forKey: .runtimeDirectory)
                ?? "/run/hydrangead",
            workdir: try c.decodeIfPresent(String.self, forKey: .workdir),
            naming: try c.decodeIfPresent(Naming.self, forKey: .naming) ?? Naming(),
            policy: try c.decodeIfPresent(Policy.self, forKey: .policy) ?? Policy(),
            toolEndpoint: try c.decodeIfPresent(ToolEndpoint.self, forKey: .toolEndpoint)
                ?? ToolEndpoint(),
            node: try c.decodeIfPresent(Node.self, forKey: .node) ?? Node(),
            control: try c.decodeIfPresent(Control.self, forKey: .control) ?? Control(),
            sessions: try c.decodeIfPresent(Sessions.self, forKey: .sessions) ?? Sessions(),
            workspaces: try c.decodeIfPresent(Workspaces.self, forKey: .workspaces)
                ?? Workspaces(),
            plugins: try c.decodeIfPresent(Plugins.self, forKey: .plugins) ?? Plugins(),
            credentials: try c.decodeIfPresent(Credentials.self, forKey: .credentials)
                ?? Credentials(),
            leases: try c.decodeIfPresent(Leases.self, forKey: .leases) ?? Leases(),
            git: try c.decodeIfPresent(Git.self, forKey: .git) ?? Git())
        try validate()
    }

    /// Read and validate the file at `path`.
    public static func load(from path: String) throws -> HydrangeadConfiguration {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw HydrangeadConfigurationError.unreadable(path, String(describing: error))
        }
        do {
            return try JSONDecoder().decode(HydrangeadConfiguration.self, from: data)
        } catch let error as HydrangeadConfigurationError {
            throw error
        } catch {
            throw HydrangeadConfigurationError.malformed(path, String(describing: error))
        }
    }

    /// The rules a decoded file must meet.
    public func validate() throws {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        guard !naming.prefix.isEmpty, naming.prefix.allSatisfy(allowed.contains),
            !naming.prefix.hasSuffix("-")
        else { throw HydrangeadConfigurationError.invalid("naming.prefix", naming.prefix) }
        guard !toolEndpoint.serverName.isEmpty else {
            throw HydrangeadConfigurationError.invalid("toolEndpoint.serverName", "")
        }
        guard !toolEndpoint.tokenEnvVar.isEmpty else {
            throw HydrangeadConfigurationError.invalid("toolEndpoint.tokenEnvVar", "")
        }
        guard !toolEndpoint.socketName.contains("/"), !toolEndpoint.socketName.isEmpty else {
            throw HydrangeadConfigurationError.invalid(
                "toolEndpoint.socketName", toolEndpoint.socketName)
        }
        guard sessions.maxUnavailable >= 0 else {
            throw HydrangeadConfigurationError.invalid(
                "sessions.maxUnavailable", String(sessions.maxUnavailable))
        }
        guard sessions.eventBacklog >= 1 else {
            throw HydrangeadConfigurationError.invalid(
                "sessions.eventBacklog", String(sessions.eventBacklog))
        }
        guard credentials.refreshAfterSeconds > 0 else {
            throw HydrangeadConfigurationError.invalid(
                "credentials.refreshAfterSeconds", String(credentials.refreshAfterSeconds))
        }
        guard credentials.refreshCheckSeconds >= 1 else {
            throw HydrangeadConfigurationError.invalid(
                "credentials.refreshCheckSeconds", String(credentials.refreshCheckSeconds))
        }
        if let origin = credentials.endpointOverride,
            URLComponents(string: origin)?.host == nil
        {
            throw HydrangeadConfigurationError.invalid("credentials.endpointOverride", origin)
        }
        for (backend, executable) in plugins.executables
        where BackendID(rawValue: backend) == nil || executable.isEmpty {
            throw HydrangeadConfigurationError.invalid("plugins.executables", backend)
        }
        guard workspaces.cgroupParent.hasPrefix("/"), workspaces.cgroupParent != "/" else {
            throw HydrangeadConfigurationError.invalid(
                "workspaces.cgroupParent", workspaces.cgroupParent)
        }
        if let writer = workspaces.writerCgroup, !writer.hasPrefix("/") || writer == "/" {
            throw HydrangeadConfigurationError.invalid("workspaces.writerCgroup", writer)
        }
        guard ["host", "none"].contains(workspaces.network) else {
            throw HydrangeadConfigurationError.invalid("workspaces.network", workspaces.network)
        }
        guard !workspaces.image.isEmpty, !workspaces.runtime.isEmpty,
            workspaces.controlSocketGuestPath.hasPrefix("/"), workspaces.controlBridgePort != 0
        else {
            throw HydrangeadConfigurationError.invalid(
                "workspaces", "image, runtime, controlSocketGuestPath and controlBridgePort")
        }
        if let name = node.serviceName,
            name.isEmpty || name.utf8.count > Self.maxBonjourInstanceNameBytes
        {
            throw HydrangeadConfigurationError.invalid("node.serviceName", name)
        }
        // Tenancy rule T3-15: a pin becomes a Mac only when a person says so. A daemon that is a Mac
        // and also auto-approves would hand every device it auto-approved to every Mac as a member
        // Mac, so the two settings are refused together. Either one alone is fine.
        if PeerKind(rawValue: node.kind) == .mac, node.inboundPairingPolicy == .autoApprove {
            throw HydrangeadConfigurationError.invalid(
                "node.inboundPairingPolicy",
                "autoApprove (not allowed with node.kind 'mac': a Mac that approves pairings by "
                    + "itself would make every device it approved a member of every Mac; change "
                    + "node.inboundPairingPolicy to 'requireApproval' to keep kind mac, or change "
                    + "node.kind to 'cloud' or 'headless' to keep auto-approve)")
        }
        guard git.hostCapLimit >= 1 else {
            throw HydrangeadConfigurationError.invalid("git.hostCapLimit", String(git.hostCapLimit))
        }
        if let directory = git.hostCapDirectory, !directory.hasPrefix("/") {
            throw HydrangeadConfigurationError.invalid("git.hostCapDirectory", directory)
        }
    }

    // MARK: Same-machine coexistence (node tenancy §3.11, wave T0)

    /// DNS-SD instance names are at most 63 bytes of UTF-8.
    public static let maxBonjourInstanceNameBytes = 63

    /// The Bonjour instance name for a host: its first DNS label and ` (hydrangead)`, the label
    /// cut at a character boundary so the whole fits in 63 bytes.
    public static func defaultServiceName(hostName: String) -> String {
        let suffix = " (hydrangead)"
        let label = hostName.split(separator: ".", omittingEmptySubsequences: true).first
            .map(String.init) ?? "hydrangead"
        var kept = ""
        for character in label {
            let next = kept + String(character)
            guard next.utf8.count + suffix.utf8.count <= maxBonjourInstanceNameBytes else { break }
            kept = next
        }
        return (kept.isEmpty ? "hydrangead" : kept) + suffix
    }

    /// The instance name this daemon advertises.
    public var serviceName: String {
        node.serviceName ?? Self.defaultServiceName(hostName: hostName)
    }

    /// The LAN port the node binds strictly, the platform default applied; nil keeps the
    /// channel-stable ladder.
    public var lanPort: UInt16? { node.lanPort ?? Node.platformDefaultLANPort }

    /// The node's LAN listener: the strict port and, on Darwin, the Bonjour instance name. Nil
    /// (Linux with neither set) keeps the listener's defaults exactly as before T0.
    public var lanListenerConfiguration: LANListenerConfiguration? {
        #if canImport(Darwin)
        let name: String? = serviceName
        #else
        let name: String? = nil
        #endif
        guard lanPort != nil || name != nil else { return nil }
        return LANListenerConfiguration(port: lanPort, serviceName: name)
    }

    /// The longest Unix socket path the platform binds: `sun_path` is 104 bytes on Darwin and
    /// 108 on Linux, one of which is the terminating NUL.
    public static var maxSocketPathBytes: Int {
        #if canImport(Darwin)
        return 103
        #else
        return 107
        #endif
    }

    /// Every socket this configuration binds whose path is too long for `sun_path`, spelled out
    /// (§3.11 "Sockets"). The daemon refuses to start with any, and `--check` lists them.
    public var socketPathProblems: [String] {
        var sockets = [("control socket", controlSocketPath), ("tool endpoint", toolSocketPath)]
        if control.legacyV0 { sockets.append(("v0 control socket", legacyControlSocketPath)) }
        return sockets.compactMap { name, path in
            let bytes = path.utf8.count
            guard bytes > Self.maxSocketPathBytes else { return nil }
            return "\(name) \(path) is \(bytes) bytes, longer than this platform's "
                + "\(Self.maxSocketPathBytes)-byte limit; choose a shorter runtimeDirectory"
        }
    }

    /// The host git cap's slot directory, or nil when the cap is off.
    public var hostGitCapDirectory: URL? {
        guard git.hostCapEnabled else { return nil }
        if let directory = git.hostCapDirectory {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hydrangea/run/git-slots", isDirectory: true)
    }

    /// Where the host-kernel engine keeps bundles, rootfs clones and the OCI runtime's state.
    public var workspacesStateRoot: String {
        (stateDirectory as NSString).appendingPathComponent("workspaces")
    }

    /// The tool endpoint's Unix socket.
    public var toolSocketPath: String {
        (runtimeDirectory as NSString).appendingPathComponent(toolEndpoint.socketName)
    }

    /// The daemon's local control socket (API v1).
    public var controlSocketPath: String {
        (runtimeDirectory as NSString).appendingPathComponent("control.sock")
    }

    /// The slice-1 API's socket, served only with `control.legacyV0`.
    public var legacyControlSocketPath: String {
        (runtimeDirectory as NSString).appendingPathComponent("control-v0.sock")
    }

    /// The secrets directory of the node's rooted persistence (the `hydrangea/` subtree of the
    /// store root): 0600 files in a 0700 directory, one per account. The daemon's credential port
    /// reads its provider keys from here.
    public var secretsDirectory: URL {
        HydrangeaPersistencePaths(durabilityStoreRoot: nodeStoreRoot).hydrangeaRoot
            .appendingPathComponent("secrets", isDirectory: true)
    }

    /// Where the daemon keeps its session table and each session's complete event transcript (the
    /// `hydrangea/` subtree of the node's store root), so sessions survive a restart.
    /// `sessions.eventBacklog` bounds only the in-memory ring. 0600 files in a 0700 directory.
    public var sessionsDirectory: URL {
        HydrangeaPersistencePaths(durabilityStoreRoot: nodeStoreRoot).hydrangeaRoot
            .appendingPathComponent("sessions", isDirectory: true)
    }

    /// The node's durable store.
    public var nodeStoreRoot: URL {
        URL(fileURLWithPath: stateDirectory, isDirectory: true)
            .appendingPathComponent("node", isDirectory: true)
    }
}

public enum HydrangeadConfigurationError: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadable(String, String)
    case malformed(String, String)
    case unsupportedVersion(Int)
    case invalid(String, String)

    public var description: String {
        switch self {
        case .unreadable(let path, let why): return "cannot read \(path): \(why)"
        case .malformed(let path, let why): return "\(path) is not a valid configuration: \(why)"
        case .unsupportedVersion(let version):
            return "configuration version \(version) is not supported (expected \(HydrangeadConfiguration.currentVersion))"
        case .invalid(let field, let value): return "invalid \(field): \"\(value)\""
        }
    }
}

// MARK: Node kind resolution (node tenancy wave T2, the sticky kind)

/// The kind a daemon advertises, and why. The default is `headless`; an install that already
/// has a node identity and names no `node.kind` keeps `cloud`, so a box that ran an earlier
/// build (which declared `cloud` by default) is not silently re-kinded when it takes this one:
/// every peer would rewrite its pin to `headless` and stop dialing, sending keys or dispatching
/// to it.
///
/// - `configured`: the configuration names `node.kind`.
/// - `default`: a fresh install, no `node.kind`: `headless`.
/// - `kept from existing identity`: no `node.kind`, and either `<stateDirectory>/node-kind`
///   holds `cloud` (a build that wrote it advertised cloud) or the node's identity already exists
///   from before that file did.
///
/// The identity is the node's host identity secret, the rooted persistence's 0600 file
/// `<stateDirectory>/node/hydrangea/secrets/<host identity account>`, created by the node's
/// persistence coordinator when the node is built. Resolution reads it and never creates it, and
/// the daemon resolves before it builds the node, so a brand-new state directory cannot be taken
/// for an existing identity.
public struct HydrangeadNodeKindResolution: Sendable, Equatable {
    public enum Source: String, Sendable, Equatable {
        case configured
        case defaulted = "default"
        case keptFromExistingIdentity = "kept from existing identity"
    }

    /// The kind to advertise (a `PeerKind` raw value).
    public let kind: String
    public let source: Source

    public init(kind: String, source: Source) {
        self.kind = kind
        self.source = source
    }

    /// The sticky rule decided it: the kind is implicit and was kept from an earlier install.
    public var keptFromExistingIdentity: Bool { source == .keptFromExistingIdentity }

    /// The secret account of the host identity (the rooted secret store names its file by it).
    static let identityAccount = HostIdentityStore.account

    /// The file the advertised kind is recorded in.
    public static func kindFilePath(stateDirectory: String) -> String {
        (stateDirectory as NSString).appendingPathComponent("node-kind")
    }

    /// The node's host identity secret under the daemon's rooted persistence.
    public static func identityFilePath(stateDirectory: String) -> String {
        URL(fileURLWithPath: stateDirectory, isDirectory: true)
            .appendingPathComponent("node", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
            .appendingPathComponent("secrets", isDirectory: true)
            .appendingPathComponent(identityAccount).path
    }

    /// Resolve the kind for `configuration`. Pure: reads two files, writes nothing.
    public static func resolve(
        _ configuration: HydrangeadConfiguration, fileManager: FileManager = .default
    ) -> HydrangeadNodeKindResolution {
        if configuration.node.kindIsExplicit {
            return HydrangeadNodeKindResolution(kind: configuration.node.kind, source: .configured)
        }
        let stateDirectory = configuration.stateDirectory
        let recorded = (try? String(
            contentsOfFile: kindFilePath(stateDirectory: stateDirectory), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kept: Bool
        if let recorded, !recorded.isEmpty {
            kept = recorded == PeerKind.cloud.rawValue
        } else {
            // No record: an identity from before the record existed is an install that ran an
            // earlier build, which advertised `cloud`.
            kept = fileManager.fileExists(
                atPath: identityFilePath(stateDirectory: stateDirectory))
        }
        if kept {
            return HydrangeadNodeKindResolution(
                kind: PeerKind.cloud.rawValue, source: .keptFromExistingIdentity)
        }
        return HydrangeadNodeKindResolution(kind: configuration.node.kind, source: .defaulted)
    }

    /// Record the advertised kind in `<stateDirectory>/node-kind`: a temporary file made 0600 and
    /// renamed over the target, so a reader sees the old or the new content and no one else can
    /// read or write it.
    public func record(stateDirectory: String, fileManager: FileManager = .default) throws {
        let path = Self.kindFilePath(stateDirectory: stateDirectory)
        let temporary = path + ".tmp-\(UUID().uuidString.prefix(8))"
        guard fileManager.createFile(
            atPath: temporary, contents: Data((kind + "\n").utf8),
            attributes: [.posixPermissions: 0o600])
        else {
            throw HydrangeadStartError.nodeKindNotRecorded(path, "cannot create \(temporary)")
        }
        if rename(temporary, path) != 0 {
            let reason = String(cString: strerror(errno))
            try? fileManager.removeItem(atPath: temporary)
            throw HydrangeadStartError.nodeKindNotRecorded(path, reason)
        }
    }

    /// The log lines `start()` writes: always the kind and its source, and a second line when the
    /// sticky rule applied.
    public var startLogLines: [String] {
        var lines = ["hydrangead: node kind \(kind) (\(source.rawValue))"]
        if keptFromExistingIdentity {
            lines.append(
                "hydrangead: node.kind absent; keeping cloud from an existing identity "
                    + "(set node.kind explicitly)")
        }
        return lines
    }

    /// The `--check` text: `kind headless (default)`, `kind cloud (configured)` or
    /// `kind cloud (kept from existing identity)`.
    public var checkDescription: String { "kind \(kind) (\(source.rawValue))" }

    /// The `--check` warning for an implicit kind kept from an existing identity; nil otherwise.
    public var checkWarning: String? {
        guard keptFromExistingIdentity else { return nil }
        return "WARNING: node.kind is not set; cloud is kept from an existing identity; "
            + "set node.kind explicitly (\"node\": { \"kind\": \"cloud\" }) so this does not "
            + "depend on files in the state directory."
    }
}

extension HydrangeadConfiguration {
    /// This configuration with the resolved kind applied, as the node is built from.
    public func applying(_ resolution: HydrangeadNodeKindResolution) -> HydrangeadConfiguration {
        var copy = self
        copy.node.kind = resolution.kind
        return copy
    }
}
