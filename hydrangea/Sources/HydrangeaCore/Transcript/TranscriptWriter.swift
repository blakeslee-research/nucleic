import Foundation
import HydrangeaProtocol

/// One entry of a derived, app-side render index, seen through the only three operations
/// ``TranscriptWriter`` performs on it. The index itself (offsets, payload shapes, checkpoints)
/// is an app concern and stays app-side; the writer only needs to keep it in step with the bytes
/// it writes.
public protocol TranscriptRenderIndexAppending: AnyObject {
    func append(_ event: AgentEvent, canonicalByteLength: Int) throws
    func sync() throws
    func close() throws
}

/// The app's render index, injected into ``TranscriptWriter``. `nil` — the package default, and
/// what every portable test and every mirror writer uses — means "no derived index", which is
/// exactly the writer's behaviour before the index existed. HYDRANGEA_SDK_DESIGN §4 forbids
/// ambient closures *across the app↔node facade*; this is a package-internal construction seam on
/// a type the app owns, which §5 sanctions.
public protocol TranscriptRenderIndexPort: Sendable {
    /// Attach an index to a brand-new transcript whose header line was just written.
    /// Returns nil when the index cannot be created; the writer then invalidates and proceeds.
    func makeAppender(
        forNewTranscriptAt url: URL, header: SessionHeader, canonicalHeaderBytes: Int
    ) -> (any TranscriptRenderIndexAppending)?

    /// Reattach to the index of an existing transcript reopened for append.
    func makeAppender(
        appendingTo url: URL, expectedLastSequence: UInt64, initialHistory: [AgentEvent]?
    ) -> (any TranscriptRenderIndexAppending)?

    /// Discard a derived index whose canonical offsets are no longer valid.
    func invalidate(for url: URL) throws

    /// Rebuild the derived index from the retained events after a revert rewrite.
    func rebuild(transcriptURL: URL, events: [AgentEvent]) throws
}

/// Append-only JSONL transcript — the UI's source of truth (locked decision).
/// The canonical, session-wide `seq` is (re)assigned here at append time, the
/// single serialization point (RUNTIME §2.1): adapters' provisional seq is only
/// an ordering hint, and synthetic events (setup logs, approval echoes) need
/// numbering too.
public actor TranscriptWriter {
    private let url: URL
    private let fileHandle: FileHandle
    private let encoder: JSONEncoder
    private let renderIndex: (any TranscriptRenderIndexPort)?
    private var renderIndexAppender: (any TranscriptRenderIndexAppending)?
    public private(set) var lastSeq: UInt64
    /// Set by the read-only initializer only: consulted before every mutation, so the embedding
    /// app (not this package) decides the refusal and its error type.
    private var writeGate: (@Sendable () throws -> Void)?
    private var isReadOnly = false
    /// The header and events a read-only writer loaded; nil/empty for every writing writer.
    public private(set) var loadedHeader: SessionHeader?
    public private(set) var loadedHistory: [AgentEvent] = []

    /// Run this actor on its own dispatch queue instead of the shared Swift cooperative
    /// pool. Every method here does BLOCKING file I/O (`write(contentsOf:)`, and
    /// `synchronize()` — an fsync that can stall for seconds on a struggling disk); on the
    /// width-limited cooperative pool (one thread per core, non-expandable) a few sessions
    /// writing to a slow volume parked enough pool threads to starve the entire concurrency
    /// runtime — decode loops, watchdogs, everything (the app-wide "frozen until stop"
    /// class, hang-report sweep 2026-07-28). On a private queue a blocked write costs one
    /// expendable GCD thread. Semantics are unchanged: the queue is serial, so actor
    /// isolation and operation atomicity hold exactly as before.
    ///
    /// Via ``SerialQueueExecutor`` rather than `DispatchSerialQueue`, which exists only in the
    /// Darwin Dispatch overlay — corelibs-libdispatch doesn't vend it, so the direct spelling
    /// doesn't compile on Windows or Linux. Same private serial queue either way.
    private nonisolated let ioExecutor = SerialQueueExecutor(
        label: "com.nucleic.transcript-io", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        ioExecutor.asUnownedSerialExecutor()
    }

    public init(
        url: URL, header: SessionHeader, renderIndex: (any TranscriptRenderIndexPort)? = nil
    ) throws {
        self.url = url
        self.renderIndex = renderIndex
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        renderIndexAppender = nil

        FileManager.default.createFile(atPath: url.path, contents: nil)
        fileHandle = try FileHandle(forWritingTo: url)
        lastSeq = 0

        var headerLine = try encoder.encode(header)
        headerLine.append(0x0A)
        try fileHandle.write(contentsOf: headerLine)
        renderIndexAppender = renderIndex?.makeAppender(
            forNewTranscriptAt: url, header: header, canonicalHeaderBytes: headerLine.count)
        // Only a caller that asked for an index can have a stale one on disk. With no port
        // injected there is nothing to invalidate (portable/mirror writes); with one injected and
        // construction failed, the pre-promotion behaviour — drop the derived file — must hold.
        if renderIndex != nil, renderIndexAppender == nil {
            try? renderIndex?.invalidate(for: url)
        }
    }

    /// Reopen an existing transcript for appending (resume after relaunch). Does not
    /// rewrite the header; continues numbering from `lastSeq`.
    public init(
        appendingTo url: URL, lastSeq: UInt64, initialHistory: [AgentEvent]? = nil,
        renderIndex: (any TranscriptRenderIndexPort)? = nil
    ) throws {
        self.url = url
        self.renderIndex = renderIndex
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        renderIndexAppender = nil
        fileHandle = try FileHandle(forWritingTo: url)
        try fileHandle.seekToEnd()
        self.lastSeq = lastSeq
        renderIndexAppender = renderIndex?.makeAppender(
            appendingTo: url, expectedLastSequence: lastSeq,
            initialHistory: initialHistory)
    }

    /// Open an existing transcript **read-only**: no `FileHandle` for writing is ever created, no
    /// render index is attached, and nothing on disk is touched. `append`, `appendVerbatim`,
    /// `truncate` and `sync` run `writeGate` first and rethrow whatever it throws (the app supplies
    /// its own typed refusal, so this package needs no dependency on it); should a gate ever
    /// return, they still refuse with `CocoaError(.fileWriteNoPermission)`. `close()` is harmless.
    ///
    /// Header, history and `lastSeq` are read from the file so the writer is a faithful stand-in
    /// for ``init(appendingTo:lastSeq:initialHistory:renderIndex:)`` when a controller is hydrated
    /// from history. Pass `lastSeq` when the caller already holds the decoded events and wants to
    /// skip the second read — then `loadedHeader`/`loadedHistory` stay empty.
    public init(
        readingFrom url: URL, lastSeq knownLastSeq: UInt64? = nil,
        writeGate: @escaping @Sendable () throws -> Void
    ) throws {
        self.url = url
        renderIndex = nil
        renderIndexAppender = nil
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        self.writeGate = writeGate
        isReadOnly = true
        // A read-only descriptor: opening also proves the file exists, like the appending init.
        fileHandle = try FileHandle(forReadingFrom: url)
        if let knownLastSeq {
            lastSeq = knownLastSeq
        } else {
            let (header, events) = try TranscriptReader(url: url).read()
            loadedHeader = header
            loadedHistory = events
            lastSeq = events.last?.seq ?? 0
        }
    }

    /// Runs the injected gate, then refuses outright if this writer was opened read-only.
    private func requireWritable() throws {
        try writeGate?()
        if isReadOnly { throw CocoaError(.fileWriteNoPermission) }
    }

    /// Appends and returns the event re-stamped with its canonical seq.
    @discardableResult
    public func append(_ event: AgentEvent) throws -> AgentEvent {
        try requireWritable()
        lastSeq += 1
        let canonical = event.withSeq(lastSeq)
        var line = try encoder.encode(canonical)
        line.append(0x0A)
        try fileHandle.write(contentsOf: line)
        appendRenderIndex(canonical, canonicalByteLength: line.count)
        return canonical
    }

    /// Append an event **verbatim** — keeping its existing canonical `seq` instead of
    /// re-stamping. Used when mirroring another device's transcript (full-transcript mesh sync):
    /// the source already assigned canonical seqs, and re-stamping would clobber them and break
    /// the receiver's dedup/gap logic. `lastSeq` tracks the written seq so a reopened mirror
    /// resumes correctly. This is the second deliberate verbatim-seq path alongside `truncate`;
    /// steady-state owned writing still goes through `append` (RUNTIME §2.1).
    public func appendVerbatim(_ event: AgentEvent) throws {
        try requireWritable()
        var line = try encoder.encode(event)
        line.append(0x0A)
        try fileHandle.write(contentsOf: line)
        appendRenderIndex(event, canonicalByteLength: line.count)
        lastSeq = event.seq
    }

    /// Rewrite the transcript so it ends at `events` (the session header on line 0 is
    /// preserved verbatim, or replaced by `header` when provided — the revert path stamps the
    /// bumped `revertEpoch` there in the same rewrite), discarding everything after — used when
    /// the user reverts the conversation to an earlier point. Events keep their existing
    /// canonical seqs; the append cursor is repositioned to the new end and `lastSeq` reset, so
    /// the next turn continues numbering cleanly. Append-only is the steady state (RUNTIME
    /// §2.1); this is the one deliberate, user-initiated rewrite.
    public func truncate(to events: [AgentEvent], header: SessionHeader? = nil) throws {
        try requireWritable()
        let headerLine: Data
        if let header {
            headerLine = try encoder.encode(header)
        } else {
            let existing = try Data(contentsOf: url)
            headerLine =
                existing.firstIndex(of: 0x0A).map { existing.subdata(in: existing.startIndex..<$0) }
                ?? existing
        }
        var out = headerLine
        out.append(0x0A)
        for event in events {
            out.append(try encoder.encode(event))
            out.append(0x0A)
        }
        try fileHandle.seek(toOffset: 0)
        try fileHandle.write(contentsOf: out)
        try fileHandle.truncate(atOffset: UInt64(out.count))
        try fileHandle.synchronize()
        lastSeq = events.last?.seq ?? 0
        // Revert replaces the epoch/sequence namespace and every canonical offset after line 0.
        // Install a fresh derived index from the already-decoded retained events.
        try? renderIndexAppender?.close()
        renderIndexAppender = nil
        if let renderIndex {
            do {
                try renderIndex.rebuild(transcriptURL: url, events: events)
                renderIndexAppender = renderIndex.makeAppender(
                    appendingTo: url, expectedLastSequence: lastSeq,
                    initialHistory: events)
            } catch {
                try? renderIndex.invalidate(for: url)
            }
        }
    }

    /// Durability point — called at turn boundaries and approval persistence
    /// (RUNTIME open-Q #2: batched fsync).
    public func sync() throws {
        try requireWritable()
        try fileHandle.synchronize()
        do {
            try renderIndexAppender?.sync()
        } catch {
            disableRenderIndex()
        }
    }

    public func close() throws {
        try? renderIndexAppender?.close()
        renderIndexAppender = nil
        try fileHandle.close()
    }

    private func appendRenderIndex(_ event: AgentEvent, canonicalByteLength: Int) {
        guard let renderIndexAppender else { return }
        do {
            try renderIndexAppender.append(event, canonicalByteLength: canonicalByteLength)
        } catch {
            disableRenderIndex()
        }
    }

    private func disableRenderIndex() {
        try? renderIndexAppender?.close()
        renderIndexAppender = nil
        try? renderIndex?.invalidate(for: url)
    }
}
