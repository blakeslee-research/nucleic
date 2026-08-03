import Foundation
import NucleicCore

/// Identity of the projection currently installed in the transcript view.
///
/// `renderedItems` is deliberately the post-filter/post-cleanup list. Its last id can belong to
/// prose, a tool, an autoship note, or any other visible event; consumers must never substitute a
/// "last message" cursor when deciding where the transcript ends.
struct TranscriptRenderRevision: Equatable {
    let session: SessionID?
    let transcriptVersion: Int
    /// Raw-stream head identity. Tail-first startup preview replacement prepends history; this
    /// changes even if coalescing preserves the same projected row count and endpoint ids.
    let firstEventSeq: UInt64?
    let tailItemID: String?

    init(
        session: SessionID?,
        transcriptVersion: Int,
        firstEventSeq: UInt64? = nil,
        renderedItems: [TranscriptItem]
    ) {
        self.session = session
        self.transcriptVersion = transcriptVersion
        self.firstEventSeq = firstEventSeq
        self.tailItemID = renderedItems.last?.id
    }
}

/// Stable render batches for the macOS transcript.
///
/// Short transcripts use one exact-height eager stack. Long transcripts hand these batches to a
/// native macOS `List`, whose AppKit-backed row virtualization keeps only nearby batches mounted
/// and caches their resolved heights. This is deliberately not a `LazyVStack`: that container's
/// changing off-screen height estimates moved mixed Markdown/tool histories under the pointer.
/// Small eager batches give the native list a useful reuse unit while a live-tail change only
/// rebuilds the final batch.
struct TranscriptRenderSegment: Identifiable, Equatable, Sendable {
    let range: Range<Int>

    /// The lower bound is the stable identity. Cost boundaries are deterministic; appending a live
    /// tail therefore preserves every settled segment and changes only the final boundary.
    var id: Int { range.lowerBound }

    /// Cheap vertical-length metadata available before the segment's view exists. Long-history
    /// rendering uses it to create every reserved canvas slot immediately; a persisted measured
    /// height refines the slot when one exists, while this row count supplies the cold-cache
    /// fallback without touching any `TranscriptRow`/TextKit body.
    var length: Int { range.count }
}

/// O(1)-at-the-main-thread invalidation tokens for native transcript rows.
///
/// `TranscriptCardPresentationBuilder` already derives a bounded revision for every projected item
/// off-main (including streamed prose text). Folding those per item into a per-segment token lets
/// `TranscriptTableView` update only the hosting cell whose two-row batch actually changed. The
/// former global transcript-version token reassigned every visible `NSHostingView.rootView` at
/// streaming cadence, so settled Markdown/tool rows kept diffing while the user scrolled.
struct TranscriptRenderSegmentContentRevision {
    static func make(
        segments: [TranscriptRenderSegment],
        items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations,
        lockLines: [String: [NoteLock]]
    ) -> [Int: UInt64] {
        // Lock lines are an environment lookup rather than part of TranscriptItem. They change
        // rarely, so one shared signature is simpler and safer than rediscovering which nested
        // card consumes each line; a lock transition may refresh all visible batches once.
        var lockHasher = Hasher()
        for key in lockLines.keys.sorted() {
            lockHasher.combine(key)
            for lock in lockLines[key] ?? [] {
                lockHasher.combine(lock.state.rawValue)
                lockHasher.combine(lock.paths)
            }
        }
        let lockRevision = lockHasher.finalize()

        var result: [Int: UInt64] = [:]
        result.reserveCapacity(segments.count)
        for segment in segments {
            var hasher = Hasher()
            hasher.combine(lockRevision)
            for item in items[segment.range] {
                hasher.combine(item.id)
                hasher.combine(cardPresentations.revision(for: item))
            }
            result[segment.id] = UInt64(bitPattern: Int64(hasher.finalize()))
        }
        return result
    }
}

/// Cheap content-derived cold height for a native-list segment. This is computed beside transcript
/// projection, away from the main actor, and prevents the old fixed 48pt-per-item reservation from
/// understating a multi-page assistant response by an order of magnitude. Persisted measurements
/// still win whenever available.
struct TranscriptRenderSegmentEstimate: Equatable, Sendable {
    private static let referenceWidth = 720.0
    private static let referenceCharactersPerLine = 92.0

    let fixedHeight: Double
    let wrappingHeightAtReferenceWidth: Double

    func height(contentWidth: Int) -> Double {
        let width = Double(max(240, contentWidth))
        let scale = min(2.8, max(0.72, Self.referenceWidth / width))
        return max(28, fixedHeight + wrappingHeightAtReferenceWidth * scale)
    }

    static func measure(_ items: ArraySlice<TranscriptItem>) -> Self {
        var fixed = 0.0
        var wrapping = 0.0

        func wrappedHeight(_ text: String, lineHeight: Double, maxLines: Int? = nil) -> Double {
            guard !text.isEmpty else { return lineHeight }
            var lines = 0
            for sourceLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let count = max(1, sourceLine.utf8.count)
                lines += max(1, Int(ceil(Double(count) / referenceCharactersPerLine)))
                if let maxLines, lines >= maxLines {
                    lines = maxLines
                    break
                }
            }
            return Double(max(1, lines)) * lineHeight
        }

        func markdownHeight(_ text: String) -> (fixed: Double, wrapping: Double) {
            var fixed = 0.0
            var wrapping = 0.0
            var codeLines = 0
            var inCode = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if String(line).trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    if inCode {
                        fixed += Double(max(1, codeLines)) * 20 + 16
                        codeLines = 0
                    }
                    inCode.toggle()
                } else if inCode {
                    codeLines += 1
                } else if line.isEmpty {
                    fixed += 10
                } else {
                    let count = max(1, line.utf8.count)
                    let visualLines = max(
                        1, Int(ceil(Double(count) / referenceCharactersPerLine)))
                    wrapping += Double(visualLines) * 22
                }
            }
            if inCode { fixed += Double(max(1, codeLines)) * 20 + 16 }
            return (fixed, max(22, wrapping))
        }

        for item in items {
            switch item {
            case .assistant(_, let text, _):
                let estimate = markdownHeight(text)
                fixed += estimate.fixed
                wrapping += estimate.wrapping
            case .thinking(_, let text, _):
                fixed += 18
                wrapping += wrappedHeight(text, lineHeight: 20)
            case .tool(_, _, _, _, _):
                fixed += 64
            case .toolGroup(_, _, let calls):
                fixed += 32 + Double(max(1, calls.count)) * 38
            case .thinkingTokens:
                fixed += 38
            case .event(let event):
                switch event.kind {
                case .userText(let chunk):
                    fixed += 44
                    wrapping += wrappedHeight(chunk.text, lineHeight: 21, maxLines: 12)
                case .assistantText(let chunk):
                    let estimate = markdownHeight(chunk.text)
                    fixed += estimate.fixed
                    wrapping += estimate.wrapping
                case .thinking(let chunk):
                    fixed += 18
                    wrapping += wrappedHeight(chunk.text, lineHeight: 20)
                case .fileChange:
                    fixed += 64
                case .error(let error):
                    fixed += 26
                    wrapping += wrappedHeight(error.message, lineHeight: 18, maxLines: 3)
                case .note(let note):
                    fixed += 20
                    wrapping += wrappedHeight(note.text, lineHeight: 18, maxLines: 3)
                default:
                    fixed += 38
                }
            }
        }
        return Self(fixedHeight: fixed, wrappingHeightAtReferenceWidth: wrapping)
    }
}

/// Deterministic, off-main estimate of the SwiftUI/TextKit work represented by a projection.
///
/// Top-level row count remains a useful signal, but it misses the two pathological shapes P4 is
/// aimed at: one logical row containing hundreds of tool calls/descendants, and a short history
/// containing a very large Markdown document. The score intentionally uses only already-projected
/// values and bounded presentation metadata. It never materializes a tool result or constructs a
/// collapsed descendant's body.
struct TranscriptRenderCost: Equatable, Sendable {
    enum MarkdownCacheState: String, Equatable, Sendable {
        case cold
        case warm
    }

    /// Existing histories above this row count retain the native-list path regardless of score.
    static let rowCountThreshold = 96
    /// Aggregate score at which many moderately complex rows benefit from native recycling.
    static let virtualizationWeightThreshold = 240
    /// A row at this score is expensive enough to virtualize and occupy a segment by itself.
    static let expensiveRowWeightThreshold = 40

    let topLevelRowCount: Int
    let totalWeight: Int
    let maximumRowWeight: Int
    let rowWeights: [Int]
    let markdownBytes: Int
    let markdownBlockCount: Int
    let toolGroupCallCount: Int
    let orchestrationWorkerCount: Int
    let nestedDescendantCount: Int
    let maximumNestedDepth: Int
    let specialCardWeight: Int
    let coldPresentationCount: Int
    let markdownCacheState: MarkdownCacheState

    static let empty = Self(
        topLevelRowCount: 0,
        totalWeight: 0,
        maximumRowWeight: 0,
        rowWeights: [],
        markdownBytes: 0,
        markdownBlockCount: 0,
        toolGroupCallCount: 0,
        orchestrationWorkerCount: 0,
        nestedDescendantCount: 0,
        maximumNestedDepth: 0,
        specialCardWeight: 0,
        coldPresentationCount: 0,
        markdownCacheState: .cold)

    var shouldVirtualize: Bool {
        topLevelRowCount > Self.rowCountThreshold
            || totalWeight >= Self.virtualizationWeightThreshold
            || maximumRowWeight >= Self.expensiveRowWeightThreshold
    }

    static func measure(
        _ items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations,
        markdownCacheState: MarkdownCacheState
    ) -> Self {
        var markdownBytes = 0
        var markdownBlocks = 0
        var groupCalls = 0
        var orchestrationWorkers = 0
        var descendantCount = 0
        var maximumDepth = 0
        var specialWeight = 0
        var coldPresentations = 0
        var rowWeights: [Int] = []
        rowWeights.reserveCapacity(items.count)

        func units(_ count: Int, per divisor: Int) -> Int {
            guard count > 0 else { return 0 }
            return (count - 1) / divisor + 1
        }

        /// Counts visible Markdown structure without invoking the renderer's parser. Paragraphs,
        /// fences, headings, list items, quotes, and table rows all add independently to layout.
        func isOrderedListLine(_ line: String) -> Bool {
            var index = line.startIndex
            var sawDigit = false
            while index < line.endIndex, line[index].isNumber {
                sawDigit = true
                index = line.index(after: index)
            }
            guard sawDigit, index < line.endIndex,
                  line[index] == "." || line[index] == ")"
            else { return false }
            index = line.index(after: index)
            return index < line.endIndex && line[index].isWhitespace
        }

        func markdownShape(_ text: String) -> (bytes: Int, blocks: Int) {
            let bytes = text.utf8.count
            guard bytes > 0 else { return (0, 0) }
            var blocks = 0
            var followsBlank = true
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else {
                    followsBlank = true
                    continue
                }
                let first = line.first
                let structural = line.hasPrefix("```")
                    || line.hasPrefix("~~~")
                    || first == "#"
                    || first == ">"
                    || line.hasPrefix("- ")
                    || line.hasPrefix("* ")
                    || line.hasPrefix("+ ")
                    || line.contains("|")
                    || isOrderedListLine(line)
                if followsBlank || structural { blocks += 1 }
                followsBlank = false
            }
            return (bytes, max(1, blocks))
        }

        func markdownWeight(_ text: String) -> Int {
            let shape = markdownShape(text)
            markdownBytes += shape.bytes
            markdownBlocks += shape.blocks
            guard shape.bytes > 0 else { return 0 }
            // Every document has a small fixed parse/layout cost. Bytes and rich block structure
            // then scale it. A cold document pays an additional half-score for cache misses.
            let base = 1
                + shape.bytes / 2_048
                + max(0, shape.blocks - 1) / 4
            return markdownCacheState == .cold ? base + max(1, base / 2) : base
        }

        func planWorkerCount(_ presentation: ToolCardPresentation?) -> Int {
            presentation?.delegatedPlan?.batches?.reduce(into: 0) {
                $0 += $1.workers.count
            } ?? 0
        }

        struct NestedShape {
            var count = 0
            var maximumDepth = 0
            var orchestrationWorkers = 0
        }

        func nestedShape(_ nestedItems: [TranscriptItem], depth: Int) -> NestedShape {
            var shape = NestedShape()
            for item in nestedItems {
                shape.count += 1
                shape.maximumDepth = max(shape.maximumDepth, depth)
                switch item {
                case .tool(_, let call, _, _, let children):
                    shape.orchestrationWorkers += planWorkerCount(
                        cardPresentations.tools[call.toolCallID])
                    let child = nestedShape(children, depth: depth + 1)
                    shape.count += child.count
                    shape.maximumDepth = max(shape.maximumDepth, child.maximumDepth)
                    shape.orchestrationWorkers += child.orchestrationWorkers
                case .toolGroup(let id, _, let calls):
                    if cardPresentations.groups[id]?.kind == .orchestration {
                        shape.orchestrationWorkers += calls.count
                    } else if cardPresentations.groups[id]?.kind == .delegatedPlans {
                        for entry in calls {
                            shape.orchestrationWorkers += planWorkerCount(
                                cardPresentations.tools[entry.call.toolCallID])
                        }
                    }
                    for entry in calls {
                        let child = nestedShape(entry.children, depth: depth + 1)
                        shape.count += child.count
                        shape.maximumDepth = max(shape.maximumDepth, child.maximumDepth)
                        shape.orchestrationWorkers += child.orchestrationWorkers
                    }
                case .assistant, .event, .thinking, .thinkingTokens:
                    break
                }
            }
            return shape
        }

        func addNested(_ shape: NestedShape, to weight: inout Int) {
            descendantCount += shape.count
            maximumDepth = max(maximumDepth, shape.maximumDepth)
            orchestrationWorkers += shape.orchestrationWorkers
            weight += units(shape.count, per: 8)
                + max(0, shape.maximumDepth) * 2
                + units(shape.orchestrationWorkers, per: 4)
        }

        for item in items {
            var weight = 1 // Every top-level SwiftUI row participates in diff and layout.
            switch item {
            case .assistant(_, let text, _):
                weight += markdownWeight(text)

            case .tool(_, let call, _, _, let children):
                let presentation = cardPresentations.tools[call.toolCallID]
                let cardWeight = presentation?.renderWeight ?? 1
                specialWeight += max(0, cardWeight - 1)
                weight += cardWeight
                if cardPresentations.coldToolIDs.contains(call.toolCallID) {
                    coldPresentations += 1
                    weight += 1
                }
                for markdown in presentation?.alwaysVisibleMarkdown ?? [] {
                    weight += markdownWeight(markdown)
                }
                let workerCount = planWorkerCount(presentation)
                orchestrationWorkers += workerCount
                weight += units(workerCount, per: 2)
                addNested(nestedShape(children, depth: 1), to: &weight)

            case .toolGroup(let id, _, let calls):
                let group = cardPresentations.groups[id]
                groupCalls += calls.count
                weight += units(calls.count, per: 8)
                if cardPresentations.coldGroupIDs.contains(id) {
                    coldPresentations += 1
                    weight += 1
                }

                var coldCalls = 0
                var groupSpecialWeight = 0
                var workerCount = 0
                for entry in calls {
                    let presentation = cardPresentations.tools[entry.call.toolCallID]
                    let cardWeight = presentation?.renderWeight ?? 1
                    groupSpecialWeight += max(0, cardWeight - 1)
                    if cardPresentations.coldToolIDs.contains(entry.call.toolCallID) {
                        coldCalls += 1
                    }
                    if group?.kind == .delegatedPlans {
                        workerCount += planWorkerCount(presentation)
                    }
                    let shape = nestedShape(entry.children, depth: 1)
                    addNested(shape, to: &weight)
                }
                specialWeight += groupSpecialWeight
                coldPresentations += coldCalls
                // Collapsed generic groups do not instantiate every specialized child card, so
                // both presentation-kind and cache-miss contributions are deliberately bounded.
                weight += units(groupSpecialWeight, per: 8)
                    + units(coldCalls, per: 4)

                switch group?.kind {
                case .orchestration:
                    workerCount = calls.count
                    weight += 6 + units(workerCount, per: 2)
                case .delegatedPlans:
                    weight += 8 + units(workerCount, per: 2)
                case .generic, .none:
                    weight += 2
                }
                orchestrationWorkers += workerCount

                // Delegated-plan groups render their member cards directly. Generic groups keep
                // member cards behind disclosure, so their plan/git Markdown stays cold until it
                // is actually revealed.
                if group?.kind == .delegatedPlans {
                    for entry in calls {
                        for markdown in cardPresentations.tools[entry.call.toolCallID]?
                            .alwaysVisibleMarkdown ?? []
                        {
                            weight += markdownWeight(markdown)
                        }
                    }
                }

            case .thinking(_, let text, _):
                weight += min(8, 1 + text.utf8.count / 2_048)

            case .thinkingTokens:
                weight += 1

            case .event(let event):
                switch event.kind {
                case .assistantText(let chunk):
                    weight += markdownWeight(chunk.text)
                case .fileChange:
                    specialWeight += 2
                    weight += 3
                default:
                    weight += 1
                }
            }
            rowWeights.append(weight)
        }

        return Self(
            topLevelRowCount: items.count,
            totalWeight: rowWeights.reduce(0, +),
            maximumRowWeight: rowWeights.max() ?? 0,
            rowWeights: rowWeights,
            markdownBytes: markdownBytes,
            markdownBlockCount: markdownBlocks,
            toolGroupCallCount: groupCalls,
            orchestrationWorkerCount: orchestrationWorkers,
            nestedDescendantCount: descendantCount,
            maximumNestedDepth: maximumDepth,
            specialCardWeight: specialWeight,
            coldPresentationCount: coldPresentations,
            markdownCacheState: markdownCacheState)
    }
}

/// Incremental owner for render-cost records. `TranscriptProjectionWorker` keeps one instance next
/// to its incremental projector and card-presentation builder, so a live-tail revision only scans
/// the changed row's Markdown/nested shape. Stable rows reuse their complete metrics by the same
/// lightweight presentation revision SwiftUI diffing consumes.
struct TranscriptRenderCostBuilder {
    private struct RowKey: Hashable {
        let id: String
        let revision: UInt64
        let markdownCacheState: TranscriptRenderCost.MarkdownCacheState
        let coldPresentationSignature: Int
    }

    private var cache: [RowKey: TranscriptRenderCost] = [:]

    mutating func update(
        items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations,
        markdownCacheState: TranscriptRenderCost.MarkdownCacheState
    ) -> TranscriptRenderCost {
        var liveKeys = Set<RowKey>()
        liveKeys.reserveCapacity(items.count)
        var rowWeights: [Int] = []
        rowWeights.reserveCapacity(items.count)
        var totalWeight = 0
        var maximumRowWeight = 0
        var markdownBytes = 0
        var markdownBlocks = 0
        var groupCalls = 0
        var orchestrationWorkers = 0
        var descendants = 0
        var maximumDepth = 0
        var specialWeight = 0
        var coldPresentations = 0

        for item in items {
            let key = RowKey(
                id: item.id,
                revision: cardPresentations.revision(for: item),
                markdownCacheState: markdownCacheState,
                coldPresentationSignature: coldPresentationSignature(
                    for: item, cardPresentations: cardPresentations))
            liveKeys.insert(key)
            let record: TranscriptRenderCost
            if let cached = cache[key] {
                record = cached
            } else {
                record = TranscriptRenderCost.measure(
                    [item],
                    cardPresentations: cardPresentations,
                    markdownCacheState: markdownCacheState)
                cache[key] = record
            }

            let rowWeight = record.rowWeights.first ?? 1
            rowWeights.append(rowWeight)
            totalWeight += rowWeight
            maximumRowWeight = max(maximumRowWeight, rowWeight)
            markdownBytes += record.markdownBytes
            markdownBlocks += record.markdownBlockCount
            groupCalls += record.toolGroupCallCount
            orchestrationWorkers += record.orchestrationWorkerCount
            descendants += record.nestedDescendantCount
            maximumDepth = max(maximumDepth, record.maximumNestedDepth)
            specialWeight += record.specialCardWeight
            coldPresentations += record.coldPresentationCount
        }

        cache = cache.filter { liveKeys.contains($0.key) }
        return TranscriptRenderCost(
            topLevelRowCount: items.count,
            totalWeight: totalWeight,
            maximumRowWeight: maximumRowWeight,
            rowWeights: rowWeights,
            markdownBytes: markdownBytes,
            markdownBlockCount: markdownBlocks,
            toolGroupCallCount: groupCalls,
            orchestrationWorkerCount: orchestrationWorkers,
            nestedDescendantCount: descendants,
            maximumNestedDepth: maximumDepth,
            specialCardWeight: specialWeight,
            coldPresentationCount: coldPresentations,
            markdownCacheState: markdownCacheState)
    }

    private func coldPresentationSignature(
        for item: TranscriptItem,
        cardPresentations: TranscriptCardPresentations
    ) -> Int {
        switch item {
        case .tool(_, let call, _, _, _):
            return cardPresentations.coldToolIDs.contains(call.toolCallID) ? 1 : 0
        case .toolGroup(let id, _, let calls):
            let groupIsCold = cardPresentations.coldGroupIDs.contains(id)
            guard groupIsCold || !cardPresentations.coldToolIDs.isEmpty else { return 0 }
            let coldCalls = calls.lazy.filter {
                cardPresentations.coldToolIDs.contains($0.call.toolCallID)
            }.count
            return coldCalls * 2 + (groupIsCold ? 1 : 0)
        case .assistant, .event, .thinking, .thinkingTokens:
            return 0
        }
    }
}

/// Bounded page geometry for activity nested inside one transcript row. A page replaces the prior
/// one rather than accumulating rows, so expanded activity has an independent O(page size) mount
/// bound even while its parent native-list segment remains visible.
struct TranscriptNestedActivityPage: Equatable, Sendable {
    static let itemLimit = 40

    let index: Int
    let count: Int
    let range: Range<Int>

    static func resolve(index requestedIndex: Int, itemCount: Int) -> Self {
        let count = max(0, (max(0, itemCount) + itemLimit - 1) / itemLimit)
        let index = min(max(0, requestedIndex), max(0, count - 1))
        let lower = min(max(0, itemCount), index * itemLimit)
        let upper = min(max(0, itemCount), lower + itemLimit)
        return Self(index: index, count: count, range: lower..<upper)
    }
}

/// Maintains deterministic cost-aware row ranges. Stable row weights reproduce the same boundaries;
/// a changed live row can split only the segment containing it, while settled expensive rows remain
/// isolated from their neighbors.
struct TranscriptRenderSegmenter {
    static let virtualizationThreshold = TranscriptRenderCost.rowCountThreshold
    /// Keep hydration work small enough to land within a frame even when a row contains Markdown
    /// or a tool card. Six-row batches made one unlucky segment a multi-second unit on massive
    /// histories; two rows retain useful native-list reuse while bounding each promotion tightly.
    static let rowsPerSegment = 2
    private(set) var rowCount = 0
    private(set) var segments: [TranscriptRenderSegment] = []
    private(set) var rowWeights: [Int] = []

    static func shouldVirtualize(renderCost: TranscriptRenderCost) -> Bool {
        renderCost.shouldVirtualize
    }

    /// Every render segment participates in progressive preparation, newest first. Native `List`
    /// still decides which prepared bodies are mounted, so covering the whole order does not
    /// eagerly instantiate off-screen SwiftUI/TextKit trees.
    static func hydrationOrder(
        _ segments: [TranscriptRenderSegment]
    ) -> [TranscriptRenderSegment] {
        Array(segments.reversed())
    }

    mutating func update(rowWeights requestedWeights: [Int]) -> [TranscriptRenderSegment] {
        let normalized = requestedWeights.map { max(1, $0) }
        guard normalized != rowWeights else { return segments }
        rowWeights = normalized
        rowCount = normalized.count
        segments = Self.makeSegments(rowWeights: normalized)
        return segments
    }

    /// Row-count-only compatibility seam for callers/tests that have no content shape. Production
    /// projection always calls the weighted overload above.
    mutating func update(rowCount requestedCount: Int) -> [TranscriptRenderSegment] {
        update(rowWeights: Array(repeating: 1, count: max(0, requestedCount)))
    }

    private static func makeSegments(rowWeights: [Int]) -> [TranscriptRenderSegment] {
        guard !rowWeights.isEmpty else { return [] }
        var result: [TranscriptRenderSegment] = []
        result.reserveCapacity((rowWeights.count + rowsPerSegment - 1) / rowsPerSegment)
        var start = 0
        while start < rowWeights.count {
            let firstIsExpensive = rowWeights[start]
                >= TranscriptRenderCost.expensiveRowWeightThreshold
            var end = start + 1
            if !firstIsExpensive, end < rowWeights.count,
               rowWeights[end] < TranscriptRenderCost.expensiveRowWeightThreshold
            {
                end = min(rowWeights.count, start + rowsPerSegment)
            }
            result.append(TranscriptRenderSegment(range: start..<end))
            start = end
        }
        return result
    }
}
