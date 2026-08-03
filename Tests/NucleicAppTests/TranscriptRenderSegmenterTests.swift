import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Transcript render batching")
struct TranscriptRenderSegmenterTests {
    @Test func onlyLongHistoriesUseNativeVirtualization() {
        func cost(rowCount: Int) -> TranscriptRenderCost {
            let session = SessionID(rawValue: "cost-threshold")
            let items: [TranscriptItem] = (0..<rowCount).map { index in
                .event(AgentEvent(
                    sessionID: session,
                    seq: UInt64(index + 1),
                    at: Date(timeIntervalSince1970: 0),
                    backend: .codex,
                    nativeType: nil,
                    kind: .note(NoteEvent(text: "note"))))
            }
            return TranscriptRenderCost.measure(
                items, cardPresentations: .empty, markdownCacheState: .warm)
        }

        #expect(!TranscriptRenderSegmenter.shouldVirtualize(
            renderCost: cost(rowCount: TranscriptRenderSegmenter.virtualizationThreshold)))
        #expect(TranscriptRenderSegmenter.shouldVirtualize(
            renderCost: cost(rowCount: TranscriptRenderSegmenter.virtualizationThreshold + 1)))
    }

    @Test func oneHugeToolGroupVirtualizesAShortTranscript() {
        let entries: [ToolEntry] = (0..<900).map { index in
            let call = ToolCall(
                toolCallID: "call-\(index)", name: "Read",
                input: ["file_path": .string("file-\(index)")])
            return (call: call, result: nil, finished: true, children: [])
        }
        let items: [TranscriptItem] = [
            .toolGroup(id: "huge", signature: 1, calls: entries),
        ]

        let cost = TranscriptRenderCost.measure(
            items, cardPresentations: .empty, markdownCacheState: .warm)

        #expect(cost.topLevelRowCount == 1)
        #expect(cost.toolGroupCallCount == 900)
        #expect(cost.maximumRowWeight >= TranscriptRenderCost.expensiveRowWeightThreshold)
        #expect(cost.shouldVirtualize)
    }

    @Test func coldMarkdownAndPresentationStateContributeToRenderWeight() {
        let markdown = Array(repeating: "- structured Markdown block", count: 80)
            .joined(separator: "\n")
        let item = TranscriptItem.assistant(id: "markdown", text: markdown, partial: false)
        let cold = TranscriptRenderCost.measure(
            [item], cardPresentations: .empty, markdownCacheState: .cold)
        let warm = TranscriptRenderCost.measure(
            [item], cardPresentations: .empty, markdownCacheState: .warm)

        #expect(cold.markdownBytes == markdown.utf8.count)
        #expect(cold.markdownBlockCount >= 80)
        #expect(cold.totalWeight > warm.totalWeight)
    }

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

    @Test func expensiveRowsOccupyTheirOwnNativeSegments() {
        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowWeights: [1, 45, 52, 1, 1])

        #expect(segments.map(\.range) == [0..<1, 1..<2, 2..<3, 3..<5])
    }

    @Test func nestedActivityPagesNeverAccumulateMoreThanTheBound() {
        let first = TranscriptNestedActivityPage.resolve(index: 0, itemCount: 105)
        let middle = TranscriptNestedActivityPage.resolve(index: 1, itemCount: 105)
        let clamped = TranscriptNestedActivityPage.resolve(index: 99, itemCount: 105)

        #expect(first.range == 0..<40)
        #expect(middle.range == 40..<80)
        #expect(clamped.index == 2)
        #expect(clamped.range == 80..<105)
        #expect([first, middle, clamped].allSatisfy {
            $0.range.count <= TranscriptNestedActivityPage.itemLimit
        })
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

    @Test func renderBatchesUseTwoRows() {
        #expect(TranscriptRenderSegmenter.rowsPerSegment == 2)

        var segmenter = TranscriptRenderSegmenter()
        let segments = segmenter.update(rowCount: 5)
        #expect(segments.map(\.length) == [2, 2, 1])
    }

    @Test func hydrationStartsAtTheNewestChunkAndWalksUpward() {
        var segmenter = TranscriptRenderSegmenter()
        let chronological = segmenter.update(rowCount: 14)
        let hydration = TranscriptRenderSegmenter.hydrationOrder(chronological)

        #expect(hydration.map(\.range) == [
            12..<14, 10..<12, 8..<10, 6..<8, 4..<6, 2..<4, 0..<2,
        ])
    }

    @Test func progressiveHydrationEventuallyIncludesEveryChunk() {
        var segmenter = TranscriptRenderSegmenter()
        let chronological = segmenter.update(
            rowCount: TranscriptRenderSegmenter.rowsPerSegment * 5 + 2)
        let hydration = TranscriptRenderSegmenter.hydrationOrder(chronological)

        #expect(hydration.map(\.range) == [
            10..<12, 8..<10, 6..<8, 4..<6, 2..<4, 0..<2,
        ])
    }

    @Test func coldHeightEstimateTracksLongProseBeforeItMounts() {
        let text = Array(repeating: "A long transcript line with enough words to wrap.", count: 180)
            .joined(separator: " ")
        let items: [TranscriptItem] = [
            .assistant(id: "long", text: text, partial: false)
        ]
        let estimate = TranscriptRenderSegmentEstimate.measure(items[...])

        let wide = estimate.height(contentWidth: 720)
        let narrow = estimate.height(contentWidth: 360)
        #expect(wide > 1_000)
        #expect(narrow > wide * 1.7)
    }

    @Test func projectionWorkerReplacesATailPreviewWithCompleteHistory() async throws {
        let session = SessionID(rawValue: "projection-preview")
        let full = (1...11).map { seq in
            AgentEvent(
                sessionID: session,
                seq: UInt64(seq),
                at: Date(timeIntervalSince1970: TimeInterval(seq)),
                backend: .codex,
                nativeType: nil,
                kind: .note(NoteEvent(text: "event \(seq)")))
        }
        let worker = TranscriptProjectionWorker()

        let previewResult = await worker.update(
            events: Array(full.suffix(3)), worktreeRoot: nil,
            projectRoot: nil,
            showDebug: true, showLock: true)
        let completeResult = await worker.update(
            events: full, worktreeRoot: nil,
            projectRoot: nil,
            showDebug: true, showLock: true)
        let preview = try #require(previewResult)
        let complete = try #require(completeResult)
        let expected = TranscriptProjection.items(full, worktreeRoot: nil)

        #expect(preview.items.map(\.id) == ["seq-9", "seq-10", "seq-11"])
        #expect(complete.items == expected.items)
        #expect(complete.lockLines == expected.lockLines)
        #expect(complete.segments.flatMap { Array($0.range) } == Array(full.indices))
    }

    @Test func projectionWorkerDropsASupersededQueuedRevision() async {
        let worker = TranscriptProjectionWorker()
        let superseded = Task {
            await Task.yield()
            return await worker.update(
                events: [], worktreeRoot: nil, projectRoot: nil,
                showDebug: true, showLock: true)
        }
        superseded.cancel()

        #expect(await superseded.value == nil)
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
        let initialCount = TranscriptRenderSegmenter.rowsPerSegment * 5 + 1
        let grownCount = initialCount + 1
        let initial = segmenter.update(rowCount: initialCount)
        let grown = segmenter.update(rowCount: grownCount)

        #expect(Array(grown.dropLast()) == Array(initial.dropLast()))
        #expect(grown.last?.id == initial.last?.id)
        #expect(grown.last?.range == (TranscriptRenderSegmenter.rowsPerSegment * 5)..<grownCount)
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
