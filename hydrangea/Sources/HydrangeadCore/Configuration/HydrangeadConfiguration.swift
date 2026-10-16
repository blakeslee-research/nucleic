import Foundation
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
///   "node": { "kind": "cloud", "transports": [], "inboundPairingPolicy": "requireApproval" },
///   "control": { "allowedGroups": ["hydrangead"], "legacyV0": false },
///   "sessions": { "defaultBackend": "claudeCode" }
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
        /// The peer kind presence reports (`cloud` for an always-on server).
        public var kind: String = PeerKind.cloud.rawValue
        public var transports: [ListenerTransport] = []
        public var inboundPairingPolicy: InboundPairingPolicy = .requireApproval
        public var traceEnabled: Bool = false

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Node()
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? defaults.kind
            transports = try c.decodeIfPresent([ListenerTransport].self, forKey: .transports)
                ?? defaults.transports
            inboundPairingPolicy = try c.decodeIfPresent(
                InboundPairingPolicy.self, forKey: .inboundPairingPolicy)
                ?? defaults.inboundPairingPolicy
            traceEnabled = try c.decodeIfPresent(Bool.self, forKey: .traceEnabled)
                ?? defaults.traceEnabled
        }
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
        /// The backend a peer's start runs on when its model names none.
        public var defaultBackend: BackendID = .claudeCode

        public init(defaultBackend: BackendID = .claudeCode) {
            self.defaultBackend = defaultBackend
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            defaultBackend = try c.decodeIfPresent(BackendID.self, forKey: .defaultBackend)
                ?? .claudeCode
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

    public init(
        hostName: String = ProcessInfo.processInfo.hostName, hostID: String? = nil,
        stateDirectory: String = "/var/lib/hydrangead",
        runtimeDirectory: String = "/run/hydrangead", workdir: String? = nil,
        naming: Naming = Naming(), policy: Policy = Policy(),
        toolEndpoint: ToolEndpoint = ToolEndpoint(), node: Node = Node(),
        control: Control = Control(), sessions: Sessions = Sessions()
    ) {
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
            sessions: try c.decodeIfPresent(Sessions.self, forKey: .sessions) ?? Sessions())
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
