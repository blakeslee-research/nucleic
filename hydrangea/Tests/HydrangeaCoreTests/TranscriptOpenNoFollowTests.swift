// A transcript is opened by path, and the session directory is writable by code the host does not
// trust (a shared container mounts the whole sessions root). These tests pin that the opens that go
// through `TranscriptFileOpen` (the writer, reader, cursor, tail repair, revert and restore in
// HydrangeaCore) refuse a symbolic link at the file's FINAL name, never block on a FIFO, refuse a
// directory, and still behave exactly as before for a regular file; and that the restore path
// writes and reads its stage through one descriptor, backs up only the file it inspected, removes
// planted names without recursing or following, and syncs its directory without blocking.
// NOT covered, by design of this slice: a link at an intermediate directory, hard links within a
// container's own mounts, swaps between two calls that each use a path (`DurableFileReplace` lists
// the ones left on the restore path), and opens elsewhere in the package that do not call
// `TranscriptFileOpen`. POSIX only: Windows keeps the Foundation behaviour (no symbolic-link attack
// surface from a container there).
#if !os(Windows)
import Foundation
import Testing
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety

@Suite("Transcript opens — no symbolic link, no blocking", .timeLimit(.minutes(2)))
struct TranscriptOpenNoFollowTests {
    struct Gate: Error {}

    // MARK: Fixtures

    private static let sessionID = SessionID(rawValue: "nofollow")

    private static var header: SessionHeader {
        SessionHeader(
            sessionID: sessionID, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    private static func event(_ seq: UInt64, text: String? = nil) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(
                TextChunk(messageID: "m\(seq)", text: text ?? "hi \(seq)", isPartial: false)))
    }

    /// A scratch directory: `session/` (where the transcript name lives) next to `sentinel/`.
    private struct Scratch {
        let root: URL
        var sessionDirectory: URL { root.appendingPathComponent("session", isDirectory: true) }
        var name: URL { sessionDirectory.appendingPathComponent("transcript.jsonl") }
        var sentinelDirectory: URL { root.appendingPathComponent("sentinel", isDirectory: true) }
        var sentinel: URL { sentinelDirectory.appendingPathComponent("user-file.jsonl") }
        var danglingTarget: URL { sentinelDirectory.appendingPathComponent("never-created.jsonl") }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("transcript-nofollow-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: sentinelDirectory, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    /// What a file looked like: bytes, size and modification time.
    private struct Snapshot: Equatable {
        let bytes: Data
        let size: UInt64
        let modified: Date

        init(of url: URL) throws {
            bytes = try Data(contentsOf: url)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? .max
            modified = (attributes[.modificationDate] as? Date) ?? .distantFuture
        }
    }

    /// The sentinel: a REAL transcript (so a read or append through a link to it would succeed and
    /// show) with a torn tail (so a tail repair through a link would change it), whose modification
    /// time is pinned to the past so any touch moves it.
    private static func makeSentinel(_ scratch: Scratch) async throws -> Snapshot {
        let writer = try TranscriptWriter(url: scratch.sentinel, header: header)
        try await writer.append(event(1))
        try await writer.append(event(2))
        try await writer.close()
        let handle = try FileHandle(forWritingTo: scratch.sentinel)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"seq":3,"kind":"#.utf8))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)],
            ofItemAtPath: scratch.sentinel.path)
        return try Snapshot(of: scratch.sentinel)
    }

    private static func fileType(at url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private static func isLink(_ url: URL, to target: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == target.path
    }

    /// What is planted at the transcript name.
    enum Hostile: CaseIterable, Sendable {
        case link, danglingLink, fifo, directory
    }

    /// A planted entry plus what must still be true of the world after a refused open.
    private struct Planted {
        let kind: Hostile
        let scratch: Scratch
        let sentinelBefore: Snapshot?

        static func plant(_ kind: Hostile, in scratch: Scratch) async throws -> Planted {
            let fm = FileManager.default
            var before: Snapshot?
            switch kind {
            case .link:
                before = try await TranscriptOpenNoFollowTests.makeSentinel(scratch)
                try fm.createSymbolicLink(
                    atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)
            case .danglingLink:
                try fm.createSymbolicLink(
                    atPath: scratch.name.path, withDestinationPath: scratch.danglingTarget.path)
            case .fifo:
                #expect(mkfifo(scratch.name.path, 0o600) == 0)
            case .directory:
                try fm.createDirectory(at: scratch.name, withIntermediateDirectories: false)
            }
            return Planted(kind: kind, scratch: scratch, sentinelBefore: before)
        }

        /// Nothing was appended, truncated, created or read-then-written; the entry is as planted.
        func assertUntouched() throws {
            let name = scratch.name
            switch kind {
            case .link:
                #expect(TranscriptOpenNoFollowTests.isLink(name, to: scratch.sentinel))
                #expect(try Snapshot(of: scratch.sentinel) == sentinelBefore)
            case .danglingLink:
                #expect(TranscriptOpenNoFollowTests.isLink(name, to: scratch.danglingTarget))
                #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
            case .fifo:
                #expect(TranscriptOpenNoFollowTests.fileType(at: name) == S_IFIFO)
            case .directory:
                #expect(TranscriptOpenNoFollowTests.fileType(at: name) == S_IFDIR)
                #expect(
                    (try? FileManager.default.contentsOfDirectory(atPath: name.path))?.isEmpty
                        == true)
            }
        }
    }

    // MARK: Bounded calls

    private final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Outcome?
        func set(_ outcome: Outcome) { lock.lock(); stored = outcome; lock.unlock() }
        func get() -> Outcome? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    enum Outcome: Equatable, Sendable {
        /// The call threw.
        case refused
        /// The call returned normally.
        case opened
        /// The call had not returned within the bound.
        case hung
    }

    /// Runs `work` on its own thread and waits at most `seconds` for it (a semaphore wait: the helper
    /// stays synchronous because two of its four callers are synchronous tests). A call that is still
    /// blocked at the bound is released by opening the FIFO's other end (so no thread is left
    /// parked) and reported as `.hung`. `later` names a FIFO only known once `work` has run a
    /// while (one planted at the stage's name by a fault hook).
    private static func bounded(
        seconds: Double = 10, releasing fifo: URL? = nil,
        alsoReleasing later: (@Sendable () -> URL?)? = nil,
        _ work: @escaping @Sendable () throws -> Void
    ) -> Outcome {
        let slot = Slot()
        let done = DispatchSemaphore(value: 0)
        // A dedicated thread, never the global dispatch queue: the callers wait on a thread of the
        // cooperative pool, and with about 40 such tests at once the pool is full of waiters, so
        // libdispatch added threads only in steps of seconds and the queued open started after the
        // bound ran out (reported as `.hung`). The bound measures the open alone.
        Thread.detachNewThread {
            do {
                try work()
                slot.set(.opened)
            } catch {
                slot.set(.refused)
            }
            done.signal()
        }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            let fifos = [fifo, later?()].compactMap { $0 }
            if !fifos.isEmpty {
                let released = fifos.map { open($0.path, O_RDWR | O_NONBLOCK) }
                _ = done.wait(timeout: .now() + 5)
                for descriptor in released where descriptor >= 0 { _ = close(descriptor) }
            }
            return .hung
        }
        return slot.get() ?? .hung
    }

    // MARK: Every open, against every hostile entry

    /// One transcript open this package makes, run against the transcript name.
    enum Operation: CaseIterable, Sendable {
        /// `TranscriptWriter.init(url:header:)`: create.
        case writerCreate
        /// `TranscriptWriter.init(appendingTo:lastSeq:)`: tail repair, then the append open.
        case writerAppend
        /// `TranscriptWriter.init(readingFrom:writeGate:)`: the read-only writer.
        case writerReadOnly
        /// `TranscriptTailRepair.repair(url:)`: the update open.
        case tailRepair
        /// `TranscriptReader.readHeader()`.
        case readHeader
        /// `TranscriptReader.readWithReport()`.
        case read
        /// `TranscriptReader.readReverseBatch(...)`: the mapped open.
        case reverseBatch
        /// `TranscriptEventCursor.init(url:)`.
        case cursor

        func run(_ url: URL) throws {
            switch self {
            case .writerCreate:
                _ = try TranscriptWriter(url: url, header: TranscriptOpenNoFollowTests.header)
            case .writerAppend:
                _ = try TranscriptWriter(appendingTo: url, lastSeq: 2)
            case .writerReadOnly:
                _ = try TranscriptWriter(readingFrom: url, writeGate: { throw Gate() })
            case .tailRepair:
                _ = try TranscriptTailRepair.repair(url: url)
            case .readHeader:
                _ = try TranscriptReader(url: url).readHeader()
            case .read:
                _ = try TranscriptReader(url: url).readWithReport()
            case .reverseBatch:
                _ = try TranscriptReader(url: url).readReverseBatch()
            case .cursor:
                _ = try TranscriptEventCursor(url: url)
            }
        }
    }

    @Test(arguments: Operation.allCases, Hostile.allCases)
    func everyOpenRefusesAHostileEntryAndLeavesItAlone(
        operation: Operation, hostile: Hostile
    ) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let planted = try await Planted.plant(hostile, in: scratch)
        let name = scratch.name

        let outcome = Self.bounded(releasing: hostile == .fifo ? name : nil) {
            try operation.run(name)
        }

        #expect(outcome == .refused)
        try planted.assertUntouched()
    }

    // MARK: The defect, in the form it would be exploited

    @Test func eventsAppendedThroughTheWritersApiNeverReachTheTargetOfALink() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try await Self.makeSentinel(scratch)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)

        // The host reopens the session's transcript at the next launch.
        let writer = try? TranscriptWriter(appendingTo: scratch.name, lastSeq: 2)
        #expect(writer == nil)
        if let writer {
            // If a writer was ever handed back, nothing it appends may land in the target.
            try await writer.append(Self.event(3, text: "$(touch /tmp/transcript-nofollow-pwned)"))
            try await writer.sync()
            try await writer.close()
        }

        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
    }

    // MARK: The revert rewrite's scan is the first read of the name

    // MARK: A replacement onto a destination the host did not create (restore)

    private static let restored = Data("restored bytes, as a regular file\n".utf8)

    private static func entries(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private static func backups(_ scratch: Scratch) throws -> [String] {
        try entries(scratch.sessionDirectory).filter {
            $0.hasPrefix(".transcript.jsonl.pre-restore-")
        }
    }

    @Test func aRestoreOntoALinkNeitherReadsBacksUpNorWritesThroughIt() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try await Self.makeSentinel(scratch)
        // A mode a copy of the target's would show: owner-executable.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: scratch.sentinel.path)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)

        try await DurableFileReplace.replaceAsync(
            at: scratch.name, backup: DurableFileReplace.Backup()
        ) { staged in
            try staged.write(contentsOf: Self.restored)
        }

        // The link was replaced by the restored regular file; the target never changed.
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        #expect(try Data(contentsOf: scratch.name) == Self.restored)
        #expect(try Snapshot(of: scratch.sentinel) == before)
        // No backup of the link or its target, and no file in the directory holds the target's
        // bytes (no hard link, no copy).
        #expect(try Self.backups(scratch).isEmpty)
        #expect(try Self.entries(scratch.sessionDirectory) == ["transcript.jsonl"])
        for entry in try Self.entries(scratch.sessionDirectory) {
            let bytes = try Data(contentsOf: scratch.sessionDirectory.appendingPathComponent(entry))
            #expect(bytes != before.bytes)
        }
        // The staged file did not take its mode from the link or its target.
        var info = stat()
        #expect(lstat(scratch.name.path, &info) == 0)
        #expect(info.st_mode & 0o111 == 0)
    }

    // MARK: The quarantine side file is created exclusively

    /// A transcript with one event and a torn tail; the tail starts at `tailOffset`.
    private static func tornTranscript(_ scratch: Scratch) async throws -> (offset: Int, tail: Data) {
        let writer = try TranscriptWriter(url: scratch.name, header: header)
        try await writer.append(event(1))
        try await writer.close()
        let offset = try Data(contentsOf: scratch.name).count
        let tail = Data(#"{"seq":2,"kind":"#.utf8)
        let handle = try FileHandle(forWritingTo: scratch.name)
        try handle.seekToEnd()
        try handle.write(contentsOf: tail)
        try handle.close()
        return (offset, tail)
    }

    private static let repairTime = Date(timeIntervalSince1970: 1_750_000_000)

    @Test(arguments: [Hostile.link, Hostile.danglingLink])
    func aLinkPlantedAtTheQuarantineNameIsNotWrittenThrough(planted: Hostile) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let torn = try await Self.tornTranscript(scratch)
        let transcriptBefore = try Data(contentsOf: scratch.name)
        // The name the repair will choose: deterministic for a given `now`.
        let quarantine = TranscriptTailRepair.quarantineURL(
            for: scratch.name, tailOffset: torn.offset, now: Self.repairTime)
        var sentinelBefore: Snapshot?
        if planted == .link {
            sentinelBefore = try await Self.makeSentinel(scratch)
            try FileManager.default.createSymbolicLink(
                atPath: quarantine.path, withDestinationPath: scratch.sentinel.path)
        } else {
            try FileManager.default.createSymbolicLink(
                atPath: quarantine.path, withDestinationPath: scratch.danglingTarget.path)
        }

        // As before this change, an unwritable quarantine makes the repair throw and the
        // transcript is not truncated.
        #expect(throws: TranscriptTailRepair.RepairError.self) {
            _ = try TranscriptTailRepair.repair(url: scratch.name, now: Self.repairTime)
        }

        #expect(Self.fileType(at: quarantine) == S_IFLNK)
        if planted == .link {
            #expect(Self.isLink(quarantine, to: scratch.sentinel))
            #expect(try Snapshot(of: scratch.sentinel) == sentinelBefore)
        } else {
            #expect(Self.isLink(quarantine, to: scratch.danglingTarget))
            #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
        }
        #expect(try Data(contentsOf: scratch.name) == transcriptBefore)
    }

    // MARK: A regular file works exactly as before

    @Test func aRegularTranscriptIsCreatedAppendedReopenedAndRead() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let first = try TranscriptWriter(url: scratch.name, header: Self.header)
        try await first.append(Self.event(1))
        try await first.append(Self.event(2))
        try await first.sync()
        try await first.close()

        let second = try TranscriptWriter(appendingTo: scratch.name, lastSeq: 2)
        let stamped = try await second.append(Self.event(0))
        #expect(stamped.seq == 3)
        try await second.close()

        let (header, events, report) = try TranscriptReader(url: scratch.name).readWithReport()
        #expect(header == Self.header)
        #expect(events.map(\.seq) == [1, 2, 3])
        #expect(report.isClean)
        #expect(try TranscriptReader(url: scratch.name).readHeader() == Self.header)

        let lines = try Data(contentsOf: scratch.name).split(separator: 0x0A)
        #expect(lines.count == 4)  // header + three events
    }

    // MARK: The restore's stage is one descriptor, never reopened by name

    private struct FileID: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private static func fileID(_ url: URL) -> FileID? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileID(
            device: UInt64(truncatingIfNeeded: info.st_dev),
            inode: UInt64(truncatingIfNeeded: info.st_ino))
    }

    private static func linkCount(_ url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return UInt64(truncatingIfNeeded: info.st_nlink)
    }

    /// The restore's stage (`.transcript.jsonl.<uuid>.tmp`) in `directory`, if one is there.
    private static func stageEntry(in directory: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.first { $0.hasPrefix(".transcript.jsonl.") && $0.hasSuffix(".tmp") }
            .map { directory.appendingPathComponent($0) }
    }

    private static let oldBytes = Data("old regular transcript, before the restore\n".utf8)

    @Test func aLinkSwappedInAtTheStageNameIsNeitherReadNorWrittenThrough() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        // The link's target holds exactly the destination's bytes: a comparison that read the
        // stage BY NAME would find them equal and keep no backup.
        try Self.oldBytes.write(to: scratch.sentinel)
        let sentinelBefore = try Snapshot(of: scratch.sentinel)
        let directory = scratch.sessionDirectory
        let sentinel = scratch.sentinel
        let name = scratch.name

        let outcome = Self.bounded {
            try DurableFileReplace.$faultHook.withValue({ point in
                guard point == .afterFsync else { return }
                guard let stage = Self.stageEntry(in: directory) else { throw Gate() }
                _ = unlink(stage.path)
                try FileManager.default.createSymbolicLink(
                    atPath: stage.path, withDestinationPath: sentinel.path)
            }) {
                try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                    try $0.write(contentsOf: Self.restored)
                }
            }
        }

        #expect(outcome == .opened)
        // Nothing was written through the link.
        #expect(try Snapshot(of: scratch.sentinel) == sentinelBefore)
        #expect(Self.linkCount(scratch.sentinel) == 1)
        // The comparison read the stage's own descriptor (new bytes), so the old file was kept.
        let kept = try Self.backups(scratch)
        #expect(kept.count == 1)
        for backup in kept {
            let url = scratch.sessionDirectory.appendingPathComponent(backup)
            #expect(Self.fileType(at: url) == S_IFREG)
            #expect(try Data(contentsOf: url) == Self.oldBytes)
            #expect(Self.fileID(url) != Self.fileID(scratch.sentinel))
        }
        // NOT closed here (documented on `DurableFileReplace`): the rename publishes whatever
        // entry holds the stage's name, so the destination is now the planted link.
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
    }

    // MARK: The backup is the file that was inspected

    @Test func aDestinationSwappedForALinkBeforeTheBackupYieldsNoHardLinkToItsTarget() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        // Same filesystem as the session directory, so a followed link could be hard-linked.
        let secret = Data("a user file the container must never get a name for\n".utf8)
        try secret.write(to: scratch.sentinel)
        let sentinelBefore = try Snapshot(of: scratch.sentinel)
        let sentinelID = Self.fileID(scratch.sentinel)
        let sentinel = scratch.sentinel
        let name = scratch.name

        let outcome = Self.bounded {
            try DurableFileReplace.$beforeBackupHook.withValue({ destination in
                // After the destination was inspected, before the backup is made.
                _ = unlink(destination.path)
                try FileManager.default.createSymbolicLink(
                    atPath: destination.path, withDestinationPath: sentinel.path)
            }) {
                try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                    try $0.write(contentsOf: Self.restored)
                }
            }
        }

        #expect(outcome == .opened)
        #expect(Self.linkCount(scratch.sentinel) == 1)
        #expect(try Snapshot(of: scratch.sentinel) == sentinelBefore)
        for entry in try Self.entries(scratch.sessionDirectory) {
            let url = scratch.sessionDirectory.appendingPathComponent(entry)
            #expect(Self.fileID(url) != sentinelID, "\(entry) is the target's inode")
        }
        // The backup holds the bytes that were inspected, as a regular file.
        let kept = try Self.backups(scratch)
        #expect(kept.count == 1)
        for backup in kept {
            let url = scratch.sessionDirectory.appendingPathComponent(backup)
            #expect(Self.fileType(at: url) == S_IFREG)
            #expect(try Data(contentsOf: url) == Self.oldBytes)
        }
        // The rename replaced the link entry with the restored file.
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        #expect(try Data(contentsOf: scratch.name) == Self.restored)
    }

    // MARK: Planted names are removed as entries, never recursively, never followed

    // MARK: The directory sync never blocks

    // MARK: mappedContents: the read path and the map path give the same bytes

    // MARK: readContents

    @Test(arguments: Hostile.allCases)
    func readContentsRefusesALinkADanglingLinkAFifoAndADirectory(hostile: Hostile) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let planted = try await Planted.plant(hostile, in: scratch)
        let name = scratch.name
        let outcome = Self.bounded(releasing: hostile == .fifo ? name : nil) {
            _ = try TranscriptFileOpen.readContents(of: name, limit: 1 << 20)
        }
        #expect(outcome == .refused)
        try planted.assertUntouched()
    }

}
#endif
