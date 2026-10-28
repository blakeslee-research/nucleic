import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaCore

/// Incident S1, D7: a transcript read never turns into an empty history. Valid lines load, an
/// unknown or drifted kind is kept as `raw` at its seq, damaged bytes are reported and skipped,
/// and the writer settles a torn append boundary before it extends the file.
@Suite("Transcript tolerance")
struct TranscriptToleranceTests {
    private let sid = SessionID(rawValue: "tolerance")

    private var header: SessionHeader {
        SessionHeader(
            sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    private func event(_ seq: UInt64, kind: AgentEvent.Kind? = nil) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: kind ?? .assistantText(TextChunk(messageID: "m\(seq)", text: "reply \(seq)", isPartial: false)))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// A canonical line, without its LF.
    private func line(_ value: some Encodable) throws -> Data {
        try Self.encoder.encode(value)
    }

    private func joined(_ lines: [Data], trailingNewline: Bool = true) -> Data {
        var out = Data()
        for (index, line) in lines.enumerated() {
            out.append(line)
            if index < lines.count - 1 || trailingNewline { out.append(0x0A) }
        }
        return out
    }

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-tolerance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ data: Data, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("transcript.jsonl")
        try data.write(to: url)
        return url
    }

    private func tornFiles(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".torn-") }
    }

    /// Header plus events 1...3, LF-terminated.
    private func base() throws -> Data {
        try joined([line(header), line(event(1)), line(event(2)), line(event(3))])
    }

    // MARK: Torn tail

    @Test func tornTailAtEveryByteOffsetIsSkippedThenQuarantinedOnceAndAppendable() async throws {
        let base = try base()
        let final = try line(event(4))
        for cut in 1..<final.count {
            let dir = try directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let torn = Data(final[..<cut])
            let url = try write(base + torn, in: dir)

            let (_, events, report) = try TranscriptReader(url: url).readWithReport()
            #expect(events.map(\.seq) == [1, 2, 3], "cut \(cut)")
            #expect(report.tornTail == .init(offset: base.count, length: cut, decodable: false), "cut \(cut)")
            #expect(report.corruptRecords.isEmpty && report.recovered.isEmpty, "cut \(cut)")
            #expect(try TranscriptReader(url: url).readReverseBatch().events.map(\.seq) == [1, 2, 3])

            let repaired = try TranscriptTailRepair.repair(url: url)
            guard case .quarantined(let quarantine) = repaired.action else {
                Issue.record("cut \(cut): expected quarantine, got \(repaired.action)")
                continue
            }
            #expect(repaired.tailOffset == base.count && repaired.tailLength == cut)
            #expect(try Data(contentsOf: url) == base, "cut \(cut)")
            #expect(try Data(contentsOf: quarantine) == torn, "cut \(cut)")
            #expect(quarantine.deletingLastPathComponent().standardizedFileURL.path
                == dir.standardizedFileURL.path)
            #expect(quarantine.lastPathComponent.hasPrefix("transcript.torn-\(base.count)-"))

            // Idempotent: a second repair finds a clean boundary and changes nothing.
            #expect(try TranscriptTailRepair.repair(url: url).action == .none)
            #expect(try Data(contentsOf: url) == base)
            #expect(try tornFiles(in: dir).count == 1)
        }
    }

    @Test func theWriterRepairsATornTailBeforeItsFirstAppend() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = try base()
        let final = try line(event(4))
        let url = try write(base + final[..<(final.count / 2)], in: dir)

        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 3)
        try await writer.append(event(99))
        try await writer.close()

        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3, 4])
        #expect(report.isClean)
        #expect(try tornFiles(in: dir).count == 1)
    }

    @Test func aValidFinalLineWithoutItsNewlineIsKeptAndTerminated() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = try base()
        let final = try line(event(4))
        let url = try write(base + final, in: dir)

        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3, 4])
        #expect(report.tornTail == .init(offset: base.count, length: final.count, decodable: true))
        #expect(!report.isClean)

        #expect(try TranscriptTailRepair.repair(url: url).action == .appendedNewline)
        #expect(try Data(contentsOf: url) == base + final + Data([0x0A]))
        #expect(try TranscriptReader(url: url).readWithReport().report.isClean)
        #expect(try TranscriptTailRepair.repair(url: url).action == .none)
        #expect(try tornFiles(in: dir).isEmpty)
    }

    @Test func aHeaderWithoutItsNewlineIsTerminatedNeverTruncated() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let headerLine = try line(header)
        let url = try write(headerLine, in: dir)
        let (readHeader, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(readHeader == header && events.isEmpty)
        #expect(report.tornTail?.decodable == true)
        #expect(try TranscriptTailRepair.repair(url: url).action == .appendedNewline)
        #expect(try Data(contentsOf: url) == headerLine + Data([0x0A]))
    }

    // MARK: Unknown and drifted kinds

    @Test func anUnknownKindMidFileLoadsAsRawAtItsSeqAndTheRestFollows() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var future = try JSONSerialization.jsonObject(with: line(event(2))) as! [String: Any]
        future["kind"] = ["type": "futureKind", "stepIndex": 3]
        let futureLine = try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
        let url = try write(
            try joined([line(header), line(event(1)), futureLine, line(event(3))]), in: dir)

        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3])
        #expect(report.unknownKindSeqs == [2])
        #expect(report.corruptRecords.isEmpty && !report.isClean)
        guard case .raw(let raw) = events[1].kind, case .object(let whole) = raw.native else {
            Issue.record("seq 2 should be raw carrying the whole line: \(events[1].kind)")
            return
        }
        // The whole line, not just the kind: nothing of the record is lost.
        #expect(whole["seq"] != nil && whole["sessionID"] == .string(sid.rawValue))
        #expect(whole["kind"] == .object(["type": .string("futureKind"), "stepIndex": .number(3)]))
        #expect(events[1].at == event(2).at && events[1].sessionID == sid)
        #expect(events[2] == event(3))
        #expect(try TranscriptReader(url: url).readReverseBatch().events.map(\.seq) == [1, 2, 3])
        // `read()` is the same tolerant read.
        #expect(try TranscriptReader(url: url).read().events == events)
    }

    @Test func aKnownKindWhosePayloadDriftedIsKeptAsRaw() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var drifted = try JSONSerialization.jsonObject(with: line(event(2))) as! [String: Any]
        drifted["kind"] = ["type": "assistantText", "messageID": "m2", "text": 42, "isPartial": false]
        let driftedLine = try JSONSerialization.data(withJSONObject: drifted, options: [.sortedKeys])
        let url = try write(
            try joined([line(header), line(event(1)), driftedLine, line(event(3))]), in: dir)
        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3])
        #expect(report.unknownKindSeqs == [2])
        if case .raw = events[1].kind {} else { Issue.record("drifted payload should be raw") }
    }

    @Test func wireDecodersStayStrictOnAnUnknownKind() throws {
        let batch = EventBatch(sessionID: sid, events: [event(1)])
        let json = try ProtocolJSON.encode(batch)
        #expect(try ProtocolJSON.decode(EventBatch.self, from: json) == batch)
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains(#""type":"assistantText""#))
        let unknown = Data(text.replacingOccurrences(
            of: #""type":"assistantText""#, with: #""type":"futureKind""#).utf8)
        #expect(throws: DecodingError.self) { try ProtocolJSON.decode(EventBatch.self, from: unknown) }
        #expect(throws: DecodingError.self) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var future = try JSONSerialization.jsonObject(with: line(event(1))) as! [String: Any]
            future["kind"] = ["type": "futureKind"]
            _ = try decoder.decode(
                AgentEvent.self,
                from: JSONSerialization.data(withJSONObject: future, options: [.sortedKeys]))
        }
    }

    // MARK: Corrupt lines

    @Test func aNonJSONLineMidFileIsSkippedAndReported() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefix = try joined([line(header), line(event(1))])
        let garbage = Data("this is not json at all".utf8)
        let url = try write(prefix + garbage + Data([0x0A]) + line(event(2)) + Data([0x0A]), in: dir)

        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2])
        #expect(report.corruptRecords.count == 1)
        #expect(report.corruptRecords.first?.offset == prefix.count)
        #expect(report.corruptRecords.first?.length == garbage.count)
        #expect(report.tornTail == nil && report.unknownKindSeqs.isEmpty)
        #expect(try TranscriptReader(url: url).readReverseBatch().events.map(\.seq) == [1, 2])
        // A complete corrupt line is not a torn tail: the writer leaves it alone.
        #expect(try TranscriptTailRepair.repair(url: url).action == .none)
    }

    @Test func aTornLineWithALaterEventGluedOnRecoversTheEvent() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Event 3's payload holds a nested `{"at":` object, so the last marker in the line is not
        // the event's own start; recovery must fall back to the earlier one.
        let nested = event(3, kind: .raw(Raw(native: .object(["at": .string("nested"), "b": .number(1)]))))
        let prefix = try joined([line(header), line(event(1))])
        let tornTwo = try line(event(2)).prefix(40)
        let gluedLine = Data(tornTwo) + (try line(nested))
        let url = try write(prefix + gluedLine + Data([0x0A]) + line(event(4)) + Data([0x0A]), in: dir)

        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 3, 4])
        #expect(events[1] == nested)
        #expect(report.recovered == [.init(offset: prefix.count, discardedBytes: tornTwo.count, seq: 3)])
        #expect(report.corruptRecords.isEmpty)
        #expect(try TranscriptReader(url: url).readReverseBatch().events.map(\.seq) == [1, 3, 4])
    }

    // MARK: Header

    @Test func anUndecodableHeaderThrowsAndTheFileIsLeftAlone() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data("{\"not\":\"a header\"}\n".utf8) + (try line(event(1))) + Data([0x0A])
        let url = try write(bytes, in: dir)
        #expect {
            try TranscriptReader(url: url).read()
        } throws: { error in
            if case TranscriptReadError.headerCorrupt = error { return true }
            return false
        }
        #expect(throws: TranscriptReadError.self) { try TranscriptReader(url: url).readWithReport() }
        #expect(try Data(contentsOf: url) == bytes)

        let empty = try write(Data(), in: try directory())
        defer { try? FileManager.default.removeItem(at: empty.deletingLastPathComponent()) }
        #expect(throws: TranscriptReadError.self) { try TranscriptReader(url: empty).read() }
        #expect(try TranscriptTailRepair.repair(url: empty).action == .none)

        // An undecodable line 0 with no LF is never truncated away.
        let headless = Data("{\"sessionID\":\"tole".utf8)
        let torn = try write(headless, in: try directory())
        defer { try? FileManager.default.removeItem(at: torn.deletingLastPathComponent()) }
        #expect(try TranscriptTailRepair.repair(url: torn).action == .refusedHeader)
        #expect(try Data(contentsOf: torn) == headless)
    }

    @Test func aMissingFileStillThrows() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-missing-\(UUID().uuidString).jsonl")
        #expect(throws: (any Error).self) { try TranscriptReader(url: url).read() }
    }

    // MARK: Repair faults

    @Test(arguments: [
        TranscriptTailRepair.FaultPoint.afterQuarantineCreate, .afterQuarantineWrite,
        .afterQuarantineSync, .beforeTruncate,
    ])
    func enospcWhileSavingTheTornBytesLeavesTheTranscriptUntruncated(
        _ point: TranscriptTailRepair.FaultPoint
    ) async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let final = try line(event(4))
        let original = try base() + final[..<(final.count - 7)]
        let url = try write(original, in: dir)

        #expect(throws: POSIXError.self) {
            try TranscriptTailRepair.$faultHook.withValue({ hit in
                if hit == point { throw POSIXError(.ENOSPC) }
            }) {
                try TranscriptTailRepair.repair(url: url)
            }
        }
        #expect(try Data(contentsOf: url) == original)
        if point == .beforeTruncate {
            // The copy was complete and durable before the failure; it stays as evidence.
            #expect(try tornFiles(in: dir).count == 1)
        } else {
            #expect(try tornFiles(in: dir).isEmpty)
        }

        // The same fault under the writer: the torn bytes stay in place, closed off by one LF,
        // and the next event starts its own line.
        let writer = try TranscriptTailRepair.$faultHook.withValue({ hit in
            if hit == point { throw POSIXError(.ENOSPC) }
        }) {
            try TranscriptWriter(appendingTo: url, lastSeq: 3)
        }
        try await writer.append(event(99))
        try await writer.close()
        let after = try Data(contentsOf: url)
        #expect(after.starts(with: original + Data([0x0A])))
        let (_, events, report) = try TranscriptReader(url: url).readWithReport()
        #expect(events.map(\.seq) == [1, 2, 3, 4])
        #expect(report.corruptRecords.map(\.offset) == [try base().count])
    }
}
