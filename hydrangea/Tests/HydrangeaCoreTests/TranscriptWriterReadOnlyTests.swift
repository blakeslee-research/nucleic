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

}
