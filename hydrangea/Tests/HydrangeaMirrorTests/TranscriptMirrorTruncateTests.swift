import Foundation
import Testing
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import HydrangeaCore
@testable import HydrangeaMirror

/// Incident S1, D11: `TranscriptMirrorStore.truncate` used to recreate the mirror file in place; a
/// failure partway left a mirror with a header and part of its events. It now streams the retained
/// byte prefix into a staged file and renames it over the mirror.
@Suite("Mirror truncate — atomic")
struct TranscriptMirrorTruncateTests {
    private typealias Fault = DurableFileReplace.FaultPoint
    private let sid = SessionID(rawValue: "mirror-truncate")

    private func event(_ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "hi \(seq)", isPartial: false)))
    }

    private func header(epoch: UInt64? = nil) -> SessionHeader {
        SessionHeader(
            sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000), revertEpoch: epoch)
    }

    private func root() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-truncate-\(UUID().uuidString)")
    }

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

    @Test func keepsTheRetainedBytesVerbatim() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        try await store.writeFull(
            sid, sourceDeviceID: "devA", header: header(), events: (1...5).map { event(UInt64($0)) })
        let url = try #require(await store.url(sid))
        let original = try Data(contentsOf: url)

        let held = try await store.truncate(sid, throughSeq: 3)

        #expect(held == 3)
        #expect(try Data(contentsOf: url) == prefix(original, lines: 4))
        #expect(await store.heldSeq(sid) == 3)
    }

    @Test func anEpochStampWithNothingToDropRewritesOnlyLineZero() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        try await store.writeFull(
            sid, sourceDeviceID: "devA", header: header(epoch: 1),
            events: (1...3).map { event(UInt64($0)) })
        let url = try #require(await store.url(sid))
        let original = try Data(contentsOf: url)

        let held = try await store.truncate(sid, throughSeq: 3, revertEpoch: 2)

        #expect(held == 3)
        #expect(await store.heldEpoch(sid) == 2)
        let after = try Data(contentsOf: url)
        let tail = { (data: Data) in data.suffix(from: data.index(after: data.firstIndex(of: 0x0A)!)) }
        #expect(tail(after) == tail(original))
        #expect(try TranscriptReader(url: url).readHeader().revertEpoch == 2)
    }

    @Test func aFailureAtAnyPointLeavesTheMirrorAsItWasOrAsItWillBe() async throws {
        for point in [Fault.afterStage, .afterFsync, .afterRename] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = TranscriptMirrorStore(root: root)
            try await store.writeFull(
                sid, sourceDeviceID: "devA", header: header(),
                events: (1...5).map { event(UInt64($0)) })
            let url = try #require(await store.url(sid))
            let original = try Data(contentsOf: url)
            let retained = prefix(original, lines: 3)

            var thrown: (any Error)?
            var held: UInt64?
            do {
                held = try await DurableFileReplace.$faultHook.withValue(fail(at: point)) {
                    try await store.truncate(sid, throughSeq: 2)
                }
            } catch {
                thrown = error
            }

            let bytes = try Data(contentsOf: url)
            #expect(bytes == original || bytes == retained, "\(point): neither old nor new bytes")
            if point == .afterRename {
                // The rename landed: the mirror is truncated and the store agrees.
                #expect(thrown == nil && held == 2, "\(point)")
                #expect(bytes == retained, "\(point)")
                #expect(await store.heldSeq(sid) == 2, "\(point)")
            } else {
                // ENOSPC while staging: the original mirror is intact and still indexed as held.
                #expect(thrown != nil, "\(point)")
                #expect(bytes == original, "\(point)")
                #expect(await store.heldSeq(sid) == 5, "\(point)")
            }
            let siblings = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            #expect(siblings == ["transcript.jsonl"], "\(point): \(siblings)")

            // A cold store reads back a self-consistent mirror either way.
            let cold = TranscriptMirrorStore(root: root)
            #expect(await cold.heldSeq(sid) == (point == .afterRename ? 2 : 5), "\(point)")
        }
    }
}
