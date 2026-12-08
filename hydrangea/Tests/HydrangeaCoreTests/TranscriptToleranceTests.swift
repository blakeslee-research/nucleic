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

    // MARK: Unknown and drifted kinds

    // MARK: Corrupt lines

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

    // MARK: Repair faults

}
