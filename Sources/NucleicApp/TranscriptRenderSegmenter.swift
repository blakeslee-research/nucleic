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

    /// Ranges always start at fixed multiples of `rowsPerSegment`, so the lower bound remains
    /// stable as rows append to the live tail.
    var id: Int { range.lowerBound }

    /// Cheap vertical-length metadata available before the segment's view exists. Long-history
    /// rendering uses it to create every reserved canvas slot immediately; a persisted measured
    /// height refines the slot when one exists, while this row count supplies the cold-cache
    /// fallback without touching any `TranscriptRow`/TextKit body.
    var length: Int { range.count }
}

/// Incrementally maintains fixed row ranges. Appending a streaming row only extends the final
/// segment or adds one segment; it never re-chunks settled history.
struct TranscriptRenderSegmenter {
    /// Below this size the eager hierarchy is cheap and retains perfectly exact initial geometry.
    /// Beyond it, removing off-screen SwiftUI/TextKit trees dominates the small cost of native
    /// list row virtualization.
    static let virtualizationThreshold = 96
    /// Keep hydration work small enough to land within a frame even when a row contains Markdown
    /// or a tool card. Six-row batches made one unlucky segment a multi-second unit on massive
    /// histories; two rows retain useful native-list reuse while bounding each promotion tightly.
    static let rowsPerSegment = 2
    private(set) var rowCount = 0
    private(set) var segments: [TranscriptRenderSegment] = []

    static func shouldVirtualize(rowCount: Int) -> Bool {
        rowCount > virtualizationThreshold
    }

    /// Every render segment participates in progressive preparation, newest first. Native `List`
    /// still decides which prepared bodies are mounted, so covering the whole order does not
    /// eagerly instantiate off-screen SwiftUI/TextKit trees.
    static func hydrationOrder(
        _ segments: [TranscriptRenderSegment]
    ) -> [TranscriptRenderSegment] {
        Array(segments.reversed())
    }

    mutating func update(rowCount requestedCount: Int) -> [TranscriptRenderSegment] {
        let newCount = max(0, requestedCount)
        guard newCount != rowCount else { return segments }

        if newCount < rowCount {
            // Revert, filter change, or transcript replacement: rebuild the cheap range table.
            segments = Self.makeSegments(rowCount: newCount)
        } else {
            var cursor = rowCount
            if let lastIndex = segments.indices.last,
               segments[lastIndex].range.count < Self.rowsPerSegment {
                let start = segments[lastIndex].range.lowerBound
                let end = min(newCount, start + Self.rowsPerSegment)
                segments[lastIndex] = TranscriptRenderSegment(range: start..<end)
                cursor = end
            }
            while cursor < newCount {
                let end = min(newCount, cursor + Self.rowsPerSegment)
                segments.append(TranscriptRenderSegment(range: cursor..<end))
                cursor = end
            }
        }

        rowCount = newCount
        return segments
    }

    private static func makeSegments(rowCount: Int) -> [TranscriptRenderSegment] {
        guard rowCount > 0 else { return [] }
        return stride(from: 0, to: rowCount, by: rowsPerSegment).map { start in
            TranscriptRenderSegment(range: start..<min(rowCount, start + rowsPerSegment))
        }
    }
}
