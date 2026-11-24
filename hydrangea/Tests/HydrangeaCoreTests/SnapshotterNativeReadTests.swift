// The snapshotter reads the agent's native transcript, whose directory the agent's container can
// write. These tests pin that it
//
// - opens the file once, without following a link or blocking on a FIFO, and ships nothing for a
//   link, a dangling link or a FIFO (and never touches what a link points at);
// - ships only the growth since the last manifest, from the offset already shipped;
// - keeps shipping a transcript larger than the 1 GiB limit an earlier version put on the read
//   (the read failed above it and the pass was silently read as "not grown"), with exactly the new
//   tail's bytes;
// - cuts a multi-window tail where `HydrangeaPayload` would, and still rebases onto an empty file.
//
// The big file is SPARSE (truncated out past 1 GiB), so it costs no real disk on a filesystem with
// holes. Its hole is never read: the chain is seeded with a hand-built previous manifest that
// covers it (one stored all-zero shard, referenced once per 2 MiB), exactly as a pass that had
// shipped it would have left it, so the snapshotter's next pass reads only the tail.
// POSIX only (`mkfifo`, sparse files).
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Snapshotter native transcript read", .serialized, .timeLimit(.minutes(5)))
struct SnapshotterNativeReadTests {
    private static let projectUUID = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000AA01")!
    private static let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0 &+ 7) }))

    /// One scratch directory: the store, the native file's directory and a `sentinel/` apart.
    private struct Rig: @unchecked Sendable {
        let root: URL
        let store: HydrangeaShardStore
        let snapshotter: HydrangeaSnapshotter
        let context: HydrangeaSnapshotter.SessionContext
        let crypto = HydrangeaCrypto(projectKey: SnapshotterNativeReadTests.key)
        var native: URL { root.appendingPathComponent("home/native.jsonl") }
        var sentinel: URL { root.appendingPathComponent("sentinel/user-file.jsonl") }

        init() async throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("snapshotter-native-\(UUID().uuidString)", isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(
                at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
            try fm.createDirectory(
                at: root.appendingPathComponent("sentinel"), withIntermediateDirectories: true)
            let key = SnapshotterNativeReadTests.key
            store = HydrangeaShardStore(
                root: root.appendingPathComponent("store"), keyProvider: { _ in key })
            snapshotter = HydrangeaSnapshotter(store: store, keyProvider: { _ in key })
            context = HydrangeaSnapshotter.SessionContext(
                sessionID: "sess-native", worktreePath: root.path, branch: "nucleic/native",
                baseSHA: nil,
                project: .init(uuid: SnapshotterNativeReadTests.projectUUID, localOnly: false),
                ownerDeviceID: "host-A", ownerGeneration: 1)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func snapshot() async throws -> String? {
            try await snapshotter.snapshotNativeTranscript(
                context: context, fileURL: native, backendSessionID: "backend-1")
        }

        func manifest(_ id: String) async throws -> HydrangeaManifest {
            try #require(
                try await store.manifest(
                    id: id, projectUUID: SnapshotterNativeReadTests.projectUUID))
        }

        /// The plaintext length a manifest's shards carry (each shard adds a 28-byte envelope).
        func shippedLength(_ manifest: HydrangeaManifest) -> UInt64 {
            manifest.shards.reduce(UInt64(0)) { $0 + $1.byteCount - 28 }
        }

        /// One shard's plaintext.
        func plaintext(of shard: HydrangeaManifest.ShardRef) async throws -> Data {
            let blob = try #require(
                await store.shard(id: shard.id, projectUUID: SnapshotterNativeReadTests.projectUUID))
            return try crypto.open(blob)
        }

        /// A manifest's whole payload (small payloads only).
        func payload(_ manifest: HydrangeaManifest) async throws -> Data {
            var data = Data()
            for shard in manifest.shards { data.append(try await plaintext(of: shard)) }
            return data
        }

        func nativeHeadExists() async -> Bool {
            let key = HydrangeaStreamKey(
                projectUUID: SnapshotterNativeReadTests.projectUUID, stream: .nativeTranscript,
                sessionID: context.sessionID)
            return await store.heads(projectUUID: SnapshotterNativeReadTests.projectUUID)[key] != nil
        }
    }

    /// The user's file behind a link: bytes and modification time pinned to the past.
    private func makeSentinel(_ rig: Rig) throws -> (bytes: Data, modified: Date) {
        let bytes = Data("USER-SECRET-\(UUID().uuidString)\n".utf8)
        try bytes.write(to: rig.sentinel)
        let modified = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: modified], ofItemAtPath: rig.sentinel.path)
        return (bytes, modified)
    }

    private func expectSentinelUntouched(_ rig: Rig, _ original: (bytes: Data, modified: Date)) throws {
        #expect(try Data(contentsOf: rig.sentinel) == original.bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: rig.sentinel.path)
        #expect((attributes[.modificationDate] as? Date) == original.modified)
    }

    /// Runs `body` on its own task and waits at most `seconds` for it. A regression that blocks on
    /// a FIFO leaves the task parked (leaked) and fails the test instead of hanging it.
    private func boundedSnapshot(_ rig: Rig, seconds: Int = 10) async -> String?? {
        let box = ResultBox()
        _ = Task {
            let id = try? await rig.snapshot()
            box.store(id)
        }
        for _ in 0..<(seconds * 20) {
            if let done = box.value { return done }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: String??

        func store(_ value: String?) {
            lock.lock()
            defer { lock.unlock() }
            result = .some(value)
        }

        var value: String?? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    // MARK: - Growth

    @Test func aFileThatGrewShipsOnlyTheGrowth() async throws {
        let rig = try await Rig()
        defer { rig.remove() }

        try Data("line-1\n".utf8).write(to: rig.native)
        let firstID = try #require(try await rig.snapshot())
        let first = try await rig.manifest(firstID)
        #expect(first.segmentOffset == 0)
        #expect(try await rig.payload(first) == Data("line-1\n".utf8))

        let handle = try FileHandle(forWritingTo: rig.native)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("line-2\n".utf8))
        try handle.close()

        let secondID = try #require(try await rig.snapshot())
        let second = try await rig.manifest(secondID)
        #expect(second.parentManifest == firstID)
        #expect(second.segmentOffset == 7)
        #expect(try await rig.payload(second) == Data("line-2\n".utf8))

        // Nothing grew since: no new manifest.
        #expect(try await rig.snapshot() == nil)
    }

    // MARK: - What a name may hold

    @Test func aLinkADanglingLinkAndAFifoShipNothing() async throws {
        let rig = try await Rig()
        defer { rig.remove() }
        let sentinel = try makeSentinel(rig)

        // A link to a user file.
        try FileManager.default.createSymbolicLink(
            atPath: rig.native.path, withDestinationPath: rig.sentinel.path)
        let linked = await boundedSnapshot(rig)
        #expect(linked != nil, "the pass must finish")
        #expect(linked == .some(nil))
        #expect(await rig.nativeHeadExists() == false)
        try expectSentinelUntouched(rig, sentinel)
        try FileManager.default.removeItem(at: rig.native)

        // A dangling link: nothing is created through it.
        let missing = rig.root.appendingPathComponent("sentinel/never-created.jsonl")
        try FileManager.default.createSymbolicLink(
            atPath: rig.native.path, withDestinationPath: missing.path)
        let dangling = await boundedSnapshot(rig)
        #expect(dangling != nil, "the pass must finish")
        #expect(dangling == .some(nil))
        #expect(await rig.nativeHeadExists() == false)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        try FileManager.default.removeItem(at: rig.native)

        // A FIFO: the open does not block, the entry is refused.
        #expect(mkfifo(rig.native.path, 0o600) == 0)
        let fifo = await boundedSnapshot(rig)
        #expect(fifo != nil, "a FIFO at the name must not block the snapshot")
        #expect(fifo == .some(nil))
        #expect(await rig.nativeHeadExists() == false)
        try expectSentinelUntouched(rig, sentinel)

        // A missing file keeps its handling: nothing shipped.
        try FileManager.default.removeItem(at: rig.native)
        #expect(try await rig.snapshot() == nil)
    }

    // MARK: - A transcript larger than the old read limit

    /// 1 GiB: the limit the read used to carry. The file below is larger.
    private static let oldLimit: UInt64 = 1 << 30

    /// Seeds the chain with the manifest a pass that had shipped `[0, length)` of zeros would have
    /// left: one stored all-zero shard of the full shard size, referenced `length / 2 MiB` times.
    private func seedShippedZeros(_ rig: Rig, length: UInt64) async throws -> String {
        let shardBytes = HydrangeaPayload.maxShardPlaintextBytes
        #expect(length % UInt64(shardBytes) == 0)
        let zero = try rig.crypto.seal(Data(count: shardBytes))
        try await rig.store.putShard(
            ciphertext: zero.ciphertext, expectedID: zero.id, projectUUID: Self.projectUUID)
        let ref = HydrangeaManifest.ShardRef(id: zero.id, byteCount: UInt64(zero.ciphertext.count))
        let seed = HydrangeaManifest(
            project: rig.context.project, stream: .nativeTranscript,
            sessionID: rig.context.sessionID, ownerDeviceID: rig.context.ownerDeviceID,
            ownerGeneration: rig.context.ownerGeneration, snapshotSeq: 1, parentManifest: nil,
            payloadKind: .jsonlSegment, segmentOffset: 0, backendSessionID: "backend-1",
            shards: Array(repeating: ref, count: Int(length / UInt64(shardBytes))),
            createdAtMs: UInt64(Date().timeIntervalSince1970 * 1000))
        #expect(rig.shippedLength(seed) == length)
        let sealed = try seed.sealed(with: rig.crypto)
        try await rig.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: Self.projectUUID)
        try await rig.store.advanceHead(seed.head(manifestID: sealed.id))
        return sealed.id
    }

    private func append(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
    }

    @Test func aTranscriptLargerThanTheOldLimitStillShipsItsTail() async throws {
        let rig = try await Rig()
        defer { rig.remove() }

        // A SPARSE file past the old limit (1 GiB + one shard of hole), and a chain that has
        // already shipped all of it: the next pass reads only what is appended.
        let hole = Self.oldLimit + UInt64(HydrangeaPayload.maxShardPlaintextBytes)
        try Data().write(to: rig.native)
        let grow = try FileHandle(forWritingTo: rig.native)
        try grow.truncate(atOffset: hole)
        try grow.close()
        let seedID = try await seedShippedZeros(rig, length: hole)

        // Size == shipped offset: not grown (the seed is the chain's head).
        #expect(try await rig.snapshot() == nil)

        let tail = Data("TAIL-AFTER-THE-LIMIT\n".utf8)
        try append(tail, to: rig.native)
        let size = hole + UInt64(tail.count)
        #expect(size > Self.oldLimit)

        let secondID = try #require(
            try await rig.snapshot(), "a transcript above 1 GiB must still be snapshotted")
        let second = try await rig.manifest(secondID)
        #expect(second.parentManifest == seedID)
        #expect(second.segmentOffset == hole)
        // Exactly the tail's bytes went out, and nothing else.
        #expect(try await rig.payload(second) == tail)

        // Shipped: the next pass has nothing new.
        #expect(try await rig.snapshot() == nil)

        // And the file keeps being followed: a small append ships alone.
        let more = Data("MORE\n".utf8)
        try append(more, to: rig.native)
        let thirdID = try #require(try await rig.snapshot())
        let third = try await rig.manifest(thirdID)
        #expect(third.parentManifest == secondID)
        #expect(third.segmentOffset == size)
        #expect(try await rig.payload(third) == more)
    }

    // MARK: - A transcript larger than the size limit

    /// Every regular file under `url` (the store's shards, manifests and heads).
    private func storedFileCount(_ url: URL) -> Int {
        guard let walk = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var count = 0
        for case let entry as URL in walk
        where (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            count += 1
        }
        return count
    }

    @Test func aTranscriptLargerThanTheSizeLimitShipsNothingAndReturnsQuickly() async throws {
        let rig = try await Rig()
        defer { rig.remove() }

        // A SPARSE file of 16 GiB (one real byte at the end): above the 8 GiB limit, and free for
        // the agent to make. The pass must refuse it without reading the holes.
        try Data().write(to: rig.native)
        let grow = try FileHandle(forWritingTo: rig.native)
        try grow.seek(toOffset: (16 << 30) - 1)
        try grow.write(contentsOf: Data([0x0A]))
        try grow.close()
        let storedBefore = storedFileCount(rig.root.appendingPathComponent("store"))

        let started = Date()
        let refused = await boundedSnapshot(rig, seconds: 5)
        #expect(refused != nil, "the pass must finish quickly, not read the holes")
        #expect(refused == .some(nil))
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(await rig.nativeHeadExists() == false)
        #expect(storedFileCount(rig.root.appendingPathComponent("store")) == storedBefore)

        // Cut back under the limit (as a chain that already shipped it would stand): the next pass
        // ships a small real tail normally and reads no holes.
        let hole = UInt64(32 * HydrangeaPayload.maxShardPlaintextBytes)
        let cut = try FileHandle(forWritingTo: rig.native)
        try cut.truncate(atOffset: hole)
        try cut.close()
        let seedID = try await seedShippedZeros(rig, length: hole)
        let tail = Data("TAIL-UNDER-THE-LIMIT\n".utf8)
        try append(tail, to: rig.native)

        let shippedID = try #require(
            try await rig.snapshot(), "a file back under the limit is snapshotted again")
        let shipped = try await rig.manifest(shippedID)
        #expect(shipped.parentManifest == seedID)
        #expect(shipped.segmentOffset == hole)
        #expect(try await rig.payload(shipped) == tail)
    }

    // MARK: - Windows and rebase

    @Test func aTailOfSeveralWindowsIsCutWhereThePayloadSharderCutsIt() async throws {
        let rig = try await Rig()
        defer { rig.remove() }
        // 5 MiB of varied bytes: several 2 MiB windows, content-defined cuts inside them.
        var generator = SystemRandomNumberGenerator()
        let bytes = Data((0..<(5 << 20)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        try bytes.write(to: rig.native)

        let id = try #require(try await rig.snapshot())
        let manifest = try await rig.manifest(id)
        #expect(manifest.segmentOffset == 0)
        #expect(manifest.shards.count > 1)
        let planned = try HydrangeaPayload.plannedShards(bytes, crypto: rig.crypto)
        #expect(manifest.shards == planned)
        #expect(try await rig.payload(manifest) == bytes)
    }

    @Test func aFileTruncatedToEmptyStillShipsItsRebase() async throws {
        let rig = try await Rig()
        defer { rig.remove() }
        try Data("before\n".utf8).write(to: rig.native)
        _ = try #require(try await rig.snapshot())

        try Data().write(to: rig.native)
        let rebaseID = try #require(try await rig.snapshot(), "a shrink to empty is a rebase")
        let rebase = try await rig.manifest(rebaseID)
        #expect(rebase.parentManifest == nil)
        #expect(rebase.segmentOffset == 0)
        #expect(rebase.shards.isEmpty)

        // Empty and shipped as empty: nothing more.
        #expect(try await rig.snapshot() == nil)
    }
}
#endif
