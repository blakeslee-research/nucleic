import Foundation
import HydrangeaProtocol

/// Who an exec is for. It replaces the env-sniffing the app's engine does today (the session id it
/// reads from the child env to bind a kernel-gate subject, and the spawn-attempt key the spawn
/// diagnostics read): attribution is a typed field, never an environment convention (C1 plan §1.5).
public struct WorkspaceExecAttribution: Sendable, Hashable, Codable {
    public let sessionID: SessionID
    /// The backend's spawn attempt this exec belongs to, for spawn-phase diagnostics.
    public let spawnAttemptID: String?

    public init(sessionID: SessionID, spawnAttemptID: String? = nil) {
        self.sessionID = sessionID
        self.spawnAttemptID = spawnAttemptID
    }
}

/// The phases an engine reports while it starts an exec, for spawn diagnostics (the app's watchdog
/// subscribes through the exec adapter).
public enum WorkspaceExecPhase: String, Sendable, Hashable, Codable {
    /// Waiting for the workspace (or a lifecycle barrier) before the exec can be created.
    case reserving
    /// Opening the exec's channel into the guest.
    case dialing
    /// The process is running.
    case started
}

/// One process to run inside a workspace.
public struct WorkspaceExec: Sendable {
    /// `argv[0]` is the executable.
    public var argv: [String]
    public var env: [String: String]
    public var workdir: String
    /// `nil` = the workspace's default user for its class.
    public var user: WorkspaceUser?
    /// Per-exec memory cap (the shared control containers' per-session cap).
    public var memoryLimitBytes: UInt64?
    public var stdin: StdinMode
    /// Who the exec is for. `nil` marks a maintenance exec (seeding, probes): it is never bound to
    /// a session's gate subject or attributed in the trace.
    public var attribution: WorkspaceExecAttribution?
    /// Called as the engine passes each phase; engines call it on no particular executor.
    public var onPhase: (@Sendable (WorkspaceExecPhase) -> Void)?

    public init(
        argv: [String], env: [String: String] = [:], workdir: String, user: WorkspaceUser? = nil,
        memoryLimitBytes: UInt64? = nil, stdin: StdinMode = .pipe,
        attribution: WorkspaceExecAttribution? = nil,
        onPhase: (@Sendable (WorkspaceExecPhase) -> Void)? = nil
    ) {
        self.argv = argv
        self.env = env
        self.workdir = workdir
        self.user = user
        self.memoryLimitBytes = memoryLimitBytes
        self.stdin = stdin
        self.attribution = attribution
        self.onPhase = onPhase
    }

    /// A maintenance exec: no attribution, so no gate binding and no trace attribution.
    public static func maintenance(
        argv: [String], env: [String: String] = [:], workdir: String = "/",
        user: WorkspaceUser? = nil
    ) -> WorkspaceExec {
        WorkspaceExec(argv: argv, env: env, workdir: workdir, user: user, stdin: .closed)
    }

    /// Whether this exec is bound to a session (gate subject, trace attribution).
    public var isAttributed: Bool { attribution != nil }
}
