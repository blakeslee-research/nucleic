import Foundation

// The coordinator's per-container binding table (C3 plan A5, pre-publish half): what the guest's
// resolver shim and vminitd told the host (the records of vendored patch #22), kept so a connect
// event can be named while it is still in hand. Pure value logic, like the projection.
//
// The node's trace keeps its own stream-ordered join (`HydrangeaTraceResolverJoin`) for the chain;
// this table is the gate's own view, so the host can name a connect (`HydrangeaGateEvent.resolution`)
// without waiting for the trace. It is empty until the guest sends resolver records, which needs
// `capture` on the container's DNS (not set until the `-nucleic7` publish).

/// The name a connect's address was resolved from.
public struct HydrangeaGateNameResolution: Sendable, Hashable {
    public enum Basis: String, Sendable, Hashable {
        /// Exactly one name answered for the address within its TTL.
        case exactAnswer
        /// Several names answered for it (CDNs); `hostname` is the newest.
        case ambiguous
        /// Past the TTL but within the retention: the name probably still holds.
        case stale
    }

    public let hostname: String
    public let basis: Basis
    /// Every name, newest first, when ``basis`` is `ambiguous`.
    public let candidates: [String]?

    public init(hostname: String, basis: Basis, candidates: [String]? = nil) {
        self.hostname = hostname
        self.basis = basis
        self.candidates = candidates
    }
}

/// One container VM generation's name <-> address <-> pid table, time-bounded.
public struct HydrangeaGateBindingTable: Sendable {
    /// An answer names its address for `max(ttl, minRetention)`: connects routinely outlive short
    /// TTLs. Within the TTL it is `exactAnswer`/`ambiguous`, past it `stale`.
    public static let minRetention: TimeInterval = 600
    public static let maxAddresses = 4_096
    public static let maxCgroups = 1_024
    public static let maxPids = 512
    public static let maxContactsPerPid = 16

    /// A cgroup vminitd registered for an exec.
    public struct CgroupBinding: Sendable, Hashable {
        public let execID: String?
        public let subjectID: UInt64
    }

    /// One connect a pid made to a named address.
    public struct Contact: Sendable, Hashable {
        public let address: String
        public let resolution: HydrangeaGateNameResolution
        public let at: Date
    }

    struct Entry {
        let qname: String
        let afterSeq: UInt64
        let answeredAt: Date
        let ttl: TimeInterval
        let touch: UInt64
    }

    struct PidState {
        var cgroupID: UInt64
        var contacts: [Contact] = []
        var touch: UInt64
    }

    private var byAddress: [String: [Entry]] = [:]
    private var cgroups: [UInt64: CgroupBinding] = [:]
    private var cgroupOrder: [UInt64] = []
    private var pids: [UInt32: PidState] = [:]
    private var counter: UInt64 = 0

    /// Answers refused for rcode, an empty answer set, or a non-address query type.
    public private(set) var ignoredAnswers = 0

    public init() {}

    public var addressCount: Int { byAddress.count }
    public var cgroupCount: Int { cgroups.count }

    // MARK: Records

    /// Take one resolver or binding record (an `.events` record is not the table's: see
    /// ``observe(_:at:)``).
    public mutating func ingest(_ record: HydrangeaGateStreamRecord, at now: Date) {
        switch record {
        case .events: break
        case .resolver(let answer): ingest(answer, at: now)
        case .binding(let binding): ingest(binding)
        }
    }

    public mutating func ingest(_ answer: HydrangeaGateResolverRecord, at now: Date) {
        // A (1) and AAAA (28) answers that succeeded (rcode 0) are the only ones that name an address.
        guard answer.rcode == 0, answer.qtype == 1 || answer.qtype == 28, !answer.addresses.isEmpty,
            !answer.qname.isEmpty
        else {
            ignoredAnswers += 1
            return
        }
        let qname = Self.normalizedName(answer.qname)
        for raw in answer.addresses {
            let address = Self.normalizedAddress(raw)
            if byAddress[address] == nil, byAddress.count >= Self.maxAddresses { evictOldestAddress() }
            counter += 1
            byAddress[address, default: []].append(Entry(
                qname: qname, afterSeq: answer.afterSeq, answeredAt: now,
                ttl: TimeInterval(answer.ttlSeconds), touch: counter))
        }
    }

    public mutating func ingest(_ binding: HydrangeaGateBindingRecord) {
        if cgroups[binding.cgroupID] == nil {
            cgroupOrder.append(binding.cgroupID)
            if cgroupOrder.count > Self.maxCgroups {
                cgroups[cgroupOrder.removeFirst()] = nil
            }
        }
        cgroups[binding.cgroupID] = CgroupBinding(
            execID: binding.execID, subjectID: binding.subjectID)
    }

    // MARK: Events

    /// Account one event in stream order: tracks pid ownership (an `exec` or a changed cgroup ends
    /// the pid's previous process, so a reused pid does not inherit its names) and, for a
    /// connect to a resolved IP, returns its name and files it under the pid.
    public mutating func observe(_ event: HydrangeaGateEvent, at now: Date) -> HydrangeaGateNameResolution? {
        let cgroup = event.cgroupID ?? 0
        if event.kind == .exec || (pids[event.pid].map { $0.cgroupID != cgroup } ?? false) {
            pids[event.pid] = nil
        }
        guard event.kind == .connect, let address = Self.connectAddress(event.target),
            let resolution = resolve(address: address, seq: event.seq, at: now)
        else { return nil }
        counter += 1
        var state = pids[event.pid] ?? PidState(cgroupID: cgroup, touch: counter)
        state.touch = counter
        state.contacts.append(Contact(address: address, resolution: resolution, at: now))
        if state.contacts.count > Self.maxContactsPerPid {
            state.contacts.removeFirst(state.contacts.count - Self.maxContactsPerPid)
        }
        if pids[event.pid] == nil, pids.count >= Self.maxPids,
            let oldest = pids.min(by: { $0.value.touch < $1.value.touch })?.key
        {
            pids[oldest] = nil
        }
        pids[event.pid] = state
        return resolution
    }

    /// The name for `address`, from the answers that preceded stream position `seq`.
    public mutating func resolve(
        address raw: String, seq: UInt64, at now: Date
    ) -> HydrangeaGateNameResolution? {
        let address = Self.normalizedAddress(raw)
        guard var entries = byAddress[address] else { return nil }
        entries.removeAll { now.timeIntervalSince($0.answeredAt) > max($0.ttl, Self.minRetention) }
        byAddress[address] = entries.isEmpty ? nil : entries
        let usable = entries.filter { $0.afterSeq < seq }.sorted {
            ($0.afterSeq, $0.touch) > ($1.afterSeq, $1.touch)
        }
        guard let newest = usable.first else { return nil }
        let fresh = usable.filter { now.timeIntervalSince($0.answeredAt) <= $0.ttl }
        guard !fresh.isEmpty else {
            return HydrangeaGateNameResolution(hostname: newest.qname, basis: .stale)
        }
        var names: [String] = []
        for entry in fresh where !names.contains(entry.qname) { names.append(entry.qname) }
        if names.count == 1 { return HydrangeaGateNameResolution(hostname: names[0], basis: .exactAnswer) }
        return HydrangeaGateNameResolution(hostname: names[0], basis: .ambiguous, candidates: names)
    }

    // MARK: Queries

    /// The cgroup vminitd registered, if its record has arrived.
    public func binding(cgroupID: UInt64) -> CgroupBinding? { cgroups[cgroupID] }

    /// The named connects the pid's current process made, oldest first.
    public func contacts(pid: UInt32) -> [Contact] { pids[pid]?.contacts ?? [] }

    // MARK: Internals

    private mutating func evictOldestAddress() {
        let oldest = byAddress.min {
            ($0.value.map(\.touch).max() ?? 0) < ($1.value.map(\.touch).max() ?? 0)
        }
        if let oldest { byAddress[oldest.key] = nil }
    }

    static func normalizedName(_ name: String) -> String {
        var n = name.lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        return n
    }

    static func normalizedAddress(_ address: String) -> String { address.lowercased() }

    /// The IP address of a `tcp4 1.2.3.4:443` / `tcp6 [::1]:443` / `udp4 1.2.3.4:443` /
    /// `udp6 [::1]:443` connect target; nil for any other family (only IPs can have been
    /// resolved).
    static func connectAddress(_ target: String) -> String? {
        let parts = target.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let rest = String(parts[1])
        switch parts[0] {
        case "tcp4", "udp4":
            guard let colon = rest.lastIndex(of: ":") else { return rest }
            return String(rest[..<colon])
        case "tcp6", "udp6":
            guard rest.hasPrefix("["), let close = rest.firstIndex(of: "]") else { return rest }
            return String(rest[rest.index(after: rest.startIndex)..<close])
        default:
            return nil
        }
    }
}
