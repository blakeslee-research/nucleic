import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// D6 (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, owner decision 2026-10-26): a follower changes a
/// path only once its pre-image is in a verified backup; when the backup (or the change) fails, the
/// apply is deferred, the cursor held, and the block persisted until a retry goes through or an
/// operator discards it. A reset backs up everything it will change before changing anything.
/// D13: a path the lane holds by digest only keeps its local bytes.
@Suite("Lane replica, verified backups and blocked applies", .serialized)
struct LaneReplicaBackupTests {
    typealias Stream = LaneOpStreamTests
    typealias Rig = LaneReplicaNonDestructiveTests.Rig
    typealias Peer = LaneReplicaNonDestructiveTests

    /// A `LaneFileSystem` over a `FaultyLaneFileSystem` that, while `corrupting`, flips the first
    /// byte of every read of a file under `prefix` (a backup read back), so the copy mismatches.
    final class CorruptingFileSystem: LaneFileSystem, @unchecked Sendable {
        let faulty = FaultyLaneFileSystem()
        let prefix: String
        private let lock = NSLock()
        private var corruptingValue = false

        init(prefix: String) { self.prefix = prefix }

        var corrupting: Bool {
            get { lock.withLock { corruptingValue } }
            set { lock.withLock { corruptingValue = newValue } }
        }

        func lstat(_ path: String) throws -> LaneFileStatus { try faulty.lstat(path) }
        func open(_ path: String) throws -> any LaneFileReader {
            let reader = try faulty.open(path)
            guard corrupting, path.hasPrefix(prefix) else { return reader }
            return Flipped(base: reader)
        }
        func readlink(_ path: String) throws -> String { try faulty.readlink(path) }
        func rename(_ from: String, to: String) throws { try faulty.rename(from, to: to) }
        func remove(_ path: String) throws { try faulty.remove(path) }
        func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws {
            try faulty.createFile(path, contents: contents, permissions: permissions, exclusive: exclusive)
        }
        func createSymbolicLink(_ path: String, target: String) throws {
            try faulty.createSymbolicLink(path, target: target)
        }
        func createDirectory(_ path: String) throws { try faulty.createDirectory(path) }

        final class Flipped: LaneFileReader {
            let base: any LaneFileReader
            var first = true
            init(base: any LaneFileReader) { self.base = base }
            func read(upTo count: Int) throws -> Data {
                var data = try base.read(upTo: count)
                if first, !data.isEmpty {
                    first = false
                    data[data.startIndex] ^= 0xFF
                }
                return data
            }
            func close() { base.close() }
        }
    }

    struct Setup {
        var rig: Rig
        let backup: URL?
        let fs: CorruptingFileSystem

        var faulty: FaultyLaneFileSystem { fs.faulty }

        func path(_ relative: String) -> String { rig.tree.appendingPathComponent(relative).path }

        /// A replica opened again on the same state root (a relaunch), through `fileSystem`.
        func reopen(_ fileSystem: (any LaneFileSystem)? = nil) -> LaneReplica {
            LaneReplica(
                subject: Peer.subject, treeRoot: rig.tree, stateRoot: rig.state,
                cache: LaneChunkCache(directory: rig.chunks),
                options: LaneReplicaOptions(backupRoot: backup), fileSystem: fileSystem ?? fs)
        }
    }

    /// A destructive follower (the policy a session lane uses, and a root lane once re-enabled),
    /// protected by a backup root unless `protected` is false, its file system behind the seam.
    static func setup(
        ownerFiles: [String: String], localFiles: [String: String] = [:], protected: Bool = true,
        maxFileBytes: UInt64 = 256 << 20
    ) async throws -> Setup {
        var rig = try await Peer.rig(
            policy: .destructive, ownerFiles: ownerFiles, localFiles: localFiles,
            maxFileBytes: maxFileBytes)
        let container = rig.tree.deletingLastPathComponent()
        let backup = protected ? container.appendingPathComponent("backup") : nil
        let fs = CorruptingFileSystem(prefix: (backup ?? container).path + "/")
        let setup = Setup(rig: rig, backup: backup, fs: fs)
        // The seeded state is in lane.json already: the protected replica reads it back.
        rig.replica = setup.reopen()
        return Setup(rig: rig, backup: backup, fs: fs)
    }

    static func backups(_ relative: String, _ setup: Setup) -> [String] {
        setup.backup.map { Peer.backups(of: relative, in: $0) } ?? []
    }

    static func scratch() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - LaneBackup

    @Test func twoBackupsOfOnePathAreKeptApartAndEachVerified() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        let backup = root.appendingPathComponent("backup")
        let file = tree.appendingPathComponent("d/a.txt")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_000)

        try Data("one\n".utf8).write(to: file)
        let first = try LaneBackup.preserve(path: "d/a.txt", from: tree, into: backup, opSeq: 7, now: now)
        try Data("two\n".utf8).write(to: file)
        let second = try LaneBackup.preserve(path: "d/a.txt", from: tree, into: backup, opSeq: 7, now: now)

        // Same millisecond, same op: still two directories, `<ms>-<opSeq>-<uuid8>`.
        #expect(first.directory != second.directory)
        for record in [first, second] {
            #expect(record.directory.hasPrefix("1000000-7-"))
            #expect(record.directory.count == "1000000-7-".count + 8)
        }
        let read = { (record: LaneBackupRecord) in
            FileManager.default.contents(atPath: backup.appendingPathComponent(record.location).path)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(read(first) == "one\n" && read(second) == "two\n")
        #expect(first.digest == HydrangeaLaneKey.digest(Data("one\n".utf8)) && first.size == 4)
        #expect(first.kind == .file)

        try FileManager.default.createSymbolicLink(
            atPath: tree.appendingPathComponent("link").path, withDestinationPath: "d/a.txt")
        let link = try LaneBackup.preserve(path: "link", from: tree, into: backup, opSeq: 8)
        #expect(link.kind == .symlink)
        #expect(link.digest == HydrangeaLaneKey.digest(Data("d/a.txt".utf8)))
        #expect(try FileManager.default.destinationOfSymbolicLink(
            atPath: backup.appendingPathComponent(link.location).path) == "d/a.txt")

        let names = FileManager.default.enumerator(atPath: backup.path)?.allObjects as? [String] ?? []
        #expect(!names.contains { $0.contains(".lane-backup-") })
    }

    // MARK: - A blocked op

    enum Fault: String, CaseIterable, CustomTestStringConvertible {
        case eacces, emfile, dataless, backupWriteEMFILE, verifyMismatch
        var testDescription: String { rawValue }
    }

    static func arm(_ fault: Fault, _ setup: Setup, path relative: String) {
        let path = setup.path(relative)
        switch fault {
        case .eacces: setup.faulty.fail(path, with: .eacces, on: [.open])
        case .emfile: setup.faulty.fail(path, with: .emfile, on: [.read])
        case .dataless: setup.faulty.fail(path, with: .dataless, on: [.lstat])
        case .backupWriteEMFILE:
            let prefix = setup.backup!.path
            setup.faulty.fail { operation, path, _ in
                operation == .createFile && path.hasPrefix(prefix) ? .emfile : nil
            }
        case .verifyMismatch: setup.fs.corrupting = true
        }
    }

    static func heal(_ setup: Setup) {
        setup.faulty.heal()
        setup.fs.corrupting = false
    }

    @Test(arguments: Fault.allCases)
    func aFailedBackupChangesNothingHoldsTheCursorAndPersistsTheBlock(_ fault: Fault) async throws {
        var setup = try await Self.setup(ownerFiles: ["a.txt": "one\n"])
        defer { setup.rig.repo.cleanup() }
        setup.rig.attach()
        #expect(setup.rig.local("a.txt") == "one\n")
        // A local edit: not what the lane put there, so the overwrite needs a backup.
        try setup.rig.writeLocal("a.txt", "edited\n")
        let cursor = try #require(setup.rig.replica.cursor)
        try setup.rig.repo.write("a.txt", "two\n")
        Self.arm(fault, setup, path: "a.txt")
        let receipts = await setup.rig.publish()

        #expect(setup.rig.local("a.txt") == "edited\n")
        #expect(setup.rig.replica.cursor == cursor)
        #expect(cursor.opSeq < setup.rig.publisher.cursor.opSeq)
        let block = try #require(setup.rig.replica.state.blocked)
        #expect(block.path == "a.txt" && !block.reset && block.opSeq == cursor.opSeq + 1)
        #expect(receipts.contains { $0.blocked == block && $0.blockChanged })
        // The ack repeats the old position.
        #expect(receipts.compactMap(\.ack).last?.appliedOpSeq == cursor.opSeq)
        #expect(Self.backups("a.txt", setup).isEmpty)
        switch fault {
        case .eacces: #expect(block.errno == EACCES)
        case .emfile, .backupWriteEMFILE: #expect(block.errno == EMFILE)
        case .dataless: #expect(!setup.faulty.opened.contains(setup.path("a.txt")))
        case .verifyMismatch: #expect(block.reason.contains("read back"))
        }

        // The block survives a relaunch, and a retry under the same fault keeps when it began.
        setup.rig.replica = setup.reopen()
        #expect(setup.rig.replica.state.blocked == block)
        let again = setup.rig.attach()
        #expect(setup.rig.local("a.txt") == "edited\n")
        #expect(setup.rig.replica.state.blocked?.since == block.since)
        #expect(again.allSatisfy { !$0.blockChanged })

        // The fault clears: the next retry applies, the local edit kept in its backup.
        Self.heal(setup)
        let healed = setup.rig.attach()
        #expect(setup.rig.local("a.txt") == "two\n")
        #expect(setup.rig.replica.state.blocked == nil)
        #expect(healed.contains { $0.unblocked?.path == "a.txt" })
        #expect(Self.backups("a.txt", setup) == ["edited\n"])
        #expect(setup.rig.replica.cursor?.opSeq == setup.rig.publisher.cursor.opSeq)
        #expect(!String(decoding: try Data(contentsOf: setup.rig.state.appendingPathComponent("lane.json")),
            as: UTF8.self).contains("blocked"))
    }

    // MARK: - Digest-only paths (D13)

    // MARK: - Resets

    static let owned = ["a.txt": "A\n", "b.txt": "B\n", "c.txt": "C\n"]
    static let mine = ["a.txt": "mine a\n", "b.txt": "mine b\n", "c.txt": "mine c\n", "keep.txt": "keep\n"]

    @Test func aResetKilledAfterAnyMutationKeepsEveryPreImageAndConvergesOnReopen() async throws {
        let owned = ["a.txt": "A\n", "d/b.txt": "B\n", "c.txt": "C\n"]
        let mine = ["a.txt": "mine a\n", "d/b.txt": "mine b\n", "gone.txt": "gone\n", "d/e/gone2.txt": "gone 2\n"]
        var sawIntent = false
        var finished = false
        for kill in 0..<80 where !finished {
            var setup = try await Self.setup(ownerFiles: owned, localFiles: mine)
            defer { setup.rig.repo.cleanup() }
            setup.faulty.crash(afterMutations: kill) {
                throw LaneFileError(code: EIO, operation: "killed", path: "")
            }
            finished = setup.rig.attach().contains { $0.completedReset }

            // Relaunch on the same state root, the real file system this time.
            setup.rig.replica = setup.reopen(LiveLaneFileSystem())
            sawIntent = sawIntent || setup.rig.replica.recoveredIntent != nil
            if !finished { #expect(setup.rig.replica.cursor == nil, "kill after \(kill)") }
            setup.rig.attach()

            for (path, text) in owned { #expect(setup.rig.local(path) == text, "kill after \(kill): \(path)") }
            for path in ["gone.txt", "d/e/gone2.txt"] {
                #expect(setup.rig.local(path) == nil, "kill after \(kill): \(path)")
            }
            #expect(setup.rig.replica.treeID == LaneEntry.treeID(setup.rig.publisher.capturer.entries))
            #expect(setup.rig.replica.state.blocked == nil)
            // Every pre-image the reset replaced or removed is in a backup.
            for (path, text) in mine {
                #expect(Self.backups(path, setup).contains(text), "kill after \(kill): \(path)")
            }
        }
        #expect(finished)
        #expect(sawIntent)
    }
}
