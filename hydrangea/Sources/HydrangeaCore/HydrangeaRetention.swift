import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let retentionRootsLog = Logger(subsystem: "com.nucleic", category: "storage")

/// A head's retained restore roots on the wire (owner decision 2026-10-31).
///
/// `checkpointRetention` appends one root per checkpoint and nothing retires them, so one lane's
/// list grows without bound: build 1026 measured a single 15.4 MB head, 8.5% under the 16 MiB frame
/// cap past which no peer could fetch heads from that host at all. The full list stays exactly
/// where it was, on disk in `heads.json` and the retention ledger, because the store's deletion
/// rules read it there. Only what crosses the wire is bounded:
///
/// - Every head a host serves keeps at most the newest `HydrangeaRetentionRootsChannel.headTailCount`
///   roots. A client that advertised `canPageHydrangeaRetentionRoots` also gets the full count and
///   digest (`bounded`).
/// - That client completes the list before anything stores or acts on it, first from a list it
///   already holds (`completed`), else from the `org.hydrangea.retention.roots` view, validated
///   against the digest (`assembled`).
/// - A head nobody could complete stays partial (`isPartial`). It is never adopted, and it claims
///   custody of only its tail, never of the full head (`equivalent`).
///
/// Ordering is the producer's (ascending by `(ownerGeneration, snapshotSeq, manifestID)`), so the
/// newest roots are the list's suffix and the tail is `suffix(headTailCount)`.
public enum HydrangeaRetentionRoots {
    /// Domain separator for `digest`; the version moves only if the encoding below does.
    static let digestDomain = "hydrangea-retention-roots-v1\n"

    // MARK: Digest

    /// Incremental form of `digest`, for hashing a prefix and a tail without joining them.
    public struct Digester {
        private var hasher = SHA256()

        public init() {
            hasher.update(data: Data(HydrangeaRetentionRoots.digestDomain.utf8))
        }

        /// Each field as a netstring (`<utf8 length>:<value>,`), integers in decimal, so no two
        /// different roots or lists encode to the same bytes.
        public mutating func add(_ root: HydrangeaRetainedRestoreRoot) {
            var bytes = Data()
            for field in [
                root.manifestID, String(root.ownerGeneration), String(root.snapshotSeq),
                root.successorCheckpointManifestID,
            ] {
                bytes.append(contentsOf: "\(field.utf8.count):".utf8)
                bytes.append(contentsOf: field.utf8)
                bytes.append(UInt8(ascii: ","))
            }
            hasher.update(data: bytes)
        }

        public mutating func add<S: Sequence>(_ roots: S)
        where S.Element == HydrangeaRetainedRestoreRoot {
            for root in roots { add(root) }
        }

        public func finalize() -> String {
            hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    /// The canonical digest of an ordered root list: lowercase hex SHA-256 over the domain line and
    /// each root's four fields in order. Hand-encoded rather than CBOR or JSON, so neither wire
    /// dialect nor key order can change it, and both sides compute it from the same function.
    public static func digest<S: Sequence>(_ roots: S) -> String
    where S.Element == HydrangeaRetainedRestoreRoot {
        var digester = Digester()
        var count = 0
        for root in roots {
            digester.add(root)
            count += 1
        }
        digestComputationObserver?(count)
        return digester.finalize()
    }

    /// Told the length of every list `digest` hashes in full. A test hook: task-local, so a test
    /// counts only its own work while the suite runs in parallel.
    @TaskLocal public static var digestComputationObserver: (@Sendable (Int) -> Void)?

    /// `digest(roots)`, memoized for long lists by the list's storage. A head value keeps its
    /// roots' buffer as it is passed around and compared, so comparing a bounded head against a
    /// full one (custody, conflict checks, a sort comparator) or bounding the same head for every
    /// client hashes the ~15 MB of a 70k-root list once rather than per call.
    public static func memoizedDigest(_ roots: [HydrangeaRetainedRestoreRoot]) -> String {
        DigestMemo.shared.digest(roots)
    }

    /// Digests of long root lists keyed by their buffer's address. Each entry keeps its list, so
    /// the buffer stays allocated and no other list can take that address while the entry lives,
    /// and a value-semantics array never changes a buffer it shares (a write to a list the memo
    /// also references copies first). Least recently used entries go past `capacity` entries or
    /// `maxRoots` roots in total.
    final class DigestMemo: @unchecked Sendable {
        static let shared = DigestMemo()

        /// Shorter lists hash in well under a millisecond and are not worth keeping.
        let minimumCount: Int
        let capacity: Int
        let maxRoots: Int
        private let lock = NSLock()
        private var entries: [UInt: (roots: [HydrangeaRetainedRestoreRoot], digest: String)] = [:]
        private var order: [UInt] = []

        // 128k roots holds the longest list seen (70k) with room for a second; at 256k the memo
        // could pin 55-60 MB of buffers only to save re-hashing.
        init(minimumCount: Int = 1_024, capacity: Int = 8, maxRoots: Int = 128 * 1_024) {
            self.minimumCount = minimumCount
            self.capacity = capacity
            self.maxRoots = maxRoots
        }

        func digest(_ roots: [HydrangeaRetainedRestoreRoot]) -> String {
            guard roots.count >= minimumCount else { return HydrangeaRetentionRoots.digest(roots) }
            let address = roots.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
            let hit = lock.withLock { () -> String? in
                guard let entry = entries[address], entry.roots.count == roots.count else {
                    return nil
                }
                order.removeAll { $0 == address }
                order.append(address)
                return entry.digest
            }
            if let hit { return hit }
            let computed = HydrangeaRetentionRoots.digest(roots)
            lock.withLock {
                if entries[address] == nil { order.append(address) }
                entries[address] = (roots, computed)
                var total = entries.values.reduce(0) { $0 + $1.roots.count }
                while let oldest = order.first, order.count > capacity || total > maxRoots,
                    oldest != address
                {
                    order.removeFirst()
                    total -= entries.removeValue(forKey: oldest)?.roots.count ?? 0
                }
            }
            return computed
        }
    }

    // MARK: Head shapes

    /// A retention this build reads, carrying only its newest tail: a stated count above the list's
    /// length. Such a head names roots it does not list, so it must be completed before it is
    /// adopted or walked.
    public static func isPartial(_ retention: HydrangeaHeadRetention?) -> Bool {
        guard let retention, retention.v == HydrangeaHeadRetention.version,
            let count = retention.retainedRestoreRootCount
        else { return false }
        return count > retention.retainedRestoreRoots.count
    }

    public static func isPartial(_ head: HydrangeaHead) -> Bool { isPartial(head.retention) }

    /// The full assertion's size and digest: stated for a bounded retention, computed for a full
    /// one. Nil for an unknown or unrecognised one.
    public static func summary(
        _ retention: HydrangeaHeadRetention?
    ) -> (count: Int, digest: String)? {
        guard let retention, retention.v == HydrangeaHeadRetention.version else { return nil }
        if let count = retention.retainedRestoreRootCount,
            let digest = retention.retainedRestoreRootsDigest
        {
            return (count, digest)
        }
        return (
            retention.retainedRestoreRoots.count,
            memoizedDigest(retention.retainedRestoreRoots)
        )
    }

    /// How many roots a retention claims: its stated count, else the length of its list.
    public static func claimedCount(_ retention: HydrangeaHeadRetention?) -> Int {
        retention?.retainedRestoreRootCount ?? retention?.retainedRestoreRoots.count ?? 0
    }

    /// `head` as a host sends it: a recognised retention longer than `tail` keeps its newest `tail`
    /// roots, with the full count and digest when `stateSummary` (the client can page). Every other
    /// head is returned unchanged, so a head that was already small encodes exactly as before.
    public static func bounded(
        _ head: HydrangeaHead, stateSummary: Bool,
        tail: Int = HydrangeaRetentionRootsChannel.headTailCount,
        digest: ([HydrangeaRetainedRestoreRoot]) -> String = memoizedDigest
    ) -> HydrangeaHead {
        guard let retention = head.retention, retention.v == HydrangeaHeadRetention.version else {
            return head
        }
        let roots = retention.retainedRestoreRoots
        let summary: (count: Int, digest: String)?
        if isPartial(retention) {
            // Never persisted, so never served; pass it on without a summary it cannot honour
            // to a client that cannot page.
            guard !stateSummary else { return head }
            summary = nil
        } else {
            guard roots.count > tail else { return head }
            summary = stateSummary ? (roots.count, digest(roots)) : nil
        }
        return replacing(
            head,
            with: HydrangeaHeadRetention(
                v: retention.v, retainedRestoreRoots: Array(roots.suffix(tail)),
                retainedRestoreRootCount: summary?.count,
                retainedRestoreRootsDigest: summary?.digest))
    }

    /// Completes a partial `head` from a list this member already holds for the same lane, which
    /// the producer only ever extends at the end: the first `count - tail.count` roots of `known`
    /// followed by the head's tail must reproduce the stated digest. Nil when they do not (more
    /// than a tail's worth of checkpoints since `known`, or a retirement), and the caller pages.
    public static func completed(
        _ head: HydrangeaHead, from known: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead? {
        guard isPartial(head), let retention = head.retention,
            let count = retention.retainedRestoreRootCount,
            let expected = retention.retainedRestoreRootsDigest
        else { return nil }
        let tail = retention.retainedRestoreRoots
        let prefixLength = count - tail.count
        guard prefixLength > 0, known.count >= prefixLength else { return nil }
        var digester = Digester()
        digester.add(known[..<prefixLength])
        digester.add(tail)
        guard digester.finalize() == expected else { return nil }
        return expanded(head, roots: Array(known[..<prefixLength]) + tail)
    }

    /// Completes a partial `head` from a view's pages: `known[..<header.start]` (what the client
    /// said it held), then `middle` (the pages, exactly `header.end - header.start` roots), then
    /// the head's own tail. Nil unless the header agrees with the head and the result reproduces
    /// the head's digest.
    public static func assembled(
        _ head: HydrangeaHead, header: HydrangeaRetentionRootsHeader,
        known: [HydrangeaRetainedRestoreRoot], middle: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead? {
        guard isPartial(head), let retention = head.retention,
            let count = retention.retainedRestoreRootCount,
            let expected = retention.retainedRestoreRootsDigest,
            header.count == count, header.digest == expected,
            header.start >= 0, header.start <= header.end,
            header.end == count - retention.retainedRestoreRoots.count,
            known.count >= header.start, middle.count == header.end - header.start
        else { return nil }
        return expanded(
            head, roots: Array(known[..<header.start]) + middle + retention.retainedRestoreRoots)
    }

    /// `head` with its full list, nil unless `roots` reproduces the head's stated count and digest.
    public static func expanded(
        _ head: HydrangeaHead, roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead? {
        // Memoized on `roots`' buffer, which the returned head keeps: comparing it later is free.
        guard let retention = head.retention, isPartial(retention),
            retention.retainedRestoreRootCount == roots.count,
            retention.retainedRestoreRootsDigest == memoizedDigest(roots)
        else { return nil }
        return replacing(
            head, with: HydrangeaHeadRetention(v: retention.v, retainedRestoreRoots: roots))
    }

    /// Whether two retentions make the same claim. Equal values do; so does a bounded one whose
    /// stated count and digest match the other's, with its tail the other's newest roots, because
    /// a host bounds only a full list it holds (a partial head is never stored, so never served).
    /// A partial head whose digest no full list matches claims nothing beyond its tail.
    public static func equivalent(
        _ lhs: HydrangeaHeadRetention?, _ rhs: HydrangeaHeadRetention?
    ) -> Bool {
        if lhs == rhs { return true }
        // Count and tail first: they are free, and most mismatches stop here before any digest.
        guard let lhs, let rhs, isPartial(lhs) || isPartial(rhs),
            lhs.v == rhs.v, claimedCount(lhs) == claimedCount(rhs)
        else { return false }
        let tail = min(lhs.retainedRestoreRoots.count, rhs.retainedRestoreRoots.count)
        guard lhs.retainedRestoreRoots.suffix(tail) == rhs.retainedRestoreRoots.suffix(tail),
            let left = summary(lhs), let right = summary(rhs)
        else { return false }
        return left.count == right.count && left.digest == right.digest
    }

    /// Whether two retentions can stand for one head at one position: the same claim
    /// (`equivalent`), or one is a no-count tail of the other. The tail is what a host sends a
    /// client that cannot page, and what an older build stores and re-advertises at the owner's
    /// position. It is not a conflict: it is the same head, held only in part. It is not custody of
    /// the longer claim either, which stays `equivalent`'s question.
    public static func compatible(
        _ lhs: HydrangeaHeadRetention?, _ rhs: HydrangeaHeadRetention?
    ) -> Bool {
        if equivalent(lhs, rhs) { return true }
        guard let lhs, let rhs else { return false }
        return isTail(lhs, of: rhs) || isTail(rhs, of: lhs)
    }

    /// `tail` states no count, lists exactly `HydrangeaRetentionRootsChannel.headTailCount` roots
    /// (what a host sends and an older build re-advertises; a suffix of any other length is some
    /// other list, e.g. an owner's list after a withdrawal, not that tail), claims fewer roots
    /// than `other`, and its roots are exactly `other`'s newest ones.
    public static func isTail(
        _ tail: HydrangeaHeadRetention, of other: HydrangeaHeadRetention
    ) -> Bool {
        let roots = tail.retainedRestoreRoots
        return tail.v == HydrangeaHeadRetention.version && other.v == tail.v
            && tail.retainedRestoreRootCount == nil && tail.retainedRestoreRootsDigest == nil
            && roots.count == HydrangeaRetentionRootsChannel.headTailCount
            && roots.count < claimedCount(other)
            && roots.count <= other.retainedRestoreRoots.count
            && other.retainedRestoreRoots.suffix(roots.count).elementsEqual(roots)
    }

    // MARK: Pages

    /// The roots a view serves: `[start, end)` of `roots`, where `end` stops before the tail the
    /// head carries and `start` skips the prefix the client proved it holds.
    public static func header(
        for roots: [HydrangeaRetainedRestoreRoot], haveCount: Int?, haveDigest: String?,
        tail: Int = HydrangeaRetentionRootsChannel.headTailCount
    ) -> HydrangeaRetentionRootsHeader {
        let end = max(0, roots.count - tail)
        var start = 0
        if let haveCount, let haveDigest, haveCount > 0, haveCount <= end,
            digest(roots[..<haveCount]) == haveDigest
        {
            start = haveCount
        }
        // The full list's digest is the memo's (the head's list is the buffer it already hashed
        // for the bounded form); only a claimed prefix is hashed here, and only when one is.
        return HydrangeaRetentionRootsHeader(
            count: roots.count, digest: memoizedDigest(roots), start: start, end: end)
    }

    /// Roots per page so a page's blob stays under `maxBytes`. A root encodes to about 230 JSON
    /// bytes; 320 leaves room for long ids, and a page always carries at least one root.
    public static func rootsPerPage(maxBytes: Int) -> Int {
        max(1, maxBytes / 320)
    }

    public static func encodePage(_ roots: ArraySlice<HydrangeaRetainedRestoreRoot>) throws -> Data {
        try ProtocolJSON.encode(Array(roots))
    }

    public static func decodePage(_ blob: Data) throws -> [HydrangeaRetainedRestoreRoot] {
        try ProtocolJSON.decode([HydrangeaRetainedRestoreRoot].self, from: blob)
    }

    // MARK: Diagnostics

    /// One notice line for a head that stayed partial, so a lane stuck behind its roots is visible
    /// rather than merely stale. Callers rate-limit (once per head).
    public static func notePartialHead(_ head: HydrangeaHead, context: String) {
        let count = head.retention?.retainedRestoreRootCount ?? 0
        let tail = head.retention?.retainedRestoreRoots.count ?? 0
        let stream = head.key.stream.rawValue
        let session = head.key.sessionID ?? "-"
        let manifest = String(head.manifestID.prefix(12))
        retentionRootsLog.notice(
            "retention roots incomplete (\(context, privacy: .public)): stream=\(stream, privacy: .public) session=\(session, privacy: .public) manifest=\(manifest, privacy: .public) roots=\(count) tail=\(tail); not adopted until the roots view completes it"
        )
    }

    private static func replacing(
        _ head: HydrangeaHead, with retention: HydrangeaHeadRetention
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, keyMissing: head.keyMissing, retention: retention,
            ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
    }
}
