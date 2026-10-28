import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaCore

/// The read-only `TranscriptWriter`: a stand-in for the appending writer that can hydrate a
/// controller with full history but never writes, whatever the embedding app's gate says.
@Suite("TranscriptWriter — read-only")
struct TranscriptWriterReadOnlyTests {
    struct Refused: Error, Equatable {}

    private func event(_ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "ro"), seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "hi \(seq)", isPartial: false)))
    }

    private var header: SessionHeader {
        SessionHeader(
            sessionID: SessionID(rawValue: "ro"), backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    private func fixture(count: Int = 3) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-ro-\(UUID().uuidString)/transcript.jsonl")
        let writer = try TranscriptWriter(url: url, header: header)
        for seq in 1...count { try await writer.append(event(UInt64(seq))) }
        try await writer.close()
        return url
    }

    @Test func readOnlyWriterLoadsHeaderHistoryAndLastSeq() async throws {
        let url = try await fixture(count: 4)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try TranscriptWriter(readingFrom: url, writeGate: { throw Refused() })
        #expect(await writer.lastSeq == 4)
        #expect(await writer.loadedHeader == header)
        #expect(await writer.loadedHistory.map(\.seq) == [1, 2, 3, 4])
        try await writer.close()
    }

    @Test func knownLastSeqSkipsTheSecondRead() async throws {
        let url = try await fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try TranscriptWriter(readingFrom: url, lastSeq: 3, writeGate: { throw Refused() })
        #expect(await writer.lastSeq == 3)
        #expect(await writer.loadedHeader == nil)
        #expect(await writer.loadedHistory.isEmpty)
    }

    @Test func everyMutationRethrowsTheGatesErrorAndLeavesTheBytesAlone() async throws {
        let url = try await fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try Data(contentsOf: url)
        let writer = try TranscriptWriter(readingFrom: url, writeGate: { throw Refused() })

        await #expect(throws: Refused.self) { try await writer.append(event(99)) }
        await #expect(throws: Refused.self) { try await writer.appendVerbatim(event(99)) }
        await #expect(throws: Refused.self) { try await writer.truncate(to: []) }
        await #expect(throws: Refused.self) { try await writer.sync() }

        #expect(await writer.lastSeq == 3, "a refused append must not advance the cursor")
        try await writer.close()
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func aGateThatReturnsStillCannotWrite() async throws {
        let url = try await fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try Data(contentsOf: url)
        let writer = try TranscriptWriter(readingFrom: url, writeGate: {})
        await #expect(throws: (any Error).self) { try await writer.append(event(99)) }
        await #expect(throws: (any Error).self) { try await writer.truncate(to: []) }
        try await writer.close()
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func missingFileThrowsLikeTheAppendingInit() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-ro-missing-\(UUID().uuidString)/transcript.jsonl")
        #expect(throws: (any Error).self) {
            _ = try TranscriptWriter(readingFrom: url, writeGate: {})
        }
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    @Test func writingWritersAreUnaffected() async throws {
        let url = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try TranscriptWriter(appendingTo: url, lastSeq: 2)
        let canonical = try await writer.append(event(0))
        #expect(canonical.seq == 3)
        try await writer.sync()
        try await writer.close()
        #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 2, 3])
    }
}
