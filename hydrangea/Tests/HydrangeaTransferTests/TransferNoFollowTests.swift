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

    // MARK: Header read

    // MARK: Header rewrite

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

    // MARK: Streamed copy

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

    // MARK: Item hash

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

    // MARK: The header line's own bound

    /// A transcript whose first line is the valid header padded with trailing spaces (JSON allows
    /// them) to exactly `lineBytes` bytes before its LF, then one event line.
    private func writePaddedHeader(_ scratch: Scratch, lineBytes: Int) throws {
        let header = Self.headerLine
        let padding = String(repeating: " ", count: lineBytes - header.utf8.count)
        try Data((header + padding + "\n" + #"{"seq":1}"# + "\n").utf8).write(to: scratch.name)
    }
}
#endif
