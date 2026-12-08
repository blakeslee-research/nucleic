import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

import HydrangeaProtocol

@testable import HydrangeaCore

/// Incident S1, D10: a revert keeps a **byte prefix** of the transcript, published by one atomic
/// rename. Nothing is re-encoded from an in-memory list, so a line no reader could decode survives
/// byte for byte and an emptied history can never be written back over the file.
@Suite("Transcript replace")
struct TranscriptReplaceTests {
    private typealias Fault = DurableFileReplace.FaultPoint
    private let sid = SessionID(rawValue: "replace")

    private var header: SessionHeader {
        SessionHeader(
            sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    /// Line 0 as `configureUnstartedSession` restamps it once the routed model is known.
    private var restamped: SessionHeader {
        SessionHeader(
            sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt", model: "restamped",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    private func event(_ seq: UInt64, text: String? = nil) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: text ?? "reply \(seq)", isPartial: false)))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func line(_ value: some Encodable) throws -> Data {
        try Self.encoder.encode(value)
    }

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-replace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A transcript of `count` events written by a real writer, closed again.
    private func seeded(
        _ dir: URL, count: Int = 5, renderIndex: (any TranscriptRenderIndexPort)? = nil
    ) async throws -> (url: URL, bytes: Data) {
        let url = dir.appendingPathComponent("transcript.jsonl")
        let writer = try TranscriptWriter(url: url, header: header, renderIndex: renderIndex)
        for seq in 1...count { try await writer.append(event(UInt64(seq))) }
        try await writer.close()
        return (url, try Data(contentsOf: url))
    }

    /// The first `lineCount` LF-terminated lines of `data`.
    private func prefix(_ data: Data, lines lineCount: Int) -> Data {
        var end = data.startIndex
        var seen = 0
        while seen < lineCount, let newline = data[end...].firstIndex(of: 0x0A) {
            end = data.index(after: newline)
            seen += 1
        }
        return Data(data[data.startIndex..<end])
    }

    private func fail(at target: Fault) -> @Sendable (Fault) throws -> Void {
        { point in
            if point == target {
                throw DurableFileReplace.SyscallError(operation: "inject \(point)", code: ENOSPC)
            }
        }
    }

    // MARK: - Byte prefix

    @Test func keepsTheExactBytePrefixAndTheWriterAppendsAfterIt() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)

        try await writer.replace(keepingThroughSeq: 3)

        let kept = prefix(original, lines: 4)  // header + events 1...3
        #expect(try Data(contentsOf: url) == kept)
        #expect(await writer.lastSeq == 3)
        let next = try await writer.append(event(0, text: "after the revert"))
        #expect(next.seq == 4)
        try await writer.close()

        var expected = kept
        expected.append(try line(next))
        expected.append(0x0A)
        #expect(try Data(contentsOf: url) == expected)
        #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 2, 3, 4])
    }

    // MARK: - Boundaries and refusals

    @Test func aMissingExactBoundaryIsRefusedAndTouchesNothing() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)

        await #expect(throws: TranscriptWriter.ReplaceError.self) {
            try await writer.replace(keepingThroughSeq: 99)
        }

        #expect(try Data(contentsOf: url) == original)
        #expect(await writer.lastSeq == 5)
        try await writer.close()
    }

    // MARK: - Faults

    @Test func theTranscriptIsOldOrNewAtEveryFaultPointAndTheWriterKeepsWorking() async throws {
        for point in [Fault.afterStage, .afterFsync, .afterRename] {
            let dir = try directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (url, original) = try await seeded(dir)
            let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)
            let retained = prefix(original, lines: 3)  // header + events 1...2

            var thrown: (any Error)?
            do {
                try await DurableFileReplace.$faultHook.withValue(fail(at: point)) {
                    try await writer.replace(keepingThroughSeq: 2)
                }
            } catch {
                thrown = error
            }

            let bytes = try Data(contentsOf: url)
            #expect(bytes == original || bytes == retained, "\(point): neither old nor new bytes")
            let published = point == .afterRename
            #expect(bytes == (published ? retained : original), "\(point)")
            // A rename that landed is a completed replacement whose directory entry is merely
            // unconfirmed; every earlier fault is a failure the caller sees.
            #expect((thrown == nil) == published, "\(point): \(String(describing: thrown))")
            #expect(await writer.lastSeq == (published ? 2 : 5), "\(point)")

            // The writer is reattached to whichever file is there and appends to it.
            let appended = try await writer.append(event(0, text: "after \(point)"))
            #expect(appended.seq == (published ? 3 : 6), "\(point)")
            try await writer.close()
            let events = try TranscriptReader(url: url).read().events
            #expect(events.last?.seq == appended.seq, "\(point)")
            #expect(events.count == (published ? 3 : 6), "\(point)")
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
                    == ["transcript.jsonl"], "\(point): stray stage left behind")
        }
    }

    // MARK: - Render index

}
