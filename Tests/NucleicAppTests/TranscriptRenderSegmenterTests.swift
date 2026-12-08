import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Transcript render batching")
struct TranscriptRenderSegmenterTests {

    @Test func incrementalCostBuilderUpdatesAChangedTailRevision() {
        let settled = TranscriptItem.assistant(
            id: "settled", text: "A settled response.", partial: false)
        let firstTail = TranscriptItem.assistant(
            id: "tail", text: "Short tail", partial: true)
        let expandedTail = TranscriptItem.assistant(
            id: "tail",
            text: Array(repeating: "- streamed block", count: 120).joined(separator: "\n"),
            partial: true)
        let firstPresentations = TranscriptCardPresentations(
            tools: [:], groups: [:],
            nodeRevisions: [settled.id: 1, firstTail.id: 2],
            coldToolIDs: [], coldGroupIDs: [])
        let nextPresentations = TranscriptCardPresentations(
            tools: [:], groups: [:],
            nodeRevisions: [settled.id: 1, expandedTail.id: 3],
            coldToolIDs: [], coldGroupIDs: [])
        var builder = TranscriptRenderCostBuilder()

        let first = builder.update(
            items: [settled, firstTail], cardPresentations: firstPresentations,
            markdownCacheState: .cold)
        let next = builder.update(
            items: [settled, expandedTail], cardPresentations: nextPresentations,
            markdownCacheState: .cold)

        #expect(first.rowWeights[0] == next.rowWeights[0])
        #expect(next.rowWeights[1] > first.rowWeights[1])
        #expect(next.totalWeight > first.totalWeight)
    }

    @Test func streamingTailChangesOnlyItsNativeCellRevision() throws {
        let settled: [TranscriptItem] = [
            .assistant(id: "one", text: "settled one", partial: false),
            .assistant(id: "two", text: "settled two", partial: false),
        ]
        let firstTail = TranscriptItem.assistant(
            id: "tail", text: "partial", partial: true)
        let nextTail = TranscriptItem.assistant(
            id: "tail", text: "partial response grew", partial: true)
        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowCount: 3)
        let firstItems = settled + [firstTail]
        let nextItems = settled + [nextTail]
        let firstPresentations = TranscriptCardPresentations(
            tools: [:], groups: [:],
            nodeRevisions: ["assist-one": 1, "assist-two": 2, "assist-tail": 3],
            coldToolIDs: [], coldGroupIDs: [])
        let nextPresentations = TranscriptCardPresentations(
            tools: [:], groups: [:],
            nodeRevisions: ["assist-one": 1, "assist-two": 2, "assist-tail": 4],
            coldToolIDs: [], coldGroupIDs: [])

        let first = TranscriptRenderSegmentContentRevision.make(
            segments: segments, items: firstItems,
            cardPresentations: firstPresentations, lockLines: [:])
        let next = TranscriptRenderSegmentContentRevision.make(
            segments: segments, items: nextItems,
            cardPresentations: nextPresentations, lockLines: [:])

        let settledSegment = try #require(segments.first)
        let tailSegment = try #require(segments.last)
        #expect(first[settledSegment.id] == next[settledSegment.id])
        #expect(first[tailSegment.id] != next[tailSegment.id])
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
