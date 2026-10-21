import Foundation

// Cross-host workspace leases (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1–§2, platform plan C5).
//
// Lease traffic is not a `ClientMsg`/`HostMsg` kind. It rides one live view per borrower→grantor
// connection under the SDK namespace ``WorkspaceLeaseChannel/namespace``: the borrower's commands
// are `viewInput` bodies (``WorkspaceLeaseInput``) at control scope, and the grantor's answers are
// `viewFrames` bodies (``WorkspaceLeaseEvent``). Exec output travels as `append` frames whose body
// is a ``LeaseExecOutputHeader`` and whose `blob` holds the bytes; a `replace` frame with the same
// header re-sends the grantor's ring from the borrower's last acknowledged offset after a resync.
// A producer never sees the mux's credit acks, so the borrower acknowledges output positions with
// its own ``LeaseChannelAck`` input, which doubles as its liveness.
//
// The protocol-abi corpus is untouched by all of this; these payloads are pinned by their own
// corpus, `hydrangea/fixtures/workspace-lease/v1/`. Every payload follows the additive rule: a
// defaulted value is encoded only when it differs from its default, an optional only when set, and
// the reason vocabularies are raw strings that decode an unknown value as itself.

/// The lease channel's constants.
public enum WorkspaceLeaseChannel {
    /// The live-view namespace. `org.hydrangea.` is reserved for SDK views (C5 decision 11), so a
    /// host's own live-view delegate never sees this one.
    public static let namespace = "org.hydrangea.workspace.lease"
    /// The payload shapes this build speaks, sent in the open's params.
    public static let currentVersion = 1
    /// The lowest peer scope the channel serves: inputs from a lower-scope peer are dropped.
    public static let scopeFloor: DeviceScope = .control
}

/// The `viewOpen.params` of a lease channel.
public struct WorkspaceLeaseChannelParams: Sendable, Codable, Hashable {
    public let channelVersion: Int

    public init(channelVersion: Int = WorkspaceLeaseChannel.currentVersion) {
        self.channelVersion = channelVersion
    }
}

// MARK: - The portable request

/// A user inside a guest, by number.
public struct WorkspaceLeaseUser: Sendable, Codable, Hashable {
    public let uid: Int
    public let gid: Int

    public init(uid: Int, gid: Int) {
        self.uid = uid
        self.gid = gid
    }
}

/// The session checkout a leased workspace mounts: the grantor follows the session's lane and
/// mounts its checkout at `guestPath`, the owner's absolute worktree path.
public struct WorkspaceLeaseWorktree: Sendable, Codable, Hashable {
    public let sessionID: SessionID
    public let projectUUID: UUID
    public let guestPath: String

    public init(sessionID: SessionID, projectUUID: UUID, guestPath: String) {
        self.sessionID = sessionID
        self.projectUUID = projectUUID
        self.guestPath = guestPath
    }
}

/// What a borrower asks for. It names no host path, because none would exist on the grantor: the
/// grantor's host resolves it into a real workspace with its own image cache, storage and mounts.
public struct WorkspaceLeaseSpec: Sendable, Codable, Hashable {
    /// A workspace class raw value (`sessionContainer`, `scratchContainer`, `linuxVM`, `macOSVM`).
    /// A class the grantor does not serve, `host` included, is refused `unsupportedClass`.
    public let workspaceClass: String
    /// Acceptable guest architectures, in preference order.
    public let architectures: [String]
    /// Whether an emulated architecture is acceptable. Encoded only when true.
    public let allowsEmulation: Bool
    /// The workspace's logical name, the same across leases so a warm guest is reused.
    public let logicalName: String
    /// A container image or VM base reference; nil asks for the grantor's default for the class.
    public let image: String?
    public let cpus: Int?
    public let memoryGiB: Int?
    public let diskGiB: Int?
    /// The default working directory, a guest path.
    public let workdir: String?
    /// Encoded only when non-empty.
    public let env: [String: String]
    public let guestUser: WorkspaceLeaseUser?
    public let worktree: WorkspaceLeaseWorktree?

    public init(
        workspaceClass: String, architectures: [String], allowsEmulation: Bool = false,
        logicalName: String, image: String? = nil, cpus: Int? = nil, memoryGiB: Int? = nil,
        diskGiB: Int? = nil, workdir: String? = nil, env: [String: String] = [:],
        guestUser: WorkspaceLeaseUser? = nil, worktree: WorkspaceLeaseWorktree? = nil
    ) {
        self.workspaceClass = workspaceClass
        self.architectures = architectures
        self.allowsEmulation = allowsEmulation
        self.logicalName = logicalName
        self.image = image
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
        self.workdir = workdir
        self.env = env
        self.guestUser = guestUser
        self.worktree = worktree
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceClass, architectures, allowsEmulation, logicalName, image, cpus, memoryGiB
        case diskGiB, workdir, env, guestUser, worktree
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workspaceClass = try c.decode(String.self, forKey: .workspaceClass)
        architectures = try c.decodeIfPresent([String].self, forKey: .architectures) ?? []
        allowsEmulation = try c.decodeIfPresent(Bool.self, forKey: .allowsEmulation) ?? false
        logicalName = try c.decode(String.self, forKey: .logicalName)
        image = try c.decodeIfPresent(String.self, forKey: .image)
        cpus = try c.decodeIfPresent(Int.self, forKey: .cpus)
        memoryGiB = try c.decodeIfPresent(Int.self, forKey: .memoryGiB)
        diskGiB = try c.decodeIfPresent(Int.self, forKey: .diskGiB)
        workdir = try c.decodeIfPresent(String.self, forKey: .workdir)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        guestUser = try c.decodeIfPresent(WorkspaceLeaseUser.self, forKey: .guestUser)
        worktree = try c.decodeIfPresent(WorkspaceLeaseWorktree.self, forKey: .worktree)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(workspaceClass, forKey: .workspaceClass)
        try c.encode(architectures, forKey: .architectures)
        if allowsEmulation { try c.encode(true, forKey: .allowsEmulation) }
        try c.encode(logicalName, forKey: .logicalName)
        try c.encodeIfPresent(image, forKey: .image)
        try c.encodeIfPresent(cpus, forKey: .cpus)
        try c.encodeIfPresent(memoryGiB, forKey: .memoryGiB)
        try c.encodeIfPresent(diskGiB, forKey: .diskGiB)
        try c.encodeIfPresent(workdir, forKey: .workdir)
        if !env.isEmpty { try c.encode(env, forKey: .env) }
        try c.encodeIfPresent(guestUser, forKey: .guestUser)
        try c.encodeIfPresent(worktree, forKey: .worktree)
    }
}

// MARK: - Borrower → grantor

/// A new owner asking to take over a fenced lease's warm guest (C5 decision 6).
public struct WorkspaceLeaseAdoption: Sendable, Codable, Hashable {
    public let priorLeaseID: UUID

    public init(priorLeaseID: UUID) { self.priorLeaseID = priorLeaseID }
}

/// Ask for a lease. `leaseID` is the borrower's choice, so an offer re-sent after a reconnect is
/// idempotent: the grantor answers it with the grant it already made.
public struct WorkspaceLeaseOffer: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let sessionID: SessionID
    /// The owner's session fence stamp. The grantor folds it into its own fence store, refuses an
    /// offer below a stamp it already holds, and revokes older leases when a newer one arrives.
    public let ownerGeneration: UInt64?
    /// The session's lock identity, which the grantor's gate projection keys on.
    public let lockIdentity: String?
    public let spec: WorkspaceLeaseSpec
    /// The owner's gate mode raw value (`off`, `observe`, `enforce`). The grantor may only tighten it.
    public let gateMode: String?
    public let adopt: WorkspaceLeaseAdoption?

    public init(
        leaseID: UUID, sessionID: SessionID, ownerGeneration: UInt64?, lockIdentity: String? = nil,
        spec: WorkspaceLeaseSpec, gateMode: String? = nil, adopt: WorkspaceLeaseAdoption? = nil
    ) {
        self.leaseID = leaseID
        self.sessionID = sessionID
        self.ownerGeneration = ownerGeneration
        self.lockIdentity = lockIdentity
        self.spec = spec
        self.gateMode = gateMode
        self.adopt = adopt
    }
}

/// Run one command in a granted workspace.
public struct LeaseExecRequest: Sendable, Codable, Hashable {
    /// P11 backend run; nil leaves the ordinary exec byte streams untouched.
    public let run: LeaseRunRequest?
    public let leaseID: UUID
    /// The borrower's choice, unique within the lease; a re-sent request with a known id is a no-op.
    public let execID: UUID
    /// `argv[0]` is the executable.
    public let argv: [String]
    /// Encoded only when non-empty.
    public let env: [String: String]
    public let workdir: String
    public let user: WorkspaceLeaseUser?
    public let memoryLimitBytes: UInt64?
    /// Whether the command's stdin is closed from the start; otherwise ``LeaseExecStdin`` feeds it.
    /// Encoded only when true.
    public let stdinClosed: Bool
    /// The owner's session-lane cursor when the tool call started: the grantor runs the command once
    /// its checkout has applied this op (bounded by the exec barrier). Nil runs at once.
    public let laneOpSeq: UInt64?

    public init(
        leaseID: UUID, execID: UUID, argv: [String], env: [String: String] = [:], workdir: String,
        user: WorkspaceLeaseUser? = nil, memoryLimitBytes: UInt64? = nil, stdinClosed: Bool = false,
        laneOpSeq: UInt64? = nil, run: LeaseRunRequest? = nil
    ) {
        self.run = run
        self.leaseID = leaseID
        self.execID = execID
        self.argv = argv
        self.env = env
        self.workdir = workdir
        self.user = user
        self.memoryLimitBytes = memoryLimitBytes
        self.stdinClosed = stdinClosed
        self.laneOpSeq = laneOpSeq
    }

    private enum CodingKeys: String, CodingKey {
        case leaseID, execID, argv, env, workdir, user, memoryLimitBytes, stdinClosed, laneOpSeq, run
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leaseID = try c.decode(UUID.self, forKey: .leaseID)
        execID = try c.decode(UUID.self, forKey: .execID)
        run = try c.decodeIfPresent(LeaseRunRequest.self, forKey: .run)
        argv = try c.decode([String].self, forKey: .argv)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        workdir = try c.decode(String.self, forKey: .workdir)
        user = try c.decodeIfPresent(WorkspaceLeaseUser.self, forKey: .user)
        memoryLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryLimitBytes)
        stdinClosed = try c.decodeIfPresent(Bool.self, forKey: .stdinClosed) ?? false
        laneOpSeq = try c.decodeIfPresent(UInt64.self, forKey: .laneOpSeq)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(leaseID, forKey: .leaseID)
        try c.encode(execID, forKey: .execID)
        try c.encodeIfPresent(run, forKey: .run)
        try c.encode(argv, forKey: .argv)
        if !env.isEmpty { try c.encode(env, forKey: .env) }
        try c.encode(workdir, forKey: .workdir)
        try c.encodeIfPresent(user, forKey: .user)
        try c.encodeIfPresent(memoryLimitBytes, forKey: .memoryLimitBytes)
        if stdinClosed { try c.encode(true, forKey: .stdinClosed) }
        try c.encodeIfPresent(laneOpSeq, forKey: .laneOpSeq)
    }
}

/// Bytes for a running command's stdin, carried in the input's `blob`. `offset` is where they
/// start in the stdin stream, so a re-sent chunk is recognized. `eof` closes stdin after them;
/// encoded only when true.
public struct LeaseExecStdin: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    public let offset: UInt64
    public let eof: Bool

    public init(leaseID: UUID, execID: UUID, offset: UInt64, eof: Bool = false) {
        self.leaseID = leaseID
        self.execID = execID
        self.offset = offset
        self.eof = eof
    }

    private enum CodingKeys: String, CodingKey { case leaseID, execID, offset, eof }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leaseID = try c.decode(UUID.self, forKey: .leaseID)
        execID = try c.decode(UUID.self, forKey: .execID)
        offset = try c.decode(UInt64.self, forKey: .offset)
        eof = try c.decodeIfPresent(Bool.self, forKey: .eof) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(leaseID, forKey: .leaseID)
        try c.encode(execID, forKey: .execID)
        try c.encode(offset, forKey: .offset)
        if eof { try c.encode(true, forKey: .eof) }
    }
}

/// Deliver a POSIX signal to a running command (an interrupted tool call sends `SIGTERM`).
public struct LeaseExecSignal: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    public let signal: Int32

    public init(leaseID: UUID, execID: UUID, signal: Int32) {
        self.leaseID = leaseID
        self.execID = execID
        self.signal = signal
    }
}

/// Drop the lease. Idempotent: releasing an unknown or ended lease is not an error.
public struct WorkspaceLeaseRelease: Sendable, Codable, Hashable {
    public let leaseID: UUID

    public init(leaseID: UUID) { self.leaseID = leaseID }
}

/// How much of one command's output the borrower holds, as stream lengths.
public struct LeaseOutputPosition: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    public let stdout: UInt64
    public let stderr: UInt64

    public init(leaseID: UUID, execID: UUID, stdout: UInt64, stderr: UInt64) {
        self.leaseID = leaseID
        self.execID = execID
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// How far the owner ingested a lease's trace ring (C5 §8.16): every ring event with `seq` at or
/// below `through` is in the owner's trace (or deliberately dropped there), so the grantor may
/// discard it.
public struct LeaseTracePosition: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let through: UInt64

    public init(leaseID: UUID, through: UInt64) {
        self.leaseID = leaseID
        self.through = through
    }
}

/// The borrower's acknowledgement, and its liveness. A live-view producer never sees the mux's
/// credit acks, so the borrower reports what it holds itself: the grantor frees its output ring up
/// to these positions and resends from them after a resync. Sent at least every heartbeat interval
/// while the channel is open; an ack with no positions is the idle keepalive. `outputs` and `trace`
/// are encoded only when non-empty.
public struct LeaseChannelAck: Sendable, Codable, Hashable {
    public let outputs: [LeaseOutputPosition]
    /// The trace ring positions the owner ingested (C5 §8.16): the grantor discards what they
    /// cover. Additive.
    public let trace: [LeaseTracePosition]

    public init(outputs: [LeaseOutputPosition] = [], trace: [LeaseTracePosition] = []) {
        self.outputs = outputs
        self.trace = trace
    }

    private enum CodingKeys: String, CodingKey { case outputs, trace }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outputs = try c.decodeIfPresent([LeaseOutputPosition].self, forKey: .outputs) ?? []
        trace = try c.decodeIfPresent([LeaseTracePosition].self, forKey: .trace) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !outputs.isEmpty { try c.encode(outputs, forKey: .outputs) }
        if !trace.isEmpty { try c.encode(trace, forKey: .trace) }
    }
}

// MARK: - Grantor → borrower

/// The wire form of the grantor's local workspace lease. Its keys are exactly the local lease's
/// `Codable` keys, so the borrower takes the grantor's hold verbatim: `id`, `owner`,
/// `ownerGeneration`, `generation` and `physicalName` mean on the borrower what they mean on the
/// grantor, and `id` is the lease id on every host.
public struct WorkspaceLeaseHold: Sendable, Codable, Hashable {
    /// The workspace's logical identity: its name and class raw value.
    public struct Workspace: Sendable, Codable, Hashable {
        public let name: String
        public let workspaceClass: String

        public init(name: String, workspaceClass: String) {
            self.name = name
            self.workspaceClass = workspaceClass
        }
    }

    public let id: UUID
    public let workspace: Workspace
    public let physicalName: String
    /// The grantor engine's generation for the workspace.
    public let generation: UInt64
    public let owner: SessionID
    public let ownerGeneration: UInt64?
    /// `run` or `pin`.
    public let kind: String
    public let acquiredAt: Date

    public init(
        id: UUID, workspace: Workspace, physicalName: String, generation: UInt64, owner: SessionID,
        ownerGeneration: UInt64?, kind: String, acquiredAt: Date
    ) {
        self.id = id
        self.workspace = workspace
        self.physicalName = physicalName
        self.generation = generation
        self.owner = owner
        self.ownerGeneration = ownerGeneration
        self.kind = kind
        self.acquiredAt = acquiredAt
    }
}

/// A lease granted: the grantor's hold plus where it lives.
public struct WorkspaceLeaseGrant: Sendable, Codable, Hashable {
    public let hold: WorkspaceLeaseHold
    public let grantorDeviceID: String
    public let borrowerDeviceID: String
    /// The grantor node's boot instance: a restart ends every lease, and a frame from another
    /// epoch is refused. It is also the channel's live-view epoch.
    public let grantorEpoch: String
    /// What the guest runs at (`arm64`, `x86_64`).
    public let architecture: String
    /// Encoded only when true.
    public let emulated: Bool
    /// The owner's worktree path as the guest mounts it; nil without a worktree.
    public let guestWorktreePath: String?
    public let grantedAt: Date
    /// An adoption (C5 §8.16): the fenced lease's undelivered trace ring follows the grant as
    /// `trace` events whose ring positions end at this one, so the new owner knows when the
    /// evidence is whole (B7's redo reads it). Nil for a grant with nothing owed. Additive.
    public let traceThrough: UInt64?

    public var leaseID: UUID { hold.id }

    public init(
        hold: WorkspaceLeaseHold, grantorDeviceID: String, borrowerDeviceID: String,
        grantorEpoch: String, architecture: String, emulated: Bool = false,
        guestWorktreePath: String? = nil, grantedAt: Date, traceThrough: UInt64? = nil
    ) {
        self.hold = hold
        self.grantorDeviceID = grantorDeviceID
        self.borrowerDeviceID = borrowerDeviceID
        self.grantorEpoch = grantorEpoch
        self.architecture = architecture
        self.emulated = emulated
        self.guestWorktreePath = guestWorktreePath
        self.grantedAt = grantedAt
        self.traceThrough = traceThrough
    }

    private enum CodingKeys: String, CodingKey {
        case hold, grantorDeviceID, borrowerDeviceID, grantorEpoch, architecture, emulated
        case guestWorktreePath, grantedAt, traceThrough
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hold = try c.decode(WorkspaceLeaseHold.self, forKey: .hold)
        grantorDeviceID = try c.decode(String.self, forKey: .grantorDeviceID)
        borrowerDeviceID = try c.decode(String.self, forKey: .borrowerDeviceID)
        grantorEpoch = try c.decode(String.self, forKey: .grantorEpoch)
        architecture = try c.decode(String.self, forKey: .architecture)
        emulated = try c.decodeIfPresent(Bool.self, forKey: .emulated) ?? false
        guestWorktreePath = try c.decodeIfPresent(String.self, forKey: .guestWorktreePath)
        grantedAt = try c.decode(Date.self, forKey: .grantedAt)
        traceThrough = try c.decodeIfPresent(UInt64.self, forKey: .traceThrough)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hold, forKey: .hold)
        try c.encode(grantorDeviceID, forKey: .grantorDeviceID)
        try c.encode(borrowerDeviceID, forKey: .borrowerDeviceID)
        try c.encode(grantorEpoch, forKey: .grantorEpoch)
        try c.encode(architecture, forKey: .architecture)
        if emulated { try c.encode(true, forKey: .emulated) }
        try c.encodeIfPresent(guestWorktreePath, forKey: .guestWorktreePath)
        try c.encode(grantedAt, forKey: .grantedAt)
        try c.encodeIfPresent(traceThrough, forKey: .traceThrough)
    }
}

/// Why a grantor refused an offer. Raw string: an unknown reason decodes as itself, and a borrower
/// treats any refusal the same way, by trying the next candidate.
public struct WorkspaceLeaseRefusal: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The class is at its cap here and nothing idle can be reclaimed. There is no queue.
    public static let capacity = Self(rawValue: "capacity")
    /// The offer's owner generation is below a stamp the grantor already holds for the session.
    public static let fenced = Self(rawValue: "fenced")
    /// This host does not serve the class to this borrower (the per-class opt-in, or the trust tier).
    public static let servingDisabled = Self(rawValue: "servingDisabled")
    /// The class is not served here at all, or is not leasable (`host`).
    public static let unsupportedClass = Self(rawValue: "unsupportedClass")
    /// No acceptable architecture, natively or (when allowed) emulated.
    public static let unsupportedArchitecture = Self(rawValue: "unsupportedArchitecture")
    /// The grantor does not hold the project, or cannot open its lane key.
    public static let projectNotHeld = Self(rawValue: "projectNotHeld")
    /// The lane needs a direct path and there is none.
    public static let noDirectPath = Self(rawValue: "noDirectPath")
    /// The grantor is leaving the mesh.
    public static let departing = Self(rawValue: "departing")
    /// The adoption names a lease that is gone or past its grace.
    public static let adoptionExpired = Self(rawValue: "adoptionExpired")
    /// The grantor could not bring the workspace up.
    public static let workspaceFailed = Self(rawValue: "workspaceFailed")
    /// The lease id is already in use by another borrower or session, or names an ended lease.
    public static let duplicateLease = Self(rawValue: "duplicateLease")

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// An offer refused.
public struct WorkspaceLeaseRefused: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let reason: WorkspaceLeaseRefusal
    /// Diagnostic text, never shown as a decision.
    public let detail: String?

    public init(leaseID: UUID, reason: WorkspaceLeaseRefusal, detail: String? = nil) {
        self.leaseID = leaseID
        self.reason = reason
        self.detail = detail
    }
}

/// Why a grantor ended a lease it had granted. Raw string: an unknown reason decodes as itself and
/// ends the lease all the same.
public struct WorkspaceLeaseEndReason: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A newer owner generation was observed for the session; running commands were killed.
    public static let fenced = Self(rawValue: "fenced")
    /// The grantor is leaving the mesh (sent at the next exec boundary).
    public static let departing = Self(rawValue: "departing")
    /// The grantor stopped serving the class.
    public static let servingDisabled = Self(rawValue: "servingDisabled")
    /// The grantor lost the project's key, so the lane can no longer be opened.
    public static let projectKeyLost = Self(rawValue: "projectKeyLost")
    /// Local demand took back an idle lease. Never sent while a command runs.
    public static let capacityReclaimed = Self(rawValue: "capacityReclaimed")
    /// The borrower was silent past the orphan grace.
    public static let orphaned = Self(rawValue: "orphaned")
    /// The guest crashed or the engine restarted.
    public static let workspaceLost = Self(rawValue: "workspaceLost")
    /// The grantor restarted; sent by its reaper for leases of an earlier epoch.
    public static let grantorRestarted = Self(rawValue: "grantorRestarted")
    /// The borrower released it (the answer to ``WorkspaceLeaseRelease``).
    public static let released = Self(rawValue: "released")

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// A lease ended by the grantor.
public struct WorkspaceLeaseEnd: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let reason: WorkspaceLeaseEndReason
    public let detail: String?

    public init(leaseID: UUID, reason: WorkspaceLeaseEndReason, detail: String? = nil) {
        self.leaseID = leaseID
        self.reason = reason
        self.detail = detail
    }
}

/// Which output stream a frame carries. Raw string; an unknown stream decodes as itself.
public struct LeaseExecStream: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let stdout = Self(rawValue: "stdout")
    public static let stderr = Self(rawValue: "stderr")

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// The body of an output frame; the bytes are the frame's `blob`. `offset` is where they start in
/// the stream, so the borrower deduplicates a resent range and detects a gap.
public struct LeaseExecOutputHeader: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    public let stream: LeaseExecStream
    public let offset: UInt64

    public init(leaseID: UUID, execID: UUID, stream: LeaseExecStream, offset: UInt64) {
        self.leaseID = leaseID
        self.execID = execID
        self.stream = stream
        self.offset = offset
    }
}

/// A command finished. Sent only after every output byte (the lengths say how many) and, with a
/// worktree, only after the write-back fence for this command was applied on the owner.
public struct LeaseExecExit: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    /// The exit status; nil when the command was killed by a signal or never started.
    public let exitCode: Int32?
    public let signal: Int32?
    /// The final length of each stream, so the borrower knows its copy is whole.
    public let stdoutLength: UInt64
    public let stderrLength: UInt64
    /// The write-back lane op the owner applies before reporting the exit; nil with no write-back.
    public let writeBackOpSeq: UInt64?
    /// The write-back did not land within the wait (no direct path). Encoded only when true.
    public let writeBackPending: Bool
    /// Paths whose write-back parked on a conflicting owner edit. Encoded only when non-empty.
    public let parkedPaths: [String]
    /// Why the command never started; nil for a command that ran.
    public let failure: String?

    public init(
        leaseID: UUID, execID: UUID, exitCode: Int32?, signal: Int32? = nil, stdoutLength: UInt64,
        stderrLength: UInt64, writeBackOpSeq: UInt64? = nil, writeBackPending: Bool = false,
        parkedPaths: [String] = [], failure: String? = nil
    ) {
        self.leaseID = leaseID
        self.execID = execID
        self.exitCode = exitCode
        self.signal = signal
        self.stdoutLength = stdoutLength
        self.stderrLength = stderrLength
        self.writeBackOpSeq = writeBackOpSeq
        self.writeBackPending = writeBackPending
        self.parkedPaths = parkedPaths
        self.failure = failure
    }

    private enum CodingKeys: String, CodingKey {
        case leaseID, execID, exitCode, signal, stdoutLength, stderrLength, writeBackOpSeq
        case writeBackPending, parkedPaths, failure
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leaseID = try c.decode(UUID.self, forKey: .leaseID)
        execID = try c.decode(UUID.self, forKey: .execID)
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode)
        signal = try c.decodeIfPresent(Int32.self, forKey: .signal)
        stdoutLength = try c.decodeIfPresent(UInt64.self, forKey: .stdoutLength) ?? 0
        stderrLength = try c.decodeIfPresent(UInt64.self, forKey: .stderrLength) ?? 0
        writeBackOpSeq = try c.decodeIfPresent(UInt64.self, forKey: .writeBackOpSeq)
        writeBackPending = try c.decodeIfPresent(Bool.self, forKey: .writeBackPending) ?? false
        parkedPaths = try c.decodeIfPresent([String].self, forKey: .parkedPaths) ?? []
        failure = try c.decodeIfPresent(String.self, forKey: .failure)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(leaseID, forKey: .leaseID)
        try c.encode(execID, forKey: .execID)
        try c.encodeIfPresent(exitCode, forKey: .exitCode)
        try c.encodeIfPresent(signal, forKey: .signal)
        try c.encode(stdoutLength, forKey: .stdoutLength)
        try c.encode(stderrLength, forKey: .stderrLength)
        try c.encodeIfPresent(writeBackOpSeq, forKey: .writeBackOpSeq)
        if writeBackPending { try c.encode(true, forKey: .writeBackPending) }
        if !parkedPaths.isEmpty { try c.encode(parkedPaths, forKey: .parkedPaths) }
        try c.encodeIfPresent(failure, forKey: .failure)
    }
}

/// The grantor's idle keepalive on a channel: its epoch and the leases it still holds for this
/// borrower. A lease the borrower holds but the heartbeat omits has ended.
public struct LeaseHeartbeat: Sendable, Codable, Hashable {
    public let grantorEpoch: String
    public let leaseIDs: [UUID]
    /// The grantor's causal stamps for the leases' write-back lanes (C5 P9). Present, even empty,
    /// only from a grantor that stamps: the owner then moves a write-back baseline past one of its
    /// own edits only once the stamp covering that edit says the guest's earlier writes are in.
    /// Nil (the key absent) from a grantor that does not, and the owner keeps the older rule.
    public let writeBackCausal: [LeaseWriteBackCausal]?
    /// How much stdin the grantor holds of each running command (C5 §8.19): the borrower frees what
    /// it kept up to there and sends the rest again, which is how stdin lost with a dropped
    /// connection arrives. Nil (the key absent) when no command is running or from a grantor that
    /// does not report it; additive.
    public let stdin: [LeaseStdinPosition]?

    public init(
        grantorEpoch: String, leaseIDs: [UUID], writeBackCausal: [LeaseWriteBackCausal]? = nil,
        stdin: [LeaseStdinPosition]? = nil
    ) {
        self.grantorEpoch = grantorEpoch
        self.leaseIDs = leaseIDs
        self.writeBackCausal = writeBackCausal
        self.stdin = stdin
    }

    private enum CodingKeys: String, CodingKey { case grantorEpoch, leaseIDs, writeBackCausal, stdin }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantorEpoch = try c.decode(String.self, forKey: .grantorEpoch)
        leaseIDs = try c.decode([UUID].self, forKey: .leaseIDs)
        writeBackCausal = try c.decodeIfPresent([LeaseWriteBackCausal].self, forKey: .writeBackCausal)
        stdin = try c.decodeIfPresent([LeaseStdinPosition].self, forKey: .stdin)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(grantorEpoch, forKey: .grantorEpoch)
        try c.encode(leaseIDs, forKey: .leaseIDs)
        try c.encodeIfPresent(writeBackCausal, forKey: .writeBackCausal)
        if let stdin, !stdin.isEmpty { try c.encode(stdin, forKey: .stdin) }
    }
}

/// How much of a running command's stdin the grantor has applied (C5 §8.19): `offset` bytes, in
/// order from the first, and whether it has closed the command's stdin.
public struct LeaseStdinPosition: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let execID: UUID
    public let offset: UInt64
    public let closed: Bool

    public init(leaseID: UUID, execID: UUID, offset: UInt64, closed: Bool = false) {
        self.leaseID = leaseID
        self.execID = execID
        self.offset = offset
        self.closed = closed
    }

    private enum CodingKeys: String, CodingKey { case leaseID, execID, offset, closed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leaseID = try c.decode(UUID.self, forKey: .leaseID)
        execID = try c.decode(UUID.self, forKey: .execID)
        offset = try c.decode(UInt64.self, forKey: .offset)
        closed = try c.decodeIfPresent(Bool.self, forKey: .closed) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(leaseID, forKey: .leaseID)
        try c.encode(execID, forKey: .execID)
        try c.encode(offset, forKey: .offset)
        if closed { try c.encode(true, forKey: .closed) }
    }
}

/// One causal stamp on a lease's write-back lane (C5 P9): when the grantor's checkout had applied
/// the owner's session lane through `forward`, its write-back lane stood at `writeBack`, so every
/// guest write that predates that state is at or below `writeBack`. The write-back lane's frames
/// and the owner's forward acks travel on different connections and can arrive in either order;
/// the owner uses the stamp, not the arrival order, to decide that a guest write was based on one
/// of its own edits (and so applies) rather than concurrent with it (and so parks).
public struct LeaseWriteBackCausal: Sendable, Codable, Hashable {
    public let leaseID: UUID
    /// The owner's session-lane position the grantor's checkout had applied.
    public let forward: LaneCursor
    /// The lease's write-back lane position after the guest's writes up to that moment.
    public let writeBack: LaneCursor

    public init(leaseID: UUID, forward: LaneCursor, writeBack: LaneCursor) {
        self.leaseID = leaseID
        self.forward = forward
        self.writeBack = writeBack
    }
}

/// Trace events a leased guest produced, attributed to the lease's owner; the owner ingests them
/// into its own trace under its fence. `ownerGeneration` is the lease's, so an owner drops a batch
/// for a generation that is not its own.
///
/// The grantor numbers the events of a lease's trace ring in each event's `seq` (from 1, with
/// `generation` 0: the owner's producer assigns the real position when it records them), so a batch
/// is a contiguous run the owner deduplicates and acknowledges by `seq` (`LeaseChannelAck.trace`).
/// A ring that overflowed leads with an explicit `gap` event standing for what it dropped: a lost
/// event is never silent (C5 §8.16).
public struct LeaseTraceBatch: Sendable, Codable, Hashable {
    public let leaseID: UUID
    public let ownerGeneration: UInt64?
    public let events: [HydrangeaTraceEvent]

    public init(leaseID: UUID, ownerGeneration: UInt64?, events: [HydrangeaTraceEvent]) {
        self.leaseID = leaseID
        self.ownerGeneration = ownerGeneration
        self.events = events
    }
}

// MARK: - The two envelopes

private enum WorkspaceLeaseTypeKey: String, CodingKey { case type }

/// One borrower command: a `viewInput` body. The `type` key sits beside the payload's own keys.
public enum WorkspaceLeaseInput: Sendable, Codable, Hashable {
    case offer(WorkspaceLeaseOffer)
    case exec(LeaseExecRequest)
    /// Stdin bytes ride the input's `blob`.
    case stdin(LeaseExecStdin)
    case signal(LeaseExecSignal)
    case release(WorkspaceLeaseRelease)
    /// Output positions and liveness, for the whole channel.
    case ack(LeaseChannelAck)
    /// A newer borrower's command, kept verbatim (`type` included). The grantor ignores it.
    case unknown(type: String, raw: JSONValue)

    public var type: String {
        switch self {
        case .offer: "offer"
        case .exec: "exec"
        case .stdin: "stdin"
        case .signal: "signal"
        case .release: "release"
        case .ack: "ack"
        case .unknown(let type, _): type
        }
    }

    /// The lease the command addresses; nil for a channel-wide ack and an unknown command.
    public var leaseID: UUID? {
        switch self {
        case .offer(let offer): offer.leaseID
        case .exec(let exec): exec.leaseID
        case .stdin(let stdin): stdin.leaseID
        case .signal(let signal): signal.leaseID
        case .release(let release): release.leaseID
        case .ack, .unknown: nil
        }
    }

    public init(from decoder: Decoder) throws {
        let type = try decoder.container(keyedBy: WorkspaceLeaseTypeKey.self)
            .decode(String.self, forKey: .type)
        switch type {
        case "offer": self = .offer(try WorkspaceLeaseOffer(from: decoder))
        case "exec": self = .exec(try LeaseExecRequest(from: decoder))
        case "stdin": self = .stdin(try LeaseExecStdin(from: decoder))
        case "signal": self = .signal(try LeaseExecSignal(from: decoder))
        case "release": self = .release(try WorkspaceLeaseRelease(from: decoder))
        case "ack": self = .ack(try LeaseChannelAck(from: decoder))
        default: self = .unknown(type: type, raw: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .offer(let payload): try payload.encode(to: encoder)
        case .exec(let payload): try payload.encode(to: encoder)
        case .stdin(let payload): try payload.encode(to: encoder)
        case .signal(let payload): try payload.encode(to: encoder)
        case .release(let payload): try payload.encode(to: encoder)
        case .ack(let payload): try payload.encode(to: encoder)
        case .unknown(_, let raw):
            try raw.encode(to: encoder)
            return
        }
        var c = encoder.container(keyedBy: WorkspaceLeaseTypeKey.self)
        try c.encode(type, forKey: .type)
    }

    /// The command as a `viewInput` body.
    public func body() throws -> JSONValue { try WorkspaceLeaseBody.encode(self) }

    /// Read a `viewInput` body.
    public init(body: JSONValue) throws { self = try body.decoded(as: Self.self) }
}

/// One grantor answer: a `viewFrames` body. The `type` key sits beside the payload's own keys.
public enum WorkspaceLeaseEvent: Sendable, Codable, Hashable {
    case grant(WorkspaceLeaseGrant)
    case refused(WorkspaceLeaseRefused)
    /// Output bytes ride the frame's `blob`.
    case output(LeaseExecOutputHeader)
    case exit(LeaseExecExit)
    case heartbeat(LeaseHeartbeat)
    case trace(LeaseTraceBatch)
    case revoked(WorkspaceLeaseEnd)
    /// A newer grantor's event, kept verbatim (`type` included). The borrower ignores it.
    case unknown(type: String, raw: JSONValue)

    public var type: String {
        switch self {
        case .grant: "grant"
        case .refused: "refuse"
        case .output: "output"
        case .exit: "exit"
        case .heartbeat: "heartbeat"
        case .trace: "trace"
        case .revoked: "revoke"
        case .unknown(let type, _): type
        }
    }

    /// The lease the event concerns; nil for a heartbeat (channel-wide) and an unknown event.
    public var leaseID: UUID? {
        switch self {
        case .grant(let grant): grant.leaseID
        case .refused(let refused): refused.leaseID
        case .output(let output): output.leaseID
        case .exit(let exit): exit.leaseID
        case .trace(let trace): trace.leaseID
        case .revoked(let end): end.leaseID
        case .heartbeat, .unknown: nil
        }
    }

    /// The frame mode the event travels in. Output is view state the mux may discard under
    /// overflow, which the producer answers with a `replace` from the acknowledged offset; every
    /// other event is never coalesced or dropped.
    public var frameMode: LiveViewFrameMode {
        if case .output = self { return .append }
        return .event
    }

    public init(from decoder: Decoder) throws {
        let type = try decoder.container(keyedBy: WorkspaceLeaseTypeKey.self)
            .decode(String.self, forKey: .type)
        switch type {
        case "grant": self = .grant(try WorkspaceLeaseGrant(from: decoder))
        case "refuse": self = .refused(try WorkspaceLeaseRefused(from: decoder))
        case "output": self = .output(try LeaseExecOutputHeader(from: decoder))
        case "exit": self = .exit(try LeaseExecExit(from: decoder))
        case "heartbeat": self = .heartbeat(try LeaseHeartbeat(from: decoder))
        case "trace": self = .trace(try LeaseTraceBatch(from: decoder))
        case "revoke": self = .revoked(try WorkspaceLeaseEnd(from: decoder))
        default: self = .unknown(type: type, raw: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .grant(let payload): try payload.encode(to: encoder)
        case .refused(let payload): try payload.encode(to: encoder)
        case .output(let payload): try payload.encode(to: encoder)
        case .exit(let payload): try payload.encode(to: encoder)
        case .heartbeat(let payload): try payload.encode(to: encoder)
        case .trace(let payload): try payload.encode(to: encoder)
        case .revoked(let payload): try payload.encode(to: encoder)
        case .unknown(_, let raw):
            try raw.encode(to: encoder)
            return
        }
        var c = encoder.container(keyedBy: WorkspaceLeaseTypeKey.self)
        try c.encode(type, forKey: .type)
    }

    /// The event as a `viewFrames` body.
    public func body() throws -> JSONValue { try WorkspaceLeaseBody.encode(self) }

    /// Read a `viewFrames` body.
    public init(body: JSONValue) throws { self = try body.decoded(as: Self.self) }
}

/// The one bridge from a payload to a live-view body: the pinned `ProtocolJSON` encoding, parsed.
enum WorkspaceLeaseBody {
    static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONValue(parsing: ProtocolJSON.encode(value))
    }
}

/// Portable backend data. Owner identity and generation come only from the admitted lease.
public struct LeaseRunRequest: Sendable, Codable, Hashable {
    public let backend: String
    public let specification: JSONValue
    public init(backend: String, specification: JSONValue) {
        self.backend = backend
        self.specification = specification
    }
}
