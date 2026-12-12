import Foundation

// The trace event model (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1). One event is one
// `ProtocolJSON` line (sorted keys, nil optionals omitted); a segment's first line carries the
// `traceFormat`, events do not (§1.3). Every `type` tag and every enum raw value below is a frozen
// spelling: never rename one. New kinds, fields and enum values are additive and need no format bump,
// because a reader keeps an unknown body verbatim and an unknown enum value as `.unknown(raw)`.

/// One recorded fact about a session: a common header, an attribution block, a typed body.
public struct HydrangeaTraceEvent: Sendable, Hashable, Codable {
    /// Per (session, generation), from 1, assigned by the producer. With `generation` it is the order.
    public let seq: UInt64
    /// The session's owner generation when recorded; 0 is a legacy import.
    public let generation: UInt64
    /// Host-observed wall clock, ms since 1970. Display only, never order.
    public let atMs: UInt64
    public let sessionID: SessionID
    public let attribution: HydrangeaTraceAttribution
    public let body: HydrangeaTraceBody

    public init(
        seq: UInt64, generation: UInt64, atMs: UInt64, sessionID: SessionID,
        attribution: HydrangeaTraceAttribution, body: HydrangeaTraceBody
    ) {
        self.seq = seq
        self.generation = generation
        self.atMs = atMs
        self.sessionID = sessionID
        self.attribution = attribution
        self.body = body
    }

    /// Stable across hosts and replicas.
    public var id: String { "g\(generation).\(seq)" }

    public var cursor: HydrangeaTraceCursor {
        HydrangeaTraceCursor(generation: generation, seq: seq)
    }

    /// This event with a different sequence position (the producer stamps events it is handed).
    public func sequenced(seq: UInt64, generation: UInt64) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: atMs, sessionID: sessionID,
            attribution: attribution, body: body)
    }

    public func with(body: HydrangeaTraceBody) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: atMs, sessionID: sessionID,
            attribution: attribution, body: body)
    }

    public func with(attribution: HydrangeaTraceAttribution) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: atMs, sessionID: sessionID,
            attribution: attribution, body: body)
    }

    /// The one-line encoding a journal and a segment carry (no trailing newline).
    public func encodedLine() throws -> Data {
        try ProtocolJSON.encode(self)
    }
}

/// `(generation, seq)`: the trace's order, and a query's paging cursor.
public struct HydrangeaTraceCursor: Sendable, Hashable, Codable, Comparable {
    public let generation: UInt64
    public let seq: UInt64

    public init(generation: UInt64, seq: UInt64) {
        self.generation = generation
        self.seq = seq
    }

    public static func < (lhs: HydrangeaTraceCursor, rhs: HydrangeaTraceCursor) -> Bool {
        (lhs.generation, lhs.seq) < (rhs.generation, rhs.seq)
    }
}

// MARK: - Attribution (§1.2, §2)

/// Who and when an event belongs to.
public struct HydrangeaTraceAttribution: Sendable, Hashable, Codable {
    public enum Source: String, Sendable, Hashable, CaseIterable {
        case kernel, shell, agent, resolver, broker, ingest, legacy
    }

    /// On kernel-gated bodies only.
    public enum Verdict: String, Sendable, Hashable, CaseIterable {
        case observed, wouldDeny, denied
    }

    /// The host's turn index (`AgentStepCheckpoint.TurnPosition.turnIndex`).
    public let turn: Int?
    public let step: HydrangeaTraceStepRef
    /// Device ID of the host that observed the event (the owner at that time).
    public let host: String
    public let environment: HydrangeaTraceEnvironmentRef
    public let subject: HydrangeaTraceSubject?
    public let process: HydrangeaTraceProcess?
    public let source: HydrangeaTraceOpen<Source>
    /// The guest kernel `seq` (unique per container VM generation) or the shell batch order.
    public let sourceSeq: UInt64?
    /// The container VM generation `sourceSeq` belongs to.
    public let sourceGeneration: String?
    public let coverage: HydrangeaTraceCoverage
    public let verdict: HydrangeaTraceOpen<Verdict>?

    public init(
        turn: Int?, step: HydrangeaTraceStepRef, host: String,
        environment: HydrangeaTraceEnvironmentRef, subject: HydrangeaTraceSubject? = nil,
        process: HydrangeaTraceProcess? = nil, source: HydrangeaTraceOpen<Source>,
        sourceSeq: UInt64? = nil, sourceGeneration: String? = nil,
        coverage: HydrangeaTraceCoverage, verdict: HydrangeaTraceOpen<Verdict>? = nil
    ) {
        self.turn = turn
        self.step = step
        self.host = host
        self.environment = environment
        self.subject = subject
        self.process = process
        self.source = source
        self.sourceSeq = sourceSeq
        self.sourceGeneration = sourceGeneration
        self.coverage = coverage
        self.verdict = verdict
    }

    public func with(turn: Int?, step: HydrangeaTraceStepRef) -> HydrangeaTraceAttribution {
        HydrangeaTraceAttribution(
            turn: turn, step: step, host: host, environment: environment, subject: subject,
            process: process, source: source, sourceSeq: sourceSeq,
            sourceGeneration: sourceGeneration, coverage: coverage, verdict: verdict)
    }
}

/// Where in the session's step clock an event fell (§2.2).
public struct HydrangeaTraceStepRef: Sendable, Hashable, Codable {
    public enum Phase: String, Sendable, Hashable, CaseIterable {
        /// Inside a step (or charged to one: `late`, `overlaps`).
        case inStep
        /// In a turn, before its first step: the turn's preamble.
        case beforeFirstStep
        /// In a turn, after step `after` closed and before the next one started.
        case betweenSteps
        /// Outside any turn: background processes, the user's own commands, maintenance.
        case outsideTurn
        /// Not placed (a legacy import).
        case unknown
    }

    /// How the placement was made.
    public enum Basis: String, Sendable, Hashable, CaseIterable {
        /// The event's shell process was first seen in this step (rule 1).
        case shellLineage
        /// The step was open when the event arrived (rules 2 and 3).
        case window
        /// No step was open, but one had closed within the late grace (rule 4).
        case late
        /// No step: phase says where the event fell (rule 5).
        case none
        /// A legacy import: never placed.
        case legacy
    }

    /// Which signals the session's step clock was running on (§2.1). B7 accepts only `a4`.
    public enum Clock: String, Sendable, Hashable, CaseIterable {
        /// A4 `stepStarted`/`stepCompleted` markers.
        case a4
        /// Tool-call start and result, numbered as A4 numbers steps.
        case toolCall
    }

    /// The step, 0-based per turn; nil when the event belongs to no single step.
    public let index: Int?
    public let phase: HydrangeaTraceOpen<Phase>
    public let basis: HydrangeaTraceOpen<Basis>
    public let clock: HydrangeaTraceOpen<Clock>?
    /// Every step open when the event arrived, when there was more than one; each is charged.
    public let overlaps: [Int]?
    /// `betweenSteps`: the step that closed last.
    public let after: Int?

    public init(
        index: Int?, phase: HydrangeaTraceOpen<Phase>, basis: HydrangeaTraceOpen<Basis>,
        clock: HydrangeaTraceOpen<Clock>? = nil, overlaps: [Int]? = nil, after: Int? = nil
    ) {
        self.index = index
        self.phase = phase
        self.basis = basis
        self.clock = clock
        self.overlaps = overlaps
        self.after = after
    }

    public static let legacy = HydrangeaTraceStepRef(
        index: nil, phase: .known(.unknown), basis: .known(.legacy))

    /// Whether this placement charges the event to step `step`.
    public func charges(_ step: Int) -> Bool {
        index == step || (overlaps?.contains(step) ?? false)
    }
}

/// The environment that observed an event. `id` is stable; a container's is its logical name.
public struct HydrangeaTraceEnvironmentRef: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case container, linuxVM, macVM, host, runner, wsl
    }

    public let kind: HydrangeaTraceOpen<Kind>
    public let id: String

    public init(kind: HydrangeaTraceOpen<Kind>, id: String) {
        self.kind = kind
        self.id = id
    }

    public init(_ kind: Kind, id: String) {
        self.init(kind: .known(kind), id: id)
    }
}

/// The kernel gate subject an event was reported under (§2.3).
public struct HydrangeaTraceSubject: Sendable, Hashable, Codable {
    public enum Precision: String, Sendable, Hashable, CaseIterable {
        /// The subject maps to exactly this session.
        case exact
        /// The subject is a lock identity shared by more than one session (§2.4).
        case lockIdentity
    }

    public let id: UInt64
    public let cgroup: UInt64?
    public let precision: HydrangeaTraceOpen<Precision>
    /// The exec the cgroup belongs to, from vminitd's binding report (G1, §2.3). Absent for a
    /// whole-container binding and when no report preceded the event. Additive: encoded only when set.
    public let execID: String?

    public init(
        id: UInt64, cgroup: UInt64? = nil, precision: HydrangeaTraceOpen<Precision>,
        execID: String? = nil
    ) {
        self.id = id
        self.cgroup = cgroup
        self.precision = precision
        self.execID = execID
    }
}

/// The process an event came from (§2.5).
public struct HydrangeaTraceProcess: Sendable, Hashable, Codable {
    public enum Role: String, Sendable, Hashable, CaseIterable {
        /// The backend CLI's own process: its model traffic and transcript writes.
        case agentRuntime
        case tool
        case unknown
    }

    public let pid: UInt32?
    public let comm: String?
    public let role: HydrangeaTraceOpen<Role>

    public init(pid: UInt32? = nil, comm: String? = nil, role: HydrangeaTraceOpen<Role>) {
        self.pid = pid
        self.comm = comm
        self.role = role
    }
}

// MARK: - Bodies (§1.2)

/// The typed body. Encodes as one object with a frozen `type` tag beside the payload's own fields.
public enum HydrangeaTraceBody: Sendable, Hashable, Codable {
    case agentStep(HydrangeaTraceAgentStep)
    case shellCommand(HydrangeaTraceShellCommand)
    case shellActivity(HydrangeaTraceShellActivity)
    case processExec(HydrangeaTraceProcessExec)
    case fileWrite(HydrangeaTraceFileWrite)
    case networkConnect(HydrangeaTraceNetworkConnect)
    case credentialRead(HydrangeaTraceCredentialRead)
    case environment(HydrangeaTraceEnvironment)
    case gap(HydrangeaTraceGap)
    case nameResolution(HydrangeaTraceNameResolution)
    /// A newer writer's kind, kept verbatim. `raw` is the whole body object, `type` included, so
    /// it re-encodes byte for byte and compaction by an older node never drops it.
    case unknown(type: String, raw: [String: HydrangeaTraceRawJSON])

    /// The frozen tags, one per known case.
    public enum Kind: String, Sendable, Hashable, CaseIterable, Codable {
        case agentStep, shellCommand, shellActivity, processExec, fileWrite, networkConnect
        case credentialRead, environment, gap, nameResolution
    }

    /// The `type` tag as written.
    public var type: String {
        switch self {
        case .agentStep: Kind.agentStep.rawValue
        case .shellCommand: Kind.shellCommand.rawValue
        case .shellActivity: Kind.shellActivity.rawValue
        case .processExec: Kind.processExec.rawValue
        case .fileWrite: Kind.fileWrite.rawValue
        case .networkConnect: Kind.networkConnect.rawValue
        case .credentialRead: Kind.credentialRead.rawValue
        case .environment: Kind.environment.rawValue
        case .gap: Kind.gap.rawValue
        case .nameResolution: Kind.nameResolution.rawValue
        case .unknown(let type, _): type
        }
    }

    public var kind: Kind? { Kind(rawValue: type) }

    private enum TypeKey: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let type = try decoder.container(keyedBy: TypeKey.self).decode(String.self, forKey: .type)
        switch Kind(rawValue: type) {
        case .agentStep: self = .agentStep(try HydrangeaTraceAgentStep(from: decoder))
        case .shellCommand: self = .shellCommand(try HydrangeaTraceShellCommand(from: decoder))
        case .shellActivity: self = .shellActivity(try HydrangeaTraceShellActivity(from: decoder))
        case .processExec: self = .processExec(try HydrangeaTraceProcessExec(from: decoder))
        case .fileWrite: self = .fileWrite(try HydrangeaTraceFileWrite(from: decoder))
        case .networkConnect:
            self = .networkConnect(try HydrangeaTraceNetworkConnect(from: decoder))
        case .credentialRead:
            self = .credentialRead(try HydrangeaTraceCredentialRead(from: decoder))
        case .environment: self = .environment(try HydrangeaTraceEnvironment(from: decoder))
        case .gap: self = .gap(try HydrangeaTraceGap(from: decoder))
        case .nameResolution:
            self = .nameResolution(try HydrangeaTraceNameResolution(from: decoder))
        case nil:
            self = .unknown(
                type: type,
                raw: try decoder.singleValueContainer().decode(
                    [String: HydrangeaTraceRawJSON].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .agentStep(let body): try body.encode(to: encoder)
        case .shellCommand(let body): try body.encode(to: encoder)
        case .shellActivity(let body): try body.encode(to: encoder)
        case .processExec(let body): try body.encode(to: encoder)
        case .fileWrite(let body): try body.encode(to: encoder)
        case .networkConnect(let body): try body.encode(to: encoder)
        case .credentialRead(let body): try body.encode(to: encoder)
        case .environment(let body): try body.encode(to: encoder)
        case .gap(let body): try body.encode(to: encoder)
        case .nameResolution(let body): try body.encode(to: encoder)
        case .unknown(_, let raw):
            var container = encoder.singleValueContainer()
            try container.encode(raw)
            return
        }
        var c = encoder.container(keyedBy: TypeKey.self)
        try c.encode(type, forKey: .type)
    }
}

/// A step or turn boundary from the agent event stream.
public struct HydrangeaTraceAgentStep: Sendable, Hashable, Codable {
    public enum Phase: String, Sendable, Hashable, CaseIterable {
        case turnStarted, stepStarted, stepCompleted, toolCall, toolResult, paused, turnEnded
    }

    public let phase: HydrangeaTraceOpen<Phase>
    public let stepIndex: Int?
    public let toolCallID: String?
    public let toolName: String?
    public let isError: Bool?
    public let durability: HydrangeaTraceDurability?

    public init(
        phase: HydrangeaTraceOpen<Phase>, stepIndex: Int? = nil, toolCallID: String? = nil,
        toolName: String? = nil, isError: Bool? = nil, durability: HydrangeaTraceDurability? = nil
    ) {
        self.phase = phase
        self.stepIndex = stepIndex
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.isError = isError
        self.durability = durability
    }
}

/// A completed step's durability evidence (`StepDurabilityMarker`, same keys), with the source
/// kept open so a newer backend's marker does not fail the whole event.
public struct HydrangeaTraceDurability: Sendable, Hashable, Codable {
    public let source: HydrangeaTraceOpen<StepDurabilityMarker.Source>
    public let byteOffset: UInt64?

    public init(source: HydrangeaTraceOpen<StepDurabilityMarker.Source>, byteOffset: UInt64?) {
        self.source = source
        self.byteOffset = byteOffset
    }

    public init(_ marker: StepDurabilityMarker) {
        self.init(source: .known(marker.source), byteOffset: marker.byteOffset)
    }
}

/// One stage's position in a shell pipeline.
public struct HydrangeaTracePipelineSlot: Sendable, Hashable, Codable {
    public let id: Int
    public let index: Int
    public let length: Int

    public init(id: Int, index: Int, length: Int) {
        self.id = id
        self.index = index
        self.length = length
    }
}

/// A completed shell command (an `exec-start` announcement is not recorded; its completion is).
public struct HydrangeaTraceShellCommand: Sendable, Hashable, Codable {
    public let argv: [String]
    public let cwd: String
    public let exitCode: Int?
    public let durationMs: Int?
    public let pipeline: HydrangeaTracePipelineSlot?
    public let shellID: String

    public init(
        argv: [String], cwd: String, exitCode: Int? = nil, durationMs: Int? = nil,
        pipeline: HydrangeaTracePipelineSlot? = nil, shellID: String
    ) {
        self.argv = argv
        self.cwd = cwd
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.pipeline = pipeline
        self.shellID = shellID
    }
}

/// Captured bytes behind a redirect, substitution or pipe. `preview` is capped at
/// ``maxPreviewBytes`` in every copy; it was redacted in-guest and is not re-redacted here.
public struct HydrangeaTracePayload: Sendable, Hashable, Codable {
    public static let maxPreviewBytes = 4 * 1024

    public let bytes: Int
    public let hash: String
    public let truncated: Bool
    public let preview: String?

    public init(bytes: Int, hash: String, truncated: Bool, preview: String?) {
        self.bytes = bytes
        self.hash = hash
        self.truncated = truncated
        self.preview = preview
    }

    /// This payload without its preview (compaction's first step, §3.4).
    public var withoutPreview: HydrangeaTracePayload {
        HydrangeaTracePayload(bytes: bytes, hash: hash, truncated: truncated, preview: nil)
    }
}

/// Shell state the instrumented shell watched change; the fields are those of the matching shell
/// event, each present only for the activity that has it.
public struct HydrangeaTraceShellActivity: Sendable, Hashable, Codable {
    public enum Activity: String, Sendable, Hashable, CaseIterable {
        case cd, export, redirect, substitution, pipe, fallback, policy
    }

    public let activity: HydrangeaTraceOpen<Activity>
    public let shellID: String
    // cd
    public let from: String?
    public let to: String?
    // export, redirect
    public let op: String?
    public let names: [String]?
    // redirect
    public let fd: Int?
    public let target: String?
    // pipe
    public let pipelineID: Int?
    public let fromIndex: Int?
    public let toIndex: Int?
    public let fromText: String?
    public let toText: String?
    // fallback
    public let reason: String?
    public let input: String?
    // policy
    public let lever: String?
    public let value: String?
    public let action: String?
    public let note: String?
    public let payload: HydrangeaTracePayload?

    public init(
        activity: HydrangeaTraceOpen<Activity>, shellID: String, from: String? = nil,
        to: String? = nil, op: String? = nil, names: [String]? = nil, fd: Int? = nil,
        target: String? = nil, pipelineID: Int? = nil, fromIndex: Int? = nil,
        toIndex: Int? = nil, fromText: String? = nil, toText: String? = nil,
        reason: String? = nil, input: String? = nil, lever: String? = nil, value: String? = nil,
        action: String? = nil, note: String? = nil, payload: HydrangeaTracePayload? = nil
    ) {
        self.activity = activity
        self.shellID = shellID
        self.from = from
        self.to = to
        self.op = op
        self.names = names
        self.fd = fd
        self.target = target
        self.pipelineID = pipelineID
        self.fromIndex = fromIndex
        self.toIndex = toIndex
        self.fromText = fromText
        self.toText = toText
        self.reason = reason
        self.input = input
        self.lever = lever
        self.value = value
        self.action = action
        self.note = note
        self.payload = payload
    }

    public func with(payload: HydrangeaTracePayload?) -> HydrangeaTraceShellActivity {
        HydrangeaTraceShellActivity(
            activity: activity, shellID: shellID, from: from, to: to, op: op, names: names,
            fd: fd, target: target, pipelineID: pipelineID, fromIndex: fromIndex,
            toIndex: toIndex, fromText: fromText, toText: toText, reason: reason, input: input,
            lever: lever, value: value, action: action, note: note, payload: payload)
    }
}

/// A process the kernel saw exec.
public struct HydrangeaTraceProcessExec: Sendable, Hashable, Codable {
    public let path: String
    public let comm: String
    public let pid: UInt32
    /// Present only after compaction folded several execs of one step into this event (§3.4).
    public let count: UInt64?

    public init(path: String, comm: String, pid: UInt32, count: UInt64? = nil) {
        self.path = path
        self.comm = comm
        self.pid = pid
        self.count = count
    }
}

/// A file write the kernel reported, or a shell redirect target as weak evidence.
public struct HydrangeaTraceFileWrite: Sendable, Hashable, Codable {
    public enum Op: String, Sendable, Hashable, CaseIterable {
        case openForWrite, truncate, create, unlink, rmdir, symlink, link, rename, redirect
    }

    /// Where the path lies, classified at ingest against the layout then in force (§3.6).
    public enum Scope: String, Sendable, Hashable, CaseIterable {
        case worktree, gitDir, sharedMount, containerLocal, host, unknown
    }

    public let path: String
    public let op: HydrangeaTraceOpen<Op>
    public let scope: HydrangeaTraceOpen<Scope>
    /// ≥ 1; coalescing counts repeats instead of adding lines.
    public let count: UInt64
    /// `path` is a directory prefix standing for many files.
    public let aggregated: Bool

    public init(
        path: String, op: HydrangeaTraceOpen<Op>, scope: HydrangeaTraceOpen<Scope>,
        count: UInt64 = 1, aggregated: Bool = false
    ) {
        self.path = path
        self.op = op
        self.scope = scope
        self.count = count
        self.aggregated = aggregated
    }
}

/// An outbound connect, joined with the resolver's answers when it can be (§5).
public struct HydrangeaTraceNetworkConnect: Sendable, Hashable, Codable {
    public enum Family: String, Sendable, Hashable, CaseIterable {
        case tcp4, tcp6, unix, other
        /// A connect on a datagram socket (the gate labels `SOCK_DGRAM` connects `udp4`/`udp6`).
        /// A reader built before these cases existed holds them as `.unknown("udp4")` and
        /// re-encodes them byte for byte (`HydrangeaTraceOpen`).
        case udp4, udp6
    }

    public enum HostnameBasis: String, Sendable, Hashable, CaseIterable {
        case exactAnswer, ambiguous, stale, none
    }

    public enum Scope: String, Sendable, Hashable, CaseIterable {
        case unix, loopback, hostService, privateNetwork, internet, unknown
    }

    public let family: HydrangeaTraceOpen<Family>
    public let address: String?
    public let port: Int?
    public let hostname: String?
    public let hostnameBasis: HydrangeaTraceOpen<HostnameBasis>
    public let candidates: [String]?
    public let scope: HydrangeaTraceOpen<Scope>

    public init(
        family: HydrangeaTraceOpen<Family>, address: String? = nil, port: Int? = nil,
        hostname: String? = nil, hostnameBasis: HydrangeaTraceOpen<HostnameBasis> = .known(.none),
        candidates: [String]? = nil, scope: HydrangeaTraceOpen<Scope>
    ) {
        self.family = family
        self.address = address
        self.port = port
        self.hostname = hostname
        self.hostnameBasis = hostnameBasis
        self.candidates = candidates
        self.scope = scope
    }
}

/// A credential read: a kernel report rule, or the host's credential broker.
public struct HydrangeaTraceCredentialRead: Sendable, Hashable, Codable {
    public enum Via: String, Sendable, Hashable, CaseIterable { case kernel, broker }

    public let path: String?
    public let label: String?
    public let via: HydrangeaTraceOpen<Via>

    public init(path: String? = nil, label: String? = nil, via: HydrangeaTraceOpen<Via>) {
        self.path = path
        self.label = label
        self.via = via
    }
}

/// An environment attached or changed: what it can observe from now on.
public struct HydrangeaTraceEnvironment: Sendable, Hashable, Codable {
    public struct Root: Sendable, Hashable, Codable {
        public let path: String
        public let scope: HydrangeaTraceOpen<HydrangeaTraceFileWrite.Scope>

        public init(path: String, scope: HydrangeaTraceOpen<HydrangeaTraceFileWrite.Scope>) {
            self.path = path
            self.scope = scope
        }
    }

    public let environment: HydrangeaTraceEnvironmentRef
    public let coverage: HydrangeaTraceCoverage
    /// The gate's status text.
    public let gate: String
    public let roots: [Root]
    /// `address:port` of every host service the environment may reach.
    public let hostServices: [String]
    /// The backend CLI's own pid, when known (§2.5).
    public let agentPid: UInt32?

    public init(
        environment: HydrangeaTraceEnvironmentRef, coverage: HydrangeaTraceCoverage, gate: String,
        roots: [Root] = [], hostServices: [String] = [], agentPid: UInt32? = nil
    ) {
        self.environment = environment
        self.coverage = coverage
        self.gate = gate
        self.roots = roots
        self.hostServices = hostServices
        self.agentPid = agentPid
    }
}

/// Events that may be missing.
public struct HydrangeaTraceGap: Sendable, Hashable, Codable {
    public enum Reason: String, Sendable, Hashable, CaseIterable {
        case kernelRing, deliverySink, shellDropped, ingestOverflow, producerCrash, ownerChange
        case newerFormat, truncated
        /// The window's kernel events were filed under another member of a shared lock identity
        /// (§2.4): this session's kernel coverage for the window is unknown, never clean.
        case sharedSubject
    }

    public let source: HydrangeaTraceOpen<HydrangeaTraceAttribution.Source>
    public let reason: HydrangeaTraceOpen<Reason>
    public let count: UInt64?
    public let fromMs: UInt64?
    public let toMs: UInt64?

    public init(
        source: HydrangeaTraceOpen<HydrangeaTraceAttribution.Source>,
        reason: HydrangeaTraceOpen<Reason>, count: UInt64? = nil, fromMs: UInt64? = nil,
        toMs: UInt64? = nil
    ) {
        self.source = source
        self.reason = reason
        self.count = count
        self.fromMs = fromMs
        self.toMs = toMs
    }
}

/// A lookup no later connect used (§5.2): itself possibly the side effect.
public struct HydrangeaTraceNameResolution: Sendable, Hashable, Codable {
    public let qname: String
    public let answers: [String]
    public let rcode: Int

    public init(qname: String, answers: [String], rcode: Int) {
        self.qname = qname
        self.answers = answers
        self.rcode = rcode
    }
}
