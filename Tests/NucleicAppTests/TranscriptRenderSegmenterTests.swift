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

    @Test func renderBatchesUseSixRows() {
        #expect(TranscriptRenderSegmenter.rowsPerSegment == 6)

        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowCount: 14)
        #expect(segments.map(\.length) == [6, 6, 2])
    }

    @Test func hydrationStartsAtTheNewestChunkAndWalksUpward() {
        var segmenter = TranscriptRenderSegmenter()
        let chronological = segmenter.update(rowCount: 14)
        let hydration = TranscriptRenderSegmenter.initialHydration(chronological)

        #expect(hydration.map(\.range) == [12..<14, 6..<12, 0..<6])
    }

    @Test func automaticHydrationIsBoundedToTheVisibleTail() {
        var segmenter = TranscriptRenderSegmenter()
        let chronological = segmenter.update(
            rowCount: TranscriptRenderSegmenter.rowsPerSegment * 5 + 2)
        let hydration = TranscriptRenderSegmenter.initialHydration(chronological)

        #expect(TranscriptRenderSegmenter.initialHydrationSegmentCount == 3)
        #expect(hydration.map(\.range) == [
            30..<32,
            24..<30,
            18..<24,
        ])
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
        let initialCount = TranscriptRenderSegmenter.rowsPerSegment * 5 + 2
        let grownCount = initialCount + 3
        let initial = segmenter.update(rowCount: initialCount)
        let grown = segmenter.update(rowCount: grownCount)

        #expect(Array(grown.dropLast()) == Array(initial.dropLast()))
        #expect(grown.last?.id == initial.last?.id)
        #expect(grown.last?.range == (TranscriptRenderSegmenter.rowsPerSegment * 5)..<grownCount)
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
        let tailCount = TranscriptRenderSegmenter.rowsPerSegment + 1
        let shrunk = segmenter.update(rowCount: tailCount)

        #expect(shrunk.map(\.range) == [
            0..<TranscriptRenderSegmenter.rowsPerSegment,
            TranscriptRenderSegmenter.rowsPerSegment..<tailCount,
        ])
        #expect(segmenter.rowCount == tailCount)
    }
}
