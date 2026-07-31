/// Coarse-grained virtualization for the macOS transcript.
///
/// A `LazyVStack` with one child per transcript row has poor height estimates for mixed Markdown,
/// tool cards, and user bubbles. It was also the source of historical bottom-anchor drift. Keeping
/// a small eager group as each lazy child gives SwiftUI a much more representative unit while
/// bounding the number of rows that participate in a viewport layout.
struct TranscriptRenderSegment: Identifiable, Equatable {
    let range: Range<Int>

    /// Ranges always start at fixed multiples of `rowsPerSegment`, so the lower bound remains
    /// stable as rows append to the live tail.
    var id: Int { range.lowerBound }
}

/// Incrementally maintains fixed row ranges. Appending a streaming row only extends the final
/// segment or adds one segment; it never re-chunks settled history.
struct TranscriptRenderSegmenter {
    /// Small transcripts keep the proven eager layout. Virtualization begins only when the
    /// off-screen hierarchy is large enough for its benefit to dominate lazy height estimation.
    static let virtualizationThreshold = 96
    /// Coarse enough for stable height estimates, small enough to cap eager work around the
    /// viewport. A segment is the unit `LazyVStack` realizes.
    static let rowsPerSegment = 12

    private(set) var rowCount = 0
    private(set) var segments: [TranscriptRenderSegment] = []

    static func shouldVirtualize(rowCount: Int) -> Bool {
        rowCount > virtualizationThreshold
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
