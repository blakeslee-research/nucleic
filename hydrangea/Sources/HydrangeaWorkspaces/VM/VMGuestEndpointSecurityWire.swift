import Foundation
import HydrangeaProtocol

/// The host half of the `es-events` op a macOS guest agent serves over its NDJSON channel
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6; agent wire v4). One request, one reply, a
/// poll-drain like the shell-events op:
///
///     request  {"op":"es-events","afterSeq":N,"maxBytes":M}
///     reply    {"es":{…status…},"bootID":"<uuid>","events":"<base64 JSONL>","truncated":false}
///
/// Each line of `events` is one record (`seq`, `type`, `pid`, `ppid`, `comm`, `path`, and for writes
/// `op`, for renames `to`, plus the cumulative `dropped`). `afterSeq` makes delivery at-least-once:
/// the guest resends everything past it, and the node de-duplicates on the generation and sequence.
/// `bootID` names the guest boot, and a new one restarts the sequence.
///
/// The corpus under hydrangea/fixtures/vm-guest-es/v1 pins these bytes; the guest extension is
/// built against it, so a change here is a deliberate regeneration.
public enum VMGuestEndpointSecurityWire {
    public static let op = "es-events"

    // request
    public static let afterSeqKey = "afterSeq"
    public static let maxBytesKey = "maxBytes"

    // reply
    public static let esKey = "es"
    public static let bootIDKey = "bootID"
    public static let eventsKey = "events"
    public static let truncatedKey = "truncated"

    // event line
    public static let seqKey = "seq"
    public static let typeKey = "type"
    public static let pidKey = "pid"
    public static let ppidKey = "ppid"
    public static let commKey = "comm"
    public static let pathKey = "path"
    public static let opKey = "op"
    public static let toKey = "to"
    public static let droppedKey = "dropped"

    /// The `type` values this build knows.
    public static let execType = "exec"
    public static let writeType = "write"

    /// The first agent wire version that serves this op.
    public static let minimumAgentWireVersion = VMGuestEndpointSecurityCapability.defaultMinimumAgentWireVersion

    /// The request fields (without `op`, which the client's framing adds).
    public static func request(afterSeq: UInt64, maxBytes: Int) -> [String: JSONValue] {
        [
            afterSeqKey: .number(Double(afterSeq)),
            maxBytesKey: .number(Double(maxBytes)),
        ]
    }

    /// Decode one reply. Never throws: a reply that is not an object, or lacks `events`, is an empty
    /// drain with `.absent` status, so a confused guest turns facets off instead of failing a poll.
    /// `agentWireVersion` is the version the agent reported in its `ping`; an agent that serves this
    /// op is at least ``minimumAgentWireVersion``.
    public static func decode(
        reply: JSONValue, agentWireVersion: Int = minimumAgentWireVersion
    ) -> VMGuestEndpointSecurityDrain {
        let status = VMGuestEndpointSecurityStatus(
            esObject: reply[esKey], agentWireVersion: agentWireVersion)
        let bootID = reply[bootIDKey]?.stringValue
        let truncated = reply[truncatedKey]?.boolValue ?? false
        var records: [VMGuestEndpointSecurityRecord] = []
        var skipped = VMGuestEndpointSecurityDrain.Skipped()
        var highest: UInt64?
        let events = reply[eventsKey]?.stringValue ?? ""
        for line in lines(base64: events) {
            guard let value = try? JSONValue(parsing: Data(line)), let object = value.objectValue
            else {
                skipped.undecodable += 1
                continue
            }
            switch VMGuestEndpointSecurityRecord.parse(object) {
            case .record(let record):
                records.append(record)
                highest = max(highest ?? 0, record.seq)
            case .unknownType(let seq):
                skipped.unknownTypes += 1
                highest = seq.map { max(highest ?? 0, $0) } ?? highest
            case .unknownOp(let seq):
                skipped.unknownOps += 1
                highest = max(highest ?? 0, seq)
            case .malformed:
                skipped.malformed += 1
            }
        }
        return VMGuestEndpointSecurityDrain(
            status: status, bootID: bootID, records: records, truncated: truncated,
            skipped: skipped, highestSeq: highest)
    }

    /// The reply the guest writes for a set of record lines; the inverse of ``decode(reply:agentWireVersion:)``
    /// for well-formed input. Used by the corpus generator and by test feeds.
    public static func reply(
        status: VMGuestEndpointSecurityStatus, bootID: String?, eventLines: [String],
        truncated: Bool = false
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            esKey: status.esObject,
            eventsKey: .string(encodeEvents(eventLines)),
            truncatedKey: .bool(truncated),
        ]
        if let bootID { object[bootIDKey] = .string(bootID) }
        return .object(object)
    }

    /// Base64 of the lines, each terminated by a newline.
    public static func encodeEvents(_ lines: [String]) -> String {
        encodeEventsRaw(lines.map { $0 + "\n" }.joined())
    }

    /// Base64 of the text as given, for a blob whose tail is deliberately unterminated.
    public static func encodeEventsRaw(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    /// The non-empty lines of a base64 NDJSON blob. A blob that is not base64 yields none. A final
    /// line the guest was still writing is returned like any other, and fails to parse in
    /// ``decode(reply:agentWireVersion:)``, which counts it as undecodable; its sequence is not
    /// acknowledged, so the next poll resends it.
    static func lines(base64: String) -> [Data.SubSequence] {
        guard !base64.isEmpty, let blob = Data(base64Encoded: base64), !blob.isEmpty else {
            return []
        }
        return blob.split(separator: 0x0A, omittingEmptySubsequences: true)
    }
}

/// One Endpoint Security event, as the guest wire carries it.
public struct VMGuestEndpointSecurityRecord: Sendable, Equatable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case exec
        case write
    }

    /// The guest's per-boot sequence, ascending.
    public let seq: UInt64
    public let type: Kind
    public let pid: Int32
    public let ppid: Int32
    /// The process name the kernel reports (not a command line).
    public let comm: String
    /// An exec's executable, or a write's target (a rename's source).
    public let path: String
    /// The write operation; nil for an exec.
    public let op: WorkspaceObservedWrite.Operation?
    /// A rename's destination, a link's or symlink's target when the guest reports one.
    public let renameTarget: String?
    /// Events the guest has lost so far this boot (cumulative, so a jump is a drop burst).
    public let dropped: UInt64

    public init(
        seq: UInt64, type: Kind, pid: Int32, ppid: Int32, comm: String, path: String,
        op: WorkspaceObservedWrite.Operation? = nil, renameTarget: String? = nil, dropped: UInt64 = 0
    ) {
        self.seq = seq
        self.type = type
        self.pid = pid
        self.ppid = ppid
        self.comm = comm
        self.path = path
        self.op = op
        self.renameTarget = renameTarget
        self.dropped = dropped
    }

    /// The wire object for this record: what the guest writes as one line.
    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            VMGuestEndpointSecurityWire.seqKey: .number(Double(seq)),
            VMGuestEndpointSecurityWire.typeKey: .string(type.rawValue),
            VMGuestEndpointSecurityWire.pidKey: .number(Double(pid)),
            VMGuestEndpointSecurityWire.ppidKey: .number(Double(ppid)),
            VMGuestEndpointSecurityWire.commKey: .string(comm),
            VMGuestEndpointSecurityWire.pathKey: .string(path),
            VMGuestEndpointSecurityWire.droppedKey: .number(Double(dropped)),
        ]
        if let op { object[VMGuestEndpointSecurityWire.opKey] = .string(op.wireName) }
        if let renameTarget { object[VMGuestEndpointSecurityWire.toKey] = .string(renameTarget) }
        return .object(object)
    }

    /// The wire line (sorted keys, no trailing newline).
    public var line: String { jsonValue.canonicalString() }

    enum Parsed: Equatable {
        case record(VMGuestEndpointSecurityRecord)
        /// A `type` this build does not know; the sequence is kept when the line had one.
        case unknownType(seq: UInt64?)
        case unknownOp(seq: UInt64)
        /// Valid JSON that lacks `seq`, `type` or `path`, or has an out-of-range number.
        case malformed
    }

    static func parse(_ object: [String: JSONValue]) -> Parsed {
        typealias W = VMGuestEndpointSecurityWire
        guard let seq = unsigned(object[W.seqKey]), let type = object[W.typeKey]?.stringValue else {
            return .malformed
        }
        guard let kind = Kind(rawValue: type) else { return .unknownType(seq: seq) }
        guard let path = object[W.pathKey]?.stringValue,
            let pid = signed32(object[W.pidKey], default: 0),
            let ppid = signed32(object[W.ppidKey], default: 0)
        else { return .malformed }
        let dropped: UInt64
        if let value = object[W.droppedKey] {
            guard let parsed = unsigned(value) else { return .malformed }
            dropped = parsed
        } else {
            dropped = 0
        }
        var operation: WorkspaceObservedWrite.Operation?
        if kind == .write {
            guard let name = object[W.opKey]?.stringValue else { return .malformed }
            guard let known = WorkspaceObservedWrite.Operation(wireName: name) else {
                return .unknownOp(seq: seq)
            }
            operation = known
        }
        return .record(
            VMGuestEndpointSecurityRecord(
                seq: seq, type: kind, pid: pid, ppid: ppid,
                comm: object[W.commKey]?.stringValue ?? "", path: path, op: operation,
                renameTarget: object[W.toKey]?.stringValue, dropped: dropped))
    }

    private static func unsigned(_ value: JSONValue?) -> UInt64? {
        guard let number = value?.numberValue else { return nil }
        return UInt64(exactly: number)
    }

    private static func signed32(_ value: JSONValue?, default fallback: Int32) -> Int32? {
        guard let value else { return fallback }
        guard let number = value.numberValue else { return nil }
        return Int32(exactly: number)
    }
}

/// One decoded `es-events` reply.
public struct VMGuestEndpointSecurityDrain: Sendable, Equatable {
    /// What the decoder set aside. None of it is an error: a newer guest may send kinds this build
    /// does not know.
    public struct Skipped: Sendable, Equatable {
        public var unknownTypes = 0
        public var unknownOps = 0
        /// Valid JSON missing a required field.
        public var malformed = 0
        /// A line that is not JSON: a partial tail the guest was still writing.
        public var undecodable = 0

        public init(unknownTypes: Int = 0, unknownOps: Int = 0, malformed: Int = 0, undecodable: Int = 0) {
            self.unknownTypes = unknownTypes
            self.unknownOps = unknownOps
            self.malformed = malformed
            self.undecodable = undecodable
        }

        public var total: Int { unknownTypes + unknownOps + malformed + undecodable }
    }

    public let status: VMGuestEndpointSecurityStatus
    /// The guest boot; nil when the reply named none, which a consumer treats as no generation.
    public let bootID: String?
    public let records: [VMGuestEndpointSecurityRecord]
    /// More remains for the next poll.
    public let truncated: Bool
    public let skipped: Skipped
    /// The highest sequence seen on any line that had one, skipped kinds included, so the next
    /// `afterSeq` moves past an event this build cannot use. Nil when no line carried one.
    public let highestSeq: UInt64?

    public init(
        status: VMGuestEndpointSecurityStatus, bootID: String?, records: [VMGuestEndpointSecurityRecord],
        truncated: Bool, skipped: Skipped = Skipped(), highestSeq: UInt64? = nil
    ) {
        self.status = status
        self.bootID = bootID
        self.records = records
        self.truncated = truncated
        self.skipped = skipped
        self.highestSeq = highestSeq
    }
}

extension WorkspaceObservedWrite.Operation {
    /// The wire spelling, which is the case name.
    public var wireName: String {
        switch self {
        case .openForWrite: "openForWrite"
        case .truncate: "truncate"
        case .create: "create"
        case .unlink: "unlink"
        case .rmdir: "rmdir"
        case .symlink: "symlink"
        case .link: "link"
        case .rename: "rename"
        }
    }

    public init?(wireName: String) {
        guard let match = Self.allCases.first(where: { $0.wireName == wireName }) else { return nil }
        self = match
    }
}
