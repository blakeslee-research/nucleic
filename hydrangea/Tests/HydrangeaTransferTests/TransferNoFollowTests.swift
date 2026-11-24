// The transfer reads, rewrites and copies the canonical transcript and a backend's native
// transcript by path, and an agent in a container can replace either name: the shared container
// writes every session directory, any agent writes its own home. These tests pin that the header
// read, the header rewrite, the streamed copy, the source-side session copy and the item hash
// refuse a symbolic link and a FIFO at the file's own name, never create through a dangling link,
// replace (never write through) an entry at a copy's destination, and still behave as before for
// a regular file. POSIX only: Windows keeps the Foundation behaviour.
#if !os(Windows)
import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaTransfer

@Suite("Transfer transcript files — no symbolic link, no blocking", .timeLimit(.minutes(2)))
struct TransferNoFollowTests {
    // MARK: Fixtures

    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// A valid header line (so a read through a link to a file holding it would succeed and show).
    private static let headerLine =
        #"{"version":1,"sessionID":"s1","backend":"claudeCode","backendSessionID":"native-1","worktree":"/Users/source/wt","model":"opus","createdAt":"2023-11-14T22:13:20Z","revertEpoch":4}"#

    /// `session/` (where the transcript name lives) and, apart from it, `sentinel/` (a user file).
    private struct Scratch {
        let root: URL
        let secret = "USER-SECRET-\(UUID().uuidString)"
        var sessionDirectory: URL { root.appendingPathComponent("session", isDirectory: true) }
        var name: URL { sessionDirectory.appendingPathComponent("transcript.jsonl") }
        var source: URL { root.appendingPathComponent("staging/source.jsonl") }
        var sentinelDirectory: URL { root.appendingPathComponent("sentinel", isDirectory: true) }
        var sentinel: URL { sentinelDirectory.appendingPathComponent("user-file.jsonl") }
        var danglingTarget: URL { sentinelDirectory.appendingPathComponent("never-created.jsonl") }
        /// The bytes of the user's file that must never appear anywhere else: a valid header, then
        /// a secret (what a rewrite would keep and a copy would carry).
        var sentinelBytes: Data { Data((TransferNoFollowTests.headerLine + "\n" + secret + "\n").utf8) }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("transfer-nofollow-\(UUID().uuidString)", isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: sentinelDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        /// The user file, its modification time pinned to the past so any touch moves it.
        func makeSentinel() throws -> Snapshot {
            try sentinelBytes.write(to: sentinel)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)],
                ofItemAtPath: sentinel.path)
            return try Snapshot(of: sentinel)
        }

        /// An honest transcript: header, then two events.
        func writeTranscript(at url: URL) throws -> Data {
            let data = Data((TransferNoFollowTests.headerLine + "\n"
                + #"{"seq":1,"kind":"assistant"}"# + "\n" + #"{"seq":2}"# + "\n").utf8)
            try data.write(to: url)
            return data
        }

        func link(_ url: URL, to target: URL) throws {
            try FileManager.default.createSymbolicLink(
                atPath: url.path, withDestinationPath: target.path)
        }

        /// True when any regular file under `root` other than the sentinel holds the secret.
        func secretLeaked() -> Bool {
            let fm = FileManager.default
            let needle = Data(secret.utf8)
            guard let walker = fm.enumerator(atPath: root.path) else { return false }
            while let relative = walker.nextObject() as? String {
                let url = root.appendingPathComponent(relative)
                guard url.standardizedFileURL.path != sentinel.standardizedFileURL.path,
                      (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                        == .typeRegular,
                      let bytes = try? Data(contentsOf: url)
                else { continue }
                if bytes.range(of: needle) != nil { return true }
            }
            return false
        }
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

    private static func fileType(at url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private static func isLink(_ url: URL, to target: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == target.path
    }

    // MARK: Bounded calls

    private final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Outcome?
        func set(_ outcome: Outcome) { lock.lock(); stored = outcome; lock.unlock() }
        func get() -> Outcome? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    enum Outcome: Equatable, Sendable {
        case refused, returned, hung
    }

    /// Runs `work` on a background thread and waits at most `seconds`. A call still blocked at the
    /// bound is released by opening the FIFO's other end and reported as `.hung`.
    private static func bounded(
        seconds: Double = 10, releasing fifo: URL? = nil, _ work: @escaping @Sendable () throws -> Void
    ) -> Outcome {
        let slot = Slot()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try work()
                slot.set(.returned)
            } catch {
                slot.set(.refused)
            }
            done.signal()
        }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            if let fifo {
                let released = open(fifo.path, O_RDWR | O_NONBLOCK)
                _ = done.wait(timeout: .now() + 5)
                if released >= 0 { _ = close(released) }
            }
            return .hung
        }
        return slot.get() ?? .hung
    }

    // MARK: Header read

    @Test func theHeaderReadStillDecodesLineZeroOfARegularFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.name)
        let header = try TransferTranscriptHeader.read(from: scratch.name)
        #expect(header.backendSessionID == "native-1")
        #expect(header.revertEpoch == 4)
    }

    @Test func theHeaderReadRefusesALinkToAUserFileAndLeavesItAlone() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.name, to: scratch.sentinel)
        #expect(throws: (any Error).self) { try TransferTranscriptHeader.read(from: scratch.name) }
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
    }

    @Test func theHeaderReadOfADanglingLinkCreatesNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.link(scratch.name, to: scratch.danglingTarget)
        #expect(throws: (any Error).self) { try TransferTranscriptHeader.read(from: scratch.name) }
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
    }

    @Test func theHeaderReadOfAFIFOReturnsPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let url = scratch.name
        #expect(Self.bounded(releasing: url) { _ = try TransferTranscriptHeader.read(from: url) }
            == .refused)
        #expect(Self.fileType(at: url) == S_IFIFO)
    }

    // MARK: Header rewrite

    @Test func theRewriteStillReplacesOnlyLineZeroAndKeepsTheMode() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.name)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640], ofItemAtPath: scratch.name.path)
        let header = try TransferTranscriptHeader.read(from: scratch.name)
            .replacingDestination(
                worktree: "/Users/destination/wt", nativeTranscriptPath: nil,
                backendSessionID: "native-9")
        try header.rewriteFile(at: scratch.name)

        let rewritten = try Data(contentsOf: scratch.name)
        let oldBody = original.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false)[1]
        let newParts = rewritten.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false)
        #expect(Data(newParts[1]) == Data(oldBody))
        #expect(String(decoding: newParts[0], as: UTF8.self).contains("/Users/destination/wt"))
        #expect(try TransferTranscriptHeader.read(from: scratch.name).backendSessionID == "native-9")
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        let mode = (try FileManager.default.attributesOfItem(atPath: scratch.name.path))[
            .posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o640)
    }

    @Test func theRewriteRefusesALinkToAUserFileAndNeverCopiesItsBytes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.source)
        let header = try TransferTranscriptHeader.read(from: scratch.source)
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.name, to: scratch.sentinel)

        #expect(throws: (any Error).self) { try header.rewriteFile(at: scratch.name) }
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(Self.isLink(scratch.name, to: scratch.sentinel))
        #expect(!scratch.secretLeaked())
    }

    @Test func theRewriteOfADanglingLinkCreatesNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.source)
        let header = try TransferTranscriptHeader.read(from: scratch.source)
        try scratch.link(scratch.name, to: scratch.danglingTarget)
        #expect(throws: (any Error).self) { try header.rewriteFile(at: scratch.name) }
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
    }

    @Test func theRewriteOfAFIFOReturnsPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.source)
        let header = try TransferTranscriptHeader.read(from: scratch.source)
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let url = scratch.name
        #expect(Self.bounded(releasing: url) { try header.rewriteFile(at: url) } == .refused)
    }

    // MARK: Streamed copy

    @Test func theCopyStillCarriesTheSameBytes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.source)
        try TransferTranscriptFile.copy(from: scratch.source, to: scratch.name)
        #expect(try Data(contentsOf: scratch.name) == original)
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
    }

    @Test func theCopyRefusesALinkAtItsSourceAndCreatesNoDestination() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.source, to: scratch.sentinel)
        #expect(throws: (any Error).self) {
            try TransferTranscriptFile.copy(from: scratch.source, to: scratch.name)
        }
        #expect(Self.fileType(at: scratch.name) == nil)
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(!scratch.secretLeaked())
    }

    @Test func theCopyOfADanglingSourceLinkCreatesNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.link(scratch.source, to: scratch.danglingTarget)
        #expect(throws: (any Error).self) {
            try TransferTranscriptFile.copy(from: scratch.source, to: scratch.name)
        }
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
        #expect(Self.fileType(at: scratch.name) == nil)
    }

    @Test func theCopyFromAFIFOReturnsPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.source.path, 0o600) == 0)
        let (source, destination) = (scratch.source, scratch.name)
        #expect(Self.bounded(releasing: source) {
            try TransferTranscriptFile.copy(from: source, to: destination)
        } == .refused)
        #expect(Self.fileType(at: destination) == nil)
    }

    @Test func aLinkAtTheCopysDestinationIsReplacedAndItsTargetUntouched() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.source)
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.name, to: scratch.sentinel)
        try TransferTranscriptFile.copy(from: scratch.source, to: scratch.name)
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        #expect(try Data(contentsOf: scratch.name) == original)
        #expect(try Snapshot(of: scratch.sentinel) == before)
    }

    @Test func aDanglingLinkAtTheCopysDestinationIsReplacedAndNothingCreatedAtItsTarget() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.source)
        try scratch.link(scratch.name, to: scratch.danglingTarget)
        try TransferTranscriptFile.copy(from: scratch.source, to: scratch.name)
        #expect(Self.fileType(at: scratch.name) == S_IFREG)
        #expect(try Data(contentsOf: scratch.name) == original)
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
    }

    @Test func aFIFOAtTheCopysDestinationIsReplacedPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.source)
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let (source, destination) = (scratch.source, scratch.name)
        #expect(Self.bounded(releasing: destination) {
            try TransferTranscriptFile.copy(from: source, to: destination)
        } == .returned)
        #expect(Self.fileType(at: destination) == S_IFREG)
        #expect(try Data(contentsOf: destination) == original)
    }

    // MARK: Item hash

    @Test func theItemHashRefusesALinkAndStillHashesARegularFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.source)
        #expect(try TransferHash.sha256Hex(ofFileAt: scratch.source) == TransferHash.sha256Hex(original))
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.name, to: scratch.sentinel)
        #expect(throws: (any Error).self) { try TransferHash.sha256Hex(ofFileAt: scratch.name) }
        #expect(try Snapshot(of: scratch.sentinel) == before)
    }

    // MARK: Source-side session copy

    private actor NoRepository: HydrangeaTransferRepository {
        func createBundle(_ request: TransferBundleRequest) async throws -> URL {
            request.destinationURL
        }
        func destinationFacts(
            _ request: TransferDestinationRepositoryRequest
        ) async -> TransferDestinationRepositoryFacts {
            TransferDestinationRepositoryFacts(branchExists: false, presentSHAs: [])
        }
        func stageWorktree(
            _ request: TransferStageWorktreeRequest
        ) async throws -> TransferStagedWorktree {
            TransferStagedWorktree(
                path: request.destinationURL, branch: request.branch, baseSHA: request.baseSHA)
        }
        func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {}
    }

    private static func lease(
        _ scratch: Scratch, transcript: URL, native: URL? = nil
    ) -> TransferSourceLease {
        let leaseID = UUID()
        let payloads = native.map {
            [TransferBackendPayloadSource(
                itemID: TransferBackendPayloadSource.claudeNativeTranscriptItemID,
                backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
                restoresBackendSession: true, sourceURL: $0)]
        } ?? []
        return TransferSourceLease(
            leaseID: leaseID, transferID: "t-nofollow",
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
                backendSessionID: "native-1", title: "No follow",
                branch: "nucleic/no-follow", baseSHA: "base", model: "opus",
                effort: "high", lastSeq: 2, createdAt: now,
                hydrangeaOriginDeviceID: "origin"),
            project: ProjectDescriptor(
                projectID: .generate(), name: "portable", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: scratch.root.appendingPathComponent("repository"),
                worktree: scratch.root.appendingPathComponent("worktree"),
                branch: "nucleic/no-follow", baseSHA: "base", branchTipSHA: "tip",
                availableBaseSHAs: ["base", "tip"]),
            payloads: TransferPayloadInventory(
                transcript: TransferTranscriptSource(sourceURL: transcript, headerVersion: 1),
                backendPayloads: payloads),
            stagingRoot: scratch.root.appendingPathComponent("outbound", isDirectory: true),
            quiesce: TransferSourceQuiesceProof(
                leaseID: leaseID, sessionID: SessionID(rawValue: "s1"),
                reservedAt: now, detachedAt: now, committedAt: now,
                committedHeadSHA: "tip", disposition: .committedWithoutMerge))
    }

    @Test func theSessionCopyStillStagesTheSameTranscriptAndNativeBytes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let original = try scratch.writeTranscript(at: scratch.name)
        let native = scratch.sessionDirectory.appendingPathComponent("native-1.jsonl")
        let nativeBytes = Data((#"{"type":"user"}"# + "\n").utf8)
        try nativeBytes.write(to: native)
        let copy = try SessionHydrangeaCopy.prepare(
            lease: Self.lease(scratch, transcript: scratch.name, native: native),
            repository: NoRepository())
        defer { copy.cleanup() }

        let staged = try #require(copy.item(.legacy(.transcript)))
        #expect(try Data(contentsOf: staged.url) == original)
        #expect(staged.byteCount == original.count)
        #expect(staged.sha256 == TransferHash.sha256Hex(original))
        let payload = try #require(copy.item(
            .backendPayload(TransferBackendPayloadSource.claudeNativeTranscriptItemID)))
        #expect(try Data(contentsOf: payload.url) == nativeBytes)
        #expect(copy.offer.backendPayloadItems.count == 1)
    }

    @Test func theSessionCopyRefusesATranscriptLinkAndShipsNothingOfTheUserFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try scratch.makeSentinel()
        try scratch.link(scratch.name, to: scratch.sentinel)
        #expect(throws: (any Error).self) {
            _ = try SessionHydrangeaCopy.prepare(
                lease: Self.lease(scratch, transcript: scratch.name), repository: NoRepository())
        }
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(!scratch.secretLeaked())
    }

    @Test func theSessionCopySkipsANativeLinkAndShipsNothingOfTheUserFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.name)
        let before = try scratch.makeSentinel()
        let native = scratch.sessionDirectory.appendingPathComponent("native-1.jsonl")
        try scratch.link(native, to: scratch.sentinel)
        let copy = try SessionHydrangeaCopy.prepare(
            lease: Self.lease(scratch, transcript: scratch.name, native: native),
            repository: NoRepository())
        defer { copy.cleanup() }
        #expect(copy.offer.backendPayloadItems.isEmpty)
        #expect(copy.item(
            .backendPayload(TransferBackendPayloadSource.claudeNativeTranscriptItemID)) == nil)
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(!scratch.secretLeaked())
    }

    @Test func theSessionCopyOfADanglingTranscriptLinkCreatesNothingAtItsTarget() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.link(scratch.name, to: scratch.danglingTarget)
        #expect(throws: (any Error).self) {
            _ = try SessionHydrangeaCopy.prepare(
                lease: Self.lease(scratch, transcript: scratch.name), repository: NoRepository())
        }
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
    }

    @Test func theSessionCopyOfATranscriptFIFOReturnsPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.name.path, 0o600) == 0)
        let lease = Self.lease(scratch, transcript: scratch.name)
        let url = scratch.name
        #expect(Self.bounded(releasing: url) {
            _ = try SessionHydrangeaCopy.prepare(lease: lease, repository: NoRepository())
        } == .refused)
    }

    @Test func theSessionCopySkipsANativeFIFOPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeTranscript(at: scratch.name)
        let native = scratch.sessionDirectory.appendingPathComponent("native-1.jsonl")
        #expect(mkfifo(native.path, 0o600) == 0)
        let lease = Self.lease(scratch, transcript: scratch.name, native: native)
        #expect(Self.bounded(releasing: native) {
            let copy = try SessionHydrangeaCopy.prepare(lease: lease, repository: NoRepository())
            defer { copy.cleanup() }
            guard copy.offer.backendPayloadItems.isEmpty else { throw CocoaError(.fileReadUnknown) }
        } == .returned)
    }

    // MARK: The header line's own bound

    /// A transcript whose first line is the valid header padded with trailing spaces (JSON allows
    /// them) to exactly `lineBytes` bytes before its LF, then one event line.
    private func writePaddedHeader(_ scratch: Scratch, lineBytes: Int) throws {
        let header = Self.headerLine
        let padding = String(repeating: " ", count: lineBytes - header.utf8.count)
        try Data((header + padding + "\n" + #"{"seq":1}"# + "\n").utf8).write(to: scratch.name)
    }

    @Test func aHeaderLineExactlyAtTheCapStillReads() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try writePaddedHeader(scratch, lineBytes: TransferTranscriptFile.maxHeaderLineBytes)
        let header = try TransferTranscriptHeader.read(from: scratch.name)
        #expect(header.backendSessionID == "native-1")
        #expect(header.revertEpoch == 4)
    }

    @Test func aHeaderLineOneByteOverTheCapIsAnUnreadableHeader() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try writePaddedHeader(scratch, lineBytes: TransferTranscriptFile.maxHeaderLineBytes + 1)
        #expect(throws: (any Error).self) { try TransferTranscriptHeader.read(from: scratch.name) }
        do {
            _ = try TransferTranscriptFile.firstLine(of: scratch.name)
            Issue.record("a first line one byte over the cap must be refused")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadTooLarge)
        }
    }

    @Test func aFileWithNoNewlineIsRefusedWithoutReadingTheRestOfIt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // 16 GiB, sparse: a read of the whole file would take far longer than the bound (and,
        // before the cap, held up to 8 GiB). The first bytes are not a newline either.
        try Data("x".utf8).write(to: scratch.name)
        let handle = try FileHandle(forWritingTo: scratch.name)
        try handle.seek(toOffset: 16 << 30)
        try handle.write(contentsOf: Data("y".utf8))
        try handle.close()
        let url = scratch.name
        #expect(Self.bounded(seconds: 10) {
            _ = try TransferTranscriptHeader.read(from: url)
        } == .refused)
        do {
            _ = try TransferTranscriptFile.firstLine(of: url)
            Issue.record("a first line over the cap must be refused")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadTooLarge)
        }
    }
}
#endif
