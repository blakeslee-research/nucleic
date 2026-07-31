import NucleicCore

/// Identity of the projection currently installed in the transcript view.
///
/// `renderedItems` is deliberately the post-filter/post-cleanup list. Its last id can belong to
/// prose, a tool, an autoship note, or any other visible event; consumers must never substitute a
/// "last message" cursor when deciding where the transcript ends.
struct TranscriptRenderRevision: Equatable {
    let session: SessionID?
    let transcriptVersion: Int
    let tailItemID: String?

    init(session: SessionID?, transcriptVersion: Int, renderedItems: [TranscriptItem]) {
        self.session = session
        self.transcriptVersion = transcriptVersion
        self.tailItemID = renderedItems.last?.id
    }
}

/// Stable render batches for the macOS transcript.
///
/// The transcript itself uses an exact-height `VStack`: lazy containers estimate the heights of
/// off-screen Markdown and tool cards, then correct those estimates while scrolling, which moves
/// the document under the pointer even when a session is completely idle. Small eager batches
/// keep that exact geometry while giving SwiftUI a bounded unit for diffing and cached layout — a
/// live-tail change only rebuilds its batch, not every settled row in a long history.
struct TranscriptRenderSegment: Identifiable, Equatable {
    let range: Range<Int>

    /// Ranges always start at fixed multiples of `rowsPerSegment`, so the lower bound remains
    /// stable as rows append to the live tail.
    var id: Int { range.lowerBound }
}

/// Incrementally maintains fixed row ranges. Appending a streaming row only extends the final
/// segment or adds one segment; it never re-chunks settled history.
struct TranscriptRenderSegmenter {
    /// Coarse enough to reduce the outer stack's child count, small enough that a changing live
    /// tail or expanded tool card only invalidates a bounded group.
    static let rowsPerSegment = 12

    private(set) var rowCount = 0
    private(set) var segments: [TranscriptRenderSegment] = []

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
