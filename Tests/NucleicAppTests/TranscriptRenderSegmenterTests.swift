import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Transcript render batching")
struct TranscriptRenderSegmenterTests {
    @Test func onlyLongHistoriesUseNativeVirtualization() {
        #expect(!TranscriptRenderSegmenter.shouldVirtualize(
            rowCount: TranscriptRenderSegmenter.virtualizationThreshold))
        #expect(TranscriptRenderSegmenter.shouldVirtualize(
            rowCount: TranscriptRenderSegmenter.virtualizationThreshold + 1))
    }

    @Test func renderedTailIncludesAStandaloneLogNoteAfterTheLastMessage() {
        let session = SessionID(rawValue: "tail-note")
        let items: [TranscriptItem] = [
            .assistant(id: "answer", text: "Done", partial: false),
            .event(AgentEvent(
                sessionID: session,
                seq: 42,
                at: Date(timeIntervalSince1970: 0),
                backend: .codex,
                nativeType: nil,
                kind: .note(NoteEvent(
                    text: NoteEvent.autoshipPrefix + " merged into main"))))
        ]

        let revision = TranscriptRenderRevision(
            session: session, transcriptVersion: 7, renderedItems: items)

        #expect(revision.tailItemID == "seq-42")
    }

    @Test func streamingTheSameTailStillAdvancesItsRenderRevision() {
        let items: [TranscriptItem] = [
            .assistant(id: "answer", text: "partial", partial: true)
        ]

        let first = TranscriptRenderRevision(
            session: nil, transcriptVersion: 10, renderedItems: items)
        let next = TranscriptRenderRevision(
            session: nil, transcriptVersion: 11, renderedItems: items)

        #expect(first.tailItemID == next.tailItemID)
        #expect(first != next)
    }

    @Test func aSmallTranscriptIsOneExactBatch() {
        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowCount: TranscriptRenderSegmenter.rowsPerSegment - 1)

        #expect(segments.map(\.range) == [0..<(TranscriptRenderSegmenter.rowsPerSegment - 1)])
    }

    @Test func segmentsAreContiguousAndBounded() {
        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowCount: 1_003)

        #expect(segments.first?.range.lowerBound == 0)
        #expect(segments.last?.range.upperBound == 1_003)
        #expect(segments.allSatisfy { !$0.range.isEmpty })
        #expect(segments.allSatisfy {
            $0.range.count <= TranscriptRenderSegmenter.rowsPerSegment
        })
        for pair in zip(segments, segments.dropFirst()) {
            #expect(pair.0.range.upperBound == pair.1.range.lowerBound)
        }
    }

    @Test func appendOnlyTouchesTheLiveSegment() {
        var segmenter = TranscriptRenderSegmenter()
        let initial = segmenter.update(rowCount: 30)
        let grown = segmenter.update(rowCount: 35)

        #expect(Array(grown.dropLast()) == Array(initial.dropLast()))
        #expect(grown.last?.id == initial.last?.id)
        #expect(grown.last?.range == 24..<35)
    }

    @Test func crossingABoundaryPreservesSettledSegmentIdentity() {
        var segmenter = TranscriptRenderSegmenter()
        let initial = segmenter.update(rowCount: TranscriptRenderSegmenter.rowsPerSegment)
        let grown = segmenter.update(rowCount: TranscriptRenderSegmenter.rowsPerSegment + 1)

        #expect(grown.first == initial.first)
        #expect(grown.count == 2)
        #expect(grown.last?.id == TranscriptRenderSegmenter.rowsPerSegment)
    }

    @Test func shrinkRebuildsTheRangeTableExactly() {
        var segmenter = TranscriptRenderSegmenter()
        _ = segmenter.update(rowCount: 100)
        let shrunk = segmenter.update(rowCount: 13)

        #expect(shrunk.map(\.range) == [0..<12, 12..<13])
        #expect(segmenter.rowCount == 13)
    }
}
