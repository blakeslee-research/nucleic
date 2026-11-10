import Foundation
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let garbageCollectionLog = Logger(subsystem: "com.nucleic", category: "gc")

// Streaming GC (scout 1026 §4b): the compact manifest graph that `collectGarbage` and retention
// adoption read instead of a dictionary of decoded manifests.
//
// The dictionary held every `HydrangeaManifest` of a project for the whole pass, twice (GC, then
// adoption), at ~120 B resident per shard reference: a 117 GB project's hourly pass was a
// 0.6 to 0.9 GB footprint spike. The graph keeps exactly what the two consumers read — parent
// links, each manifest's shard references, and adoption's handful of scalars — as dense indices:
// one `UInt32` per shard reference into a table of distinct `(shard, declared byteCount)` pairs,
// which in turn index one table of distinct shard ids. Manifests are decoded one at a time and
// dropped as soon as they are recorded.
//
// The graph is cached per project between passes. That is safe because a manifest id is the
// content address of its blob: an entry recorded for an id can never describe other content. Each
// pass still re-checks every listed manifest's file stamp (device, size, mtime, ctime) and
// the project key, and re-verifies any manifest whose stamp moved, so a file rewritten behind the
// store's back is decoded again exactly as the dictionary version would have decoded it.
//
// A stamp only vouches once it has *settled*: it is recorded only when the file's ctime is at
// least two full seconds older than the moment it was observed (`HydrangeaManifestStampTrust`).
// Linux filesystems stamp ctime from a coarse clock (ext4 hands every write inside one jiffy the
// same value), so a manifest rewritten in the very tick of its recording would otherwise keep a
// stamp equal to the one the cache holds. A fresh entry records no stamp, is read again by the
// next pass, and is trusted from then on; on a nanosecond-ctime filesystem (APFS) that costs one
// extra decode for a manifest under two seconds old and nothing for any other.

// MARK: - Ids

/// A manifest or shard id packed for the graph. Every id this store writes is 64 lowercase hex
/// (`HydrangeaCrypto.blobID`) and packs into four words; anything else — a parent or shard id a
/// decryptable manifest merely *claims* — is kept verbatim in the graph's side table, so lookups
/// and the ids a report names are exactly the strings the manifests carried.
struct HydrangeaGraphID: Hashable, Sendable {
    var w0: UInt64
    var w1: UInt64
    var w2: UInt64
    var w3: UInt64
    /// -1 for a packed hex id; otherwise the index of the verbatim string.
    var exotic: Int32

    /// The packed form of a canonical id, or nil when `id` is not 64 lowercase hex.
    static func canonical(_ id: String) -> HydrangeaGraphID? {
        var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        var count = 0
        for byte in id.utf8 {
            let nibble: UInt64
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): nibble = UInt64(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): nibble = UInt64(byte - UInt8(ascii: "a") + 10)
            default: return nil
            }
            guard count < 64 else { return nil }
            switch count / 16 {
            case 0: words.0 = words.0 << 4 | nibble
            case 1: words.1 = words.1 << 4 | nibble
            case 2: words.2 = words.2 << 4 | nibble
            default: words.3 = words.3 << 4 | nibble
            }
            count += 1
        }
        guard count == 64 else { return nil }
        return HydrangeaGraphID(w0: words.0, w1: words.1, w2: words.2, w3: words.3, exotic: -1)
    }

    /// The hex string of a packed id.
    var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes = [UInt8](repeating: 0, count: 64)
        for (wordIndex, word) in [w0, w1, w2, w3].enumerated() {
            for nibble in 0..<16 {
                bytes[wordIndex * 16 + nibble] = digits[Int((word >> (60 - 4 * nibble)) & 0xF)]
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - File stamp

/// Enough of a manifest file's identity to vouch for a cached entry without reading the file. The
/// ctime is what makes it complete: no user-level API can set it, and every write, truncate,
/// chmod, attribute change, and rename-over moves it, so even an in-place rewrite that restores
/// size and mtime (a test backdating files does exactly that) still moves the stamp. The inode is
/// deliberately left out: ctime already covers a replacement, and a virtiofs mount re-issues inode
/// numbers whenever its inode cache evicts, which would turn every pass into a full decode there.
struct HydrangeaManifestFileStamp: Equatable, Sendable {
    var device: UInt64
    var size: UInt64
    /// Nanoseconds since the epoch (exact until 2262).
    var modifiedNs: Int64
    var changedNs: Int64

    /// The stamp of a node that has none; equal to no real file's.
    static let unknown = HydrangeaManifestFileStamp(
        device: .max, size: .max, modifiedNs: .min, changedNs: .min)

    private init(device: UInt64, size: UInt64, modifiedNs: Int64, changedNs: Int64) {
        self.device = device
        self.size = size
        self.modifiedNs = modifiedNs
        self.changedNs = changedNs
    }

    /// nil when the path cannot be stat'ed or is not a regular file; such an entry is never vouched for.
    init?(path: String) {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = UInt64(truncatingIfNeeded: st.st_dev)
        size = UInt64(truncatingIfNeeded: st.st_size)
        #if canImport(Darwin)
        modifiedNs = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        changedNs = Int64(st.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_ctimespec.tv_nsec)
        #else
        modifiedNs = Int64(st.st_mtim.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtim.tv_nsec)
        changedNs = Int64(st.st_ctim.tv_sec) &* 1_000_000_000 &+ Int64(st.st_ctim.tv_nsec)
        #endif
    }
}

/// When a stamp may vouch for a cached entry. A stamp is trusted only if the file's ctime is at
/// least `settleNs` older than `nowNs()` as read just before the file was stat'ed: any later
/// rewrite then lands in a later clock tick (every filesystem's tick is finer than the default
/// window) and so cannot reproduce the recorded ctime. A ctime in the future of `nowNs()` never
/// settles, which is the safe direction for a skewed network mount. Tests replace the clock.
struct HydrangeaManifestStampTrust: Sendable {
    /// Two full seconds: FAT and exFAT stamp ctime at 2 s granularity, the coarsest of any
    /// filesystem a store lives on (ext4's jiffy, HFS+/ext3's 1 s and APFS's nanoseconds are all
    /// finer), so a rewrite after the window always lands in a later tick.
    static let defaultSettleNs: Int64 = 2_000_000_000

    var settleNs: Int64 = HydrangeaManifestStampTrust.defaultSettleNs
    /// Nanoseconds since the epoch.
    var nowNs: @Sendable () -> Int64 = {
        Int64((Date().timeIntervalSince1970 * 1_000_000_000).rounded())
    }

    func isSettled(_ stamp: HydrangeaManifestFileStamp, observedAtNs: Int64) -> Bool {
        stamp.changedNs <= observedAtNs &- settleNs
    }
}

// MARK: - Graph

/// One project's manifests as a compact graph (see the file comment). Node indices and shard
/// ordinals are stable only until the next synchronizing call, so no caller holds one across a
/// suspension point.
struct HydrangeaManifestGraph: Sendable {
    struct Node: Sendable {
        var id: HydrangeaGraphID
        /// The parent's node index, -1 for none. A parent this store does not hold is a
        /// placeholder node (`present == false`), so the id a failed walk reports is preserved.
        var parent: Int32 = -1
        var firstRef: UInt32 = 0
        var refCount: UInt32 = 0
        /// Indices into `strings`; -1 for nil.
        var owner: Int32 = -1
        var session: Int32 = -1
        var stream: HydrangeaStreamKind = .history
        var present = false
        var ownerGeneration: UInt64 = 0
        var snapshotSeq: UInt64 = 0
        /// `.unknown` until a stat succeeds; it vouches for nothing.
        var stamp = HydrangeaManifestFileStamp.unknown
    }

    /// One distinct `(shard, declared byteCount)` pair. A manifest may declare a size for a shard
    /// that disagrees with another manifest's; the mark checks each declaration it reaches first,
    /// exactly as the dictionary walk did, so both are kept.
    struct ShardRef: Hashable, Sendable {
        var shard: UInt32
        var byteCount: UInt64
    }

    /// The project key every recorded entry was verified with. A different key empties the graph.
    private(set) var key: HydrangeaCrypto.ProjectKey?
    /// Survives a re-key and a compaction: the graph is the only place the rule can live, since
    /// the store creates it on demand from several call sites.
    var stampTrust = HydrangeaManifestStampTrust()
    private(set) var nodes: [Node] = []
    private var nodeIndex: [HydrangeaGraphID: Int32] = [:]
    /// Every manifest's references, contiguous per manifest: indices into `shardRefs`.
    private(set) var refs: [UInt32] = []
    private(set) var shardRefs: [ShardRef] = []
    private var shardRefIndex: [ShardRef: UInt32] = [:]
    /// Distinct shard ids; a shard ordinal indexes this.
    private(set) var shardIDs: [HydrangeaGraphID] = []
    private var shardIndex: [HydrangeaGraphID: UInt32] = [:]
    private var strings: [String] = []
    private var stringIndex: [String: Int32] = [:]
    private var exoticIDs: [String] = []
    private var exoticIndex: [String: Int32] = [:]
    /// References owned by manifests that have since been forgotten; reclaimed by compaction.
    private(set) var deadRefs = 0
    private(set) var presentCount = 0

    init(key: HydrangeaCrypto.ProjectKey?) {
        self.key = key
    }

    var shardCount: Int { shardIDs.count }
    var liveRefCount: Int { refs.count - deadRefs }

    // MARK: Lookup

    private func graphID(lookingUp id: String) -> HydrangeaGraphID? {
        if let packed = HydrangeaGraphID.canonical(id) { return packed }
        guard let index = exoticIndex[id] else { return nil }
        return HydrangeaGraphID(w0: 0, w1: 0, w2: 0, w3: 0, exotic: index)
    }

    private mutating func graphID(interning id: String) -> HydrangeaGraphID {
        if let packed = HydrangeaGraphID.canonical(id) { return packed }
        let index: Int32
        if let existing = exoticIndex[id] {
            index = existing
        } else {
            index = Int32(exoticIDs.count)
            exoticIDs.append(id)
            exoticIndex[id] = index
        }
        return HydrangeaGraphID(w0: 0, w1: 0, w2: 0, w3: 0, exotic: index)
    }

    private func string(_ id: HydrangeaGraphID) -> String {
        id.exotic < 0 ? id.hex : exoticIDs[Int(id.exotic)]
    }

    /// The node of a manifest this store holds, by id.
    func presentNode(_ id: String) -> Int32? {
        guard let packed = graphID(lookingUp: id), let index = nodeIndex[packed],
              nodes[Int(index)].present
        else { return nil }
        return index
    }

    func idString(_ node: Int32) -> String { string(nodes[Int(node)].id) }

    /// The parent's node — present or a placeholder — or nil for a chain start.
    func parentNode(_ node: Int32) -> Int32? {
        let parent = nodes[Int(node)].parent
        return parent < 0 ? nil : parent
    }

    func parentID(_ node: Int32) -> String? { parentNode(node).map(idString) }

    func refRange(_ node: Int32) -> Range<Int> {
        let entry = nodes[Int(node)]
        return Int(entry.firstRef)..<Int(entry.firstRef) + Int(entry.refCount)
    }

    func shardIDString(_ shard: UInt32) -> String { string(shardIDs[Int(shard)]) }

    /// The ordinal of a shard some held manifest references, by id; nil means unreferenced.
    func shardOrdinal(_ id: String) -> UInt32? {
        graphID(lookingUp: id).flatMap { shardIndex[$0] }
    }

    func ownerDeviceID(_ node: Int32) -> String? {
        let owner = nodes[Int(node)].owner
        return owner < 0 ? nil : strings[Int(owner)]
    }

    func sessionID(_ node: Int32) -> String? {
        let session = nodes[Int(node)].session
        return session < 0 ? nil : strings[Int(session)]
    }

    // MARK: Recording

    private mutating func node(interning id: String) -> Int32 {
        let packed = graphID(interning: id)
        if let existing = nodeIndex[packed] { return existing }
        let index = Int32(nodes.count)
        nodes.append(Node(id: packed))
        nodeIndex[packed] = index
        return index
    }

    private mutating func stringIndex(interning value: String?) -> Int32 {
        guard let value else { return -1 }
        if let existing = stringIndex[value] { return existing }
        let index = Int32(strings.count)
        strings.append(value)
        stringIndex[value] = index
        return index
    }

    private mutating func shardRef(interning id: String, byteCount: UInt64) -> UInt32 {
        let packed = graphID(interning: id)
        let shard: UInt32
        if let existing = shardIndex[packed] {
            shard = existing
        } else {
            shard = UInt32(shardIDs.count)
            shardIDs.append(packed)
            shardIndex[packed] = shard
        }
        let ref = ShardRef(shard: shard, byteCount: byteCount)
        if let existing = shardRefIndex[ref] { return existing }
        let index = UInt32(shardRefs.count)
        shardRefs.append(ref)
        shardRefIndex[ref] = index
        return index
    }

    /// Records one verified manifest. Its decoded form is not retained.
    mutating func record(
        id: String, manifest: HydrangeaManifest, stamp: HydrangeaManifestFileStamp?
    ) {
        let index = node(interning: id)
        if nodes[Int(index)].present {
            // Same content address, so the same content: only the stamp can have moved.
            nodes[Int(index)].stamp = stamp ?? .unknown
            return
        }
        let parent = manifest.parentManifest.map { node(interning: $0) } ?? -1
        let firstRef = UInt32(refs.count)
        // Geometric, not exact: an exact reservation per manifest reallocates (and copies) the
        // whole table for every manifest recorded. `shrinkToFit` trims the slack once built.
        let neededRefs = refs.count + manifest.shards.count
        if refs.capacity < neededRefs {
            refs.reserveCapacity(Swift.max(neededRefs, refs.capacity * 2))
        }
        for shard in manifest.shards {
            refs.append(shardRef(interning: shard.id, byteCount: shard.byteCount))
        }
        var entry = nodes[Int(index)]
        entry.parent = parent
        entry.firstRef = firstRef
        entry.refCount = UInt32(manifest.shards.count)
        entry.owner = stringIndex(interning: manifest.ownerDeviceID)
        entry.session = stringIndex(interning: manifest.sessionID)
        entry.stream = manifest.stream
        entry.present = true
        entry.ownerGeneration = manifest.ownerGeneration
        entry.snapshotSeq = manifest.snapshotSeq
        entry.stamp = stamp ?? .unknown
        nodes[Int(index)] = entry
        presentCount += 1
    }

    /// Demotes a held manifest to a placeholder: the store no longer holds it (or can no longer
    /// verify it), so no walk may treat it as present.
    mutating func forget(_ node: Int32) {
        guard nodes[Int(node)].present else { return }
        deadRefs += Int(nodes[Int(node)].refCount)
        nodes[Int(node)].present = false
        nodes[Int(node)].refCount = 0
        nodes[Int(node)].parent = -1
        nodes[Int(node)].stamp = .unknown
        presentCount -= 1
    }

    // MARK: Synchronizing with the store

    /// What bringing one listed manifest up to date cost.
    enum Refresh: Equatable {
        /// The stamp vouched for the recorded entry; nothing was read.
        case cached
        /// Read, verified, and recorded (or re-verified).
        case decoded
        /// Unreadable, not this content address, undecryptable, or another project's.
        case unreadable
    }

    /// Brings one listed manifest up to date: a stamp the cache recorded vouches for the entry;
    /// anything else is read and verified exactly as the dictionary pass verified every manifest.
    mutating func refresh(
        _ url: URL, project: UUID, crypto: HydrangeaCrypto
    ) -> (node: Int32?, outcome: Refresh) {
        let id = url.lastPathComponent
        // Read before the stat, so a write after the stat is after this moment too.
        let observedAtNs = stampTrust.nowNs()
        let stamp = HydrangeaManifestFileStamp(path: url.path)
        let held = presentNode(id)
        if let held, let stamp, nodes[Int(held)].stamp == stamp {
            return (held, .cached)
        }
        let verified: HydrangeaManifest? = Self.autoreleasing {
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == id,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project
            else { return nil }
            return manifest
        }
        guard let verified else {
            if let held { forget(held) }
            return (nil, .unreadable)
        }
        // A stamp younger than the settle window vouches for nothing: the entry is read again.
        let settled = stamp.flatMap {
            stampTrust.isSettled($0, observedAtNs: observedAtNs) ? $0 : nil
        }
        record(id: id, manifest: verified, stamp: settled)
        return (presentNode(id), .decoded)
    }

    /// Makes the graph hold exactly the listed manifests, without suspending: every listed one is
    /// refreshed in listing order and every held one the listing no longer names is forgotten.
    /// Returns the first listed id that cannot be verified, with the graph left consistent.
    mutating func synchronize(
        with manifestURLs: [URL], project: UUID, key: HydrangeaCrypto.ProjectKey
    ) -> (unreadable: String?, decoded: Int) {
        adopt(key: key)
        let crypto = HydrangeaCrypto(projectKey: key)
        var listed = [Bool](repeating: false, count: nodes.count)
        var decoded = 0
        for url in manifestURLs {
            let (node, outcome) = refresh(url, project: project, crypto: crypto)
            if outcome == .decoded { decoded += 1 }
            guard let node else { return (url.lastPathComponent, decoded) }
            if Int(node) >= listed.count {
                listed.append(contentsOf: repeatElement(false, count: nodes.count - listed.count))
            }
            listed[Int(node)] = true
        }
        for index in nodes.indices where nodes[index].present
            && (index >= listed.count || !listed[index])
        {
            forget(Int32(index))
        }
        compactIfWasteful()
        shrinkToFit()
        return (nil, decoded)
    }

    /// Re-keys the graph for `key`, emptying it if the key changed. The warm phase calls this
    /// before refreshing one manifest at a time.
    mutating func adopt(key: HydrangeaCrypto.ProjectKey) {
        guard self.key != key else { return }
        let trust = stampTrust
        self = HydrangeaManifestGraph(key: key)
        stampTrust = trust
    }

    // MARK: Compaction

    /// Rebuilds the tables from the held manifests once forgotten ones own most of the
    /// references, so a long-lived cache never grows past about twice its live size.
    mutating func compactIfWasteful() {
        guard deadRefs > 4096, deadRefs * 2 > refs.count else { return }
        var compacted = HydrangeaManifestGraph(key: key)
        compacted.stampTrust = stampTrust
        var refRemap = [UInt32](repeating: .max, count: shardRefs.count)
        compacted.refs.reserveCapacity(liveRefCount)
        for index in nodes.indices where nodes[index].present {
            let old = nodes[index]
            let newIndex = compacted.node(interning: string(old.id))
            let parent = old.parent < 0
                ? Int32(-1) : compacted.node(interning: string(nodes[Int(old.parent)].id))
            let firstRef = UInt32(compacted.refs.count)
            for position in Int(old.firstRef)..<Int(old.firstRef) + Int(old.refCount) {
                let ref = Int(refs[position])
                if refRemap[ref] == .max {
                    let entry = shardRefs[ref]
                    refRemap[ref] = compacted.shardRef(
                        interning: string(shardIDs[Int(entry.shard)]), byteCount: entry.byteCount)
                }
                compacted.refs.append(refRemap[ref])
            }
            var entry = compacted.nodes[Int(newIndex)]
            entry.parent = parent
            entry.firstRef = firstRef
            entry.refCount = old.refCount
            entry.owner = compacted.stringIndex(interning: old.owner < 0 ? nil : strings[Int(old.owner)])
            entry.session = compacted.stringIndex(
                interning: old.session < 0 ? nil : strings[Int(old.session)])
            entry.stream = old.stream
            entry.present = true
            entry.ownerGeneration = old.ownerGeneration
            entry.snapshotSeq = old.snapshotSeq
            entry.stamp = old.stamp
            compacted.nodes[Int(newIndex)] = entry
            compacted.presentCount += 1
        }
        compacted.shrinkToFit()
        self = compacted
    }

    /// Trims the tables' growth slack, so `approximateBytes` reports content and a cached graph
    /// does not carry up to 2x of it between passes. Called once a pass has built the graph and
    /// after a compaction; a table with little slack is left as it is.
    mutating func shrinkToFit() {
        nodes = Self.trimmed(nodes)
        refs = Self.trimmed(refs)
        shardRefs = Self.trimmed(shardRefs)
        shardIDs = Self.trimmed(shardIDs)
    }

    private static func trimmed<T>(_ array: [T]) -> [T] {
        // The allocator rounds a request up, so "exact" is a little over the count.
        guard array.capacity - array.count > array.count / 16 + 16 else { return array }
        var exact: [T] = []
        exact.reserveCapacity(array.count)
        exact.append(contentsOf: array)
        return exact
    }

    // MARK: Memory

    /// Approximate resident bytes of the tables (array storage plus hash-table entries), for the
    /// `gc pass` line and the memory tests.
    var approximateBytes: Int {
        func table<K, V>(_ count: Int, _: K.Type, _: V.Type) -> Int {
            // Hash tables keep a load factor of at most 3/4.
            count * (MemoryLayout<K>.stride + MemoryLayout<V>.stride) * 4 / 3
        }
        return nodes.capacity * MemoryLayout<Node>.stride
            + refs.capacity * MemoryLayout<UInt32>.stride
            + shardRefs.capacity * MemoryLayout<ShardRef>.stride
            + shardIDs.capacity * MemoryLayout<HydrangeaGraphID>.stride
            + table(nodeIndex.count, HydrangeaGraphID.self, Int32.self)
            + table(shardRefIndex.count, ShardRef.self, UInt32.self)
            + table(shardIndex.count, HydrangeaGraphID.self, UInt32.self)
    }

    private static func autoreleasing<T>(_ body: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }
}

// MARK: - Per-pass figures

/// Why a pass found its project busy: the `busy=` field of the `gc pass` line, and `atEntry=` on
/// the line of a pass turned away before it began.
enum HydrangeaGCBusyReason: String, Sendable, Equatable {
    /// The project's heads are retracted for an eviction: refused at the door, or the warm
    /// phase stopped.
    case evictionPending
    /// A multi-call operation held the project when the synchronous phase was due to begin.
    case activityLease
    /// Another pass over the same project was already running.
    case passInFlight
}

/// What one GC pass did, for the `gc pass` line and tests. Held per project until the next pass.
struct HydrangeaGCPassStats: Sendable, Equatable {
    var projectUUID: UUID
    var outcome: HydrangeaGCOutcome
    /// The pass stopped mid-warm because an eviction became pending; the producer retries it.
    var abortedBusy = false
    /// Why the pass was `skippedBusy`, when it was.
    var busy: HydrangeaGCBusyReason?
    /// For `busy == .activityLease`: the oldest open lease's holder (`<file>:<line>`) and how long
    /// it had been open when the pass was turned away.
    var leaseHolder: String?
    var leaseAgeMs: Int?
    /// The phase a `skippedBusy` pass stopped in: `entry` (turned away before anything was listed
    /// or decoded), `warm` (an eviction found between two decode batches, or a cancelled caller;
    /// `decoded=` says how far it got and what it read stays cached — a lease no longer stops
    /// the warm phase, 1040) or `tail` (the door of the exclusive tail: a lease still open when
    /// the bounded tail wait ran out, or an eviction found there; the warm phase's work stays
    /// cached, so the next pass starts at the tail), or `entry` for a `skippedUnchanged` pass too
    /// (nothing listed or decoded: the project is exactly as the last completed pass left it).
    /// Nil for a pass that was not turned away.
    var abortedAt: String?
    /// Wall time of the warm phase (listing and decoding fan-out batches into the cache).
    var warmMs = 0
    /// How long the pass waited at the tail's door for the project's activity leases to close.
    var tailWaitMs = 0
    /// The pass picked up warm progress an earlier pass of this process left when it ended before
    /// its exclusive tail (a tail wait that ran out, an eviction, a cancelled caller).
    var resumed = false
    /// Manifests this pass read and verified, warm phase and tail delta together: the same figure
    /// as `decoded=`, named for the soak's convergence check (a pass resumed at the tail of a
    /// project nothing has touched reads none).
    var decodedThisPass: Int { manifestsDecoded }

    /// Whole milliseconds of a non-negative duration, for the `…Ms=` fields.
    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(max(0, parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
    }
    var manifests = 0
    /// Manifests read and verified this pass (the rest the cache vouched for).
    var manifestsDecoded = 0
    var shards = 0
    var shardRefs = 0
    var graphBytes = 0
    var bytesFreed: UInt64 = 0
    /// Highest footprint seen during the pass minus the footprint at its start; nil where the
    /// footprint cannot be read (everywhere but Darwin).
    var peakFootprintDeltaBytes: UInt64?
    var elapsedSeconds: Double = 0

    /// `gc pass: project=39E59D6F outcome=completed manifests=… decoded=… shards=… refs=…
    /// graphBytes=… bytesFreed=… peakFootprintDeltaBytes=… elapsedMs=…`; a busy pass adds
    /// `busy=…` after the outcome (and `abortedBusy=true` before it, when the warm phase stopped);
    /// one turned away by an activity lease adds `leaseHolder=<file>:<line> leaseAgeMs=…`. Every
    /// line then ends `warmMs=… tailWaitMs=… resumed=… decodedThisPass=…` (1040), before the
    /// `abortedAt=` of a pass that was turned away.
    var line: String {
        "gc pass: project=\(projectUUID.uuidString.prefix(8)) outcome=\(outcome.rawValue)"
            + (abortedBusy ? " abortedBusy=true" : "")
            + (busy.map { " busy=\($0.rawValue)" } ?? "")
            + (leaseHolder.map { " leaseHolder=\($0)" } ?? "")
            + (leaseAgeMs.map { " leaseAgeMs=\($0)" } ?? "")
            + " manifests=\(manifests) decoded=\(manifestsDecoded) shards=\(shards)"
            + " refs=\(shardRefs) graphBytes=\(graphBytes) bytesFreed=\(bytesFreed)"
            + " peakFootprintDeltaBytes=\(peakFootprintDeltaBytes.map { "\($0)" } ?? "n/a")"
            + " elapsedMs=\(Int((elapsedSeconds * 1000).rounded()))"
            + " warmMs=\(warmMs) tailWaitMs=\(tailWaitMs) resumed=\(resumed)"
            + " decodedThisPass=\(decodedThisPass)"
            + (abortedAt.map { " abortedAt=\($0)" } ?? "")
    }

    func emit() {
        garbageCollectionLog.notice("\(line, privacy: .public)")
    }
}

/// What the last COMPLETED pass of this process saw of a project, so the next pass can tell that
/// nothing it reads has changed (`outcome=skippedUnchanged`). In memory only: a restart runs one
/// full pass first.
struct HydrangeaGCUnchangedMark: Sendable, Equatable {
    /// Canonical rendering of everything a pass reads: mode, age floors, key identity, the
    /// heads.json and retention-roots.json file identities, and the identity (inode, mtime, size)
    /// of the manifests and objects fan-out roots and each of their fan-out and quarantine
    /// directories. Compared as a whole; never parsed.
    var fingerprint: String
    /// The earliest moment a blob the pass found too young to sweep (or quarantine residue too
    /// young to remove) comes of age: from then on the same listing has a different answer.
    /// Nil when the pass met no young candidate.
    var validUntil: Date?
    // The completing pass's figures, repeated on the skip's `gc pass` line.
    var manifests = 0
    var shards = 0
    var shardRefs = 0
    var graphBytes = 0
}

// MARK: - Resumable warm phase (1040)
//
// Canary 1039, atlas: project 39E59D6F (275,190 manifests) was never collected. Every attempt
// re-listed the whole project (one URL per manifest, a sort key per URL, the sorted copy) and
// re-stat'ed every cached manifest before it reached the manifests still to decode, then stopped
// two seconds after the standby's converge-follow lease opened: 8-17 s per attempt, of which only
// the last seconds decoded anything new, and a 270-537 MB footprint peak on the first attempt of
// each window that was that full listing, not the graph (graphBytes was a few MB at the time).
// The warm phase now walks one fan-out directory at a time, remembers per fan-out what it has
// walked, and on the next pass skips a fan-out whose directory has not changed since: a retry
// costs 256 directory stats, not a re-listing of the project.

/// A fan-out directory's identity: its mtime and ctime move whenever an entry is created,
/// removed or renamed in it, which is all the warm phase needs to know to skip it. Only an
/// accelerator: the exclusive tail re-lists the project and re-checks every manifest's own stamp.
struct HydrangeaGCDirectoryStamp: Equatable, Sendable {
    var device: UInt64
    var size: UInt64
    var modifiedNs: Int64
    var changedNs: Int64

    /// nil when the path cannot be stat'ed or is not a directory.
    init?(path: String) {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        device = UInt64(truncatingIfNeeded: st.st_dev)
        size = UInt64(truncatingIfNeeded: st.st_size)
        #if canImport(Darwin)
        modifiedNs = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        changedNs = Int64(st.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_ctimespec.tv_nsec)
        #else
        modifiedNs = Int64(st.st_mtim.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtim.tv_nsec)
        changedNs = Int64(st.st_ctim.tv_sec) &* 1_000_000_000 &+ Int64(st.st_ctim.tv_nsec)
        #endif
    }
}

/// What the warm phase has done for one project, kept between passes and across the tail wait
/// so a pass that ended before its exclusive tail is resumed rather than started over.
struct HydrangeaGCWarmState: Sendable {
    /// One fan-out the warm phase walked to the end.
    struct Walked: Sendable, Equatable {
        /// Recorded only once settled (the graph's `stampTrust` rule), so a later change to the
        /// directory always moves it.
        var stamp: HydrangeaGCDirectoryStamp
        /// Manifests the walk listed in it: what a skipped fan-out adds to `manifests=`.
        var manifests: Int
    }

    /// The key the walked fan-outs were verified under; another key starts over.
    var key: HydrangeaCrypto.ProjectKey
    /// Per fan-out directory name.
    var walked: [String: Walked] = [:]
    /// Set when a pass that warmed ended before its exclusive tail; read (as `resumed=`) and
    /// cleared by the next pass.
    var pendingResume = false

    init(key: HydrangeaCrypto.ProjectKey) {
        self.key = key
    }

    /// The fan-out directories under a manifests root, by name: the order the tail's listing
    /// reads them in. Empty for a missing root; nil for an unreadable one (the tail reports it).
    static func fanouts(in dir: URL) -> [URL]? {
        autoreleasing { () -> [URL]? in
            let listed: [URL]
            do {
                listed = try FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            } catch {
                return FileManager.default.fileExists(atPath: dir.path) ? nil : []
            }
            var named: [(name: String, url: URL)] = []
            named.reserveCapacity(listed.count)
            for url in listed where url.lastPathComponent != "quarantine" {
                named.append((url.lastPathComponent, url))
            }
            named.sort { $0.name < $1.name }
            var ordered: [URL] = []
            ordered.reserveCapacity(named.count)
            for entry in named { ordered.append(entry.url) }
            return ordered
        }
    }

    /// One fan-out's manifests in name order: the warm phase's batch. Its URLs and the
    /// listing's temporaries are released with the batch (an autorelease pool on Darwin), so
    /// the warm phase never holds more than one fan-out's listing — about 1/256 of a project.
    static func batch(in fanout: URL) -> [URL]? {
        autoreleasing { () -> [URL]? in
            guard let listed = try? FileManager.default.contentsOfDirectory(
                at: fanout, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { return nil }
            var named: [(name: String, url: URL)] = []
            named.reserveCapacity(listed.count)
            for url in listed {
                let name = url.lastPathComponent
                if name.hasPrefix(".tmp-") { continue }
                named.append((name, url))
            }
            named.sort { $0.name < $1.name }
            var ordered: [URL] = []
            ordered.reserveCapacity(named.count)
            for entry in named { ordered.append(entry.url) }
            return ordered
        }
    }

    static func autoreleasing<T>(_ body: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }
}

/// Consecutive passes over one project whose tail wait ran out, for the hourly notice.
struct HydrangeaGCTailExhaustion: Sendable, Equatable {
    var attempts = 0
    var lastNoticeAt: Date?
}

/// The store's GC-side state: the per-project graph cache, the projects with a pass in flight,
/// the last pass's figures, the reason a pass was last turned away at the door, and the test seam
/// for the warm phase.
struct HydrangeaManifestGraphCache {
    var graphs: [UUID: HydrangeaManifestGraph] = [:]
    var collecting: Set<UUID> = []
    var lastPass: [UUID: HydrangeaGCPassStats] = [:]
    /// Per project, why its last pass was turned away before it began, until a pass gets through.
    var entrySkips: [UUID: HydrangeaGCBusyReason] = [:]
    /// Per project, the last completed pass's view of it, while that pass found nothing to do.
    var unchangedMarks: [UUID: HydrangeaGCUnchangedMark] = [:]
    /// Passes finished as `skippedUnchanged` since launch. Test and diagnostic observability.
    var unchangedSkips = 0
    /// A directory or file touched this recently when a pass starts could still be mid-change in
    /// the filesystem's timestamp granularity (ext4 rounds to a kernel tick), so a pass that began
    /// that close to a change records no mark. Replaced by tests.
    var unchangedSettleSeconds: TimeInterval = 2
    /// Lines `noteEntrySkip` has logged. Test observability; never consulted by production logic.
    private(set) var entrySkipLinesLogged = 0
    /// Called after each warm-phase yield with the project and the manifests decoded so far, before
    /// the pending-eviction check. Tests use it to make a project busy mid-pass.
    var warmYieldHook: (@Sendable (UUID, Int) async -> Void)?
    /// Cache hits between yields; a decoded manifest always yields.
    var warmYieldEvery = 256
    /// Reads the footprint for the pass's peak; replaced by tests.
    var footprint: @Sendable () -> UInt64? = { HydrangeaProcessMemory.current()?.physFootprintBytes }
    /// The wall clock the full-mode re-check at the synchronous phase reads; replaced by tests.
    var clock: @Sendable () -> Date = { Date() }
    /// Hands freed heap back after a completed pass; replaced by tests.
    var pressureRelief: @Sendable (String) -> Void = { reason in
        _ = HydrangeaMallocPressureRelief.run(reason: reason)
    }
    /// Per project, what the warm phase has walked (1040). Dropped with the project's graph.
    var warmStates: [UUID: HydrangeaGCWarmState] = [:]
    /// Per project, consecutive passes whose tail wait ran out, and when the notice last went out.
    var tailExhaustions: [UUID: HydrangeaGCTailExhaustion] = [:]
    /// The `gc: … could not get …` notices logged, newest last. Test observability.
    private(set) var tailNoticeLines: [String] = []

    /// Counts a pass that could not get its gap and returns the notice to log, at most one per
    /// project per hour and only from the second attempt in a row:
    /// `gc: project=39E59D6F could not get 90 s without activity in 3 attempts (holder <file:line>)`.
    /// A run begins with a pass whose tail wait ran out (`tailExhausted`); the passes after it
    /// that a lease turns away at entry count too — a resumed pass with nothing left to warm
    /// reaches the tail's door in the same turn as its entry check, so that is where it meets
    /// the lease — while an entry turn-away outside such a run counts for nothing.
    mutating func noteGapMissed(
        _ project: UUID, tailExhausted: Bool, waitedSeconds: Int, holder: String?, now: Date
    ) -> String? {
        var exhaustion = tailExhaustions[project] ?? HydrangeaGCTailExhaustion()
        guard tailExhausted || exhaustion.attempts > 0 else { return nil }
        exhaustion.attempts += 1
        defer { tailExhaustions[project] = exhaustion }
        guard exhaustion.attempts >= 2 else { return nil }
        if let last = exhaustion.lastNoticeAt, now.timeIntervalSince(last) < 3600 { return nil }
        exhaustion.lastNoticeAt = now
        let line = "gc: project=\(project.uuidString.prefix(8)) could not get \(waitedSeconds) s"
            + " without activity in \(exhaustion.attempts) attempts (holder \(holder ?? "unknown"))"
        tailNoticeLines.append(line)
        if tailNoticeLines.count > 16 { tailNoticeLines.removeFirst(tailNoticeLines.count - 16) }
        garbageCollectionLog.notice("\(line, privacy: .public)")
        return line
    }

    /// A pass got through the tail's door: the run of exhausted waits is over. When the last
    /// notice went out is kept, so a project that flaps still logs at most once an hour.
    mutating func noteTailReached(_ project: UUID) {
        tailExhaustions[project]?.attempts = 0
    }

    /// Logs a pass turned away before it began — `gc pass: project=39E59D6F outcome=skippedBusy
    /// atEntry=evictionPending` — once per change of reason rather than once per attempt: a
    /// project whose eviction is pending is asked about every time it comes due, and such a pass
    /// used to leave no line at all.
    mutating func noteEntrySkip(_ project: UUID, reason: HydrangeaGCBusyReason) {
        guard entrySkips.updateValue(reason, forKey: project) != reason else { return }
        entrySkipLinesLogged += 1
        let line = "gc pass: project=\(project.uuidString.prefix(8)) outcome=skippedBusy"
            + " atEntry=\(reason.rawValue)"
        garbageCollectionLog.notice("\(line, privacy: .public)")
    }
}

extension HydrangeaShardStore {
    /// The last GC pass's figures for `project`. Test and diagnostic observability.
    func garbageCollectionPassStats(project: UUID) -> HydrangeaGCPassStats? {
        manifestGraphCache.lastPass[project]
    }

    /// Why `project`'s last pass was turned away at the door (nil once one got through), and how
    /// many such lines this store has logged. Test observability.
    func garbageCollectionEntrySkip(
        project: UUID
    ) -> (reason: HydrangeaGCBusyReason?, linesLogged: Int) {
        (manifestGraphCache.entrySkips[project], manifestGraphCache.entrySkipLinesLogged)
    }

    /// The cached graph for `project`, if any. Test observability.
    func cachedManifestGraph(project: UUID) -> HydrangeaManifestGraph? {
        manifestGraphCache.graphs[project]
    }

    func setGarbageCollectionWarmHook(
        every: Int = 256, _ hook: (@Sendable (UUID, Int) async -> Void)?
    ) {
        manifestGraphCache.warmYieldEvery = max(1, every)
        manifestGraphCache.warmYieldHook = hook
    }

    func setGarbageCollectionFootprintReader(_ reader: @escaping @Sendable () -> UInt64?) {
        manifestGraphCache.footprint = reader
    }

    func setGarbageCollectionClock(_ clock: @escaping @Sendable () -> Date) {
        manifestGraphCache.clock = clock
    }

    /// How close to a change a pass may begin and still record an unchanged mark (default 2 s).
    /// Test seam.
    func setGarbageCollectionUnchangedSettle(seconds: TimeInterval) {
        manifestGraphCache.unchangedSettleSeconds = seconds
    }

    /// Passes this store has finished as `skippedUnchanged`. Test observability.
    func garbageCollectionUnchangedSkips() -> Int {
        manifestGraphCache.unchangedSkips
    }

    /// The mark `project`'s last completed pass left, if it left one. Test observability.
    func garbageCollectionUnchangedMark(project: UUID) -> HydrangeaGCUnchangedMark? {
        manifestGraphCache.unchangedMarks[project]
    }

    func setGarbageCollectionPressureRelief(_ relief: @escaping @Sendable (String) -> Void) {
        manifestGraphCache.pressureRelief = relief
    }

    /// Replaces how `project`'s cached graph decides a stamp has settled (see
    /// ``HydrangeaManifestStampTrust``). Creates the graph, under `key`, if the project has none yet.
    func setManifestStampTrust(
        project: UUID, key: HydrangeaCrypto.ProjectKey,
        settleNs: Int64 = HydrangeaManifestStampTrust.defaultSettleNs,
        nowNs: @escaping @Sendable () -> Int64
    ) {
        var graph = manifestGraphCache.graphs[project] ?? HydrangeaManifestGraph(key: key)
        graph.stampTrust = HydrangeaManifestStampTrust(settleNs: settleNs, nowNs: nowNs)
        manifestGraphCache.graphs[project] = graph
    }

    /// Drops `project`'s cached graph. An evicted project's directory is gone, so nothing could
    /// ever vouch for the entries again; this is what keeps the cache from outliving its projects.
    func dropManifestGraph(project: UUID) {
        manifestGraphCache.graphs[project] = nil
        manifestGraphCache.warmStates[project] = nil
    }

    /// What the warm phase has walked of `project`, if anything. Test observability.
    func garbageCollectionWarmState(project: UUID) -> HydrangeaGCWarmState? {
        manifestGraphCache.warmStates[project]
    }

    /// The `gc: … could not get … without activity …` notices logged. Test observability.
    func garbageCollectionTailNotices() -> [String] {
        manifestGraphCache.tailNoticeLines
    }
}
