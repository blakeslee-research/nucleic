import Foundation
import HydrangeaProtocol

// The hydrangeaOS kernel gate's event decoding (C1 plan §5.3, slice W3): a guest's raw records, the
// attributed host-facing event, and the bounded hand-off between the per-container streams and the
// host's one consumer. Pure value logic, like the projection.

/// One guest gate event before attribution — a platform-neutral mirror of the vendored
/// `GateEvent`, so decoding is testable without Containerization.
public struct HydrangeaGateRawEvent: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case exec, write, read, connect, mount, unknown(Int) }
    public enum Action: Sendable, Hashable { case observed, wouldDeny, denied, reported, unknown(Int) }

    public var seq: UInt64
    public var subjectID: UInt64
    public var cgroupID: UInt64
    /// Total kernel ring drops so far; a jump between events means events were lost in the guest.
    public var dropped: UInt64
    public var pid: UInt32
    public var kind: Kind
    public var action: Action
    public var aux: UInt32
    public var comm: String
    public var path: String

    public init(
        seq: UInt64, subjectID: UInt64, cgroupID: UInt64 = 0, dropped: UInt64 = 0, pid: UInt32,
        kind: Kind, action: Action, aux: UInt32 = 0, comm: String, path: String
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

/// The host-facing kernel gate event: what a session did inside a container VM and what the gate
/// decided. Delivered to the host in batches through ``HydrangeaGateCoordinator/sink``.
public struct HydrangeaGateEvent: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case exec
        case write
        /// A read of a path a report rule marks as a credential.
        case credentialRead
        case connect
        case mount
        case unknown
    }

    public enum Verdict: String, Sendable, Hashable, Codable {
        /// Allowed and reported (includes a reported credential read).
        case observed
        /// Observe mode: a lock rule would have denied this write; it was allowed.
        case wouldDeny
        /// Enforce mode: denied with EPERM.
        case denied
    }

    /// Write operation of a `.write` event (the kernel's `aux`).
    public enum WriteOperation: UInt32, Sendable, Hashable, Codable {
        case openForWrite = 1, truncate, create, unlink, rmdir, symlink, link, rename
    }

    /// The container's stable **logical** name (a shared control container's, a session
    /// container's, a scratch box's) — not the randomized physical one.
    public let containerID: String
    /// The session the acting task is attributed to — its lock identity, so a worker reports as
    /// the supervisor it writes for. nil when the subject is unknown to this host.
    public let sessionID: SessionID?
    public let kind: Kind
    /// File or exec path, or for `.connect` the address (e.g. `tcp4 1.2.3.4:443`).
    public let target: String
    public let verdict: Verdict
    /// Host receive time (the kernel record carries no wall clock).
    public let timestamp: Date
    /// Guest-monotonic sequence number, unique within one container VM generation.
    public let seq: UInt64
    public let pid: UInt32
    /// The acting task's `comm` (≤ 15 bytes).
    public let command: String
    public let writeOperation: WriteOperation?
    /// `.connect` destination port.
    public let port: UInt32?
    /// The kernel subject the record named (per lock identity, not per session).
    public let subjectID: UInt64
    /// The acting task's cgroup, which is per exec; nil when the kernel did not name one. The trace
    /// (C3 §2.3) uses it to tell sessions that share a subject apart.
    public let cgroupID: UInt64?
    /// The container VM generation `seq` belongs to; empty when not known. A restart resets `seq`,
    /// so the trace keys its dedup on this too.
    public let generationID: String
    /// The kernel ring's cumulative drop counter as of this record: a jump between records means
    /// events were lost in the guest.
    public let guestDropped: UInt64
    /// For a `.connect` to an address the guest's resolver answered: the name it was resolved from
    /// (C3 A5, from the coordinator's binding table). nil until the guest sends resolver records.
    public let resolution: HydrangeaGateNameResolution?

    public var id: String { "\(containerID)#\(seq)" }

    public init(
        containerID: String, sessionID: SessionID?, kind: Kind, target: String, verdict: Verdict,
        timestamp: Date, seq: UInt64, pid: UInt32, command: String,
        writeOperation: WriteOperation? = nil, port: UInt32? = nil,
        subjectID: UInt64 = 0, cgroupID: UInt64? = nil, generationID: String = "",
        guestDropped: UInt64 = 0, resolution: HydrangeaGateNameResolution? = nil
    ) {
        self.resolution = resolution
        self.subjectID = subjectID
        self.cgroupID = cgroupID
        self.generationID = generationID
        self.guestDropped = guestDropped
        self.containerID = containerID
        self.sessionID = sessionID
        self.kind = kind
        self.target = target
        self.verdict = verdict
        self.timestamp = timestamp
        self.seq = seq
        self.pid = pid
        self.command = command
        self.writeOperation = writeOperation
        self.port = port
    }

    /// This event with its connect named.
    public func resolved(_ resolution: HydrangeaGateNameResolution?) -> HydrangeaGateEvent {
        HydrangeaGateEvent(
            containerID: containerID, sessionID: sessionID, kind: kind, target: target,
            verdict: verdict, timestamp: timestamp, seq: seq, pid: pid, command: command,
            writeOperation: writeOperation, port: port, subjectID: subjectID, cgroupID: cgroupID,
            generationID: generationID, guestDropped: guestDropped, resolution: resolution)
    }

    /// Attribute and type one raw guest event.
    public init(
        raw: HydrangeaGateRawEvent, containerID: String, session: SessionID?, at timestamp: Date,
        generationID: String = ""
    ) {
        let kind: Kind
        switch raw.kind {
        case .exec: kind = .exec
        case .write: kind = .write
        case .read: kind = .credentialRead
        case .connect: kind = .connect
        case .mount: kind = .mount
        case .unknown: kind = .unknown
        }
        let verdict: Verdict
        switch raw.action {
        case .wouldDeny: verdict = .wouldDeny
        case .denied: verdict = .denied
        case .observed, .reported, .unknown: verdict = .observed
        }
        self.init(
            containerID: containerID, sessionID: session, kind: kind, target: raw.path,
            verdict: verdict, timestamp: timestamp, seq: raw.seq, pid: raw.pid, command: raw.comm,
            writeOperation: kind == .write ? WriteOperation(rawValue: raw.aux) : nil,
            port: kind == .connect ? raw.aux : nil,
            subjectID: raw.subjectID, cgroupID: raw.cgroupID == 0 ? nil : raw.cgroupID,
            generationID: generationID, guestDropped: raw.dropped)
    }
}

/// Bounded hand-off of event batches from the per-container streams to the host. A consumer that
/// is absent or slower than the guests never grows memory: the buffer keeps the newest `capacity`
/// batches, and every batch it sheds is counted in `droppedBatches` / `droppedEvents`.
public final class HydrangeaGateEventSink: @unchecked Sendable {
    public let stream: AsyncStream<[HydrangeaGateEvent]>
    private let continuation: AsyncStream<[HydrangeaGateEvent]>.Continuation
    private let lock = NSLock()
    private var droppedBatchCount: UInt64 = 0
    private var droppedEventCount: UInt64 = 0

    public init(capacity: Int = 64) {
        (stream, continuation) = AsyncStream<[HydrangeaGateEvent]>.makeStream(
            bufferingPolicy: .bufferingNewest(capacity))
    }

    public func yield(_ batch: [HydrangeaGateEvent]) {
        guard !batch.isEmpty else { return }
        switch continuation.yield(batch) {
        case .dropped(let shed):
            lock.withLock {
                droppedBatchCount += 1
                droppedEventCount += UInt64(shed.count)
            }
        case .terminated:
            lock.withLock {
                droppedBatchCount += 1
                droppedEventCount += UInt64(batch.count)
            }
        case .enqueued:
            break
        @unknown default:
            break
        }
    }

    public var droppedBatches: UInt64 { lock.withLock { droppedBatchCount } }
    public var droppedEvents: UInt64 { lock.withLock { droppedEventCount } }
}
