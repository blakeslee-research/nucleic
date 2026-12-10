import Foundation

// The ingest inputs (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7): source facts in SDK types,
// which the correlator turns into events. In-process values, never persisted or put on the wire.

/// The agent signals the step clock runs on (§2.1): the step-relevant subset of the agent event
/// stream, so a producer need not decode every `AgentEvent.Kind`.
public enum HydrangeaTraceAgentSignal: Sendable, Equatable {
    /// The host's run start: a new turn, numbered one past the clock's last.
    case runStarted
    /// The host's run start, naming the turn by the host's own index (what
    /// `AgentStepCheckpoint.TurnPosition.turnIndex` is stamped with). Prefer it to `runStarted`: the
    /// number survives an app restart and a move, where a counter local to the clock would restart
    /// at 0 and collide with the turns already in the chain.
    case turnStarted(turnIndex: Int)
    case toolCallStarted(toolCallID: String, toolName: String?)
    case toolResult(toolCallID: String, isError: Bool)
    case stepStarted(StepStarted)
    case stepCompleted(StepCompleted)
    case paused
    case turnCompleted
    case runFinished
}

/// One kernel gate record (§0), with the coordinator's mapping to sessions.
public struct HydrangeaTraceKernelRecord: Sendable, Hashable {
    public enum RecordType: String, Sendable, Hashable { case exec, write, read, connect, mount }

    public let seq: UInt64
    public let subjectID: UInt64
    public let cgroupID: UInt64?
    /// The record's cumulative `dropped` counter.
    public let dropped: UInt64
    /// Init-namespace tgid.
    public let pid: UInt32
    public let type: HydrangeaTraceOpen<RecordType>
    /// The gate's verdict spelling (`observed`, `wouldDeny`, `denied`).
    public let action: String
    /// A write's operation, or a connect's port.
    public let aux: UInt32
    public let comm: String
    /// A path, or a formatted connect address (`tcp4 1.2.3.4:443`).
    public let path: String
    /// Every session the subject maps to; more than one is a shared lock identity (§2.4). The
    /// first is the one the event is filed under.
    public let sessions: [SessionID]

    public init(
        seq: UInt64, subjectID: UInt64, cgroupID: UInt64?, dropped: UInt64, pid: UInt32,
        type: HydrangeaTraceOpen<RecordType>, action: String, aux: UInt32, comm: String,
        path: String, sessions: [SessionID]
    ) {
        self.seq = seq
        self.subjectID = subjectID
        self.cgroupID = cgroupID
        self.dropped = dropped
        self.pid = pid
        self.type = type
        self.action = action
        self.aux = aux
        self.comm = comm
        self.path = path
        self.sessions = sessions
    }
}

/// One resolver answer captured in a guest (§5.1).
public struct HydrangeaTraceResolverAnswer: Sendable, Hashable {
    public let qname: String
    /// CNAME targets in order; the last one is the canonical name.
    public let cnameChain: [String]
    public let addresses: [String]
    public let ttlSeconds: UInt32
    public let rcode: Int

    public init(
        qname: String, cnameChain: [String] = [], addresses: [String], ttlSeconds: UInt32,
        rcode: Int = 0
    ) {
        self.qname = qname
        self.cnameChain = cnameChain
        self.addresses = addresses
        self.ttlSeconds = ttlSeconds
        self.rcode = rcode
    }
}

/// A source fact, as the node's ingest queue takes it.
public enum HydrangeaTraceObservation: Sendable, Equatable {
    /// A signal of the agent's run. `environment` says where the tool call this signal starts ran
    /// (it is read for `toolCallStarted` only), and has three meanings:
    /// - omitted (`nil`, the default): the producer did not say where the call ran. The node
    ///   treats that exactly as the unresolved value (below): the call may have acted anywhere, so
    ///   the step can never read as "nothing unobserved". Omitting the argument is never a way to
    ///   say "harmless".
    /// - `HydrangeaTraceEnvironmentRef(kind: .unknown("own"), id: "own")`: the call ran in the
    ///   agent's own environment (a built-in tool, or an app tool that only asks). The step counts
    ///   nothing extra for it beyond the session's container, which is counted as live anyway; in a
    ///   session with no declared container the agent runs on the host, so the host counts, and
    ///   nothing observes it.
    /// - a real reference (the one the environment's own events use): the tool call ran there, and
    ///   the step counts that environment at the coverage it declared. The value
    ///   `HydrangeaTraceEnvironmentRef(kind: .unknown("unresolved"), id: "unresolved")` is the
    ///   reference to "somewhere nothing can name": the step can never read as "nothing
    ///   unobserved".
    /// A trace recorded before this convention holds none of these: its tool-call events carry the
    /// recording host as a placeholder, and the summary reads those steps by the older rule.
    case agent(
        sessionID: SessionID, signal: HydrangeaTraceAgentSignal, atMs: UInt64,
        environment: HydrangeaTraceEnvironmentRef? = nil)
    /// Shell events in the instrumented shell's wire shape (`ShellObservation.event`).
    case shell(
        sessionID: SessionID, environment: HydrangeaTraceEnvironmentRef, events: [JSONValue],
        atMs: UInt64)
    case kernel(
        container: String, generation: String, records: [HydrangeaTraceKernelRecord],
        atMs: UInt64)
    case binding(
        container: String, generation: String, execID: String, cgroupID: UInt64,
        subjectID: UInt64)
    case resolver(
        container: String, generation: String, sourceSeq: UInt64,
        answer: HydrangeaTraceResolverAnswer, atMs: UInt64)
    case environment(sessionID: SessionID, environment: HydrangeaTraceEnvironment, atMs: UInt64)
    case brokerCredentialRead(sessionID: SessionID, label: String, consumer: String, atMs: UInt64)
    case loss(
        sessionIDs: [SessionID], source: HydrangeaTraceAttribution.Source,
        reason: HydrangeaTraceGap.Reason, count: UInt64, atMs: UInt64)
}

extension HydrangeaTraceEnvironmentRef {
    /// The environment a producer reports for a tool call that leaves the agent's own environment
    /// and whose target it cannot name, and what the node stamps on a tool call whose producer
    /// passed no environment at all. Not public: the one app producer builds the same value
    /// through the public initialiser, and a test pins that the two agree.
    package static let unresolvedToolTarget = HydrangeaTraceEnvironmentRef(
        kind: .unknown("unresolved"), id: "unresolved")

    /// Whether this is the value of ``unresolvedToolTarget`` (by kind: the id is not read).
    package var isUnresolvedToolTarget: Bool { kind == Self.unresolvedToolTarget.kind }

    /// What a producer passes, explicitly, for a tool call that ran in the agent's own
    /// environment. Another open kind, so an old reader keeps it byte for byte. Never a default:
    /// a producer that passes nothing gets ``unresolvedToolTarget``. The one app producer builds
    /// the same value through the public initialiser, and a test pins that the two agree.
    package static let ownToolTarget = HydrangeaTraceEnvironmentRef(
        kind: .unknown("own"), id: "own")

    /// Whether this is the value of ``ownToolTarget`` (by kind: the id is not read).
    package var isOwnToolTarget: Bool { kind == Self.ownToolTarget.kind }

    /// What the node stamps on a step START whose call it could not tie to an announcement it
    /// holds (the call is not in its table of pending calls, or the start names no call). Not a
    /// place: it says "this build looked and found no tie", which tells a start of this build from
    /// the older placeholder (an older build stamped nothing). The summary then reads such a start
    /// as unresolved when the trace holds no tie either, never by the older rule. A third open
    /// kind, like the two above: an older reader keeps it byte for byte and reads it as an
    /// undeclared reference, which counts as `unknown`.
    package static let untiedToolTarget = HydrangeaTraceEnvironmentRef(
        kind: .unknown("untied"), id: "untied")

    /// Whether this is the value of ``untiedToolTarget`` (by kind: the id is not read).
    package var isUntiedToolTarget: Bool { kind == Self.untiedToolTarget.kind }
}
