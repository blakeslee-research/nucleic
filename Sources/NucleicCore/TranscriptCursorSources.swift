import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaCore
import HydrangeaProtocol

// Bounded transcript sources for the mesh fetch (`SyncHostBridge.transcriptSource`): the fetch
// stream reads one batch at a time from these instead of holding a chat's whole history.

/// Where a fetch after `afterSeq` starts reading the canonical file, from the render index.
enum TranscriptFetchSeek {
    /// The canonical byte offset of the first event after `afterSeq`, found by binary search
    /// over the render index's records, with that event's seq for the cursor to check. Nil when
    /// `afterSeq` is 0 (the read starts at line 0 anyway) or the index is missing, stale or
    /// unreadable: the cursor then scans from line 0, which serves the same events.
    static func seek(transcriptURL: URL, afterSeq: UInt64) -> TranscriptEventCursor.Seek? {
        guard afterSeq > 0 else { return nil }
        let reader = TranscriptRenderIndex.Reader(transcriptURL: transcriptURL)
        // Growth allowed: a running chat's writer appends the canonical line before its record.
        guard let validation = try? reader.validate(allowingCanonicalGrowth: true),
              // No link followed, no FIFO blocked on, regular file under the side-file limit only.
              let data = try? SessionFileOpen.mapRegularFile(
                  reader.indexURL.path, limit: TranscriptRenderIndex.maximumSideFileBytes),
              let headerLF = data.firstIndex(of: 0x0A)
        else { return nil }
        let recordsStart = data.index(after: headerLF)
        // Complete lines only: a writer may be midway through the final record.
        guard let lastLF = data[recordsStart...].lastIndex(of: 0x0A) else {
            return TranscriptEventCursor.Seek(
                byteOffset: validation.indexedCanonicalEnd, expectedFirstSeq: nil)
        }
        let upper = data.index(after: lastLF)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func record(at start: Data.Index) -> (TranscriptRenderIndex.Record, end: Data.Index)? {
            guard let newline = data[start..<upper].firstIndex(of: 0x0A),
                  let record = try? decoder.decode(
                      TranscriptRenderIndex.Record.self, from: Data(data[start..<newline]))
            else { return nil }
            return (record, data.index(after: newline))
        }

        // `lo` and `hi` are record starts: every record before `lo` has `sequence <= afterSeq`,
        // every record from `hi` on is past it.
        var lo = recordsStart
        var hi = upper
        var lastAtOrBefore: TranscriptRenderIndex.Record?
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            var start = mid
            while start > lo, data[data.index(before: start)] != 0x0A {
                start = data.index(before: start)
            }
            guard let (probe, end) = record(at: start) else { return nil }
            if probe.sequence <= afterSeq {
                lastAtOrBefore = probe
                lo = end
            } else {
                hi = start
            }
        }
        if lo < upper {
            guard let (first, _) = record(at: lo) else { return nil }
            return TranscriptEventCursor.Seek(
                byteOffset: first.canonicalByteOffset, expectedFirstSeq: first.sequence)
        }
        // Every indexed event is at or before `afterSeq`: start after the last one (anything the
        // writer appended past the index is read from there).
        if lastAtOrBefore == nil, lo > recordsStart {
            var start = data.index(before: upper)
            while start > recordsStart, data[data.index(before: start)] != 0x0A {
                start = data.index(before: start)
            }
            lastAtOrBefore = record(at: start)?.0
        }
        guard let last = lastAtOrBefore else {
            return TranscriptEventCursor.Seek(
                byteOffset: validation.indexedCanonicalEnd, expectedFirstSeq: nil)
        }
        return TranscriptEventCursor.Seek(
            byteOffset: last.canonicalByteOffset + UInt64(last.canonicalByteLength),
            expectedFirstSeq: nil)
    }

    /// A cursor over a transcript at rest, opened now (so a later move of the path does not
    /// change what it reads) and seeked by the render index when it can be.
    static func fileCursor(transcriptURL: URL, afterSeq: UInt64) async -> TranscriptEventCursor? {
        await Task.detached(priority: .utility) {
            try? TranscriptEventCursor(
                url: transcriptURL, afterSeq: afterSeq,
                seek: seek(transcriptURL: transcriptURL, afterSeq: afterSeq))
        }.value
    }
}

/// A running chat served to the mesh without holding its `history`: the events from the file
/// its controller writes, through the fetch point, then whatever the file read did not reach
/// (events not yet written, or after a line it could not read) from the controller in bounded
/// slices. Same events as the controller's `history` at the fetch point, after `afterSeq`:
///  - the controller appends each canonical line before it appends the event to `history`, so
///    every event at or before the fetch point is complete in the file (the file's unterminated
///    tail, a line still being written, is never served);
///  - the tail resumes strictly after the last seq the file served, and an index after that, so
///    nothing is served twice and nothing between the two is skipped;
///  - an event `history` holds that the file lacks (a line it could not read, or a write that
///    failed) is served from the tail where the file's seqs jump over it, never skipped;
///  - a revert during the fetch fails the next tail read, ending the serve unavailable rather
///    than mixing two generations.
actor LiveTranscriptEventSource: TranscriptEventSource {
    private let controller: SessionController
    private let point: SessionController.TranscriptFetchPoint
    private let afterSeq: UInt64
    private var file: TranscriptEventCursor?
    private var lastFileSeq: UInt64?
    private var tailIndex: Int?
    /// File events read and not yet served: the part of a batch behind a gap being filled.
    private var held: [AgentEvent] = []
    /// A seq gap in the file being filled from the tail: the seq the file resumed at, and the
    /// tail index to continue from (nil before the first slice).
    private var gapFill: (before: UInt64, index: Int?)?
    /// The seq up to which everything has been served, or is known not to exist.
    private var lastSeq: UInt64

    /// A revert replaced the controller's history while the fetch was being served.
    struct HistoryReplaced: Error {}

    init(
        controller: SessionController, point: SessionController.TranscriptFetchPoint,
        afterSeq: UInt64, file: TranscriptEventCursor?
    ) {
        self.controller = controller
        self.point = point
        self.afterSeq = afterSeq
        self.file = file
        self.lastSeq = afterSeq
    }

    /// The source for `controller`'s transcript at `transcriptURL`, fixed at this moment's tip.
    static func make(
        controller: SessionController, transcriptURL: URL, afterSeq: UInt64
    ) async -> LiveTranscriptEventSource {
        let point = await controller.transcriptFetchPoint()
        var file: TranscriptEventCursor?
        if let tip = point.tipSeq, tip > afterSeq || afterSeq == 0 {
            file = await Task.detached(priority: .utility) {
                try? TranscriptEventCursor(
                    url: transcriptURL, afterSeq: afterSeq, throughSeq: tip,
                    seek: TranscriptFetchSeek.seek(transcriptURL: transcriptURL, afterSeq: afterSeq),
                    includesUnterminatedTail: false)
            }.value
        }
        return LiveTranscriptEventSource(
            controller: controller, point: point, afterSeq: afterSeq, file: file)
    }

    func nextBatch(maxEvents: Int) async throws -> [AgentEvent] {
        while true {
            if let fill = gapFill {
                // The file skipped these (a line it could not read, or one the controller failed
                // to write): serve them from `history`, up to the event the file went on with.
                guard let tail = await controller.transcriptFetchTail(
                    resumingAt: fill.index, afterSeq: fill.index == nil ? lastSeq : nil,
                    within: point, limit: maxEvents)
                else { throw HistoryReplaced() }
                let filled = Array(tail.events.prefix { $0.seq < fill.before })
                if filled.count < tail.events.count || tail.next >= point.count {
                    gapFill = nil
                    lastSeq = fill.before - 1
                } else {
                    gapFill = (fill.before, tail.next)
                    if let last = filled.last { lastSeq = last.seq }
                }
                guard let last = filled.last else { continue }
                lastFileSeq = last.seq
                return filled
            }
            if held.isEmpty, let file {
                // An unreadable file is not fatal: the tail serves on from the last seq it gave.
                if let batch = try? await file.nextBatch(maxEvents: maxEvents), !batch.isEmpty {
                    held = batch
                } else {
                    self.file = nil
                }
            }
            if held.isEmpty { break }
            // Cut at the first seq the file jumped over. `history` may itself skip seqs: the fill
            // then finds nothing below the jump and the file's events go on.
            var previous = lastSeq
            var cut = held.count
            for (index, event) in held.enumerated() {
                if event.seq > previous &+ 1 { cut = index; break }
                previous = event.seq
            }
            if cut == 0 {
                gapFill = (held[0].seq, nil)
                continue
            }
            let batch = Array(held.prefix(cut))
            held.removeFirst(cut)
            lastSeq = batch[cut - 1].seq
            lastFileSeq = lastSeq
            return batch
        }
        let resumeAfter: UInt64? = tailIndex != nil ? nil : (lastFileSeq ?? (afterSeq > 0 ? afterSeq : nil))
        guard let tail = await controller.transcriptFetchTail(
            resumingAt: tailIndex, afterSeq: resumeAfter, within: point, limit: maxEvents)
        else { throw HistoryReplaced() }
        tailIndex = tail.next
        return tail.events
    }
}
