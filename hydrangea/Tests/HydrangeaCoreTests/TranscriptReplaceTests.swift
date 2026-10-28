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

    private func joined(_ lines: [Data]) -> Data {
        lines.reduce(into: Data()) { out, line in
            out.append(line)
            out.append(0x0A)
        }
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

    @Test func aReplacementHeaderIsStampedAndEverythingElseIsUntouched() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)
        var stamped = header
        stamped.revertEpoch = 7

        try await writer.replace(keepingThroughSeq: 2, header: stamped)
        try await writer.close()

        let originalLines = prefix(original, lines: 3)
        var expected = try line(stamped)
        expected.append(0x0A)
        expected.append(originalLines.suffix(from: originalLines.index(after: originalLines.firstIndex(of: 0x0A)!)))
        #expect(try Data(contentsOf: url) == expected)
        #expect(try TranscriptReader(url: url).readHeader().revertEpoch == 7)
    }

    @Test func theTruncateWrapperKeepsTheSameBytes() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)
        let decoded = try TranscriptReader(url: url).read().events

        try await writer.truncate(to: Array(decoded.prefix(2)))
        try await writer.close()

        #expect(try Data(contentsOf: url) == prefix(original, lines: 3))
    }

    @Test func aLineNoReaderCouldDecodeInsideThePrefixSurvivesByteForByte() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        var future = try JSONSerialization.jsonObject(with: line(event(3))) as! [String: Any]
        future["kind"] = ["type": "futureKind", "stepIndex": 3]
        let futureLine = try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
        let garbage = Data("{\"at\": torn, not json at all".utf8)
        let lines = try [
            line(header), line(event(1)), garbage, line(event(2)), futureLine, line(event(4)),
            line(event(5)),
        ]
        try joined(lines).write(to: url)

        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5)
        try await writer.replace(keepingThroughSeq: 4)
        try await writer.close()

        // Header, event 1, the garbage line, event 2, the future-kind record (seq 3) and event 4 —
        // exactly the original bytes of those lines, in order.
        #expect(try Data(contentsOf: url) == joined(Array(lines.prefix(6))))
        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3, 4])
        #expect(report.corruptRecords.count == 1)
        #expect(report.unknownKindSeqs == [3])
    }

    @Test func aPrefixLargerThanOneReadChunkIsCopiedWhole() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        let filler = String(repeating: "x", count: 20_000)
        let writer = try TranscriptWriter(url: url, header: header)
        for seq in 1...160 { try await writer.append(event(UInt64(seq), text: "\(seq) \(filler)")) }
        try await writer.close()
        let original = try Data(contentsOf: url)
        #expect(original.count > 3 * DurableFileReplace.chunkSize)

        let reopened = try TranscriptWriter(appendingTo: url, lastSeq: 160)
        try await reopened.replace(keepingThroughSeq: 120)
        try await reopened.close()

        #expect(try Data(contentsOf: url) == prefix(original, lines: 121))
        #expect(try TranscriptReader(url: url).read().events.count == 120)
    }

    @Test func aFinalLineWithoutALFIsTerminated() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir, count: 2)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 2)
        // A crash-torn append the writer has not seen: event 3 reached the disk without its LF.
        let side = try FileHandle(forWritingTo: url)
        try side.seekToEnd()
        try side.write(contentsOf: try line(event(3)))
        try side.close()

        try await writer.replace(keepingThroughSeq: 3)
        try await writer.close()

        var expected = original
        expected.append(try line(event(3)))
        expected.append(0x0A)
        #expect(try Data(contentsOf: url) == expected)
        #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 2, 3])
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

    @Test func atOrBelowKeepsEverythingUpToTheLastEventAtOrBelowTheSeq() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        // A mirror may hold a gap: seqs 1, 2, 5, 6.
        let lines = try [line(header), line(event(1)), line(event(2)), line(event(5)), line(event(6))]
        try joined(lines).write(to: url)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 6)

        try await writer.replace(keepingThroughSeq: 4, boundary: .atOrBelow)

        #expect(try Data(contentsOf: url) == joined(Array(lines.prefix(3))))
        #expect(await writer.lastSeq == 2)
        try await writer.close()
    }

    @Test func refuseToDropEventsLeavesAFileWithEventsAlone() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir, count: 2)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 2)
        let other = restamped

        await #expect(throws: TranscriptWriter.ReplaceError.wouldDropEvents) {
            try await writer.replace(keepingThroughSeq: 0, header: other, refuseToDropEvents: true)
        }

        #expect(try Data(contentsOf: url) == original)
        #expect(await writer.lastSeq == 2)
        try await writer.close()
    }

    @Test func refuseToDropEventsRestampsAHeaderOnlyFileAndTheWriterAppendsAfterIt() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        let writer = try TranscriptWriter(url: url, header: header)
        let other = restamped

        try await writer.replace(keepingThroughSeq: 0, header: other, refuseToDropEvents: true)

        #expect(try TranscriptReader(url: url).readHeader().model == "restamped")
        let first = try await writer.append(event(0))
        #expect(first.seq == 1)
        try await writer.close()
        #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1])
    }

    @Test func aFileWithNoHeaderNeedsOneSuppliedAndIsOtherwiseRefused() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        try Data().write(to: url)
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 0)

        await #expect(throws: TranscriptWriter.ReplaceError.missingHeader) {
            try await writer.replace(keepingThroughSeq: 0)
        }
        #expect(try Data(contentsOf: url).isEmpty)

        try await writer.replace(keepingThroughSeq: 0, header: header)
        try await writer.close()
        #expect(try TranscriptReader(url: url).readHeader() == header)
    }

    @Test func aReadOnlyWriterRefusesAndLeavesTheBytes() async throws {
        struct Refused: Error, Equatable {}
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, original) = try await seeded(dir)
        let writer = try TranscriptWriter(readingFrom: url, writeGate: { throw Refused() })

        await #expect(throws: Refused.self) {
            try await writer.replace(keepingThroughSeq: 2)
        }
        await #expect(throws: Refused.self) { try await writer.truncate(to: []) }
        #expect(try Data(contentsOf: url) == original)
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

    /// Records what the writer asks of the derived index.
    private final class RecordingPort: TranscriptRenderIndexPort, @unchecked Sendable {
        private let lock = NSLock()
        private var rebuilt: [[UInt64]] = []
        private var invalidations = 0
        private var attached = 0
        var failRebuild = false

        var rebuiltSeqs: [[UInt64]] { lock.withLock { rebuilt } }
        var invalidated: Int { lock.withLock { invalidations } }
        var appenders: Int { lock.withLock { attached } }

        func makeAppender(
            forNewTranscriptAt url: URL, header: SessionHeader, canonicalHeaderBytes: Int
        ) -> (any TranscriptRenderIndexAppending)? { nil }

        func makeAppender(
            appendingTo url: URL, expectedLastSequence: UInt64, initialHistory: [AgentEvent]?
        ) -> (any TranscriptRenderIndexAppending)? {
            lock.withLock { attached += 1 }
            return Appender()
        }

        func invalidate(for url: URL) throws { lock.withLock { invalidations += 1 } }

        func rebuild(transcriptURL: URL, events: [AgentEvent]) throws {
            if failRebuild { throw DurableFileReplace.SyscallError(operation: "rebuild", code: EIO) }
            lock.withLock { rebuilt.append(events.map(\.seq)) }
        }

        final class Appender: TranscriptRenderIndexAppending {
            func append(_ event: AgentEvent, canonicalByteLength: Int) throws {}
            func sync() throws {}
            func close() throws {}
        }
    }

    @Test func theIndexIsRebuiltFromTheRetainedEventsAndReattached() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, _) = try await seeded(dir)
        let port = RecordingPort()
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5, renderIndex: port)
        let attachedAtOpen = port.appenders

        try await writer.replace(keepingThroughSeq: 3)
        try await writer.close()

        #expect(port.rebuiltSeqs == [[1, 2, 3]])
        #expect(port.invalidated == 0)
        #expect(port.appenders == attachedAtOpen + 1)
    }

    @Test func aFailedRebuildInvalidatesTheIndexInsteadOfTrustingIt() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (url, _) = try await seeded(dir)
        let port = RecordingPort()
        port.failRebuild = true
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 5, renderIndex: port)

        try await writer.replace(keepingThroughSeq: 3)
        try await writer.close()

        #expect(port.invalidated == 1)
        #expect(port.rebuiltSeqs.isEmpty)
    }

    @Test func aPrefixWithACorruptLineInvalidatesTheIndexRatherThanRebuildingItFromEventsAlone() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("transcript.jsonl")
        let lines = try [
            line(header), line(event(1)), Data("not json".utf8), line(event(2)), line(event(3)),
        ]
        try joined(lines).write(to: url)
        let port = RecordingPort()
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 3, renderIndex: port)

        try await writer.replace(keepingThroughSeq: 2)
        try await writer.close()

        #expect(port.rebuiltSeqs.isEmpty)
        #expect(port.invalidated >= 1)
        #expect(try Data(contentsOf: url) == joined(Array(lines.prefix(4))))
    }
}
