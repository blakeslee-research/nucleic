import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import NucleicCore

/// The bounded transcript fetch's sources: `TranscriptEventCursor` serves exactly what
/// `TranscriptReader.read()` returns, one batch at a time; the render-index seek starts it past
/// `afterSeq` without changing what it serves; and a live controller's source (file, then the
/// in-memory tail) serves its history at the fetch point with no duplicate and no gap while the
/// controller keeps appending.
@Suite struct TranscriptCursorReaderTests {
    private let sid = SessionID(rawValue: "cursor-reader")

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func header() -> SessionHeader {
        SessionHeader(
            sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    private func event(_ seq: UInt64, textBytes: Int = 40) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: "reply \(seq) " + String(repeating: "z", count: textBytes),
                isPartial: false)))
    }

    private func line(_ value: some Encodable) throws -> Data {
        var data = try Self.encoder.encode(value)
        data.append(0x0A)
        return data
    }

    private func temporaryTranscript() throws -> (url: URL, cleanup: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cursor-reader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (
            directory.appendingPathComponent("transcript.jsonl"),
            { try? FileManager.default.removeItem(at: directory) })
    }

    /// Every event of `cursor`, read `batch` at a time; asserts no batch is over the limit.
    private func drain(_ source: any TranscriptEventSource, batch: Int) async throws -> [AgentEvent] {
        var all: [AgentEvent] = []
        while true {
            let next = try await source.nextBatch(maxEvents: batch)
            #expect(next.count <= batch)
            if next.isEmpty { return all }
            all += next
        }
    }

    // MARK: - Cursor vs read()

    // MARK: - Render-index seek

    @Test func theIndexSeekServesTheSameEventsAsAScan() async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        var data = try line(header())
        for seq in UInt64(1)...3_000 { data += try line(event(seq, textBytes: Int(seq % 97) * 11)) }
        try data.write(to: url)
        try TranscriptRenderIndex.rebuild(transcriptURL: url)
        let all = try TranscriptReader(url: url).read().events

        for afterSeq: UInt64 in [1, 2, 499, 1_500, 2_999, 3_000, 5_000] {
            let seek = try #require(TranscriptFetchSeek.seek(transcriptURL: url, afterSeq: afterSeq))
            let seeked = try TranscriptEventCursor(url: url, afterSeq: afterSeq, seek: seek)
            let served = try await drain(seeked, batch: 500)
            let scanned = try await drain(
                try TranscriptEventCursor(url: url, afterSeq: afterSeq), batch: 500)
            #expect(served == scanned)
            #expect(served == all.filter { $0.seq > afterSeq })
            #expect(await seeked.usedSeek)
        }
        // Nothing to seek past 0, and no index means a scan.
        #expect(TranscriptFetchSeek.seek(transcriptURL: url, afterSeq: 0) == nil)
        try TranscriptRenderIndex.invalidate(for: url)
        #expect(TranscriptFetchSeek.seek(transcriptURL: url, afterSeq: 10) == nil)
    }

    // MARK: - Live controller

    private func makeController() throws -> (SessionController, URL, () -> Void) {
        let (url, cleanup) = try temporaryTranscript()
        let sessionID = SessionID.generate()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: sessionID, backend: .claudeCode, worktree: "/tmp", createdAt: now))
        let session = Session(
            id: sessionID, projectID: .generate(), backend: .claudeCode, title: "live fetch",
            status: .idle, transcriptPath: url.path, createdAt: now, updatedAt: now)
        TestProcessGuards.install()
        let controller = SessionController(
            session: session, backend: ScriptedBackend { _, _ in }, transcript: writer,
            now: { now })
        return (controller, url, cleanup)
    }

    @Test func aLiveFetchWhileTheControllerAppendsHasNoDuplicateAndNoGap() async throws {
        let (controller, url, cleanup) = try makeController()
        defer { cleanup() }
        for index in 0..<1_200 { await controller.note("before \(index)") }
        #expect(await controller.transcriptSoFar().count == 1_200)

        for afterSeq: UInt64 in [0, 317] {
            // The history at the fetch point (the previous round's appends included).
            let history = await controller.transcriptSoFar()
            let source = await LiveTranscriptEventSource.make(
                controller: controller, transcriptURL: url, afterSeq: afterSeq)
            let appender = Task {
                for index in 0..<300 { await controller.note("during \(index)") }
            }
            var served: [AgentEvent] = []
            while true {
                let batch = try await source.nextBatch(maxEvents: 100)
                #expect(batch.count <= 100)
                if batch.isEmpty { break }
                served += batch
                await Task.yield()
            }
            await appender.value
            // Exactly the history at the fetch point, after `afterSeq`: nothing the controller
            // appended during the fetch, nothing twice, nothing skipped.
            let expected = history.filter { $0.seq > afterSeq }
            #expect(served == expected)
            #expect(Set(served.map(\.seq)).count == served.count)
        }
    }
}
