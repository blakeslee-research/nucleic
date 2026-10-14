import Foundation
import HydrangeaProtocol

/// Joins connects with the guest resolver's answers, per container VM generation
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §5.2).
///
/// The resolver emits an answer *before* returning it to the client, on the same ordered stream as
/// the kernel's connects, so an answer can name a connect only if its `sourceSeq` is lower: the
/// join is by stream order, not by a time window. Ages are measured on `atMs`.
///
/// - An entry is kept for `max(ttl, 600 s)`, because connects routinely outlive short TTLs; past its
///   TTL but within that it still names the address, as `stale`.
/// - One name for the address is `exactAnswer`; several (CDNs) is `ambiguous`, with `candidates`
///   newest first and `hostname` the newest.
/// - The table holds at most ``maxAddresses`` addresses; the least recently answered goes first.
/// - An answer no connect used within ``unusedAfterMs`` becomes a `nameResolution` event: the lookup
///   may itself be the side effect.
public struct HydrangeaTraceResolverJoin: Sendable {
    public static let maxAddresses = 4_096
    public static let minRetentionMs: UInt64 = 600_000
    public static let unusedAfterMs: UInt64 = 30_000

    public struct Join: Sendable, Equatable {
        public let hostname: String?
        public let basis: HydrangeaTraceNetworkConnect.HostnameBasis
        public let candidates: [String]?
    }

    struct Entry: Sendable {
        let qname: String
        let canonical: String
        let sourceSeq: UInt64
        let atMs: UInt64
        let ttlMs: UInt64
        let answerID: Int
    }

    struct Pending: Sendable {
        let answer: HydrangeaTraceResolverAnswer
        let atMs: UInt64
        var used: Bool
    }

    private var byAddress: [String: [Entry]] = [:]
    /// Address → when it was last answered (an insertion counter), for eviction.
    private var touched: [String: UInt64] = [:]
    private var counter: UInt64 = 0
    private var pending: [Int: Pending] = [:]
    private var nextAnswerID = 0

    public init() {}

    public var addressCount: Int { byAddress.count }

    public mutating func record(
        _ answer: HydrangeaTraceResolverAnswer, sourceSeq: UInt64, atMs: UInt64
    ) {
        let id = nextAnswerID
        nextAnswerID += 1
        pending[id] = Pending(answer: answer, atMs: atMs, used: false)
        let entry = Entry(
            qname: Self.normalized(answer.qname),
            canonical: Self.normalized(answer.cnameChain.last ?? answer.qname),
            sourceSeq: sourceSeq, atMs: atMs, ttlMs: UInt64(answer.ttlSeconds) * 1_000,
            answerID: id)
        for raw in answer.addresses {
            let address = Self.normalized(raw)
            if byAddress[address] == nil, byAddress.count >= Self.maxAddresses { evictOldest() }
            byAddress[address, default: []].append(entry)
            counter += 1
            touched[address] = counter
        }
    }

    /// The hostname for a connect to `address`, seen at `sourceSeq` on the same stream.
    public mutating func join(address raw: String, sourceSeq: UInt64, atMs: UInt64) -> Join {
        let address = Self.normalized(raw)
        guard var entries = byAddress[address] else { return Join(hostname: nil, basis: .none, candidates: nil) }
        entries.removeAll { atMs > $0.atMs + max($0.ttlMs, Self.minRetentionMs) }
        if entries.isEmpty {
            byAddress[address] = nil
            touched[address] = nil
        } else {
            byAddress[address] = entries
        }
        let usable = entries.filter { $0.sourceSeq < sourceSeq }.sorted { $0.sourceSeq > $1.sourceSeq }
        guard let newest = usable.first else { return Join(hostname: nil, basis: .none, candidates: nil) }
        for entry in usable { pending[entry.answerID]?.used = true }
        let fresh = usable.filter { atMs <= $0.atMs + $0.ttlMs }
        guard !fresh.isEmpty else { return Join(hostname: newest.qname, basis: .stale, candidates: nil) }
        var names: [String] = []
        for entry in fresh where !names.contains(entry.qname) { names.append(entry.qname) }
        if names.count == 1 { return Join(hostname: names[0], basis: .exactAnswer, candidates: nil) }
        return Join(hostname: names[0], basis: .ambiguous, candidates: names)
    }

    /// Answers older than ``unusedAfterMs`` that no connect used, as `nameResolution` bodies, and
    /// forgets every answer that old.
    public mutating func drainUnused(nowMs: UInt64) -> [HydrangeaTraceNameResolution] {
        let due = pending.filter { nowMs >= $0.value.atMs + Self.unusedAfterMs }
            .sorted { $0.key < $1.key }
        var out: [HydrangeaTraceNameResolution] = []
        for (id, item) in due {
            pending[id] = nil
            guard !item.used else { continue }
            out.append(HydrangeaTraceNameResolution(
                qname: item.answer.qname, answers: item.answer.cnameChain + item.answer.addresses,
                rcode: item.answer.rcode))
        }
        return out
    }

    private mutating func evictOldest() {
        guard let oldest = touched.min(by: { $0.value < $1.value })?.key else { return }
        byAddress[oldest] = nil
        touched[oldest] = nil
    }

    static func normalized(_ value: String) -> String {
        var lowered = value.lowercased()
        if lowered.hasSuffix("."), lowered.count > 1 { lowered.removeLast() }
        return lowered
    }
}
