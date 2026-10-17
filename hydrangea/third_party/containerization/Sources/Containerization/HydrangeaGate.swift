//===----------------------------------------------------------------------===//
// [Nucleic vendored patch #21] Host-side types for the guest kernel's
// hydrangeaos_gate LSM, driven through vminitd (SetGatePolicy / GateEvents).
// Kernel wire contract: os/kernel/hydrangeaos_gate/README.md (Nucleic repo).
//===----------------------------------------------------------------------===//

/// Gate enforcement mode in the guest kernel.
public enum GateMode: String, Sendable, Codable {
    /// Every hook is a no-op.
    case off
    /// Report activity; a rule that would deny is reported but allowed.
    case observe
    /// Report activity and deny writes covered by another session's enforce rule.
    case enforce
}

/// Binds a guest cgroup to a host-chosen subject id (one per session).
public struct GateBinding: Sendable, Hashable, Codable {
    public var containerID: String
    /// The exec whose own cgroup is the session. `nil` binds the whole container
    /// (a scratch container, where everything belongs to one session).
    public var execID: String?
    public var subjectID: UInt64

    public init(containerID: String, execID: String?, subjectID: UInt64) {
        self.containerID = containerID
        self.execID = execID
        self.subjectID = subjectID
    }
}

/// One row of the gate's rule table.
public struct GateRule: Sendable, Hashable, Codable {
    /// For an enforce rule: the lock holder (every other subject is denied).
    /// For a report rule: the subject to report, or 0 for any.
    public var subjectID: UInt64
    public var read: Bool
    public var write: Bool
    public var enforce: Bool
    /// Absolute guest path prefix (componentwise, like Conflict.pathsOverlap).
    public var path: String

    public init(subjectID: UInt64, read: Bool, write: Bool, enforce: Bool, path: String) {
        self.subjectID = subjectID
        self.read = read
        self.write = write
        self.enforce = enforce
        self.path = path
    }

    /// A file lock held by `holder`: other subjects' writes under `path` are denied.
    public static func lock(path: String, holder: UInt64) -> GateRule {
        .init(subjectID: holder, read: false, write: true, enforce: true, path: path)
    }

    /// Report reads of a credential path by any subject.
    public static func reportReads(of path: String) -> GateRule {
        .init(subjectID: 0, read: true, write: false, enforce: false, path: path)
    }
}

/// The full gate policy for one VM. Each push replaces the previous one.
public struct GatePolicy: Sendable, Hashable, Codable {
    /// `nil` leaves the mode the VM booted with.
    public var mode: GateMode?
    /// Path prefixes under which a session's ordinary writes are reported.
    public var roots: [String]
    public var rules: [GateRule]
    public var bindings: [GateBinding]

    public init(mode: GateMode? = nil, roots: [String] = [], rules: [GateRule] = [], bindings: [GateBinding] = []) {
        self.mode = mode
        self.roots = roots
        self.rules = rules
        self.bindings = bindings
    }
}

public struct GatePolicyResult: Sendable, Hashable {
    /// False when the VM's kernel has no hydrangeaos_gate (stock kernel).
    public var supported: Bool
    public var registeredSubjects: Int
    /// The mode now in effect ("off" | "observe" | "enforce" | "unsupported").
    public var mode: String

    public init(supported: Bool, registeredSubjects: Int, mode: String) {
        self.supported = supported
        self.registeredSubjects = registeredSubjects
        self.mode = mode
    }
}

/// One activity event from the guest kernel.
public struct GateEvent: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case exec, write, read, connect, mount, unknown(Int)
    }

    public enum Action: Sendable, Hashable {
        /// Allowed activity report.
        case observed
        /// Observe mode: an enforce rule would have denied this.
        case wouldDeny
        /// Enforce mode: denied with EPERM.
        case denied
        /// A credential-path read was reported.
        case reported
        case unknown(Int)
    }

    /// Write operation carried in `aux` for `.write` events.
    public enum WriteOp: UInt32, Sendable {
        case openForWrite = 1, truncate, create, unlink, rmdir, symlink, link, rename
    }

    public var seq: UInt64
    public var subjectID: UInt64
    public var cgroupID: UInt64
    /// Total ring drops so far; an increase between events means events were lost.
    public var dropped: UInt64
    public var pid: UInt32
    public var kind: Kind
    public var action: Action
    /// `.write`: a `WriteOp` raw value. `.connect`: the port.
    public var aux: UInt32
    public var comm: String
    /// File path, exec path, or for `.connect` e.g. "tcp4 1.2.3.4:443".
    public var path: String

    public var writeOp: WriteOp? { kind == .write ? WriteOp(rawValue: aux) : nil }

    public init(
        seq: UInt64, subjectID: UInt64, cgroupID: UInt64, dropped: UInt64, pid: UInt32,
        kind: Kind, action: Action, aux: UInt32, comm: String, path: String
    ) {
        self.seq = seq
        self.subjectID = subjectID
        self.cgroupID = cgroupID
        self.dropped = dropped
        self.pid = pid
        self.kind = kind
        self.action = action
        self.aux = aux
        self.comm = comm
        self.path = path
    }
}

extension GatePolicy {
    func toProto() -> Com_Apple_Containerization_Sandbox_V3_SetGatePolicyRequest {
        .with {
            if let mode { $0.mode = mode.rawValue }
            $0.roots = roots
            $0.rules = rules.map { r in
                .with {
                    $0.subjectID = r.subjectID
                    $0.read = r.read
                    $0.write = r.write
                    $0.enforce = r.enforce
                    $0.path = r.path
                }
            }
            $0.bindings = bindings.map { b in
                .with {
                    $0.containerID = b.containerID
                    $0.execID = b.execID ?? ""
                    $0.subjectID = b.subjectID
                }
            }
        }
    }
}

extension GateEvent {
    init(proto e: Com_Apple_Containerization_Sandbox_V3_GateEvent) {
        let kind: Kind
        switch e.type {
        case .exec: kind = .exec
        case .write: kind = .write
        case .read: kind = .read
        case .connect: kind = .connect
        case .mount: kind = .mount
        case .unspecified: kind = .unknown(0)
        case .UNRECOGNIZED(let v): kind = .unknown(v)
        }
        let action: Action
        switch e.action {
        case .observed: action = .observed
        case .wouldDeny: action = .wouldDeny
        case .denied: action = .denied
        case .reported: action = .reported
        case .UNRECOGNIZED(let v): action = .unknown(v)
        }
        self.init(
            seq: e.seq, subjectID: e.subjectID, cgroupID: e.cgroupID, dropped: e.dropped, pid: e.pid,
            kind: kind, action: action, aux: e.aux, comm: e.comm, path: e.path)
    }
}

// [Nucleic vendored patch #22] Resolver and binding records on the GateEvents stream.

/// One DNS answer captured by the guest resolver shim (enabled with `DNS.capture`). The guest
/// emits it before the reply reaches the client, so a connect that uses the answer follows it.
public struct GateResolverRecord: Sendable, Hashable {
    /// The highest kernel event `seq` already delivered when the guest emitted this record. A
    /// kernel event with a larger `seq` may have used the answer; one with a smaller or equal
    /// `seq` cannot have.
    public var afterSeq: UInt64
    public var qname: String
    /// DNS RR type of the question (1 A, 28 AAAA, ...).
    public var qtype: UInt32
    /// CNAME targets in answer order; the last one is the canonical name.
    public var cnameChain: [String]
    /// A and AAAA addresses in answer order, in text form.
    public var addresses: [String]
    /// The smallest TTL among the A, AAAA and CNAME answers (0 when there are none).
    public var ttlSeconds: UInt32
    public var rcode: UInt32

    public init(
        afterSeq: UInt64, qname: String, qtype: UInt32, cnameChain: [String], addresses: [String],
        ttlSeconds: UInt32, rcode: UInt32
    ) {
        self.afterSeq = afterSeq
        self.qname = qname
        self.qtype = qtype
        self.cnameChain = cnameChain
        self.addresses = addresses
        self.ttlSeconds = ttlSeconds
        self.rcode = rcode
    }
}

/// A host-bound cgroup was registered as a gate subject. The guest emits it before any process
/// joins the cgroup, so it precedes the subject's first kernel event; a stream subscriber is
/// also told about every subject registered before it subscribed.
public struct GateBindingRecord: Sendable, Hashable {
    public var containerID: String
    /// `nil` = the whole container cgroup (a scratch container).
    public var execID: String?
    public var cgroupID: UInt64
    public var subjectID: UInt64

    public init(containerID: String, execID: String?, cgroupID: UInt64, subjectID: UInt64) {
        self.containerID = containerID
        self.execID = execID
        self.cgroupID = cgroupID
        self.subjectID = subjectID
    }
}

/// One message of the GateEvents stream, in the order the guest produced it.
public enum GateStreamRecord: Sendable, Hashable {
    case events([GateEvent])
    case resolver(GateResolverRecord)
    case binding(GateBindingRecord)
}

extension GateResolverRecord {
    init(proto r: Com_Apple_Containerization_Sandbox_V3_GateResolverRecord) {
        self.init(
            afterSeq: r.afterSeq, qname: r.qname, qtype: r.qtype, cnameChain: r.cnameChain,
            addresses: r.addresses, ttlSeconds: r.ttlSeconds, rcode: r.rcode)
    }
}

extension GateBindingRecord {
    init(proto b: Com_Apple_Containerization_Sandbox_V3_GateBindingRecord) {
        self.init(
            containerID: b.containerID, execID: b.execID.isEmpty ? nil : b.execID, cgroupID: b.cgroupID,
            subjectID: b.subjectID)
    }
}

extension GateStreamRecord {
    /// The records of one stream message (a guest writes one kind per message).
    static func records(of response: Com_Apple_Containerization_Sandbox_V3_GateEventsResponse) -> [GateStreamRecord] {
        var out: [GateStreamRecord] = []
        if !response.events.isEmpty { out.append(.events(response.events.map(GateEvent.init(proto:)))) }
        out += response.resolvers.map { .resolver(GateResolverRecord(proto: $0)) }
        out += response.bindings.map { .binding(GateBindingRecord(proto: $0)) }
        return out
    }
}
