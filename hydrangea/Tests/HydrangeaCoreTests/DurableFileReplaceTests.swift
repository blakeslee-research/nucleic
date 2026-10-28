import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

/// Incident S1, D10/D11: a whole-file replacement leaves the destination holding the old bytes or
/// the new bytes — at every point a fault can land — and keeps what it overwrites on request.
@Suite("DurableFileReplace")
struct DurableFileReplaceTests {
    private typealias Fault = DurableFileReplace.FaultPoint

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("durable-replace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func fail(
        at target: Fault, code: Int32 = ENOSPC
    ) -> @Sendable (Fault) throws -> Void {
        { point in
            if point == target {
                throw DurableFileReplace.SyscallError(operation: "inject \(point)", code: code)
            }
        }
    }

    private let old = Data("old bytes\n".utf8)
    private let new = Data("new bytes, and more of them\n".utf8)

    // MARK: - Replace

    @Test func publishesNewBytesAndLeavesNoStage() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try old.write(to: url)

        try DurableFileReplace.replace(at: url) { try $0.write(contentsOf: new) }

        #expect(try Data(contentsOf: url) == new)
        #expect(try names(dir) == ["file.bin"])
    }

    @Test func createsADestinationThatDidNotExist() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fresh.bin")
        try DurableFileReplace.replace(at: url) { try $0.write(contentsOf: new) }
        #expect(try Data(contentsOf: url) == new)
        #expect(try names(dir) == ["fresh.bin"])
    }

    @Test func destinationIsOldOrNewAtEveryFaultPoint() throws {
        for point in [Fault.afterStage, .afterFsync, .afterRename] {
            let dir = try directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("file.bin")
            try old.write(to: url)

            var thrown: (any Error)?
            do {
                try DurableFileReplace.$faultHook.withValue(fail(at: point)) {
                    try DurableFileReplace.replace(at: url) { try $0.write(contentsOf: new) }
                }
            } catch {
                thrown = error
            }

            let bytes = try Data(contentsOf: url)
            #expect(bytes == old || bytes == new, "\(point): neither old nor new bytes")
            if point == .afterRename {
                // The rename is the commit point: from here the new bytes are the destination.
                #expect(thrown is DurableFileReplace.PublishedWithError, "\(point)")
                #expect(bytes == new, "\(point)")
            } else {
                #expect(thrown is DurableFileReplace.SyscallError, "\(point)")
                #expect(bytes == old, "\(point)")
            }
            #expect(try names(dir) == ["file.bin"], "\(point): stray stage left behind")
        }
    }

    @Test func aFaultBeforeTheRenameLeavesNothingWhenThereWasNoDestination() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fresh.bin")
        #expect(throws: DurableFileReplace.SyscallError.self) {
            try DurableFileReplace.$faultHook.withValue(fail(at: .afterFsync)) {
                try DurableFileReplace.replace(at: url) { try $0.write(contentsOf: new) }
            }
        }
        #expect(try names(dir).isEmpty)
    }

    @Test func aWriterThatFailsMidwayLeavesTheDestination() throws {
        struct Boom: Error {}
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try old.write(to: url)
        #expect(throws: Boom.self) {
            try DurableFileReplace.replace(at: url) { handle in
                try handle.write(contentsOf: Data(new.prefix(5)))
                throw Boom()
            }
        }
        #expect(try Data(contentsOf: url) == old)
        #expect(try names(dir) == ["file.bin"])
    }

    @Test func keepsTheDestinationsPermissions() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("secret.bin")
        try old.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        try DurableFileReplace.replace(at: url) { try $0.write(contentsOf: new) }

        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func asyncWriterPublishesAndFaultsLikeTheSyncOne() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try old.write(to: url)

        await #expect(throws: DurableFileReplace.SyscallError.self) {
            try await DurableFileReplace.$faultHook.withValue(fail(at: .afterStage)) {
                try await DurableFileReplace.replaceAsync(at: url) { handle in
                    await Task.yield()
                    try handle.write(contentsOf: new)
                }
            }
        }
        #expect(try Data(contentsOf: url) == old)
        #expect(try names(dir) == ["file.bin"])

        try await DurableFileReplace.replaceAsync(at: url) { handle in
            await Task.yield()
            try handle.write(contentsOf: new)
        }
        #expect(try Data(contentsOf: url) == new)
    }

    // MARK: - Backup

    private func backups(_ dir: URL, of name: String) throws -> [String] {
        try names(dir).filter { $0.hasPrefix(".\(name).pre-restore-") }
    }

    @Test func aDifferingDestinationIsKeptAsABackup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try old.write(to: url)

        try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: new) }

        #expect(try Data(contentsOf: url) == new)
        let kept = try backups(dir, of: "file.bin")
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(kept[0])) == old)
        #expect(try names(dir).count == 2)
    }

    @Test func anIdenticalDestinationNeedsNoBackup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try new.write(to: url)
        try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: new) }
        #expect(try names(dir) == ["file.bin"])
    }

    @Test func noDestinationNeedsNoBackup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: new) }
        #expect(try names(dir) == ["file.bin"])
    }

    @Test func onlyTheLatestBackupIsKept() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file.bin")
        try old.write(to: url)
        let second = Data("second generation\n".utf8)
        let third = Data("third generation\n".utf8)

        try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: second) }
        try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: third) }

        #expect(try Data(contentsOf: url) == third)
        let kept = try backups(dir, of: "file.bin")
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(kept[0])) == second)
    }

    @Test func backupFaultsStillLeaveOldOrNew() throws {
        for point in [Fault.afterStage, .afterFsync, .afterBackup, .afterRename] {
            let dir = try directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("file.bin")
            try old.write(to: url)

            _ = try? DurableFileReplace.$faultHook.withValue(fail(at: point)) {
                try DurableFileReplace.replace(at: url, backup: .init()) { try $0.write(contentsOf: new) }
            }

            let bytes = try Data(contentsOf: url)
            #expect(bytes == old || bytes == new, "\(point)")
            #expect(bytes == (point == .afterRename ? new : old), "\(point)")
            // No stage survives; a backup, when one was linked, holds the old bytes.
            let all = try names(dir)
            #expect(all.allSatisfy { !$0.hasSuffix(".tmp") }, "\(point): \(all)")
            for kept in try backups(dir, of: "file.bin") {
                #expect(try Data(contentsOf: dir.appendingPathComponent(kept)) == old, "\(point)")
            }
        }
    }

    // MARK: - moveOver

    @Test func moveOverReplacesAtomicallyAndKeepsTheDisplacedFile() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("restored.jsonl")
        let destination = dir.appendingPathComponent("native-1.jsonl")
        try new.write(to: source)
        try old.write(to: destination)

        try DurableFileReplace.moveOver(from: source, to: destination, backup: .init())

        #expect(try Data(contentsOf: destination) == new)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        let kept = try backups(dir, of: "native-1.jsonl")
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(kept[0])) == old)
    }

    @Test func moveOverFaultsLeaveTheDestinationOldOrNew() throws {
        for point in [Fault.afterBackup, .afterRename] {
            let dir = try directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("restored.jsonl")
            let destination = dir.appendingPathComponent("native-1.jsonl")
            try new.write(to: source)
            try old.write(to: destination)

            _ = try? DurableFileReplace.$faultHook.withValue(fail(at: point)) {
                try DurableFileReplace.moveOver(from: source, to: destination, backup: .init())
            }

            let bytes = try Data(contentsOf: destination)
            #expect(bytes == (point == .afterRename ? new : old), "\(point)")
            if point != .afterRename {
                // Nothing was published, so the completed source is still there to retry from.
                #expect(try Data(contentsOf: source) == new, "\(point)")
            }
        }
    }

    @Test func moveOverWithoutADestinationJustMoves() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("restored.jsonl")
        let destination = dir.appendingPathComponent("native-1.jsonl")
        try new.write(to: source)
        try DurableFileReplace.moveOver(from: source, to: destination, backup: .init())
        #expect(try Data(contentsOf: destination) == new)
        #expect(try names(dir) == ["native-1.jsonl"])
    }

    // MARK: - Streaming copy

    @Test func copyBytesStreamsARangeAndRefusesAShortSource() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceURL = dir.appendingPathComponent("source.bin")
        let targetURL = dir.appendingPathComponent("target.bin")
        let payload = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: sourceURL)
        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let source = try FileHandle(forReadingFrom: sourceURL)
        let target = try FileHandle(forWritingTo: targetURL)
        defer { try? source.close(); try? target.close() }

        try DurableFileReplace.copyBytes(from: source, offset: 1_000, length: 2_500_000, to: target)
        #expect(try Data(contentsOf: targetURL) == payload[1_000..<2_501_000])

        #expect(throws: DurableFileReplace.SyscallError.self) {
            try DurableFileReplace.copyBytes(
                from: source, offset: 2_999_000, length: 5_000, to: target)
        }
    }
}

/// Incident S1, D11: `restoreNativeTranscript` streams the chain into a staged file and publishes
/// it by one rename; the destination is never a half-assembled file.
@Suite("Native transcript restore")
struct NativeTranscriptRestoreTests {
    private typealias Fault = DurableFileReplace.FaultPoint

    private let projectUUID = UUID(uuidString: "D1E2F3A4-B5C6-4789-8ABC-DEF012345679")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private let sessionID = "sess-native"

    private struct Fixture {
        let root: URL
        let store: HydrangeaShardStore
        let crypto: HydrangeaCrypto
        let restore: HydrangeaRestore
        var destination: URL { root.appendingPathComponent("out/native.jsonl") }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = self.key
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("store"), keyProvider: { _ in key })
        return Fixture(
            root: root, store: store, crypto: HydrangeaCrypto(projectKey: key),
            restore: HydrangeaRestore(store: store, keyProvider: { _ in key }))
    }

    /// One `jsonlSegment` manifest at `offset`, chained to `parent`, advanced to head.
    @discardableResult
    private func putSegment(
        _ f: Fixture, _ payload: Data, offset: UInt64, parent: String?, seq: UInt64
    ) async throws -> String {
        let shards = try await HydrangeaPayload.shard(
            payload, projectUUID: projectUUID, crypto: f.crypto, store: f.store)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID, localOnly: false), stream: .nativeTranscript,
            sessionID: sessionID, ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .jsonlSegment, segmentOffset: offset,
            backendSessionID: "backend-1", shards: shards, createdAtMs: 1)
        let sealed = try manifest.sealed(with: f.crypto)
        try await f.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try await f.store.advanceHead(manifest.head(manifestID: sealed.id))
        return sealed.id
    }

    private func bytes(_ count: Int, seed: UInt8) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) })
    }

    /// The original assembly: the whole file in RAM, overlap by truncating back.
    private func reference(_ segments: [(offset: Int, payload: Data)]) -> Data {
        var file = Data()
        for (offset, payload) in segments {
            if offset < file.count { file = file.prefix(offset) }
            file.append(payload)
        }
        return file
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    @Test func multiSegmentChainWithOverlapMatchesTheInRAMReference() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let segments: [(offset: Int, payload: Data)] = [
            (0, bytes(5_000, seed: 1)),
            (5_000, bytes(3_000, seed: 2)),
            // Overlaps the previous segment: the chain rewinds to 6_500 and continues from there.
            (6_500, bytes(4_000, seed: 3)),
            (10_500, bytes(1, seed: 4)),
        ]
        var parent: String?
        for (index, segment) in segments.enumerated() {
            parent = try await putSegment(
                f, segment.payload, offset: UInt64(segment.offset), parent: parent,
                seq: UInt64(index + 1))
        }

        let backendID = try await f.restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: f.destination)

        #expect(backendID == "backend-1")
        #expect(try Data(contentsOf: f.destination) == reference(segments))
        #expect(try names(f.destination.deletingLastPathComponent()) == ["native.jsonl"])
    }

    @Test func aGapInTheChainIsRefusedAndPublishesNothing() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try await putSegment(f, bytes(1_000, seed: 1), offset: 0, parent: nil, seq: 1)
        try await putSegment(f, bytes(500, seed: 2), offset: 4_000, parent: first, seq: 2)

        await #expect(throws: DurableFileReplace.SizeMismatch.self) {
            try await f.restore.restoreNativeTranscript(
                projectUUID: projectUUID, sessionID: sessionID, to: f.destination)
        }
        #expect(try names(f.destination.deletingLastPathComponent()).isEmpty)
    }

    @Test func destinationIsOldOrNewAtEveryFaultPoint() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try await putSegment(f, bytes(2_000, seed: 1), offset: 0, parent: nil, seq: 1)
        try await putSegment(f, bytes(2_000, seed: 2), offset: 2_000, parent: first, seq: 2)
        let expected = bytes(2_000, seed: 1) + bytes(2_000, seed: 2)
        let previous = Data("a different file that was already here\n".utf8)

        for point in [Fault.afterStage, .afterFsync, .afterBackup, .afterRename] {
            try FileManager.default.createDirectory(
                at: f.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try previous.write(to: f.destination)
            let hook: @Sendable (Fault) throws -> Void = { reached in
                if reached == point {
                    throw DurableFileReplace.SyscallError(operation: "inject \(reached)", code: ENOSPC)
                }
            }

            var thrown: (any Error)?
            do {
                try await DurableFileReplace.$faultHook.withValue(hook) {
                    _ = try await f.restore.restoreNativeTranscript(
                        projectUUID: projectUUID, sessionID: sessionID, to: f.destination)
                }
            } catch {
                thrown = error
            }

            let now = try Data(contentsOf: f.destination)
            #expect(now == previous || now == expected, "\(point): neither old nor new bytes")
            #expect(now == (point == .afterRename ? expected : previous), "\(point)")
            #expect(thrown != nil, "\(point)")
            let left = try names(f.destination.deletingLastPathComponent())
            #expect(left.allSatisfy { !$0.hasSuffix(".tmp") }, "\(point): \(left)")
            try FileManager.default.removeItem(at: f.destination.deletingLastPathComponent())
        }
    }

    @Test func aDifferingExistingDestinationIsBackedUpAndTheLatestBackupKept() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try await putSegment(f, bytes(1_500, seed: 1), offset: 0, parent: nil, seq: 1)
        let directory = f.destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = Data("hand-edited resume file\n".utf8)
        try existing.write(to: f.destination)

        _ = try await f.restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: f.destination)

        #expect(try Data(contentsOf: f.destination) == bytes(1_500, seed: 1))
        var kept = try names(directory).filter { $0.hasPrefix(".native.jsonl.pre-restore-") }
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: directory.appendingPathComponent(kept[0])) == existing)

        // Restoring again over an identical file needs no new backup; a later, differing chain
        // replaces the old backup with the file it displaced.
        _ = try await f.restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: f.destination)
        kept = try names(directory).filter { $0.hasPrefix(".native.jsonl.pre-restore-") }
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: directory.appendingPathComponent(kept[0])) == existing)

        try await putSegment(f, bytes(700, seed: 9), offset: 1_500, parent: first, seq: 2)
        _ = try await f.restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: f.destination)
        kept = try names(directory).filter { $0.hasPrefix(".native.jsonl.pre-restore-") }
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: directory.appendingPathComponent(kept[0])) == bytes(1_500, seed: 1))
        #expect(try Data(contentsOf: f.destination) == bytes(1_500, seed: 1) + bytes(700, seed: 9))
    }

    #if os(Linux)
    /// The restore keeps one segment's payload in memory, not the transcript. Peak RSS growth
    /// across a many-segment restore stays near one segment; the in-RAM assembly grew by the whole
    /// file. (`VmHWM` is a process-wide high-water mark, so this can only under-report growth.)
    @Test func peakMemoryIsBoundedBySegmentSize() async throws {
        func highWaterMarkKiB() -> Int {
            guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
                  let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmHWM:") })
            else { return 0 }
            return Int(line.split(whereSeparator: { !$0.isNumber }).first ?? "") ?? 0
        }
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let segmentBytes = 6 * 1024 * 1024
        let segmentCount = 8
        var parent: String?
        for index in 0..<segmentCount {
            parent = try await putSegment(
                f, bytes(segmentBytes, seed: UInt8(index)), offset: UInt64(index * segmentBytes),
                parent: parent, seq: UInt64(index + 1))
        }

        let before = highWaterMarkKiB()
        _ = try await f.restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: f.destination)
        let growthKiB = highWaterMarkKiB() - before

        let size = try FileManager.default.attributesOfItem(atPath: f.destination.path)[.size] as? NSNumber
        #expect(size?.intValue == segmentBytes * segmentCount)
        // The whole file is 48 MiB; staying under half of it rules out assembling it in RAM.
        #expect(growthKiB < (segmentBytes * segmentCount) / 1024 / 2, "peak grew by \(growthKiB) KiB")
    }
    #endif
}
