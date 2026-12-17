import Foundation

// The guest half of the macOS guest's Endpoint Security trace feed (platform plan C4;
// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). Pure and Foundation-only, so it is unit-tested on any
// host. The ES client itself (`HydrangeaVMAgentES`, a root launch daemon holding the
// `com.apple.developer.endpoint-security.client` entitlement) fills an ``ESEventRing``; the agent serves
// the `es-events` op from it over the daemon's XPC service.
//
// The wire is pinned on the host side by hydrangea/fixtures/vm-guest-es/v1 (owner test:
// `VMGuestEndpointSecurityFixtureTests`) and mirrored by `VMGuestEndpointSecurityWire`. A change to any
// byte here is a change to that contract.

extension AgentWire {
    /// The **`es-events`** drain op and the `es` status object (agent wire v4).
    ///
    ///     request  {"op":"es-events","afterSeq":N,"maxBytes":M}
    ///     reply    {"ok":true,"es":{…},"bootID":"<uuid>","events":"<base64 JSONL>","truncated":false}
    ///
    /// The same `es` object rides on every `ping` reply.
    public enum EndpointSecurity {
        public static let op = "es-events"
        // request
        public static let afterSeqKey = "afterSeq"
        public static let maxBytesKey = "maxBytes"
        // reply
        public static let esKey = "es"
        public static let bootIDKey = "bootID"
        public static let eventsKey = "events"
        public static let truncatedKey = "truncated"
        // the `es` object
        public static let stateKey = "state"
        public static let extensionIDKey = "extensionID"
        public static let extensionVersionKey = "extensionVersion"
        public static let reasonKey = "reason"

        /// The host's default poll size (`VMGuestEndpointSecurityPump.defaultMaxBytes`).
        public static let defaultMaxBytes = 256 * 1024
        /// The guest's own ceiling on one reply, whatever the host asks for: the reply is one NDJSON
        /// line and base64 grows it by a third.
        public static let maxMaxBytes = 4 * 1024 * 1024

        /// The ES client's bundle identifier. The host compares the `extensionID` it reports with its own
        /// expected value (`NucleicVMEndpointSecurity.extensionID`) before any facet turns on.
        public static let clientBundleIdentifier = "xyz.blakeslee.hydrangea.vmagent.es"
        /// The ES client daemon's launchd label (its plist under /Library/LaunchDaemons).
        public static let daemonLabel = clientBundleIdentifier
        /// The XPC Mach service the daemon vends (its launchd plist's `MachServices` key). The agent
        /// connects to it privileged; the daemon accepts only the agent's signature.
        public static let machServiceName = clientBundleIdentifier + ".xpc"
    }
}

/// The `state` values of the `es` object. Raw values are the wire spellings.
public enum ESState: String, CaseIterable, Sendable {
    case active
    case notInstalled
    case awaitingApproval
    case notEntitled
    case notPermitted
    case failed
    case absent
}

/// The `es` status object.
public struct ESStatus: Equatable, Sendable {
    public var state: ESState
    public var extensionID: String?
    public var extensionVersion: String?
    public var reason: String?

    public init(
        state: ESState, extensionID: String? = nil, extensionVersion: String? = nil, reason: String? = nil
    ) {
        self.state = state
        self.extensionID = extensionID
        self.extensionVersion = extensionVersion
        self.reason = reason
    }

    /// The wire object. `reason` is omitted for `active` (the host reads it only for the other states).
    public var object: [String: Any] {
        typealias W = AgentWire.EndpointSecurity
        var object: [String: Any] = [W.stateKey: state.rawValue]
        if let extensionID { object[W.extensionIDKey] = extensionID }
        if let extensionVersion { object[W.extensionVersionKey] = extensionVersion }
        if let reason, state != .active { object[W.reasonKey] = reason }
        return object
    }

    /// Read a wire object back. Nil when it has no known `state`.
    public init?(object: [String: Any]) {
        typealias W = AgentWire.EndpointSecurity
        guard let raw = object[W.stateKey] as? String, let state = ESState(rawValue: raw) else { return nil }
        self.init(
            state: state, extensionID: object[W.extensionIDKey] as? String,
            extensionVersion: object[W.extensionVersionKey] as? String,
            reason: object[W.reasonKey] as? String)
    }
}

// MARK: - Client start

/// How `es_new_client` answered, without the EndpointSecurity types (so it is testable anywhere).
public enum ESClientStart: Equatable, Sendable {
    case success
    case invalidArgument
    case internalError
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED`: the signature lacks the ES entitlement, or its
    /// provisioning profile does not match.
    case notEntitled
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED`: the client has no Full Disk Access grant.
    case notPermitted
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED`: not running as root.
    case notPrivileged
    case tooManyClients
    case other(Int)

    /// The status the daemon reports for this outcome.
    public func status(extensionID: String?, extensionVersion: String?) -> ESStatus {
        func make(_ state: ESState, _ reason: String?) -> ESStatus {
            ESStatus(state: state, extensionID: extensionID, extensionVersion: extensionVersion, reason: reason)
        }
        switch self {
        case .success: return make(.active, nil)
        case .notEntitled:
            return make(.notEntitled, "es_new_client: not entitled (endpoint-security.client entitlement or profile)")
        case .notPermitted:
            return make(.notPermitted, "es_new_client: not permitted (no Full Disk Access grant)")
        case .notPrivileged: return make(.failed, "es_new_client: not running as root")
        case .tooManyClients: return make(.failed, "es_new_client: too many clients")
        case .invalidArgument: return make(.failed, "es_new_client: invalid argument")
        case .internalError: return make(.failed, "es_new_client: internal error")
        case .other(let code): return make(.failed, "es_new_client: result \(code)")
        }
    }

    /// Whether a later retry can succeed without a new build: a grant can arrive after boot (the base's
    /// policy lane writes Full Disk Access), the other refusals cannot change at runtime.
    public var isRetryable: Bool {
        switch self {
        case .notPermitted, .tooManyClients, .internalError: return true
        default: return false
        }
    }
}

// MARK: - Agent-side status

/// What the agent knows when it answers for the `es` object, folded into one status.
public enum ESAgentStatus {
    /// What the agent learned from the daemon's XPC service.
    public enum ServiceAnswer: Equatable, Sendable {
        case status(ESStatus)
        case unreachable(String)
    }

    /// - Parameters:
    ///   - clientInstalled: whether this build carries the ES client bundle at all.
    ///   - service: the daemon's answer; nil when not asked yet.
    /// The running daemon is authoritative whenever it answers; otherwise the agent says why there is
    /// no feed.
    public static func resolve(clientInstalled: Bool, service: ServiceAnswer?) -> ESStatus {
        let id = AgentWire.EndpointSecurity.clientBundleIdentifier
        switch service {
        case .status(let status)?:
            return status
        case .unreachable(let why)?:
            guard clientInstalled else {
                return ESStatus(state: .notInstalled, reason: "this agent build carries no Endpoint Security client")
            }
            return ESStatus(
                state: .notInstalled, extensionID: id,
                reason: "the Endpoint Security daemon is not running: \(why)")
        case nil:
            guard clientInstalled else {
                return ESStatus(state: .notInstalled, reason: "this agent build carries no Endpoint Security client")
            }
            return ESStatus(state: .awaitingApproval, extensionID: id, reason: "the daemon has not answered yet")
        }
    }
}

// MARK: - Event lines

/// The write operations the wire knows (`op`). Raw values are the wire spellings.
public enum ESWriteOp: String, CaseIterable, Sendable {
    case openForWrite
    case truncate
    case create
    case unlink
    case rmdir
    case symlink
    case link
    case rename

    /// `open` counts as a write only when the open asked for write access (`FWRITE`, 0x2, in
    /// `es_event_open_t.fflag`, which carries the kernel's `FREAD`/`FWRITE` flags, not `O_*`).
    public static func open(fflag: Int32) -> ESWriteOp? {
        (fflag & 0x0002) != 0 ? .openForWrite : nil
    }

    /// An unlink of a directory is `rmdir` (ES reports both as `unlink`).
    public static func unlink(targetMode: UInt32) -> ESWriteOp {
        (targetMode & 0o170000) == 0o040000 ? .rmdir : .unlink
    }

    /// A created symbolic link is `symlink`; anything else ES reports as `create` is `create`.
    public static func create(mode: UInt32?) -> ESWriteOp {
        guard let mode else { return .create }
        return (mode & 0o170000) == 0o120000 ? .symlink : .create
    }
}

/// One event line (`seq`, `type`, `pid`, `ppid`, `comm`, `path`, `op`, `to`, `dropped`).
public struct ESEventRecord: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case exec
        case write
    }

    public var seq: UInt64
    public var kind: Kind
    public var pid: Int32
    public var ppid: Int32
    /// The process name: the executable's last path component.
    public var comm: String
    /// An exec's executable; a write's target (a rename's source).
    public var path: String
    public var op: ESWriteOp?
    /// A rename's destination; a link's existing file.
    public var to: String?
    /// Events lost so far this boot, cumulative.
    public var dropped: UInt64

    public init(
        seq: UInt64, kind: Kind, pid: Int32, ppid: Int32, comm: String, path: String,
        op: ESWriteOp? = nil, to: String? = nil, dropped: UInt64 = 0
    ) {
        self.seq = seq
        self.kind = kind
        self.pid = pid
        self.ppid = ppid
        self.comm = comm
        self.path = path
        self.op = op
        self.to = to
        self.dropped = dropped
    }

    /// The line's bytes, without the newline: compact JSON with sorted keys and unescaped slashes,
    /// byte-identical to the corpus (`reply-batch.events.jsonl`).
    public var line: Data {
        var object: [String: Any] = [
            "seq": seq, "type": kind.rawValue, "pid": Int(pid), "ppid": Int(ppid), "comm": comm,
            "path": path, "dropped": dropped,
        ]
        if let op { object["op"] = op.rawValue }
        if let to { object["to"] = to }
        return (try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// The `comm` for an executable path.
    public static func comm(forExecutable path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }
}

// MARK: - The ring

/// The daemon's bounded in-memory store of event lines, drained by the host through the agent.
///
/// - Sequences start at 1 and ascend without gaps; a new ring (a new daemon process) is a new boot ID,
///   which restarts the host's sequence.
/// - Delivery is at-least-once: a drain returns the lines past `afterSeq` and deletes nothing, so a
///   lost reply or a restarted host gets them again. The host de-duplicates.
/// - When the ring is full the oldest line goes. If the host had not taken it yet (its sequence is past
///   the highest `afterSeq` seen) it counts as dropped; so do events Endpoint Security itself reports
///   lost (``noteLost(_:)``). Every later line carries the cumulative count, which the host turns into
///   a gap.
public struct ESEventRing: Sendable {
    public static let defaultCapacity = 65_536
    public static let defaultByteLimit = 16 * 1024 * 1024

    public let bootID: String
    public let capacity: Int
    public let byteLimit: Int
    /// The next sequence ``append(_:)`` assigns.
    public private(set) var nextSeq: UInt64 = 1
    /// Events lost so far, cumulative.
    public private(set) var dropped: UInt64 = 0
    /// The highest `afterSeq` a drain carried that named a sequence this ring issued.
    public private(set) var acknowledged: UInt64 = 0

    private var lines: [Data] = []
    /// Index in `lines` of the oldest kept line (a ring over a growing array, compacted lazily).
    private var head = 0
    private var bytes = 0

    public init(
        bootID: String = UUID().uuidString.lowercased(), capacity: Int = ESEventRing.defaultCapacity,
        byteLimit: Int = ESEventRing.defaultByteLimit
    ) {
        self.bootID = bootID
        self.capacity = max(1, capacity)
        self.byteLimit = max(1, byteLimit)
    }

    /// Lines currently held.
    public var count: Int { lines.count - head }
    /// The oldest held sequence, or ``nextSeq`` when empty.
    public var firstSeq: UInt64 { nextSeq - UInt64(count) }

    /// Count events Endpoint Security lost before they reached the client.
    public mutating func noteLost(_ count: UInt64) {
        dropped &+= count
    }

    /// Stamp `record` with the next sequence and the current drop count, store its line, and return it.
    @discardableResult
    public mutating func append(_ record: ESEventRecord) -> ESEventRecord {
        var stamped = record
        stamped.seq = nextSeq
        // Make room first so the new line carries any loss its own arrival causes.
        let estimate = stamped.line.count + 24
        while count > 0, count >= capacity || bytes + estimate > byteLimit {
            evictOldest()
        }
        stamped.dropped = dropped
        let line = stamped.line
        lines.append(line)
        bytes += line.count
        nextSeq += 1
        compactIfNeeded()
        return stamped
    }

    /// The lines past `afterSeq`, newline-terminated, up to `maxBytes` (at least one line, so a single
    /// oversized line still moves), and whether more remain.
    ///
    /// An `afterSeq` at or past ``nextSeq`` names another boot's sequence (the host resets to 0 on a new
    /// boot ID and asks again), so it returns everything held without acknowledging anything.
    public mutating func drain(afterSeq: UInt64, maxBytes: Int) -> (data: Data, truncated: Bool) {
        let limit = max(1, maxBytes)
        let start: UInt64
        if afterSeq < nextSeq {
            acknowledged = max(acknowledged, afterSeq)
            start = max(afterSeq + 1, firstSeq)
        } else {
            start = firstSeq
        }
        var out = Data()
        var index = head + Int(start - firstSeq)
        while index < lines.count {
            let line = lines[index]
            if !out.isEmpty, out.count + line.count + 1 > limit { break }
            out.append(line)
            out.append(0x0A)
            index += 1
        }
        return (out, index < lines.count)
    }

    private mutating func evictOldest() {
        let seq = firstSeq
        bytes -= lines[head].count
        lines[head] = Data()
        head += 1
        if seq > acknowledged { dropped &+= 1 }
    }

    private mutating func compactIfNeeded() {
        guard head > 4_096, head * 2 > lines.count else { return }
        lines.removeFirst(head)
        head = 0
    }
}

// MARK: - Which processes count

/// Decides which processes' events belong to the agent's work: the descendants of the agent's own
/// execs, and anything those processes are responsible for. Everything else in the guest (system
/// daemons, the session's own background agents) is not the agent's doing, and recording it would make
/// every step look like it wrote outside its worktree.
///
/// Roots are processes whose executable is one of ``rootExecutables`` (the agent app's binary); a root
/// itself is not recorded, only what it starts. Pids are tracked from fork and exec and forgotten at
/// exit; the table is bounded so a fork bomb cannot grow it without limit (past the bound new children
/// are not tracked, and the daemon counts the misses as lost).
public struct ESProcessTracker: Sendable {
    public static let defaultLimit = 32_768

    public let rootExecutables: Set<String>
    public let limit: Int
    public private(set) var tracked: Set<Int32> = []
    /// Children not tracked because the table was full.
    public private(set) var overflow: UInt64 = 0

    public init(rootExecutables: Set<String>, limit: Int = ESProcessTracker.defaultLimit) {
        self.rootExecutables = rootExecutables
        self.limit = max(1, limit)
    }

    /// Whether a process with this identity is the agent's work. `responsiblePid` is the process ES
    /// names as responsible (an XPC service started on a tracked process's behalf answers to it).
    public func isTracked(pid: Int32, ppid: Int32, responsiblePid: Int32?) -> Bool {
        if tracked.contains(pid) || tracked.contains(ppid) { return true }
        if let responsiblePid, responsiblePid != pid, tracked.contains(responsiblePid) { return true }
        return false
    }

    /// A fork: the child is tracked when the parent is a root or tracked.
    public mutating func fork(parentPid: Int32, parentPpid: Int32, parentExecutable: String, childPid: Int32) {
        if rootExecutables.contains(parentExecutable)
            || isTracked(pid: parentPid, ppid: parentPpid, responsiblePid: nil)
        {
            insert(childPid)
        }
    }

    /// An exec by `pid` (whose pre-exec image is `executable`). Returns whether to record it. A child of
    /// a root that execs (posix_spawn reports the child with the parent's image) becomes tracked here
    /// even when its fork was not seen.
    public mutating func exec(pid: Int32, ppid: Int32, responsiblePid: Int32?, executable: String) -> Bool {
        if isTracked(pid: pid, ppid: ppid, responsiblePid: responsiblePid) {
            insert(pid)
            return true
        }
        // The pre-exec image is the root's own binary: a fresh child of the agent about to exec.
        if rootExecutables.contains(executable), !tracked.contains(pid) {
            // The root itself never execs another image (that would end the agent), so this is a child.
            insert(pid)
            return true
        }
        return false
    }

    /// Whether a write by this process is recorded. A root's own writes (its log, its caches) are not.
    public mutating func write(pid: Int32, ppid: Int32, responsiblePid: Int32?, executable: String) -> Bool {
        if rootExecutables.contains(executable), !tracked.contains(pid) { return false }
        guard isTracked(pid: pid, ppid: ppid, responsiblePid: responsiblePid) else { return false }
        // A process whose fork was missed but whose parent is tracked joins now.
        insert(pid)
        return true
    }

    public mutating func exit(pid: Int32) {
        tracked.remove(pid)
    }

    private mutating func insert(_ pid: Int32) {
        guard !tracked.contains(pid) else { return }
        guard tracked.count < limit else {
            overflow &+= 1
            return
        }
        tracked.insert(pid)
    }
}

/// Target paths whose writes are plumbing, not the agent's work.
public struct ESTargetFilter: Sendable {
    public var ignoredPrefixes: [String]

    public init(ignoredPrefixes: [String]) {
        self.ignoredPrefixes = ignoredPrefixes
    }

    /// `/dev/` (terminals, `/dev/null`) and hydrashell's spool, which is how shell events reach the
    /// host, under every user's home (the daemon runs as root, so it names the spool by its tail).
    public static let standard = ESTargetFilter(ignoredPrefixes: ["/dev/"])
    static let spoolTail = "/Library/Caches/nucleic-hydrashell/"

    public func ignores(_ path: String) -> Bool {
        if ignoredPrefixes.contains(where: { path.hasPrefix($0) }) { return true }
        return path.contains(Self.spoolTail)
    }
}

/// The code-signing requirements the agent and the daemon hold each other to over XPC: the daemon
/// accepts only the agent, and the agent talks only to the daemon. Both are pinned to the Team ID the
/// requiring side is itself signed with; an unsigned or ad-hoc build (no Team ID) pins the identifier
/// alone, which is what a development round-trip can offer (Endpoint Security refuses such a client
/// anyway, so it can never deliver events).
public enum ESServicePolicy {
    public static let agentIdentifier = "xyz.blakeslee.hydrangea.vmagent"

    public static func requirement(identifier: String, teamID: String?) -> String {
        guard let teamID, !teamID.isEmpty,
            teamID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return "identifier \"\(identifier)\"" }
        return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    }
}

/// Composes the `es-events` reply body the daemon returns to the agent (the agent adds `ok`).
public enum ESReply {
    public static func body(status: ESStatus, bootID: String?, events: Data, truncated: Bool) -> [String: Any] {
        typealias W = AgentWire.EndpointSecurity
        var body: [String: Any] = [
            W.esKey: status.object,
            W.eventsKey: events.base64EncodedString(),
            W.truncatedKey: truncated,
        ]
        if let bootID { body[W.bootIDKey] = bootID }
        return body
    }

    /// The request's `afterSeq` and `maxBytes`, clamped to the guest's ceiling. Missing or malformed
    /// values read as 0 and the default.
    public static func request(_ request: [String: Any]) -> (afterSeq: UInt64, maxBytes: Int) {
        typealias W = AgentWire.EndpointSecurity
        let afterSeq: UInt64
        if let n = request[W.afterSeqKey] as? NSNumber, n.doubleValue >= 0,
            n.doubleValue < 1.8e19
        {
            afterSeq = n.uint64Value
        } else {
            afterSeq = 0
        }
        var maxBytes = W.defaultMaxBytes
        if let n = request[W.maxBytesKey] as? NSNumber, n.intValue > 0 { maxBytes = n.intValue }
        return (afterSeq, min(maxBytes, W.maxMaxBytes))
    }
}
