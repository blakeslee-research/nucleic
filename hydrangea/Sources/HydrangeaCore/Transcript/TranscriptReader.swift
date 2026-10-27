import Foundation
import HydrangeaProtocol

// os.Logger on Darwin; the stderr shim in PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Transcript storage anomalies: one notice per transcript and distinct finding, so a damaged
/// chat is visible in `log stream --predicate 'subsystem == "com.nucleic" && category ==
/// "transcript"'` without repeating on every page or reopen.
let transcriptLog = Logger(subsystem: "com.nucleic", category: "transcript")

/// What a tolerant read found besides the events it returned. Offsets are byte offsets into the
/// transcript; a line's `offset` is its first byte and `length` excludes its LF.
public struct TranscriptReadReport: Sendable, Equatable {
    public struct CorruptRecord: Sendable, Equatable {
        public let offset: Int
        public let length: Int
        public let reason: String

        public init(offset: Int, length: Int, reason: String) {
            self.offset = offset
            self.length = length
            self.reason = reason
        }
    }

    /// An event recovered from a line whose first `discardedBytes` were torn.
    public struct Recovery: Sendable, Equatable {
        public let offset: Int
        public let discardedBytes: Int
        public let seq: UInt64

        public init(offset: Int, discardedBytes: Int, seq: UInt64) {
            self.offset = offset
            self.discardedBytes = discardedBytes
            self.seq = seq
        }
    }

    /// Final bytes with no LF. `decodable` tails were returned as an event (or as the header);
    /// the rest were skipped. ``TranscriptTailRepair`` settles either kind before an append.
    public struct TornTail: Sendable, Equatable {
        public let offset: Int
        public let length: Int
        public let decodable: Bool

        public init(offset: Int, length: Int, decodable: Bool) {
            self.offset = offset
            self.length = length
            self.decodable = decodable
        }
    }

    /// Records kept as `raw` because their kind did not decode, by seq.
    public var unknownKindSeqs: [UInt64] = []
    /// Complete lines (LF-terminated) that hold no event; their bytes stay in the file.
    public var corruptRecords: [CorruptRecord] = []
    public var recovered: [Recovery] = []
    public var tornTail: TornTail?

    public init(
        unknownKindSeqs: [UInt64] = [], corruptRecords: [CorruptRecord] = [],
        recovered: [Recovery] = [], tornTail: TornTail? = nil
    ) {
        self.unknownKindSeqs = unknownKindSeqs
        self.corruptRecords = corruptRecords
        self.recovered = recovered
        self.tornTail = tornTail
    }

    public var isClean: Bool {
        unknownKindSeqs.isEmpty && corruptRecords.isEmpty && recovered.isEmpty && tornTail == nil
    }

    /// One log-safe line: counts, the first corrupt offset and reason, the tail's state.
    public var summary: String {
        var parts: [String] = []
        if !unknownKindSeqs.isEmpty {
            parts.append("\(unknownKindSeqs.count) unknown-kind record(s) kept as raw (first seq \(unknownKindSeqs[0]))")
        }
        if let first = corruptRecords.first {
            parts.append(
                "\(corruptRecords.count) corrupt line(s) skipped (first at byte \(first.offset): \(first.reason))")
        }
        if let first = recovered.first {
            parts.append(
                "\(recovered.count) event(s) recovered from torn lines (first seq \(first.seq) at byte \(first.offset))")
        }
        if let tornTail {
            parts.append(
                "torn tail of \(tornTail.length) byte(s) at \(tornTail.offset) "
                    + (tornTail.decodable ? "(decodes; missing LF)" : "(skipped)"))
        }
        return parts.isEmpty ? "clean" : parts.joined(separator: "; ")
    }

    private static let noticeLock = NSLock()
    nonisolated(unsafe) private static var noticed: Set<String> = []

    /// Log this report once per transcript path and distinct summary for the process lifetime.
    func noticeOnce(for url: URL) {
        guard !isClean else { return }
        let summary = summary
        let key = url.path + "\u{0}" + summary
        Self.noticeLock.lock()
        let first = Self.noticed.insert(key).inserted
        Self.noticeLock.unlock()
        guard first else { return }
        let path = url.path
        transcriptLog.notice(
            "Transcript read with anomalies \(path, privacy: .public): \(summary, privacy: .public)")
    }
}

/// The only ways a tolerant read still fails besides an unreadable file.
public enum TranscriptReadError: Error, Equatable, Sendable, LocalizedError {
    /// Line 0 is missing or does not decode as a `SessionHeader`. Nothing after it can be trusted
    /// to belong to this chat, and a writer on it would extend a file no reader can open; the
    /// caller keeps the bytes and opens the chat read-only.
    case headerCorrupt(reason: String)

    public var errorDescription: String? {
        switch self {
        case .headerCorrupt(let reason):
            "This chat's transcript header is unreadable (\(reason)); it is open read-only so its file is left as it is."
        }
    }
}

/// Why a chat hydrated with less than a clean transcript — carried to the app (a transcript
/// banner is the UI follow-up).
public enum TranscriptStorageFault: Sendable, Equatable {
    /// Line 0 does not decode: no history, and the chat must not get a writer.
    case headerCorrupt(reason: String)
    /// History loaded, with the anomalies the tolerant read skipped or preserved.
    case anomalies(TranscriptReadReport)
}

/// Reads a transcript back for resume/history paging. No CLI involved — the
/// transcript is canonical (RUNTIME §6).
public struct TranscriptReader: Sendable {
    /// One tail-first paging result. Events inside a batch remain chronological; successive calls
    /// move toward older history and their events should be prepended to the already-visible tail.
    public struct ReverseBatch: Sendable, Equatable {
        public let events: [AgentEvent]
        public let nextByteOffset: Int?

        public init(events: [AgentEvent], nextByteOffset: Int?) {
            self.events = events
            self.nextByteOffset = nextByteOffset
        }
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Decode just line 0 — for callers that need the header (e.g. the revert path stamping
    /// `revertEpoch`, the fetch server attaching it) without paying to decode every event.
    public func readHeader() throws -> SessionHeader {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var line = Data()
        while let chunk = try handle.read(upToCount: Self.readChunkSize), !chunk.isEmpty {
            if let newline = chunk.firstIndex(of: 0x0A) {
                line.append(chunk[..<newline])
                break
            }
            line.append(chunk)
            if Task.isCancelled { throw CancellationError() }
        }
        return try decoder.decode(SessionHeader.self, from: line)
    }

    /// Tolerant: every line that holds an event is returned (unknown kinds as `raw`, glued events
    /// recovered), damaged lines are skipped. Throws only when the file cannot be read or its
    /// header does not decode (``TranscriptReadError/headerCorrupt(reason:)``). Callers that must
    /// refuse anything less than a clean file use ``readWithReport()``.
    public func read() throws -> (header: SessionHeader, events: [AgentEvent]) {
        let (header, events, _) = try readWithReport()
        return (header, events)
    }

    public func readWithReport() throws -> (
        header: SessionHeader, events: [AgentEvent], report: TranscriptReadReport
    ) {
        let lineDecoder = TranscriptLineDecoder()

        // Stream JSONL in bounded chunks instead of materializing the file, its line-slice array,
        // and every decoded event at once. The returned event array is the controller's canonical
        // history and is unavoidable today; eliminating the other two full-file representations
        // keeps several concurrent long-session hydrations from multiplying peak memory.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data()
        /// File offset of `buffer`'s first byte.
        var bufferOffset = 0
        var header: SessionHeader?
        var events: [AgentEvent] = []
        var report = TranscriptReadReport()
        var decodedLineCount = 0

        func take(_ bytes: Data.SubSequence, at offset: Int, terminated: Bool) throws {
            guard !bytes.isEmpty else { return }
            let line: Data.SubSequence
            if bytes.last == 0x0D { line = bytes.dropLast() } else { line = bytes }
            guard !line.isEmpty else { return }
            if header == nil {
                do {
                    header = try lineDecoder.decodeHeader(Data(line))
                } catch {
                    throw TranscriptReadError.headerCorrupt(reason: TranscriptLineDecoder.reason(error))
                }
                if !terminated {
                    report.tornTail = .init(offset: offset, length: bytes.count, decodable: true)
                }
            } else {
                let classified = lineDecoder.classify(Data(line))
                switch classified {
                case .event(let event):
                    events.append(event)
                case .unknownKind(let event):
                    events.append(event)
                    report.unknownKindSeqs.append(event.seq)
                case .recovered(let event, let discarded):
                    events.append(event)
                    report.recovered.append(
                        .init(offset: offset, discardedBytes: discarded, seq: event.seq))
                case .corrupt(let reason):
                    if terminated {
                        report.corruptRecords.append(
                            .init(offset: offset, length: bytes.count, reason: reason))
                    }
                }
                if !terminated {
                    report.tornTail = .init(
                        offset: offset, length: bytes.count, decodable: classified.event != nil)
                }
            }
            decodedLineCount += 1
            if decodedLineCount.isMultiple(of: 256), Task.isCancelled {
                throw CancellationError()
            }
        }

        while let chunk = try handle.read(upToCount: Self.readChunkSize), !chunk.isEmpty {
            buffer.append(chunk)
            var lineStart = buffer.startIndex
            while lineStart < buffer.endIndex,
                  let newline = buffer[lineStart...].firstIndex(of: 0x0A)
            {
                try take(
                    buffer[lineStart..<newline],
                    at: bufferOffset + buffer.distance(from: buffer.startIndex, to: lineStart),
                    terminated: true)
                lineStart = buffer.index(after: newline)
            }
            if lineStart > buffer.startIndex {
                bufferOffset += buffer.distance(from: buffer.startIndex, to: lineStart)
                buffer.removeSubrange(buffer.startIndex..<lineStart)
            }
        }
        if !buffer.isEmpty {
            try take(buffer[buffer.startIndex..<buffer.endIndex], at: bufferOffset, terminated: false)
        }
        guard let header else {
            throw TranscriptReadError.headerCorrupt(reason: "the transcript has no header line")
        }
        report.noticeOnce(for: url)
        return (header, events, report)
    }

    /// Decode one bounded page from the end of the JSONL file. Unlike `read()`, this makes the
    /// newest useful history available without visiting or decoding every older line first. The
    /// file is mapped read-only, so creating each cursor page does not copy the transcript into
    /// heap memory; `beforeByteOffset` resumes immediately before the prior page.
    ///
    /// `maximumEncodedBytes` is a soft bound because one canonical JSON event cannot be split. A
    /// single oversized event therefore occupies its own page, while ordinary pages stay within
    /// both limits. Work is deliberately synchronous and bounded so callers can run one page per
    /// detached task and publish/yield between pages.
    ///
    /// Tolerant like `read()`: a line that holds no event is skipped, and does not count toward
    /// either limit.
    public func readReverseBatch(
        beforeByteOffset: Int? = nil,
        maximumEvents: Int = 24,
        maximumEncodedBytes: Int = 128 * 1024
    ) throws -> ReverseBatch {
        let eventLimit = max(1, maximumEvents)
        let byteLimit = max(1, maximumEncodedBytes)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let start = data.startIndex
        var upper = beforeByteOffset.map {
            data.index(start, offsetBy: min(max(0, $0), data.count))
        } ?? data.endIndex

        // A canonical writer ends each line with LF. Ignore trailing empty lines without making
        // the first page an empty page.
        while upper > start, data[data.index(before: upper)] == 0x0A {
            upper = data.index(before: upper)
        }

        let lineDecoder = TranscriptLineDecoder()
        var newestFirst: [AgentEvent] = []
        newestFirst.reserveCapacity(eventLimit)
        var encodedBytes = 0
        var exhausted = false

        while upper > start {
            if Task.isCancelled { throw CancellationError() }
            guard let newline = data[start..<upper].lastIndex(of: 0x0A) else {
                // The only newline-free prefix is line 0 (the SessionHeader), never an event.
                exhausted = true
                break
            }
            let lower = data.index(after: newline)
            var line = data[lower..<upper]
            if line.last == 0x0D { line = line.dropLast() }
            upper = newline
            guard !line.isEmpty else { continue }

            guard let event = lineDecoder.classify(Data(line)).event else { continue }
            newestFirst.append(event)
            encodedBytes += line.count
            if newestFirst.count >= eventLimit || encodedBytes >= byteLimit { break }
        }

        if upper <= start { exhausted = true }
        let next = exhausted ? nil : data.distance(from: start, to: upper)
        return ReverseBatch(events: Array(newestFirst.reversed()), nextByteOffset: next)
    }

    private static let readChunkSize = 256 * 1024
}
