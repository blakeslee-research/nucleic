import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
// @preconcurrency: as in HydrangeaCrypto.swift, swift-crypto's types are not all marked Sendable.
@preconcurrency import Crypto
#endif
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

private let graphCacheLog = Logger(subsystem: "com.nucleic", category: "gc")

// Persisted GC graph cache (1042).
//
// Canary 1040: the first pass after every relaunch over 39E59D6F decoded all 292,342 manifests
// again (`warmMs=92182`, a 2.5 GB footprint peak) because the compact manifest graph
// (`HydrangeaManifestGraph`) lives only in memory, and the app relaunches at every upgrade. The
// graph is now also written to a file after a pass, and the first pass of the next process seeds
// itself from it, so that pass costs what a quiet pass costs: a stat per manifest.
//
// WHERE. `<store root>/.gc-graph-cache/<PROJECT-UUID>.gc-graph-cache-v1.bin`, beside the root's
// other root-level files (`eviction-history.json`, the compaction ledger), not inside the project
// directory: the strict usage walk counts every regular file there and the usage fingerprint
// counts the directory's entries, so a cache file in it would skew the figures and spoil
// usage-account restore at every save. The hidden, non-UUID directory is skipped by every
// listing of the root (`knownProjects`, `strictKnownProjects`, so the store-level usage too; the
// temp sweep visits UUID directories only), and the collector's sweeps only ever look inside a
// project's `manifests/` and `objects/`. Files of projects that no longer exist, other format
// versions and temps an interrupted save left behind are pruned by the next save.
//
// FORMAT (all integers little-endian; "varint" is unsigned LEB128):
//
//     header (104 bytes)
//       magic "HYGCGRPH" · u32 format version (1) · u32 flags (0)
//       project UUID (16) · key digest (16) · store identity (16)
//       u64 savedAtMs · u64 common device (the device most stamps share)
//       u32 nodes · u32 refs · u32 shard refs · u32 shards · u32 strings · u32 exotic ids
//     body (`HydrangeaManifestGraph.persist`)
//       strings, exotic ids: varint length + UTF-8 each
//       shard ids: tag 0 + four u64 words (canonical hex id), or tag 1 + varint exotic index
//       shard refs: varint shard ordinal, varint declared byte count
//       nodes: u8 flags (present, exotic, stamped, other device; stream code in bits 4-6), the id
//         (four u64 words, or a varint exotic index), and for a present node: varint parent+1,
//         varint ref count and the refs (varint shard-ref indices), varint owner+1, varint
//         session+1, u16 fan-out tag, varint owner generation, varint snapshot seq, and when
//         stamped [u64 device if not the common one] varint size, i64 mtime ns, i64 ctime ns
//     trailer: SHA-256 of everything before it (32 bytes)
//
// About 110-130 bytes per manifest on a real project (a node is ~70 bytes, a shard about 40).
// The key digest is HMAC-SHA256 keyed by the project key over a label and the project id (it says
// nothing about the key); the store identity is a SHA-256 of the root's path, device and inode.
//
// WRITE. Off the store actor, streamed (1 MiB buffer) into `.<name>.<uuid>.tmp` in the same
// directory, then `rename(2)` over the file: a reader sees the old file or the new one. No fsync:
// a file torn by a power loss fails its size or checksum check and is ignored, which costs one
// full warm phase and nothing else. After a completed or report-only pass whose graph moved, at
// most once per 10 minutes per project; ``HydrangeaShardStore/flushGarbageCollectionGraphCaches()``
// writes what that interval held back. Never after a pass that stopped before its tail.
//
// LOAD. At the first pass for a project in a process, off the actor, streamed straight into the
// graph's tables (no intermediate decoded form; reservations are bounded by the file's size).
// Missing, short, corrupt, another version, another project, another key or another store root:
// ignored, deleted, and the pass warms from disk exactly as before.
//
// TRUST. A seeded node is treated exactly like a node an earlier pass of the same process left in
// memory, because that is all it is: every pass already re-stats each listed manifest and
// re-decodes any whose stamp (device, size, mtime and ctime — ctime moves on every write,
// truncate, chmod and rename-over, and no user API can set it; inode deliberately excluded, see
// `HydrangeaManifestFileStamp`) differs from the node's, decodes any listed manifest the graph does
// not hold, and forgets any node whose manifest is no longer listed. The file holds stamps only
// as the graph recorded them, and the graph records a stamp only once it has settled
// (`HydrangeaManifestStampTrust`), so a manifest rewritten in the tick of its recording is read
// again after a relaunch as it would be within a process. The id is the content address of the
// manifest's blob, the key digest ties the file to the key every node was verified with, and the
// checksum to the bytes that were written. So the persisted cache can only ever stand in for
// decoding a manifest file whose identity is unchanged since a process verified it — the same
// trust the running process extends between passes. The directory-stamp shortcut
// (`HydrangeaGCWarmState.walked`) is NOT persisted: after a load every fan-out is listed once.

/// Why a persisted file was ignored: the `(<reason>)` of its log line.
enum HydrangeaGraphCacheError: Error, Equatable {
    case short
    case truncated
    case badMagic
    case wrongVersion
    case wrongProject
    case wrongKey
    case wrongStore
    case checksum
    case corrupt(String)
    case io(String)

    var reason: String {
        switch self {
        case .short: return "short"
        case .truncated: return "truncated"
        case .badMagic: return "badMagic"
        case .wrongVersion: return "wrongVersion"
        case .wrongProject: return "wrongProject"
        case .wrongKey: return "wrongKey"
        case .wrongStore: return "wrongStore"
        case .checksum: return "checksum"
        case .corrupt(let what): return "corrupt:\(what)"
        case .io(let what): return "io:\(what)"
        }
    }
}

// MARK: - Streamed IO

/// Buffered writer that hashes everything it writes; ``finish()`` appends the checksum.
struct HydrangeaGraphCacheWriter {
    static let chunk = 1 << 20

    private let fd: Int32
    private var buffer: [UInt8] = []
    private var hasher = SHA256()
    private(set) var bytesWritten = 0

    init(fd: Int32) {
        self.fd = fd
        buffer.reserveCapacity(Self.chunk + 64)
    }

    mutating func u8(_ value: UInt8) throws {
        buffer.append(value)
        try drainIfFull()
    }

    mutating func u16(_ value: UInt16) throws {
        buffer.append(UInt8(truncatingIfNeeded: value))
        buffer.append(UInt8(truncatingIfNeeded: value >> 8))
        try drainIfFull()
    }

    mutating func u32(_ value: UInt32) throws {
        for shift in stride(from: 0, to: 32, by: 8) {
            buffer.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
        try drainIfFull()
    }

    mutating func u64(_ value: UInt64) throws {
        for shift in stride(from: 0, to: 64, by: 8) {
            buffer.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
        try drainIfFull()
    }

    mutating func i64(_ value: Int64) throws {
        try u64(UInt64(bitPattern: value))
    }

    mutating func varint(_ value: UInt64) throws {
        var rest = value
        while rest >= 0x80 {
            buffer.append(UInt8(truncatingIfNeeded: rest) | 0x80)
            rest >>= 7
        }
        buffer.append(UInt8(truncatingIfNeeded: rest))
        try drainIfFull()
    }

    mutating func raw(_ bytes: [UInt8]) throws {
        buffer.append(contentsOf: bytes)
        try drainIfFull()
    }

    mutating func utf8(_ value: String) throws {
        let bytes = Array(value.utf8)
        try varint(UInt64(bytes.count))
        try raw(bytes)
    }

    /// Flushes, then writes the SHA-256 of everything written so far. Returns the file's size.
    mutating func finish() throws -> Int {
        try drain()
        let digest = Array(hasher.finalize())
        try Self.emit(digest, to: fd)
        bytesWritten += digest.count
        return bytesWritten
    }

    private mutating func drainIfFull() throws {
        if buffer.count >= Self.chunk { try drain() }
    }

    private mutating func drain() throws {
        guard !buffer.isEmpty else { return }
        hasher.update(data: buffer)
        try Self.emit(buffer, to: fd)
        bytesWritten += buffer.count
        buffer.removeAll(keepingCapacity: true)
    }

    private static func emit(_ bytes: [UInt8], to fd: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let start = offset
            let count = bytes.count - start
            let written = bytes.withUnsafeBytes { raw -> Int in
                write(fd, raw.baseAddress! + start, count)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw HydrangeaGraphCacheError.io("write errno \(errno)")
            }
            guard written > 0 else { throw HydrangeaGraphCacheError.io("write returned 0") }
            offset += written
        }
    }
}

/// Buffered reader over the first `payloadBytes` of a file (everything but the trailer), hashing
/// what it reads; ``verifyTrailer()`` checks the body was consumed exactly and the checksum.
struct HydrangeaGraphCacheReader {
    private let fd: Int32
    private var buffer: [UInt8]
    private var position = 0
    private var filled = 0
    private var remaining: Int
    private var hasher = SHA256()

    init(fd: Int32, payloadBytes: Int, chunk: Int = 1 << 20) {
        self.fd = fd
        self.remaining = payloadBytes
        self.buffer = [UInt8](repeating: 0, count: Swift.max(64, Swift.min(chunk, payloadBytes)))
    }

    mutating func u8() throws -> UInt8 {
        if position == filled { try refill() }
        let value = buffer[position]
        position += 1
        return value
    }

    mutating func u16() throws -> UInt16 {
        let low = UInt16(try u8())
        let high = UInt16(try u8())
        return low | high << 8
    }

    mutating func u32() throws -> UInt32 {
        var value: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            let byte = try u8()
            value |= UInt32(byte) << UInt32(shift)
        }
        return value
    }

    mutating func u64() throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            let byte = try u8()
            value |= UInt64(byte) << UInt64(shift)
        }
        return value
    }

    mutating func i64() throws -> Int64 {
        Int64(bitPattern: try u64())
    }

    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = try u8()
            guard shift < 63 || (shift == 63 && byte <= 1) else {
                throw HydrangeaGraphCacheError.corrupt("varint")
            }
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
    }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count { out.append(try u8()) }
        return out
    }

    /// Interned owner and session strings and exotic ids: short by construction.
    mutating func utf8() throws -> String {
        let length = try varint()
        guard length <= 1 << 16 else { throw HydrangeaGraphCacheError.corrupt("stringLength") }
        guard let value = String(bytes: try bytes(Int(length)), encoding: .utf8) else {
            throw HydrangeaGraphCacheError.corrupt("utf8")
        }
        return value
    }

    /// The body ended exactly at the trailer, and the trailer is the checksum of what was read.
    mutating func verifyTrailer() throws {
        guard position == filled, remaining == 0 else {
            throw HydrangeaGraphCacheError.corrupt("trailingBytes")
        }
        var trailer = [UInt8](repeating: 0, count: HydrangeaGCGraphCacheFile.trailerSize)
        let got = try Self.fill(&trailer, count: trailer.count, from: fd)
        guard got == trailer.count else { throw HydrangeaGraphCacheError.truncated }
        guard Array(hasher.finalize()) == trailer else { throw HydrangeaGraphCacheError.checksum }
    }

    private mutating func refill() throws {
        guard remaining > 0 else { throw HydrangeaGraphCacheError.truncated }
        let want = Swift.min(buffer.count, remaining)
        let got = try Self.fill(&buffer, count: want, from: fd)
        guard got == want else { throw HydrangeaGraphCacheError.truncated }
        hasher.update(data: buffer[0..<got])
        remaining -= got
        position = 0
        filled = got
    }

    private static func fill(_ buffer: inout [UInt8], count: Int, from fd: Int32) throws -> Int {
        var got = 0
        while got < count {
            let start = got
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                Self.readSome(fd, raw.baseAddress! + start, count - start)
            }
            if read < 0 {
                if errno == EINTR { continue }
                throw HydrangeaGraphCacheError.io("read errno \(errno)")
            }
            if read == 0 { break }
            got += read
        }
        return got
    }

    private static func readSome(_ fd: Int32, _ pointer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        read(fd, pointer, count)
    }
}

// MARK: - The file

enum HydrangeaGCGraphCacheFile {
    static let directoryName = ".gc-graph-cache"
    static let formatVersion: UInt32 = 1
    static let magic: [UInt8] = Array("HYGCGRPH".utf8)
    static let headerSize = 104
    static let trailerSize = 32
    /// Header field offsets. Test observability (the wrong-version and wrong-project tests).
    static let versionOffset = 8
    static let projectOffset = 16
    static let keyDigestOffset = 32
    static let storeIdentityOffset = 48

    static func directory(root: URL) -> URL {
        root.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func fileName(project: UUID) -> String {
        "\(project.uuidString).gc-graph-cache-v\(formatVersion).bin"
    }

    static func url(root: URL, project: UUID) -> URL {
        directory(root: root).appendingPathComponent(fileName(project: project))
    }

    static func uuidBytes(_ project: UUID) -> [UInt8] {
        withUnsafeBytes(of: project.uuid) { Array($0) }
    }

    /// Ties the file to the key its nodes were verified with, without saying anything about it.
    static func keyDigest(_ key: HydrangeaCrypto.ProjectKey, project: UUID) -> [UInt8] {
        let message = Array("hydrangea.gc-graph-cache.key.v1".utf8) + uuidBytes(project)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key.bytes))
        return Array(Array(mac).prefix(16))
    }

    /// The store root's path, device and inode. nil when the root cannot be stat'ed.
    static func storeIdentity(root: URL) -> [UInt8]? {
        let path = root.standardizedFileURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        var message: [UInt8] = Array("hydrangea.gc-graph-cache.store.v1".utf8)
        message.append(0)
        message.append(contentsOf: Array(path.utf8))
        message.append(0)
        let device = UInt64(truncatingIfNeeded: st.st_dev)
        let inode = UInt64(truncatingIfNeeded: st.st_ino)
        for shift in stride(from: 0, to: 64, by: 8) {
            message.append(UInt8(truncatingIfNeeded: device >> UInt64(shift)))
        }
        for shift in stride(from: 0, to: 64, by: 8) {
            message.append(UInt8(truncatingIfNeeded: inode >> UInt64(shift)))
        }
        return Array(Array(SHA256.hash(data: message)).prefix(16))
    }

    // MARK: Save

    struct Saved: Sendable, Equatable {
        var nodes: Int
        var bytes: Int
    }

    /// Writes `graph` for `project` atomically (temp file + rename, no fsync: see the file comment).
    static func save(
        _ graph: HydrangeaManifestGraph, project: UUID, key: HydrangeaCrypto.ProjectKey,
        root: URL, now: Date
    ) throws -> Saved {
        guard graph.key == key else { throw HydrangeaGraphCacheError.wrongKey }
        guard let identity = storeIdentity(root: root) else {
            throw HydrangeaGraphCacheError.io("storeRoot")
        }
        let (map, shape) = graph.persistedPlan()
        let limit = Int(Int32.max) - 1
        guard shape.nodes <= limit, shape.refs <= limit, shape.shardRefs <= limit,
              shape.shards <= limit, shape.strings <= limit, shape.exotics <= limit
        else { throw HydrangeaGraphCacheError.corrupt("tooLarge") }
        let cacheDir = directory(root: root)
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        } catch {
            throw HydrangeaGraphCacheError.io("mkdir")
        }
        let name = fileName(project: project)
        let destination = cacheDir.appendingPathComponent(name).path
        let temp = cacheDir.appendingPathComponent(".\(name).\(UUID().uuidString).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HydrangeaGraphCacheError.io("open errno \(errno)") }
        var fdOpen = true
        var published = false
        defer {
            if fdOpen { _ = close(fd) }
            if !published { _ = unlink(temp) }
        }
        var writer = HydrangeaGraphCacheWriter(fd: fd)
        try writer.raw(magic)
        try writer.u32(formatVersion)
        try writer.u32(0)
        try writer.raw(uuidBytes(project))
        try writer.raw(keyDigest(key, project: project))
        try writer.raw(identity)
        try writer.u64(UInt64(Swift.max(0, (now.timeIntervalSince1970 * 1000).rounded())))
        try writer.u64(shape.commonDevice)
        try writer.u32(UInt32(shape.nodes))
        try writer.u32(UInt32(shape.refs))
        try writer.u32(UInt32(shape.shardRefs))
        try writer.u32(UInt32(shape.shards))
        try writer.u32(UInt32(shape.strings))
        try writer.u32(UInt32(shape.exotics))
        try graph.persist(into: &writer, map: map, shape: shape)
        let bytes = try writer.finish()
        fdOpen = false
        guard close(fd) == 0 else { throw HydrangeaGraphCacheError.io("close errno \(errno)") }
        guard rename(temp, destination) == 0 else {
            throw HydrangeaGraphCacheError.io("rename errno \(errno)")
        }
        published = true
        return Saved(nodes: shape.nodes, bytes: bytes)
    }

    /// Removes files of projects whose directory is gone, files of another format version, and
    /// temps older than an hour (an interrupted save's; a save in flight is seconds old).
    static func pruneStale(root: URL, now: Date) {
        let cacheDir = directory(root: root).path
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cacheDir)
        else { return }
        for name in names {
            let path = cacheDir + "/" + name
            if name.hasPrefix(".") {
                guard name.hasSuffix(".tmp"),
                      let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                      let modified = attributes[.modificationDate] as? Date,
                      now.timeIntervalSince(modified) > 3600
                else { continue }
                _ = unlink(path)
                continue
            }
            guard let dot = name.firstIndex(of: "."),
                  let project = UUID(uuidString: String(name[..<dot]))
            else { continue }
            if name != fileName(project: project)
                || !FileManager.default.fileExists(
                    atPath: root.appendingPathComponent(project.uuidString).path)
            {
                _ = unlink(path)
            }
        }
    }

    // MARK: Load

    enum LoadOutcome: Sendable {
        case loaded(HydrangeaManifestGraph, bytes: Int)
        case missing
        case ignored(String)
    }

    /// Reads `project`'s file. Anything but a file that passes every check is deleted.
    static func load(project: UUID, key: HydrangeaCrypto.ProjectKey, root: URL) -> LoadOutcome {
        let path = url(root: root, project: project).path
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .missing }
            _ = unlink(path)
            return .ignored("unreadable")
        }
        defer { _ = close(fd) }
        do {
            let (graph, bytes) = try decode(fd: fd, project: project, key: key, root: root)
            return .loaded(graph, bytes: bytes)
        } catch let error as HydrangeaGraphCacheError {
            _ = unlink(path)
            return .ignored(error.reason)
        } catch {
            _ = unlink(path)
            return .ignored("unreadable")
        }
    }

    private static func decode(
        fd: Int32, project: UUID, key: HydrangeaCrypto.ProjectKey, root: URL
    ) throws -> (HydrangeaManifestGraph, Int) {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw HydrangeaGraphCacheError.io("notAFile")
        }
        let size = Int(st.st_size)
        guard size >= headerSize + trailerSize else { throw HydrangeaGraphCacheError.short }
        var reader = HydrangeaGraphCacheReader(fd: fd, payloadBytes: size - trailerSize)
        guard try reader.bytes(magic.count) == magic else { throw HydrangeaGraphCacheError.badMagic }
        guard try reader.u32() == formatVersion else { throw HydrangeaGraphCacheError.wrongVersion }
        _ = try reader.u32()
        guard try reader.bytes(16) == uuidBytes(project) else {
            throw HydrangeaGraphCacheError.wrongProject
        }
        guard try reader.bytes(16) == keyDigest(key, project: project) else {
            throw HydrangeaGraphCacheError.wrongKey
        }
        let identity = try reader.bytes(16)
        guard let expected = storeIdentity(root: root), identity == expected else {
            throw HydrangeaGraphCacheError.wrongStore
        }
        _ = try reader.u64()
        var shape = HydrangeaManifestGraph.PersistedShape()
        shape.commonDevice = try reader.u64()
        shape.nodes = Int(try reader.u32())
        shape.refs = Int(try reader.u32())
        shape.shardRefs = Int(try reader.u32())
        shape.shards = Int(try reader.u32())
        shape.strings = Int(try reader.u32())
        shape.exotics = Int(try reader.u32())
        // Every record of a kind takes at least this many body bytes, so a count beyond what the
        // body could hold is corrupt before anything is reserved for it.
        let body = size - headerSize - trailerSize
        let limit = Int(Int32.max) - 1
        guard shape.nodes <= Swift.min(limit, body / 2), shape.refs <= Swift.min(limit, body),
              shape.shardRefs <= Swift.min(limit, body / 2),
              shape.shards <= Swift.min(limit, body / 2),
              shape.strings <= Swift.min(limit, body), shape.exotics <= Swift.min(limit, body)
        else { throw HydrangeaGraphCacheError.corrupt("counts") }
        let graph = try HydrangeaManifestGraph.restore(
            from: &reader, shape: shape, key: key, bodyBytes: body)
        try reader.verifyTrailer()
        return (graph, size)
    }
}

// MARK: - Store integration

extension HydrangeaShardStore {
    /// The kill switch: false stops this store loading and saving persisted graph caches (files
    /// already written are left alone, and are re-checked by stamp if the switch comes back on).
    /// Default on; `HYDRANGEA_GC_GRAPH_CACHE=0` in the environment defaults it off.
    public func setGarbageCollectionGraphCachePersistence(enabled: Bool) {
        manifestGraphCache.persistGraphs = enabled
    }

    /// At most one save per project per `seconds` (default 600). Test seam.
    func setGarbageCollectionGraphCacheSaveInterval(seconds: TimeInterval) {
        manifestGraphCache.graphCacheSaveInterval = max(0, seconds)
    }

    /// The `gc graph cache: …` lines this store logged, newest last. Test observability.
    func garbageCollectionGraphCacheLines() -> [String] {
        manifestGraphCache.graphCacheLines
    }

    /// Waits for every save in flight and returns the lines logged. Test seam.
    @discardableResult
    func garbageCollectionGraphCacheSettled() async -> [String] {
        let saves = Array(manifestGraphCache.graphCacheSaves.values)
        for save in saves { await save.value }
        return manifestGraphCache.graphCacheLines
    }

    /// Writes every graph whose last pass completed but whose save the 10-minute interval held
    /// back, then waits for all saves. For an orderly shutdown; costs nothing when nothing is held
    /// back (a completed pass otherwise saves right away). Not called by the app's termination
    /// flush yet (`HydrangeaService.flushUsageAccounts()`): wiring it there is a separate change.
    public func flushGarbageCollectionGraphCaches() async {
        if manifestGraphCache.persistGraphs, let root = manifestGraphCache.graphCacheStoreRoot {
            let held = manifestGraphCache.graphCacheSavable.sorted { $0.uuidString < $1.uuidString }
            for project in held {
                guard let key = manifestGraphCache.graphs[project]?.key else { continue }
                startGraphCacheSave(project: project, key: key, root: root)
            }
        }
        await garbageCollectionGraphCacheSettled()
    }

    /// The first pass over `project` in this process: seeds its graph from the persisted file
    /// when every check holds (see the file comment), and only into a graph nobody has filled.
    /// The file is read off the actor. Logs one `gc graph cache:` line.
    func seedManifestGraphFromPersistedCache(
        project: UUID, key: HydrangeaCrypto.ProjectKey, storeRoot: URL
    ) async {
        manifestGraphCache.graphCacheStoreRoot = storeRoot
        guard manifestGraphCache.graphCacheLoadAttempted.insert(project).inserted else { return }
        let label = "gc graph cache: project=\(project.uuidString.prefix(8))"
        guard manifestGraphCache.persistGraphs else {
            recordGraphCacheLine("\(label) ignored (disabled)")
            return
        }
        if let held = manifestGraphCache.graphs[project], !held.nodes.isEmpty {
            // Something already built this process's graph (an adoption): it is fresher.
            manifestGraphCache.graphCacheDirty.insert(project)
            recordGraphCacheLine("\(label) ignored (inMemory)")
            return
        }
        let started = ContinuousClock.now
        let outcome = await Task.detached(priority: .utility) {
            HydrangeaGCGraphCacheFile.load(project: project, key: key, root: storeRoot)
        }.value
        let ms = HydrangeaGCPassStats.milliseconds(started.duration(to: ContinuousClock.now))
        switch outcome {
        case .loaded(let graph, let bytes):
            let current = manifestGraphCache.graphs[project]
            if let current, !current.nodes.isEmpty {
                manifestGraphCache.graphCacheDirty.insert(project)
                recordGraphCacheLine("\(label) ignored (inMemory)")
                return
            }
            var seeded = graph
            // A stamp rule installed before the first pass (tests) survives the seeding.
            if let current { seeded.stampTrust = current.stampTrust }
            manifestGraphCache.graphs[project] = seeded
            // Never trust a directory stamp across a relaunch: every fan-out is listed once.
            manifestGraphCache.warmStates[project] = HydrangeaGCWarmState(key: key)
            manifestGraphCache.graphCacheSeeded[project] = seeded.nodes.count
            recordGraphCacheLine(
                "\(label) loaded \(seeded.nodes.count) nodes in \(ms) ms (\(bytes) B)")
        case .missing:
            manifestGraphCache.graphCacheDirty.insert(project)
            recordGraphCacheLine("\(label) ignored (missing)")
        case .ignored(let reason):
            manifestGraphCache.graphCacheDirty.insert(project)
            recordGraphCacheLine("\(label) ignored (\(reason))")
        }
    }

    /// The end of a pass that began its warm phase. `changed`: it decoded something or the graph's
    /// held count moved. `completed`: it got through its tail and ended `completed` or
    /// `reportOnly`. Only such a pass saves, and at most once per interval.
    func noteManifestGraphPassEnded(
        project: UUID, key: HydrangeaCrypto.ProjectKey, storeRoot: URL,
        changed: Bool, completed: Bool
    ) {
        guard manifestGraphCache.persistGraphs else { return }
        manifestGraphCache.graphCacheStoreRoot = storeRoot
        if changed {
            manifestGraphCache.graphCacheDirty.insert(project)
            manifestGraphCache.graphCacheSavable.remove(project)
        }
        guard completed, manifestGraphCache.graphCacheDirty.contains(project) else { return }
        let now = manifestGraphCache.clock()
        if let last = manifestGraphCache.graphCacheLastSave[project], now >= last,
           now.timeIntervalSince(last) < manifestGraphCache.graphCacheSaveInterval
        {
            manifestGraphCache.graphCacheSavable.insert(project)
            return
        }
        startGraphCacheSave(project: project, key: key, root: storeRoot)
    }

    /// Hands a copy of the graph (copy-on-write: no table is duplicated unless the actor mutates
    /// it meanwhile) to a detached save that waits for the project's previous one.
    private func startGraphCacheSave(project: UUID, key: HydrangeaCrypto.ProjectKey, root: URL) {
        guard let graph = manifestGraphCache.graphs[project], graph.key == key,
              graph.presentCount > 0
        else { return }
        let now = manifestGraphCache.clock()
        manifestGraphCache.graphCacheDirty.remove(project)
        manifestGraphCache.graphCacheSavable.remove(project)
        manifestGraphCache.graphCacheLastSave[project] = now
        let previous = manifestGraphCache.graphCacheSaves[project]
        let label = "gc graph cache: project=\(project.uuidString.prefix(8))"
        manifestGraphCache.graphCacheSaves[project] = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            let started = ContinuousClock.now
            let line: String
            let failed: Bool
            do {
                let saved = try HydrangeaGCGraphCacheFile.save(
                    graph, project: project, key: key, root: root, now: now)
                let ms = HydrangeaGCPassStats.milliseconds(started.duration(to: ContinuousClock.now))
                line = "\(label) saved \(saved.nodes) nodes in \(ms) ms (\(saved.bytes) B)"
                failed = false
            } catch let error as HydrangeaGraphCacheError {
                line = "\(label) save failed (\(error.reason))"
                failed = true
            } catch {
                line = "\(label) save failed (unknown)"
                failed = true
            }
            HydrangeaGCGraphCacheFile.pruneStale(root: root, now: now)
            await self?.finishGraphCacheSave(project: project, line: line, failed: failed)
        }
    }

    private func finishGraphCacheSave(project: UUID, line: String, failed: Bool) {
        if failed { manifestGraphCache.graphCacheDirty.insert(project) }
        recordGraphCacheLine(line)
    }

    private func recordGraphCacheLine(_ line: String) {
        manifestGraphCache.noteGraphCacheLine(line)
        graphCacheLog.notice("\(line, privacy: .public)")
    }
}
