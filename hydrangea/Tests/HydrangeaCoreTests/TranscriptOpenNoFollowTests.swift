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

    /// Runs `work` on a background thread and waits at most `seconds` for it. A call that is still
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
        DispatchQueue.global().async {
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

    @Test func aRevertRewriteWillNotFollowALinkSwappedInAtTheName() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        for seq in 1...3 { try await writer.append(Self.event(UInt64(seq))) }
        let before = try await Self.makeSentinel(scratch)
        // The agent swaps the name for a link while the writer is open.
        try FileManager.default.removeItem(at: scratch.name)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)

        await #expect(throws: (any Error).self) {
            try await writer.replace(keepingThroughSeq: 1)
        }
        try? await writer.close()

        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
    }

    // MARK: The revert rewrite's scan is the first read of the name

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        func bump() { lock.lock(); stored += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return stored }
    }

    @Test func theRewritePrefixScanNeverOpensTheTargetOfALink() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        for seq in 1...3 { try await writer.append(Self.event(UInt64(seq))) }
        let before = try await Self.makeSentinel(scratch)
        try FileManager.default.removeItem(at: scratch.name)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)

        // `afterStage` fires only once a staged file exists and its writer closure returned: it
        // must never fire, because the call has to fail in the scan, before any staging.
        let reachedStage = Counter()
        await DurableFileReplace.$faultHook.withValue({ point in
            if point == .afterStage { reachedStage.bump() }
        }) {
            await #expect(throws: (any Error).self) {
                try await writer.replace(keepingThroughSeq: 1)
            }
        }
        try? await writer.close()

        #expect(reachedStage.value == 0)
        // No staging file (a dot-prefixed `.tmp` sibling) was ever left in the directory.
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.sessionDirectory.path)
        #expect(names == ["transcript.jsonl"])
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
        #expect(try Snapshot(of: scratch.sentinel) == before)
    }

    @Test func thePrefixScanItselfRefusesALinkAndAFifo() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try await Self.makeSentinel(scratch)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.sentinel.path)
        #expect(throws: (any Error).self) {
            _ = try TranscriptPrefixScan.scan(url: scratch.name, throughSeq: 1, collectEvents: true)
        }
        #expect(try Snapshot(of: scratch.sentinel) == before)

        try FileManager.default.removeItem(at: scratch.name)
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let name = scratch.name
        let outcome = Self.bounded(releasing: name) {
            _ = try TranscriptPrefixScan.scan(url: name, throughSeq: 1, collectEvents: true)
        }
        #expect(outcome == .refused)
    }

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

    @Test func aRestoreOntoADanglingLinkCreatesTheFileAndNothingAtTheTarget() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createSymbolicLink(
            atPath: scratch.name.path, withDestinationPath: scratch.danglingTarget.path)
        try await DurableFileReplace.replaceAsync(
            at: scratch.name, backup: DurableFileReplace.Backup()
        ) { staged in
            try staged.write(contentsOf: Self.restored)
        }
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        #expect(try Data(contentsOf: scratch.name) == Self.restored)
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
        #expect(try Self.backups(scratch).isEmpty)
    }

    @Test func aRestoreOntoAFifoReturnsAndReplacesIt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let name = scratch.name
        let outcome = Self.bounded(releasing: name) {
            try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                try $0.write(contentsOf: Self.restored)
            }
        }
        #expect(outcome == .opened)
        #expect(Self.fileType(at: name) == S_IFREG)
        #expect(try Data(contentsOf: name) == Self.restored)
        #expect(try Self.backups(scratch).isEmpty)
    }

    @Test func aRestoreOntoADirectoryCopiesNothingAndLeavesItAlone() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(at: scratch.name, withIntermediateDirectories: false)
        let inner = scratch.name.appendingPathComponent("inner.txt")
        try Data("inner\n".utf8).write(to: inner)

        #expect(throws: (any Error).self) {
            try DurableFileReplace.replace(at: scratch.name, backup: DurableFileReplace.Backup()) {
                try $0.write(contentsOf: Self.restored)
            }
        }
        #expect(Self.fileType(at: scratch.name) == S_IFDIR)
        #expect(try Data(contentsOf: inner) == Data("inner\n".utf8))
        #expect(try Self.entries(scratch.sessionDirectory) == ["transcript.jsonl"])
    }

    @Test func aRestoreOntoARegularFileIsBackedUpAsBeforeAndKeepsItsMode() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let old = Data("old regular transcript\n".utf8)
        try old.write(to: scratch.name)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640], ofItemAtPath: scratch.name.path)

        try DurableFileReplace.replace(at: scratch.name, backup: DurableFileReplace.Backup()) {
            try $0.write(contentsOf: Self.restored)
        }

        #expect(try Data(contentsOf: scratch.name) == Self.restored)
        let kept = try Self.backups(scratch)
        #expect(kept.count == 1)
        if let name = kept.first {
            #expect(try Data(contentsOf: scratch.sessionDirectory.appendingPathComponent(name)) == old)
        }
        var info = stat()
        #expect(lstat(scratch.name.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o640)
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

    @Test func aFilePlantedAtTheQuarantineNameIsNotOverwritten() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let torn = try await Self.tornTranscript(scratch)
        let quarantine = TranscriptTailRepair.quarantineURL(
            for: scratch.name, tailOffset: torn.offset, now: Self.repairTime)
        let planted = Data("planted\n".utf8)
        try planted.write(to: quarantine)

        #expect(throws: TranscriptTailRepair.RepairError.self) {
            _ = try TranscriptTailRepair.repair(url: scratch.name, now: Self.repairTime)
        }
        #expect(try Data(contentsOf: quarantine) == planted)
    }

    @Test func theQuarantineFileIsStillWrittenForAnOrdinaryTornTail() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let torn = try await Self.tornTranscript(scratch)
        let report = try TranscriptTailRepair.repair(url: scratch.name, now: Self.repairTime)
        let expected = TranscriptTailRepair.quarantineURL(
            for: scratch.name, tailOffset: torn.offset, now: Self.repairTime)
        #expect(report.action == .quarantined(expected))
        #expect(report.tailOffset == torn.offset)
        #expect(try Data(contentsOf: expected) == torn.tail)
        #expect(Self.fileType(at: expected) == S_IFREG)
        var info = stat()
        #expect(lstat(expected.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(try Data(contentsOf: scratch.name).count == torn.offset)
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

    @Test func creatingOverALeftoverRegularFileStillEmptiesIt() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Data("leftover bytes that are not a transcript\n".utf8).write(to: scratch.name)
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        try await writer.close()
        let (header, events) = try TranscriptReader(url: scratch.name).read()
        #expect(header == Self.header)
        #expect(events.isEmpty)
    }

    @Test func aRegularTranscriptIsReadThroughEveryReader() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        for seq in 1...5 { try await writer.append(Self.event(UInt64(seq))) }
        try await writer.close()

        let reader = TranscriptReader(url: scratch.name)
        let page = try reader.readReverseBatch(maximumEvents: 3)
        #expect(page.events.map(\.seq) == [3, 4, 5])
        let older = try reader.readReverseBatch(beforeByteOffset: page.nextByteOffset)
        #expect(older.events.map(\.seq) == [1, 2])
        #expect(older.nextByteOffset == nil)

        let cursor = try TranscriptEventCursor(url: scratch.name)
        #expect(try await cursor.nextBatch(maxEvents: 10).map(\.seq) == [1, 2, 3, 4, 5])

        let readOnly = try TranscriptWriter(readingFrom: scratch.name, writeGate: { throw Gate() })
        #expect(await readOnly.lastSeq == 5)
        #expect(await readOnly.loadedHistory.count == 5)
        try await readOnly.close()
    }

    @Test func anEmptyRegularFileMapsToNoBytes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = FileManager.default.createFile(atPath: scratch.name.path, contents: nil)
        let page = try TranscriptReader(url: scratch.name).readReverseBatch()
        #expect(page.events.isEmpty)
        #expect(page.nextByteOffset == nil)
    }

    @Test func tailRepairStillRepairsATornTailOfARegularFile() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        try await writer.append(Self.event(1))
        try await writer.close()
        let handle = try FileHandle(forWritingTo: scratch.name)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"seq":2,"kind":"#.utf8))
        try handle.close()

        let report = try TranscriptTailRepair.repair(url: scratch.name)
        guard case .quarantined = report.action else {
            Issue.record("expected the torn tail to be quarantined, got \(report.action)")
            return
        }
        let bytes = try Data(contentsOf: scratch.name)
        #expect(bytes.last == 0x0A)
        let (_, events) = try TranscriptReader(url: scratch.name).read()
        #expect(events.map(\.seq) == [1])

        // And a writer reopening it appends after the repaired end.
        let reopened = try TranscriptWriter(appendingTo: scratch.name, lastSeq: 1)
        try await reopened.append(Self.event(0))
        try await reopened.close()
        #expect(try TranscriptReader(url: scratch.name).read().events.map(\.seq) == [1, 2])
    }

    @Test func aRevertRewriteStillWorksOnARegularFile() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let writer = try TranscriptWriter(url: scratch.name, header: Self.header)
        for seq in 1...4 { try await writer.append(Self.event(UInt64(seq))) }
        try await writer.replace(keepingThroughSeq: 2)
        try await writer.append(Self.event(0))
        try await writer.close()
        #expect(try TranscriptReader(url: scratch.name).read().events.map(\.seq) == [1, 2, 3])
    }

    // MARK: The restore's stage is one descriptor, never reopened by name

    private final class PathBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: URL?
        func set(_ url: URL) { lock.lock(); stored = url; lock.unlock() }
        func get() -> URL? { lock.lock(); defer { lock.unlock() }; return stored }
    }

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

    @Test(arguments: Hostile.allCases)
    func theStageCreateRefusesAnyEntryAlreadyAtItsName(hostile: Hostile) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let planted = try await Planted.plant(hostile, in: scratch)
        let name = scratch.name
        let outcome = Self.bounded(releasing: hostile == .fifo ? name : nil) {
            _ = try TranscriptFileOpen.createExclusive(name, mode: 0o666, access: .update)
        }
        #expect(outcome == .refused)
        try planted.assertUntouched()
    }

    @Test func theWriterClosureWritesTheFileTheStageCreateMade() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        let directory = scratch.sessionDirectory
        var handleID: FileID?
        var entryID: FileID?
        try DurableFileReplace.replace(at: scratch.name) { staged in
            var info = stat()
            if fstat(staged.fileDescriptor, &info) == 0 {
                handleID = FileID(
                    device: UInt64(truncatingIfNeeded: info.st_dev),
                    inode: UInt64(truncatingIfNeeded: info.st_ino))
            }
            entryID = Self.stageEntry(in: directory).flatMap { Self.fileID($0) }
            try staged.write(contentsOf: Self.restored)
        }
        // One descriptor: the handle the closure got is the entry created at the stage's name.
        #expect(handleID != nil)
        #expect(handleID == entryID)
        #expect(try Data(contentsOf: scratch.name) == Self.restored)
    }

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

    @Test func aFifoSwappedInAtTheStageNameDoesNotBlockTheComparison() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // An empty destination: a FIFO's `lstat` size is 0 too, so a by-name comparison would
        // reach the open of the FIFO.
        _ = FileManager.default.createFile(atPath: scratch.name.path, contents: nil)
        let directory = scratch.sessionDirectory
        let name = scratch.name
        let planted = PathBox()

        let outcome = Self.bounded(alsoReleasing: { planted.get() }) {
            try DurableFileReplace.$faultHook.withValue({ point in
                guard point == .afterFsync else { return }
                guard let stage = Self.stageEntry(in: directory) else { throw Gate() }
                _ = unlink(stage.path)
                guard mkfifo(stage.path, 0o600) == 0 else { throw Gate() }
                planted.set(stage)
            }) {
                try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                    try $0.write(contentsOf: Self.restored)
                }
            }
        }

        #expect(outcome == .opened)
        #expect(planted.get() != nil)
        // The empty old file was kept (the stage's descriptor held different bytes).
        let kept = try Self.backups(scratch)
        #expect(kept.count == 1)
        // NOT closed here: the rename published the FIFO that held the stage's name.
        #expect(Self.fileType(at: scratch.name) == S_IFIFO)
    }

    @Test func moveOverDoesNotBlockOnAFifoAsItsSource() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = FileManager.default.createFile(atPath: scratch.name.path, contents: nil)
        let source = scratch.sessionDirectory.appendingPathComponent("restored.jsonl")
        #expect(mkfifo(source.path, 0o600) == 0)
        let name = scratch.name
        let outcome = Self.bounded(releasing: source) {
            try DurableFileReplace.moveOver(
                from: source, to: name, backup: DurableFileReplace.Backup())
        }
        #expect(outcome == .opened)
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

    @Test func removeFileOrLinkEntryUnlinksOnlyAFileOrALink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = Data("sentinel\n".utf8)
        try before.write(to: scratch.sentinel)
        let directory = scratch.sessionDirectory
        let file = directory.appendingPathComponent("file")
        let link = directory.appendingPathComponent("link")
        let dangling = directory.appendingPathComponent("dangling")
        let fifo = directory.appendingPathComponent("fifo")
        let tree = directory.appendingPathComponent("tree", isDirectory: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: scratch.sentinel.path)
        try FileManager.default.createSymbolicLink(
            atPath: dangling.path, withDestinationPath: scratch.danglingTarget.path)
        #expect(mkfifo(fifo.path, 0o600) == 0)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
        try Data("inner\n".utf8).write(to: tree.appendingPathComponent("inner.txt"))

        for url in [file, link, dangling, fifo, tree, directory.appendingPathComponent("absent")] {
            TranscriptFileOpen.removeFileOrLinkEntry(url)
        }

        #expect(Self.fileType(at: file) == nil)
        #expect(Self.fileType(at: link) == nil)
        #expect(Self.fileType(at: dangling) == nil)
        #expect(try Data(contentsOf: scratch.sentinel) == before)
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
        #expect(Self.fileType(at: fifo) == S_IFIFO)
        #expect(Self.fileType(at: tree) == S_IFDIR)
        #expect(try Data(contentsOf: tree.appendingPathComponent("inner.txt")) == Data("inner\n".utf8))
    }

    @Test func plantedBackupNamesArePrunedAsEntriesWithoutRecursion() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        let sentinelBytes = Data("sentinel\n".utf8)
        try sentinelBytes.write(to: scratch.sentinel)
        let directory = scratch.sessionDirectory
        let prefix = ".transcript.jsonl.pre-restore-"
        let file = directory.appendingPathComponent(prefix + "planted-file")
        let link = directory.appendingPathComponent(prefix + "planted-link")
        let fifo = directory.appendingPathComponent(prefix + "planted-fifo")
        let tree = directory.appendingPathComponent(prefix + "planted-dir", isDirectory: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: scratch.sentinel.path)
        #expect(mkfifo(fifo.path, 0o600) == 0)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
        let inner = tree.appendingPathComponent("inner.txt")
        try Data("inner\n".utf8).write(to: inner)
        // A recursive removal that followed this would empty the sentinel directory.
        try FileManager.default.createSymbolicLink(
            atPath: tree.appendingPathComponent("escape").path,
            withDestinationPath: scratch.sentinelDirectory.path)
        let name = scratch.name

        let outcome = Self.bounded(releasing: fifo) {
            try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                try $0.write(contentsOf: Self.restored)
            }
        }

        #expect(outcome == .opened)
        #expect(try Data(contentsOf: scratch.name) == Self.restored)
        #expect(Self.fileType(at: file) == nil)
        #expect(Self.fileType(at: link) == nil)
        #expect(try Data(contentsOf: scratch.sentinel) == sentinelBytes)
        #expect(Self.fileType(at: fifo) == S_IFIFO)
        #expect(Self.fileType(at: tree) == S_IFDIR)
        #expect(try Data(contentsOf: inner) == Data("inner\n".utf8))
        #expect(Self.fileType(at: tree.appendingPathComponent("escape")) == S_IFLNK)
        // The fresh backup, plus the two entries that were left alone.
        let kept = try Self.backups(scratch)
        #expect(kept.count == 3)
        let fresh = kept.filter { !$0.hasPrefix(prefix + "planted-") }
        #expect(fresh.count == 1)
        for backup in fresh {
            #expect(try Data(contentsOf: directory.appendingPathComponent(backup)) == Self.oldBytes)
        }
    }

    @Test(arguments: [Hostile.link, Hostile.fifo, Hostile.directory])
    func anEntryPlantedAtTheStageNameIsUnlinkedOrLeftAloneOnAbandon(hostile: Hostile) throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        let sentinelBytes = Data("sentinel\n".utf8)
        try sentinelBytes.write(to: scratch.sentinel)
        let directory = scratch.sessionDirectory
        let sentinel = scratch.sentinel
        let name = scratch.name
        let planted = PathBox()

        let outcome = Self.bounded(alsoReleasing: { hostile == .fifo ? planted.get() : nil }) {
            try DurableFileReplace.$faultHook.withValue({ point in
                guard point == .afterFsync else { return }
                guard let stage = Self.stageEntry(in: directory) else { throw Gate() }
                _ = unlink(stage.path)
                switch hostile {
                case .link, .danglingLink:
                    try FileManager.default.createSymbolicLink(
                        atPath: stage.path, withDestinationPath: sentinel.path)
                case .fifo:
                    guard mkfifo(stage.path, 0o600) == 0 else { throw Gate() }
                case .directory:
                    try FileManager.default.createDirectory(
                        at: stage, withIntermediateDirectories: false)
                    try Data("inner\n".utf8).write(to: stage.appendingPathComponent("inner.txt"))
                }
                planted.set(stage)
                // Fail the replacement here: the stage is abandoned.
                throw Gate()
            }) {
                try DurableFileReplace.replace(at: name, backup: DurableFileReplace.Backup()) {
                    try $0.write(contentsOf: Self.restored)
                }
            }
        }

        #expect(outcome == .refused)
        #expect(try Data(contentsOf: scratch.name) == Self.oldBytes)
        #expect(try Data(contentsOf: scratch.sentinel) == sentinelBytes)
        guard let stage = planted.get() else {
            Issue.record("the fault hook never planted an entry")
            return
        }
        switch hostile {
        case .link, .danglingLink:
            #expect(Self.fileType(at: stage) == nil)
        case .fifo:
            #expect(Self.fileType(at: stage) == S_IFIFO)
        case .directory:
            #expect(Self.fileType(at: stage) == S_IFDIR)
            #expect(
                try Data(contentsOf: stage.appendingPathComponent("inner.txt"))
                    == Data("inner\n".utf8))
        }
    }

    @Test(arguments: [Hostile.link, Hostile.directory])
    func anEntrySwappedInAtTheQuarantineNameIsUnlinkedOrLeftAloneOnFailure(
        hostile: Hostile
    ) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let torn = try await Self.tornTranscript(scratch)
        let transcriptBefore = try Data(contentsOf: scratch.name)
        let quarantine = TranscriptTailRepair.quarantineURL(
            for: scratch.name, tailOffset: torn.offset, now: Self.repairTime)
        let sentinelBytes = Data("sentinel\n".utf8)
        try sentinelBytes.write(to: scratch.sentinel)
        let sentinel = scratch.sentinel
        let name = scratch.name

        let outcome = Self.bounded {
            try TranscriptTailRepair.$faultHook.withValue({ point in
                guard point == .afterQuarantineWrite else { return }
                _ = unlink(quarantine.path)
                if hostile == .directory {
                    try FileManager.default.createDirectory(
                        at: quarantine, withIntermediateDirectories: false)
                    try Data("inner\n".utf8).write(
                        to: quarantine.appendingPathComponent("inner.txt"))
                } else {
                    try FileManager.default.createSymbolicLink(
                        atPath: quarantine.path, withDestinationPath: sentinel.path)
                }
                throw Gate()
            }) {
                _ = try TranscriptTailRepair.repair(url: name, now: Self.repairTime)
            }
        }

        #expect(outcome == .refused)
        #expect(try Data(contentsOf: scratch.name) == transcriptBefore)
        #expect(try Data(contentsOf: scratch.sentinel) == sentinelBytes)
        if hostile == .directory {
            #expect(Self.fileType(at: quarantine) == S_IFDIR)
            #expect(
                try Data(contentsOf: quarantine.appendingPathComponent("inner.txt"))
                    == Data("inner\n".utf8))
        } else {
            #expect(Self.fileType(at: quarantine) == nil)
        }
    }

    // MARK: The directory sync never blocks

    @Test func theDirectorySyncOpenRefusesAFifoAndALinkAndSyncsADirectory() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let fifo = scratch.root.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let link = scratch.root.appendingPathComponent("link-to-session")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: scratch.sessionDirectory.path)
        let directory = scratch.sessionDirectory

        let onFifo = Self.bounded(releasing: fifo) { try TranscriptFileOpen.syncDirectory(fifo) }
        let onLink = Self.bounded { try TranscriptFileOpen.syncDirectory(link) }
        let onDirectory = Self.bounded { try TranscriptFileOpen.syncDirectory(directory) }
        #expect(onFifo == .refused)
        #expect(onLink == .refused)
        #expect(onDirectory == .opened)
    }

    @Test func aFifoSwappedInAtTheParentAfterTheRenameDoesNotHangTheRestore() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.oldBytes.write(to: scratch.name)
        let directory = scratch.sessionDirectory
        let moved = scratch.root.appendingPathComponent("session-moved", isDirectory: true)
        let name = scratch.name

        let outcome = Self.bounded(releasing: directory) {
            try DurableFileReplace.$faultHook.withValue({ point in
                guard point == .afterRename else { return }
                try FileManager.default.moveItem(at: directory, to: moved)
                guard mkfifo(directory.path, 0o600) == 0 else { throw Gate() }
            }) {
                try DurableFileReplace.replace(at: name) { try $0.write(contentsOf: Self.restored) }
            }
        }

        // The directory sync failed (published, durability unproven), without blocking.
        #expect(outcome == .refused)
        #expect(Self.fileType(at: directory) == S_IFIFO)
        #expect(
            try Data(contentsOf: moved.appendingPathComponent("transcript.jsonl")) == Self.restored)
    }

    @Test func aFifoSwappedInAtTheParentDoesNotHangTheQuarantineSync() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try await Self.tornTranscript(scratch)
        let transcriptBefore = try Data(contentsOf: scratch.name)
        let directory = scratch.sessionDirectory
        let moved = scratch.root.appendingPathComponent("session-moved", isDirectory: true)
        let name = scratch.name

        let outcome = Self.bounded(releasing: directory) {
            try TranscriptTailRepair.$faultHook.withValue({ point in
                guard point == .afterQuarantineSync else { return }
                try FileManager.default.moveItem(at: directory, to: moved)
                guard mkfifo(directory.path, 0o600) == 0 else { throw Gate() }
            }) {
                _ = try TranscriptTailRepair.repair(url: name, now: Self.repairTime)
            }
        }

        #expect(outcome == .refused)
        // The repair failed before truncating: the transcript is byte-identical.
        #expect(
            try Data(contentsOf: moved.appendingPathComponent("transcript.jsonl"))
                == transcriptBefore)
    }

    // MARK: mappedContents: the read path and the map path give the same bytes

    @Test func mappedContentsReadPathReturnsTheSameBytesAsTheMapPath() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // Larger than one positioned-read chunk (256 KiB), not a multiple of it.
        let payload = Data((0..<700_001).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ 7) })
        try payload.write(to: scratch.name)

        let mapped = try TranscriptFileOpen.mappedContents(of: scratch.name, strategy: .map)
        let read = try TranscriptFileOpen.mappedContents(of: scratch.name, strategy: .read)
        let automatic = try TranscriptFileOpen.mappedContents(of: scratch.name)
        #expect(mapped == payload)
        #expect(read == payload)
        #expect(automatic == payload)

        let empty = scratch.sessionDirectory.appendingPathComponent("empty.jsonl")
        _ = FileManager.default.createFile(atPath: empty.path, contents: nil)
        #expect(try TranscriptFileOpen.mappedContents(of: empty, strategy: .map).isEmpty)
        #expect(try TranscriptFileOpen.mappedContents(of: empty, strategy: .read).isEmpty)
    }

    @Test(arguments: Hostile.allCases)
    func mappedContentsReadPathRefusesAHostileEntry(hostile: Hostile) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let planted = try await Planted.plant(hostile, in: scratch)
        let name = scratch.name
        let outcome = Self.bounded(releasing: hostile == .fifo ? name : nil) {
            _ = try TranscriptFileOpen.mappedContents(of: name, strategy: .read)
        }
        #expect(outcome == .refused)
        try planted.assertUntouched()
    }

    // MARK: readContents

    @Test func readContentsReturnsTheBytesOfARegularFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try payload.write(to: scratch.name)
        #expect(try TranscriptFileOpen.readContents(of: scratch.name, limit: payload.count) == payload)
        #expect(try TranscriptFileOpen.readContents(of: scratch.name, limit: .max) == payload)

        let empty = scratch.sessionDirectory.appendingPathComponent("empty.jsonl")
        _ = FileManager.default.createFile(atPath: empty.path, contents: nil)
        #expect(try TranscriptFileOpen.readContents(of: empty, limit: 0).isEmpty)
    }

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

    @Test func readContentsRefusesAFileLargerThanItsLimit() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let payload = Data(repeating: 0x41, count: 4_096)
        try payload.write(to: scratch.name)
        for limit in [payload.count - 1, 0] {
            do {
                _ = try TranscriptFileOpen.readContents(of: scratch.name, limit: limit)
                Issue.record("a \(payload.count)-byte file was read with limit \(limit)")
            } catch let error as CocoaError {
                #expect(error.code == .fileReadTooLarge, "limit \(limit)")
            } catch {
                Issue.record("unexpected error for limit \(limit): \(error)")
            }
        }
    }
}
#endif
