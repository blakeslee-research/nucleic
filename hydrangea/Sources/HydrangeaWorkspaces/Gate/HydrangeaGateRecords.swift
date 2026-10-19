import Foundation

// The guest gate's record stream (C3 plan G1/A5, vendored patch #22): the `GateEvents` stream also
// carries resolver answers from the guest's DNS shim and cgroup bindings from vminitd, interleaved
// with the event batches in the guest's order. ``HydrangeaGateTransport/events(onBatch:)`` never sees
// a record-only message; ``HydrangeaGateTransport/records(onRecords:)`` sees all three. The
// coordinator still subscribes to events only: what the trace ingests from the records is A5's call.

/// A DNS answer the guest's resolver shim relayed (only with `capture` set on the container's DNS).
public struct HydrangeaGateResolverRecord: Sendable, Hashable {
    /// The `seq` of the last kernel event emitted before this answer, so an ingest can order it.
    public var afterSeq: UInt64
    public var qname: String
    public var qtype: UInt32
    public var cnameChain: [String]
    public var addresses: [String]
    public var ttlSeconds: UInt32
    /// The DNS response code (2 for SERVFAIL, including "no upstream answered").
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

/// A cgroup the guest agent registered for an exec, sent before that exec's first event (and
/// replayed to a subscriber that connects later).
public struct HydrangeaGateBindingRecord: Sendable, Hashable {
    public var containerID: String
    /// The exec the cgroup belongs to; `nil` for the container's init process.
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

/// One element of the guest gate's record stream, in stream order.
public enum HydrangeaGateStreamRecord: Sendable, Hashable {
    case events([HydrangeaGateRawEvent])
    case resolver(HydrangeaGateResolverRecord)
    case binding(HydrangeaGateBindingRecord)
}

extension HydrangeaGateTransport {
    /// Default: the event batches alone, each as one `.events` record (a transport whose guest
    /// sends no resolver or binding records loses nothing).
    public func records(onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void)
        async throws
    {
        try await events { batch in await onRecords([.events(batch)]) }
    }
}

extension HydrangeaGateGuestDialer {
    /// Default: the event batches alone, as for ``HydrangeaGateTransport/records(onRecords:)``.
    public func streamGateRecords(
        onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void
    ) async throws {
        try await streamGateEvents { batch in await onRecords([.events(batch)]) }
    }
}
