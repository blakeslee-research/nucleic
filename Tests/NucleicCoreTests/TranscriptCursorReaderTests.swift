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

    /// A transcript with every anomaly the tolerant reader handles: an unknown kind, a corrupt
    /// line, a glued (recovered) event, a CRLF line, a blank line, a long line, a torn tail.
    private func damagedTranscript(at url: URL, tornTail: Bool) throws {
        var data = try line(header())
        for seq in UInt64(1)...40 { data += try line(event(seq)) }
        // Unknown kind: kept as raw at its seq.
        data += Data(#"{"at":"2025-06-15T15:06:40Z","backend":"claudeCode","kind":{"type":"fromTheFuture","x":1},"seq":41,"sessionID":"cursor-reader"}"#.utf8)
        data.append(0x0A)
        data += Data("not json at all\n".utf8)
        // Torn bytes with a complete event glued after them.
        data += Data(#"{"at":"2025-06-15T15:0"#.utf8)
        data += try line(event(42))
        var crlf = try Self.encoder.encode(event(43))
        crlf += Data([0x0D, 0x0A])
        data += crlf
        data += Data("\n".utf8)
        data += try line(event(44, textBytes: 600_000))  // spans several read chunks
        for seq in UInt64(45)...60 { data += try line(event(seq)) }
        if tornTail { data += Data(#"{"at":"2025-06-15T15:1"#.utf8) }
        try data.write(to: url)
    }

    // MARK: - Cursor vs read()

    @Test(arguments: [(1, 4096), (7, 1024), (500, 256 * 1024), (64, 17)])
    func theCursorServesExactlyWhatReadReturns(batch: Int, chunk: Int) async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        try damagedTranscript(at: url, tornTail: true)
        let expected = try TranscriptReader(url: url).read().events

        let cursor = try TranscriptEventCursor(url: url, readChunkSize: chunk)
        let served = try await drain(cursor, batch: batch)
        #expect(served == expected)
        #expect(served.count >= 59)  // every good line, the glued and the CRLF event included
        #expect(served.contains { $0.seq == 42 } && served.contains { $0.seq == 44 })
    }

    @Test func aDecodableUnterminatedTailIsServedAtRestAndHeldBackWhileLive() async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        var data = try line(header())
        for seq in UInt64(1)...5 { data += try line(event(seq)) }
        data += try Self.encoder.encode(event(6))  // no LF: a line still being written
        try data.write(to: url)

        let atRest = try await drain(try TranscriptEventCursor(url: url), batch: 4)
        #expect(atRest.map(\.seq) == [1, 2, 3, 4, 5, 6])
        #expect(atRest == (try TranscriptReader(url: url).read().events))
        let live = try await drain(
            try TranscriptEventCursor(url: url, includesUnterminatedTail: false), batch: 4)
        #expect(live.map(\.seq) == [1, 2, 3, 4, 5])
    }

    @Test func anEmptyTranscriptServesNothingAndACorruptHeaderThrows() async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        try line(header()).write(to: url)
        #expect(try await TranscriptEventCursor(url: url).nextBatch(maxEvents: 10).isEmpty)

        try Data("garbage\n".utf8).write(to: url)
        let cursor = try TranscriptEventCursor(url: url)
        await #expect(throws: TranscriptReadError.self) {
            _ = try await cursor.nextBatch(maxEvents: 10)
        }
    }

    @Test func afterSeqAndThroughSeqBoundTheServe() async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        try damagedTranscript(at: url, tornTail: false)
        let all = try TranscriptReader(url: url).read().events

        let after = try await drain(try TranscriptEventCursor(url: url, afterSeq: 41), batch: 5)
        #expect(after == all.filter { $0.seq > 41 })
        let window = try await drain(
            try TranscriptEventCursor(url: url, afterSeq: 10, throughSeq: 44), batch: 3)
        #expect(window == all.filter { $0.seq > 10 && $0.seq <= 44 })
    }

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

    @Test func aSeekThatMissesItsEventFallsBackToAScan() async throws {
        let (url, cleanup) = try temporaryTranscript()
        defer { cleanup() }
        var data = try line(header())
        for seq in UInt64(1)...50 { data += try line(event(seq)) }
        try data.write(to: url)
        let all = try TranscriptReader(url: url).read().events
        let lineLength = try line(event(10)).count
        let headerLength = try line(header()).count

        // On a line boundary, but the wrong event: restarts from line 0.
        let wrongEvent = try TranscriptEventCursor(
            url: url, afterSeq: 20,
            seek: .init(byteOffset: UInt64(headerLength + lineLength), expectedFirstSeq: 21))
        #expect(try await drain(wrongEvent, batch: 8) == all.filter { $0.seq > 20 })
        #expect(await wrongEvent.usedSeek == false)
        // Not on a line boundary at all.
        let midLine = try TranscriptEventCursor(
            url: url, afterSeq: 20, seek: .init(byteOffset: UInt64(headerLength + 3), expectedFirstSeq: nil))
        #expect(try await drain(midLine, batch: 8) == all.filter { $0.seq > 20 })
        #expect(await midLine.usedSeek == false)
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

    @Test func theTailPicksUpExactlyWhereTheFileReadStopped() async throws {
        let (controller, url, cleanup) = try makeController()
        defer { cleanup() }
        for index in 0..<900 { await controller.note("note \(index)") }
        let history = await controller.transcriptSoFar()
        let point = await controller.transcriptFetchPoint()
        #expect(point.count == 900)

        // The file read stops at seq 450 (as if the rest were not yet written): the controller's
        // tail serves 451... in bounded slices.
        let stopSeq = history[449].seq
        let lagging = try TranscriptEventCursor(
            url: url, afterSeq: 0, throughSeq: stopSeq, includesUnterminatedTail: false)
        let mixed = LiveTranscriptEventSource(
            controller: controller, point: point, afterSeq: 0, file: lagging)
        let served = try await drain(mixed, batch: 128)
        #expect(served == history)

        // No file at all: the whole serve comes from the controller, still in bounded slices.
        let tailOnly = LiveTranscriptEventSource(
            controller: controller, point: point, afterSeq: 100, file: nil)
        #expect(try await drain(tailOnly, batch: 64) == history.filter { $0.seq > 100 })
    }

    @Test func anEventInHistoryButMissingFromTheFileIsServedFromTheTail() async throws {
        let (controller, url, cleanup) = try makeController()
        defer { cleanup() }
        for index in 0..<120 { await controller.note("note \(index)") }
        let history = await controller.transcriptSoFar()
        #expect(history.count == 120)

        // The file loses lines the controller still holds: the first event, one in the middle, a
        // run of three, and one in the last batch (a corrupt line, or a write that failed).
        let lostEvents = [1, 31, 60, 61, 62, 119]
        var lines = try Data(contentsOf: url).split(
            separator: 0x0A, omittingEmptySubsequences: false
        ).map { Data($0) }
        for lost in lostEvents {
            // Line 0 is the header, so event n is line n.
            #expect(lines[lost].count > 20)
            lines[lost] = Data("not json at all".utf8)
        }
        try Data(lines.joined(separator: Data([0x0A]))).write(to: url)
        let onFile = try TranscriptReader(url: url).read().events
        #expect(onFile.count == history.count - lostEvents.count)

        for afterSeq: UInt64 in [0, 20, 61] {
            for batch in [7, 128] {
                let source = await LiveTranscriptEventSource.make(
                    controller: controller, transcriptURL: url, afterSeq: afterSeq)
                let served = try await drain(source, batch: batch)
                #expect(served == history.filter { $0.seq > afterSeq })
                #expect(Set(served.map(\.seq)).count == served.count)
            }
        }
    }
}
