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
        /// The fan-out directory the manifest's file was last found in, as its two name bytes
        /// (`HydrangeaGCWarmState.fanoutTag`); `.max` when unknown. Lets the streamed tail (1041)
        /// name an unchanged fan-out's manifests without listing it. Sits in the padding after
        /// `present`, so a node is no larger for it.
        var fanoutTag: UInt16 = .max
        /// The pass-local index of the fan-out the tail's synchronization found the file in;
        /// `.max` for not listed. Reset at the start of every such synchronization.
        var listedIn: UInt16 = .max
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
        _ url: URL, project: UUID, crypto: HydrangeaCrypto, fanoutTag: UInt16 = .max
    ) -> (node: Int32?, outcome: Refresh) {
        // The URL's name and path are Foundation objects on Darwin: rendered inside a pool, so
        // nothing per manifest outlives this call in the caller's (possibly never-drained) pool.
        let (id, path) = Self.autoreleasing { (url.lastPathComponent, url.path) }
        return refresh(path: path, id: id, project: project, crypto: crypto, fanoutTag: fanoutTag)
    }

    /// `refresh(_:)` by path (1041): the streamed tail builds plain path strings, so a cache hit
    /// — a `lstat` and a comparison — allocates no Foundation object at all.
    mutating func refresh(
        path: String, id: String, project: UUID, crypto: HydrangeaCrypto,
        fanoutTag: UInt16 = .max
    ) -> (node: Int32?, outcome: Refresh) {
        // Read before the stat, so a write after the stat is after this moment too.
        let observedAtNs = stampTrust.nowNs()
        let stamp = HydrangeaManifestFileStamp(path: path)
        let held = presentNode(id)
        if let held, let stamp, nodes[Int(held)].stamp == stamp {
            if fanoutTag != .max { nodes[Int(held)].fanoutTag = fanoutTag }
            return (held, .cached)
        }
        let verified: HydrangeaManifest? = Self.autoreleasing {
            guard let blob = try? Data(contentsOf: URL(fileURLWithPath: path, isDirectory: false)),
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
        let node = presentNode(id)
        if let node, fanoutTag != .max { nodes[Int(node)].fanoutTag = fanoutTag }
        return (node, .decoded)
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

    /// What the streamed tail's synchronization found (1041).
    struct FanoutSynchronization {
        /// The first manifest, in listing order, that cannot be verified.
        var unreadable: String?
        /// A fan-out's listing failed (or it vanished) while the tail walked it.
        var storeUnreadable = false
        var decoded = 0
        /// Manifest files the listing names (an id found in two fan-outs counts twice, as the
        /// whole-project listing counted it).
        var listed = 0
        /// Fan-outs read from disk / named from the graph because the warm phase vouches for them.
        var listedFanouts = 0
        var reusedFanouts = 0
        /// Where this walk's time went (1043), by the monotonic clock, with no call of its own:
        /// `statTime` the stat calls (each fan-out's directory stamp, the existence check of every
        /// manifest of a reused fan-out, and the file stamp of every cached manifest);
        /// `listTime` the directory listings and the sort of their names; `decodeTime` the
        /// manifests it had to read and verify. The three never overlap.
        var statTime = Duration.zero
        var listTime = Duration.zero
        var decodeTime = Duration.zero
        /// A second file for an id already listed in an earlier fan-out: (fan-out index, id).
        var duplicates: [(fanout: UInt16, id: String)] = []
    }

    /// The streamed tail's `synchronize` (1041): makes the graph hold exactly the manifests the
    /// fan-outs `fanouts` (sorted names under `rootPath`, each already checked to be a
    /// directory) contain, one fan-out at a time, without suspending, and in the order the
    /// whole-project listing read them: fan-out by fan-out, names sorted within each.
    ///
    /// A fan-out is named from the graph instead of listed when the warm phase vouches for it:
    /// its settled directory stamp is the one the warm phase recorded after walking it to the
    /// end (so no entry has been created, removed or renamed in it since), the graph holds
    /// exactly as many present manifests tagged with it as that walk listed, and every one of
    /// them still exists there. Those three together make the tagged set the listing itself
    /// (an injection into an unchanged set of the same size). Every manifest is then refreshed
    /// by its own file stamp exactly as a listed one is, so an in-place rewrite is still read
    /// again. Anything short of that, and the fan-out is listed.
    ///
    /// Only one fan-out's names are alive at a time, each listing inside an autorelease pool;
    /// `listedIn` on each node replaces the whole-project URL array the tail used to hold.
    mutating func synchronize(
        fanouts: [String], in rootPath: String, project: UUID, key: HydrangeaCrypto.ProjectKey,
        walked: [String: HydrangeaGCWarmState.Walked]
    ) -> FanoutSynchronization {
        adopt(key: key)
        var result = FanoutSynchronization()
        guard fanouts.count < Int(UInt16.max) else {
            result.storeUnreadable = true
            return result
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let clock = ContinuousClock()
        for index in nodes.indices { nodes[index].listedIn = .max }
        // Present manifests by fan-out tag, taken once before any is refreshed: only consulted
        // for a fan-out the warm phase vouches for.
        var tagged: [UInt16: [Int32]] = [:]
        if !walked.isEmpty {
            for index in nodes.indices where nodes[index].present && nodes[index].fanoutTag != .max {
                tagged[nodes[index].fanoutTag, default: []].append(Int32(index))
            }
        }
        for position in fanouts.indices {
            let name = fanouts[position]
            let fanoutPath = rootPath + "/" + name
            let directoryStatStart = clock.now
            guard let stamp = HydrangeaGCDirectoryStamp(path: fanoutPath) else {
                result.storeUnreadable = true
                return result
            }
            result.statTime += directoryStatStart.duration(to: clock.now)
            let tag = HydrangeaGCWarmState.fanoutTag(name)
            var names: [String] = []
            var reused = false
            let reuseCheckStart = clock.now
            if tag != .max, let vouched = walked[name], vouched.stamp == stamp,
               let held = tagged[tag], held.count == vouched.manifests
            {
                reused = true
                names.reserveCapacity(held.count)
                for node in held {
                    let id = idString(node)
                    guard HydrangeaGCWarmState.entryExists(fanoutPath + "/" + id) else {
                        reused = false
                        break
                    }
                    names.append(id)
                }
            }
            result.statTime += reuseCheckStart.duration(to: clock.now)
            if reused {
                result.reusedFanouts += 1
            } else {
                let listStart = clock.now
                guard let listed = HydrangeaGCWarmState.blobNames(inFanout: fanoutPath) else {
                    result.storeUnreadable = true
                    return result
                }
                result.listTime += listStart.duration(to: clock.now)
                names = listed
                result.listedFanouts += 1
            }
            let sortStart = clock.now
            names.sort()
            result.listTime += sortStart.duration(to: clock.now)
            let fanoutIndex = UInt16(position)
            for id in names {
                let refreshStart = clock.now
                let (node, outcome) = refresh(
                    path: fanoutPath + "/" + id, id: id, project: project, crypto: crypto,
                    fanoutTag: tag)
                // A cached manifest cost a stat; one that was read cost the read.
                if outcome == .decoded {
                    result.decoded += 1
                    result.decodeTime += refreshStart.duration(to: clock.now)
                } else {
                    result.statTime += refreshStart.duration(to: clock.now)
                }
                result.listed += 1
                guard let node else {
                    result.unreadable = id
                    return result
                }
                if nodes[Int(node)].listedIn == .max {
                    nodes[Int(node)].listedIn = fanoutIndex
                } else {
                    result.duplicates.append((fanoutIndex, id))
                }
            }
        }
        for index in nodes.indices where nodes[index].present && nodes[index].listedIn == .max {
            forget(Int32(index))
        }
        compactIfWasteful()
        shrinkToFit()
        return result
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
            entry.fanoutTag = old.fanoutTag
            entry.listedIn = old.listedIn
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

    /// Heap objects the graph keeps beyond its flat tables: the interned owner and session
    /// strings and the verbatim exotic ids. Never one per manifest — a decoded manifest, its
    /// blob or its URL is never retained (nodes, refs and shard tables are plain values).
    /// Test observability (1041).
    var retainedObjectCount: Int { strings.count + exoticIDs.count }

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
    /// Highest footprint seen during the pass minus the footprint at its start — or, when this
    /// pass seeded its graph from the persisted cache (1043), minus the footprint just after the
    /// seed (`seedDeltaBytes` is the seed's own part); nil where the footprint cannot be read
    /// (everywhere but Darwin).
    var peakFootprintDeltaBytes: UInt64?
    var elapsedSeconds: Double = 0
    /// The phase in which the pass's highest footprint sample was taken (1041): `warm` (listing
    /// and decoding fan-out batches), `tail` (the exclusive tail: synchronize, mark, sweep), or
    /// `entry` for a pass that never began its warm phase or whose samples never rose above its
    /// starting footprint. Read with `peakFootprintDeltaBytes`: it says which half of the pass
    /// the peak belongs to.
    var peakPhase = "entry"
    /// Nodes in the project's cached graph when the pass ended (held manifests plus parent
    /// placeholders): what the graph's resident size scales with (1041).
    var graphNodes = 0
    /// Nodes this process seeded the project's graph with from its persisted graph cache
    /// (`gc-graph-cache-v1.bin`, 1042); 0 when nothing was loaded. Read with `graphNodes` and
    /// `decodedThisPass`: the first pass after a relaunch should show it close to `graphNodes`
    /// and decode only what changed while the app was down.
    var cacheSeeded = 0
    /// Manifest fan-outs the tail listed from disk, and those it named from the graph because
    /// the warm phase vouched for them unchanged (1041). Not on the line; tests and diagnostics.
    var tailFanoutsListed = 0
    var tailFanoutsReused = 0
    /// The footprint the seed from the persisted graph cache added (1043): the footprint just
    /// after the seed minus the footprint at the pass's entry, 0 when this pass did not seed (a
    /// later pass of the process, no file, a file ignored) or the footprint cannot be read. It is
    /// NOT part of `peakFootprintDeltaBytes`, which is measured from just after the seed: the
    /// graph a relaunch loads from the file is resident whatever the pass then does, and on 1042
    /// it was 296 MB of that pass's reported 296 MB peak.
    var seedDeltaBytes: UInt64 = 0
    /// `approximateBytes` of the project's graph when the highest footprint sample was taken: what
    /// the graph weighed at the pass's peak (a seeded graph is in it from the first sample).
    var graphBytesAtPeak = 0
    /// The exclusive tail (1043), from the moment the pass got through its door to the end of the
    /// pass, and where that time went. `tailStatMs`: stat calls over the manifests and fan-out
    /// directories (the directory stamps, the existence check of every manifest of a fan-out
    /// named from the graph, and the file stamp of every cached manifest). `tailListMs`: directory
    /// listings (the manifest fan-outs the tail listed and every objects fan-out) and the sort of
    /// their names. `tailDecodeMs`: manifests read and verified in the tail. `tailMarkMs`: the
    /// mark's presence check of every reachable shard. `tailSweepMs`: choosing and removing the
    /// candidates (the age of each unreached manifest, unprotected shard and quarantined file,
    /// then the removals), without the objects listings above. The five never overlap, so they sum
    /// to at most `tailMs`; what is left is the graph's own bookkeeping (resetting `listedIn`,
    /// grouping nodes by fan-out, forgetting, compaction, `shrinkToFit`), the reachability
    /// bitsets and the retention transition. All of it is 0 for a pass that never reached its
    /// tail.
    var tailMs = 0
    var tailStatMs = 0
    var tailListMs = 0
    var tailDecodeMs = 0
    var tailMarkMs = 0
    var tailSweepMs = 0

    /// `gc pass: project=39E59D6F outcome=completed manifests=… decoded=… shards=… refs=…
    /// graphBytes=… bytesFreed=… peakFootprintDeltaBytes=… elapsedMs=…`; a busy pass adds
    /// `busy=…` after the outcome (and `abortedBusy=true` before it, when the warm phase stopped);
    /// one turned away by an activity lease adds `leaseHolder=<file>:<line> leaseAgeMs=…`. Every
    /// line then ends `warmMs=… tailWaitMs=… resumed=… decodedThisPass=…` (1040) and
    /// `peakPhase=… graphNodes=…` (1041) and `cacheSeeded=…` (1042) and
    /// `seedDeltaBytes=… graphBytesAtPeak=… tailMs=… tailFanouts=<listed>/<named from the graph>
    /// tailStatMs=… tailListMs=… tailSweepMs=… tailMarkMs=… tailDecodeMs=…` (1043), before the
    /// `abortedAt=` of a pass that was turned away. Read the fields by name, never by position.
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
            + " peakPhase=\(peakPhase) graphNodes=\(graphNodes) cacheSeeded=\(cacheSeeded)"
            + " seedDeltaBytes=\(seedDeltaBytes) graphBytesAtPeak=\(graphBytesAtPeak)"
            + " tailMs=\(tailMs) tailFanouts=\(tailFanoutsListed)/\(tailFanoutsReused)"
            + " tailStatMs=\(tailStatMs) tailListMs=\(tailListMs) tailSweepMs=\(tailSweepMs)"
            + " tailMarkMs=\(tailMarkMs) tailDecodeMs=\(tailDecodeMs)"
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
/// removed or renamed in it, which is all the warm phase needs to know to skip it. Since 1041 the
/// exclusive tail also names such a fan-out from the graph instead of listing it, and only with
/// two more checks (the graph's count of manifests tagged with it equals the walk's, and each of
/// them still exists there); it still re-checks every manifest's own stamp.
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

    // MARK: Streamed tail (1041)
    //
    // Canary 1040, octopus: the first pass after a relaunch over 39E59D6F (292,342 manifests)
    // peaked 2.5 GB over its start, 1.33 GB of it in the 62 s tail — one actor turn that listed
    // every manifest and every shard as URLs (a sort key and a sorted copy each), re-stat'ed the
    // manifests through those URLs, and checked each reachable shard with `resourceValues`, all
    // outside any autorelease pool, so nothing it autoreleased was freed until the turn ended.
    // The tail now walks one fan-out at a time by name: a listing lives inside a pool and only
    // until its fan-out is done, and stats and shard checks are `lstat` on plain path strings.

    /// A fan-out directory's name as the two bytes a node keeps (`Node.fanoutTag`); `.max` for
    /// any name that is not two ASCII bytes (such a fan-out is always listed, never vouched for).
    static func fanoutTag(_ name: String) -> UInt16 {
        var bytes = name.utf8.makeIterator()
        guard let first = bytes.next(), let second = bytes.next(), bytes.next() == nil,
              first < 0x80, second < 0x80
        else { return .max }
        return UInt16(first) << 8 | UInt16(second)
    }

    /// The fan-out directory names under a blob root, sorted: what the whole-project listing
    /// iterated, without `quarantine` and hidden entries. Empty for a missing root; nil for an
    /// unreadable one (or one that is not a directory).
    static func fanoutNames(in rootPath: String) -> [String]? {
        autoreleasing { () -> [String]? in
            let listed: [String]
            do {
                listed = try FileManager.default.contentsOfDirectory(atPath: rootPath)
            } catch {
                return FileManager.default.fileExists(atPath: rootPath) ? nil : []
            }
            var names: [String] = []
            names.reserveCapacity(listed.count)
            for name in listed where name != "quarantine" && !name.hasPrefix(".") {
                names.append(name)
            }
            names.sort()
            return names
        }
    }

    /// True when every named entry under `rootPath` is a directory: the check the whole-project
    /// listing made of each fan-out before reading it (anything else blocks the pass).
    static func allDirectories(_ names: [String], in rootPath: String) -> Bool {
        for name in names where HydrangeaGCDirectoryStamp(path: rootPath + "/" + name) == nil {
            return false
        }
        return true
    }

    /// One fan-out's blob file names, unsorted, without hidden entries (which covers `.tmp-`
    /// residue). nil when it cannot be listed. The listing's temporaries are freed with the pool.
    static func blobNames(inFanout path: String) -> [String]? {
        autoreleasing { () -> [String]? in
            guard let listed = try? FileManager.default.contentsOfDirectory(atPath: path)
            else { return nil }
            var names: [String] = []
            names.reserveCapacity(listed.count)
            for name in listed where !name.hasPrefix(".") {
                names.append(name)
            }
            return names
        }
    }

    /// Whether anything is at `path` (not following a final symlink).
    static func entryExists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// The mark's presence check: a regular file of exactly `byteCount` bytes at `path`. Metadata
    /// only, the same answer `resourceValues([.isRegularFileKey, .fileSizeKey])` gave (neither
    /// follows a final symlink) without an `NSURL` and its resource cache per shard.
    static func isRegularFile(atPath path: String, byteCount: UInt64) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return UInt64(truncatingIfNeeded: st.st_size) == byteCount
    }

    /// What the age check and the unchanged fingerprint read of a file: its modification time,
    /// size and inode, from one `lstat(2)` (1043).
    struct LstatFacts: Equatable, Sendable {
        var modified: Date
        var size: UInt64
        var inode: UInt64
    }

    /// The facts of the entry at `path`, nil when `lstat` fails (the same case in which
    /// `FileManager.attributesOfItem` throws). Never follows a symlink, as `attributesOfItem`
    /// does not: a link answers for itself. On Darwin `attributesOfItem` also lists and reads
    /// every extended attribute of the entry (`listxattr`, `getxattr`) — 316 of the 1,372 samples
    /// of a CPU sample of 1042's GC pass were there, and the age check needs the mtime only. The
    /// date is built as Foundation builds `.modificationDate` (seconds and nanoseconds from the
    /// reference date), so an age comparison cannot move by a rounding step.
    static func lstatFacts(atPath path: String) -> LstatFacts? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        #if canImport(Darwin)
        let seconds = Int64(st.st_mtimespec.tv_sec)
        let nanoseconds = Int64(st.st_mtimespec.tv_nsec)
        #else
        let seconds = Int64(st.st_mtim.tv_sec)
        let nanoseconds = Int64(st.st_mtim.tv_nsec)
        #endif
        let interval = (TimeInterval(seconds) - 978_307_200) + 1.0e-9 * TimeInterval(nanoseconds)
        return LstatFacts(
            modified: Date(timeIntervalSinceReferenceDate: interval),
            size: UInt64(truncatingIfNeeded: Swift.max(0, Int64(st.st_size))),
            inode: UInt64(truncatingIfNeeded: st.st_ino))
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

    // MARK: Persisted graph cache (1042)
    //
    // See `HydrangeaShardStoreGCGraphCache.swift`. All of it is an accelerator: with the switch off,
    // or with every file ignored, a pass is exactly the pass of 1041.

    /// The kill switch: false disables both loading and saving. On by default; the environment
    /// variable `HYDRANGEA_GC_GRAPH_CACHE=0` turns it off for a process, and
    /// ``HydrangeaShardStore/setGarbageCollectionGraphCachePersistence(enabled:)`` sets it.
    var persistGraphs = ProcessInfo.processInfo.environment["HYDRANGEA_GC_GRAPH_CACHE"] != "0"
    /// The store root the persisted files live under, recorded by the first pass (the store's
    /// root is private to its own file).
    var graphCacheStoreRoot: URL?
    /// Projects whose persisted file this process has already looked at: only the first pass
    /// for a project in a process loads.
    var graphCacheLoadAttempted: Set<UUID> = []
    /// Per project, nodes seeded from the persisted file this process (`cacheSeeded=`).
    var graphCacheSeeded: [UUID: Int] = [:]
    /// Projects whose in-memory graph differs from (or was never written to) their file.
    var graphCacheDirty: Set<UUID> = []
    /// Projects whose last pass completed with a dirty graph but fell inside the save interval:
    /// what a shutdown flush may still write. Cleared by any later pass that moves the graph
    /// without completing, so a flush never writes a graph an aborted pass left behind.
    var graphCacheSavable: Set<UUID> = []
    /// When each project's file was last written by this process (the `clock` above).
    var graphCacheLastSave: [UUID: Date] = [:]
    /// At most one save per project per this many seconds. Replaced by tests.
    var graphCacheSaveInterval: TimeInterval = 600
    /// The save in flight (or last finished) per project; each save waits for the one before it.
    var graphCacheSaves: [UUID: Task<Void, Never>] = [:]
    /// The `gc graph cache: …` lines logged, newest last (at most 32). Test observability.
    var graphCacheLines: [String] = []

    mutating func noteGraphCacheLine(_ line: String) {
        graphCacheLines.append(line)
        if graphCacheLines.count > 32 { graphCacheLines.removeFirst(graphCacheLines.count - 32) }
    }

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

    /// What the GC cache keeps for `project` between passes (1041): the graph's table bytes, the
    /// heap objects it holds beyond its flat tables (interned strings and exotic ids — never one
    /// per manifest), and the warm state's entries (one per walked fan-out, no listing). Test
    /// observability for "no decoded manifest, blob or URL list outlives a pass".
    func garbageCollectionRetained(
        project: UUID
    ) -> (graphBytes: Int, graphObjects: Int, warmEntries: Int) {
        let graph = manifestGraphCache.graphs[project]
        return (graph?.approximateBytes ?? 0, graph?.retainedObjectCount ?? 0,
                manifestGraphCache.warmStates[project]?.walked.count ?? 0)
    }

    /// The `gc: … could not get … without activity …` notices logged. Test observability.
    func garbageCollectionTailNotices() -> [String] {
        manifestGraphCache.tailNoticeLines
    }
}

// MARK: - Persisted graph cache: the graph's half of the codec (1042)
//
// The file format, the header checks, the IO and the store integration live in
// `HydrangeaShardStoreGCGraphCache.swift`; this half reads and writes the graph's own tables,
// which are private to this file. Nothing here decides what the collector may delete: a restored
// graph is only ever a set of nodes the next pass re-checks by file stamp, exactly as it re-checks
// the nodes an earlier pass of the same process left in memory.

extension HydrangeaManifestFileStamp {
    /// A stamp read back from a persisted graph cache. It compares equal only to a file whose
    /// device, size, mtime and ctime are all exactly the recorded ones, as the in-memory stamp does.
    static func persisted(
        device: UInt64, size: UInt64, modifiedNs: Int64, changedNs: Int64
    ) -> HydrangeaManifestFileStamp {
        HydrangeaManifestFileStamp(
            device: device, size: size, modifiedNs: modifiedNs, changedNs: changedNs)
    }
}

extension HydrangeaManifestGraph {
    /// The counts a persisted file's header carries, and the device most stamps share (written
    /// once in the header instead of once per node).
    struct PersistedShape: Sendable, Equatable {
        var nodes = 0
        var refs = 0
        var shardRefs = 0
        var shards = 0
        var strings = 0
        var exotics = 0
        var commonDevice: UInt64 = 0
    }

    /// A node record's flag byte: bits 0-3 below, bits 4-6 the stream code.
    static let persistedPresent: UInt8 = 0x01
    static let persistedExotic: UInt8 = 0x02
    static let persistedStamped: UInt8 = 0x04
    static let persistedOtherDevice: UInt8 = 0x08

    /// Fixed codes, independent of the enum's declaration order.
    static func persistedStreamCode(_ stream: HydrangeaStreamKind) -> UInt8 {
        switch stream {
        case .worktreeSnapshot: return 0
        case .history: return 1
        case .nativeTranscript: return 2
        case .lock: return 3
        case .trace: return 4
        }
    }

    static func persistedStream(_ code: UInt8) -> HydrangeaStreamKind? {
        switch code {
        case 0: return .worktreeSnapshot
        case 1: return .history
        case 2: return .nativeTranscript
        case 3: return .lock
        case 4: return .trace
        default: return nil
        }
    }

    /// What `persist(into:map:shape:)` writes: the file index of every node it keeps (-1 for one
    /// it drops) and the header's counts. Kept: every present node, and every placeholder a
    /// present node names as its parent (so a walk that fails still names the missing parent);
    /// forgotten nodes nobody points at are dropped, and so are dead references.
    func persistedPlan() -> (map: [Int32], shape: PersistedShape) {
        var keep = [Bool](repeating: false, count: nodes.count)
        var shape = PersistedShape()
        var deviceKnown = false
        for index in nodes.indices where nodes[index].present {
            keep[index] = true
            let parent = nodes[index].parent
            if parent >= 0 { keep[Int(parent)] = true }
            shape.refs += Int(nodes[index].refCount)
            if !deviceKnown, nodes[index].stamp != .unknown {
                shape.commonDevice = nodes[index].stamp.device
                deviceKnown = true
            }
        }
        var map = [Int32](repeating: -1, count: nodes.count)
        var next: Int32 = 0
        for index in nodes.indices where keep[index] {
            map[index] = next
            next += 1
        }
        shape.nodes = Int(next)
        shape.shardRefs = shardRefs.count
        shape.shards = shardIDs.count
        shape.strings = strings.count
        shape.exotics = exoticIDs.count
        return (map, shape)
    }

    /// Writes the body of a persisted file: strings, exotic ids, shard ids, shard references,
    /// then one record per kept node with its references inline (so a node's edge range is
    /// rebuilt as it is read). Stamps are written exactly as held: a stamp that had not settled
    /// was never recorded, so it is written as none and the next pass reads that manifest again.
    func persist(
        into writer: inout HydrangeaGraphCacheWriter, map: [Int32], shape: PersistedShape
    ) throws {
        for value in strings { try writer.utf8(value) }
        for value in exoticIDs { try writer.utf8(value) }
        for id in shardIDs { try Self.persistTaggedID(id, into: &writer) }
        for ref in shardRefs {
            try writer.varint(UInt64(ref.shard))
            try writer.varint(ref.byteCount)
        }
        for index in nodes.indices where map[index] >= 0 {
            let node = nodes[index]
            let stamped = node.present && node.stamp != .unknown
            let otherDevice = stamped && node.stamp.device != shape.commonDevice
            var flags = Self.persistedStreamCode(node.stream) << 4
            if node.present { flags |= Self.persistedPresent }
            if node.id.exotic >= 0 { flags |= Self.persistedExotic }
            if stamped { flags |= Self.persistedStamped }
            if otherDevice { flags |= Self.persistedOtherDevice }
            try writer.u8(flags)
            if node.id.exotic >= 0 {
                try writer.varint(UInt64(node.id.exotic))
            } else {
                try writer.u64(node.id.w0)
                try writer.u64(node.id.w1)
                try writer.u64(node.id.w2)
                try writer.u64(node.id.w3)
            }
            guard node.present else { continue }
            let parent: Int32 = node.parent < 0 ? -1 : map[Int(node.parent)]
            try writer.varint(UInt64(Int64(parent) + 1))
            try writer.varint(UInt64(node.refCount))
            let first = Int(node.firstRef)
            for position in first..<first + Int(node.refCount) {
                try writer.varint(UInt64(refs[position]))
            }
            try writer.varint(UInt64(Int64(node.owner) + 1))
            try writer.varint(UInt64(Int64(node.session) + 1))
            try writer.u16(node.fanoutTag)
            try writer.varint(node.ownerGeneration)
            try writer.varint(node.snapshotSeq)
            if stamped {
                if otherDevice { try writer.u64(node.stamp.device) }
                try writer.varint(node.stamp.size)
                try writer.i64(node.stamp.modifiedNs)
                try writer.i64(node.stamp.changedNs)
            }
        }
    }

    /// Reads a body `persist` wrote straight into a new graph's tables: no intermediate decoded
    /// form, and every index bounds-checked against the header's counts (which the caller has
    /// already bounded by the file's size) before it is stored, so a corrupt file fails with an
    /// error rather than a trap. The trailing checksum is checked by the caller afterwards; a
    /// graph from a file that fails it is discarded. Reservations are bounded by `bodyBytes`
    /// (what the file's body could hold at the smallest record of each kind), so a corrupt
    /// header can never reserve more than a few times the file's size.
    static func restore(
        from reader: inout HydrangeaGraphCacheReader, shape: PersistedShape,
        key: HydrangeaCrypto.ProjectKey, bodyBytes: Int
    ) throws -> HydrangeaManifestGraph {
        var graph = HydrangeaManifestGraph(key: key)
        // A canonical node record or shard id is at least 33 bytes; a shard ref and a ref at
        // least 2 and 1.
        let nodeReserve = Swift.min(shape.nodes, bodyBytes / 33)
        let shardReserve = Swift.min(shape.shards, bodyBytes / 33)
        let shardRefReserve = Swift.min(shape.shardRefs, bodyBytes / 2)
        graph.nodeIndex.reserveCapacity(nodeReserve)
        graph.shardIndex.reserveCapacity(shardReserve)
        graph.shardRefIndex.reserveCapacity(shardRefReserve)
        graph.strings.reserveCapacity(Swift.min(shape.strings, bodyBytes))
        for index in 0..<shape.strings {
            let value = try reader.utf8()
            guard graph.stringIndex.updateValue(Int32(index), forKey: value) == nil else {
                throw HydrangeaGraphCacheError.corrupt("duplicateString")
            }
            graph.strings.append(value)
        }
        graph.exoticIDs.reserveCapacity(Swift.min(shape.exotics, bodyBytes))
        for index in 0..<shape.exotics {
            let value = try reader.utf8()
            guard HydrangeaGraphID.canonical(value) == nil,
                  graph.exoticIndex.updateValue(Int32(index), forKey: value) == nil
            else { throw HydrangeaGraphCacheError.corrupt("exoticID") }
            graph.exoticIDs.append(value)
        }
        graph.shardIDs.reserveCapacity(shardReserve)
        for ordinal in 0..<shape.shards {
            let id = try restoreTaggedID(from: &reader, exotics: shape.exotics)
            guard graph.shardIndex.updateValue(UInt32(ordinal), forKey: id) == nil else {
                throw HydrangeaGraphCacheError.corrupt("duplicateShard")
            }
            graph.shardIDs.append(id)
        }
        graph.shardRefs.reserveCapacity(shardRefReserve)
        for index in 0..<shape.shardRefs {
            let shard = try reader.varint()
            let byteCount = try reader.varint()
            guard shard < UInt64(shape.shards) else {
                throw HydrangeaGraphCacheError.corrupt("shardOrdinal")
            }
            let ref = ShardRef(shard: UInt32(shard), byteCount: byteCount)
            guard graph.shardRefIndex.updateValue(UInt32(index), forKey: ref) == nil else {
                throw HydrangeaGraphCacheError.corrupt("duplicateShardRef")
            }
            graph.shardRefs.append(ref)
        }
        graph.nodes.reserveCapacity(nodeReserve)
        graph.refs.reserveCapacity(Swift.min(shape.refs, bodyBytes))
        for index in 0..<shape.nodes {
            let flags = try reader.u8()
            let id: HydrangeaGraphID
            if flags & persistedExotic != 0 {
                let exotic = try reader.varint()
                guard exotic < UInt64(shape.exotics) else {
                    throw HydrangeaGraphCacheError.corrupt("nodeExotic")
                }
                id = HydrangeaGraphID(w0: 0, w1: 0, w2: 0, w3: 0, exotic: Int32(exotic))
            } else {
                let w0 = try reader.u64()
                let w1 = try reader.u64()
                let w2 = try reader.u64()
                let w3 = try reader.u64()
                id = HydrangeaGraphID(w0: w0, w1: w1, w2: w2, w3: w3, exotic: -1)
            }
            guard graph.nodeIndex.updateValue(Int32(index), forKey: id) == nil else {
                throw HydrangeaGraphCacheError.corrupt("duplicateNode")
            }
            var node = Node(id: id)
            if flags & persistedPresent != 0 {
                let parent = try reader.varint()
                guard parent <= UInt64(shape.nodes) else {
                    throw HydrangeaGraphCacheError.corrupt("parent")
                }
                node.parent = Int32(parent) - 1
                let refCount = try reader.varint()
                guard refCount <= UInt64(shape.refs - graph.refs.count) else {
                    throw HydrangeaGraphCacheError.corrupt("refCount")
                }
                node.firstRef = UInt32(graph.refs.count)
                node.refCount = UInt32(refCount)
                for _ in 0..<Int(refCount) {
                    let ref = try reader.varint()
                    guard ref < UInt64(shape.shardRefs) else {
                        throw HydrangeaGraphCacheError.corrupt("ref")
                    }
                    graph.refs.append(UInt32(ref))
                }
                let owner = try reader.varint()
                let session = try reader.varint()
                guard owner <= UInt64(shape.strings), session <= UInt64(shape.strings) else {
                    throw HydrangeaGraphCacheError.corrupt("string")
                }
                node.owner = Int32(owner) - 1
                node.session = Int32(session) - 1
                node.fanoutTag = try reader.u16()
                node.ownerGeneration = try reader.varint()
                node.snapshotSeq = try reader.varint()
                guard let stream = persistedStream((flags >> 4) & 0x07) else {
                    throw HydrangeaGraphCacheError.corrupt("stream")
                }
                node.stream = stream
                node.present = true
                if flags & persistedStamped != 0 {
                    let device: UInt64
                    if flags & persistedOtherDevice != 0 {
                        device = try reader.u64()
                    } else {
                        device = shape.commonDevice
                    }
                    let size = try reader.varint()
                    let modifiedNs = try reader.i64()
                    let changedNs = try reader.i64()
                    node.stamp = HydrangeaManifestFileStamp.persisted(
                        device: device, size: size, modifiedNs: modifiedNs, changedNs: changedNs)
                }
                graph.presentCount += 1
            } else if flags & (persistedStamped | persistedOtherDevice) != 0 {
                throw HydrangeaGraphCacheError.corrupt("placeholder")
            }
            graph.nodes.append(node)
        }
        guard graph.refs.count == shape.refs else {
            throw HydrangeaGraphCacheError.corrupt("refTotal")
        }
        return graph
    }

    private static func persistTaggedID(
        _ id: HydrangeaGraphID, into writer: inout HydrangeaGraphCacheWriter
    ) throws {
        if id.exotic >= 0 {
            try writer.u8(1)
            try writer.varint(UInt64(id.exotic))
        } else {
            try writer.u8(0)
            try writer.u64(id.w0)
            try writer.u64(id.w1)
            try writer.u64(id.w2)
            try writer.u64(id.w3)
        }
    }

    private static func restoreTaggedID(
        from reader: inout HydrangeaGraphCacheReader, exotics: Int
    ) throws -> HydrangeaGraphID {
        switch try reader.u8() {
        case 0:
            let w0 = try reader.u64()
            let w1 = try reader.u64()
            let w2 = try reader.u64()
            let w3 = try reader.u64()
            return HydrangeaGraphID(w0: w0, w1: w1, w2: w2, w3: w3, exotic: -1)
        case 1:
            let exotic = try reader.varint()
            guard exotic < UInt64(exotics) else {
                throw HydrangeaGraphCacheError.corrupt("shardExotic")
            }
            return HydrangeaGraphID(w0: 0, w1: 0, w2: 0, w3: 0, exotic: Int32(exotic))
        default:
            throw HydrangeaGraphCacheError.corrupt("idTag")
        }
    }
}
