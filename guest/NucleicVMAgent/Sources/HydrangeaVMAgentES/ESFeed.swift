import EndpointSecurity
import Foundation
import VMAgentCore

/// The Endpoint Security client: subscribes to process and file-write notifications, keeps the ones
/// that belong to the agent's work (``ESProcessTracker``) and stores them in an ``ESEventRing`` the
/// XPC service drains. Notify-only: it never authorizes or denies anything.
///
/// Endpoint Security calls ``handle(_:)`` on its own serial queue; the XPC service reads from other
/// threads, so all state sits behind one lock. The handler does only lookups and one append.
final class ESFeed: @unchecked Sendable {
    static let events: [es_event_type_t] = [
        ES_EVENT_TYPE_NOTIFY_EXEC,
        ES_EVENT_TYPE_NOTIFY_FORK,
        ES_EVENT_TYPE_NOTIFY_EXIT,
        ES_EVENT_TYPE_NOTIFY_OPEN,
        ES_EVENT_TYPE_NOTIFY_TRUNCATE,
        ES_EVENT_TYPE_NOTIFY_CREATE,
        ES_EVENT_TYPE_NOTIFY_UNLINK,
        ES_EVENT_TYPE_NOTIFY_LINK,
        ES_EVENT_TYPE_NOTIFY_RENAME,
    ]
    /// How often a refusal that a later grant can lift (no Full Disk Access yet) is retried.
    static let retryInterval: TimeInterval = 30

    let extensionID: String
    let extensionVersion: String?

    private let lock = NSLock()
    private var ring = ESEventRing()
    private var tracker: ESProcessTracker
    private let filter = ESTargetFilter.standard
    private var currentStatus: ESStatus
    private var lastGlobalSeq: UInt64?
    private var reportedOverflow: UInt64 = 0
    private var client: OpaquePointer?

    init(extensionID: String, extensionVersion: String?, agentExecutables: Set<String>) {
        self.extensionID = extensionID
        self.extensionVersion = extensionVersion
        self.tracker = ESProcessTracker(rootExecutables: agentExecutables)
        self.currentStatus = ESStatus(
            state: .failed, extensionID: extensionID, extensionVersion: extensionVersion,
            reason: "the Endpoint Security client has not started")
    }

    // MARK: Lifecycle

    /// Create the client and subscribe; on a refusal a grant can lift, try again every
    /// ``retryInterval`` until it succeeds.
    func start() {
        let outcome = connect()
        lock.withLock { currentStatus = outcome.status(extensionID: extensionID, extensionVersion: extensionVersion) }
        daemonLog("es_new_client: \(outcome)")
        if outcome != .success, outcome.isRetryable {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.retryInterval) { [weak self] in
                self?.start()
            }
        }
    }

    private func connect() -> ESClientStart {
        var newClient: OpaquePointer?
        let result = es_new_client(&newClient) { [weak self] _, message in
            self?.handle(message)
        }
        let outcome: ESClientStart
        switch result {
        case ES_NEW_CLIENT_RESULT_SUCCESS: outcome = .success
        case ES_NEW_CLIENT_RESULT_ERR_INVALID_ARGUMENT: outcome = .invalidArgument
        case ES_NEW_CLIENT_RESULT_ERR_INTERNAL: outcome = .internalError
        case ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED: outcome = .notEntitled
        case ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED: outcome = .notPermitted
        case ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED: outcome = .notPrivileged
        case ES_NEW_CLIENT_RESULT_ERR_TOO_MANY_CLIENTS: outcome = .tooManyClients
        default: outcome = .other(Int(result.rawValue))
        }
        guard outcome == .success, let newClient else { return outcome }
        var events = Self.events
        guard es_subscribe(newClient, &events, UInt32(events.count)) == ES_RETURN_SUCCESS else {
            es_delete_client(newClient)
            return .internalError
        }
        lock.withLock { client = newClient }
        return .success
    }

    // MARK: Service

    var status: ESStatus { lock.withLock { currentStatus } }

    /// The `es-events` reply body for one drain.
    func drain(afterSeq: UInt64, maxBytes: Int) -> [String: Any] {
        lock.withLock {
            let (events, truncated) = ring.drain(afterSeq: afterSeq, maxBytes: maxBytes)
            return ESReply.body(status: currentStatus, bootID: ring.bootID, events: events, truncated: truncated)
        }
    }

    // MARK: Events

    private func handle(_ message: UnsafePointer<es_message_t>) {
        let m = message.pointee
        let process = m.process.pointee
        let pid = Self.pid(process.audit_token)
        let ppid = process.ppid
        let executable = Self.path(process.executable)
        let responsible: Int32? = m.version >= 4 ? Self.pid(process.responsible_audit_token) : nil

        lock.lock()
        defer { lock.unlock() }
        if m.version >= 4 { noteGlobalSequence(m.global_seq_num) }

        switch m.event_type {
        case ES_EVENT_TYPE_NOTIFY_FORK:
            let child = Self.pid(m.event.fork.child.pointee.audit_token)
            tracker.fork(parentPid: pid, parentPpid: ppid, parentExecutable: executable, childPid: child)
            noteOverflow()
        case ES_EVENT_TYPE_NOTIFY_EXIT:
            tracker.exit(pid: pid)
        case ES_EVENT_TYPE_NOTIFY_EXEC:
            let recorded = tracker.exec(pid: pid, ppid: ppid, responsiblePid: responsible, executable: executable)
            noteOverflow()
            guard recorded else { return }
            let target = Self.path(m.event.exec.target.pointee.executable)
            ring.append(
                ESEventRecord(
                    seq: 0, kind: .exec, pid: pid, ppid: ppid, comm: ESEventRecord.comm(forExecutable: target),
                    path: target))
        default:
            guard let (op, path, to) = Self.write(m), !filter.ignores(path),
                tracker.write(pid: pid, ppid: ppid, responsiblePid: responsible, executable: executable)
            else { return }
            ring.append(
                ESEventRecord(
                    seq: 0, kind: .write, pid: pid, ppid: ppid,
                    comm: ESEventRecord.comm(forExecutable: executable), path: path, op: op, to: to))
        }
    }

    /// Endpoint Security numbers every message it sends this client; a gap is messages it dropped.
    /// Called under the lock.
    private func noteGlobalSequence(_ seq: UInt64) {
        if let last = lastGlobalSeq, seq > last + 1 { ring.noteLost(seq - last - 1) }
        lastGlobalSeq = seq
    }

    /// Children the tracker could not hold are events this feed will miss: count them as lost.
    /// Called under the lock.
    private func noteOverflow() {
        let overflow = tracker.overflow
        if overflow > reportedOverflow {
            ring.noteLost(overflow - reportedOverflow)
            reportedOverflow = overflow
        }
    }

    /// The write operation, target and second path of a write notification; nil for one that is not a
    /// write (an `open` without write access).
    private static func write(_ m: es_message_t) -> (ESWriteOp, String, String?)? {
        switch m.event_type {
        case ES_EVENT_TYPE_NOTIFY_OPEN:
            guard let op = ESWriteOp.open(fflag: m.event.open.fflag) else { return nil }
            return (op, path(m.event.open.file), nil)
        case ES_EVENT_TYPE_NOTIFY_TRUNCATE:
            return (.truncate, path(m.event.truncate.target), nil)
        case ES_EVENT_TYPE_NOTIFY_CREATE:
            let create = m.event.create
            if create.destination_type == ES_DESTINATION_TYPE_EXISTING_FILE {
                let file = create.destination.existing_file.pointee
                return (ESWriteOp.create(mode: UInt32(file.stat.st_mode)), string(file.path), nil)
            }
            let new = create.destination.new_path
            return (
                ESWriteOp.create(mode: UInt32(new.mode)),
                join(path(new.dir), string(new.filename)), nil
            )
        case ES_EVENT_TYPE_NOTIFY_UNLINK:
            let target = m.event.unlink.target.pointee
            return (ESWriteOp.unlink(targetMode: UInt32(target.stat.st_mode)), string(target.path), nil)
        case ES_EVENT_TYPE_NOTIFY_LINK:
            let link = m.event.link
            return (.link, join(path(link.target_dir), string(link.target_filename)), path(link.source))
        case ES_EVENT_TYPE_NOTIFY_RENAME:
            let rename = m.event.rename
            let destination: String
            if rename.destination_type == ES_DESTINATION_TYPE_EXISTING_FILE {
                destination = path(rename.destination.existing_file)
            } else {
                destination = join(path(rename.destination.new_path.dir), string(rename.destination.new_path.filename))
            }
            return (.rename, path(rename.source), destination)
        default:
            return nil
        }
    }

    // MARK: Field readers

    /// The pid in an audit token. The token's layout is fixed (`audit_token_to_pid` reads `val[5]`);
    /// reading it here avoids linking libbsm for one accessor.
    static func pid(_ token: audit_token_t) -> Int32 {
        Int32(bitPattern: token.val.5)
    }

    static func string(_ token: es_string_token_t) -> String {
        guard token.length > 0, let data = token.data else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: data, count: token.length), as: UTF8.self)
    }

    static func path(_ file: UnsafeMutablePointer<es_file_t>) -> String {
        string(file.pointee.path)
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}
