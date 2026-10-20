import Foundation

/// A launched process as a backend sees it: line-framed output streams, stdin, signals and exit.
/// The host's launcher (a host child process, a containerized exec, a VM guest process) supplies
/// the concrete handle.
///
/// There are two ports onto the same pipes. The line port (``stdoutLines``, ``writeLine(_:)``) is
/// what agent backends and tools use. The byte-stream port (``stdoutBytes``, ``writeBytes(_:)``)
/// carries exactly the bytes the process wrote and exactly the bytes written to it: no newline is
/// stripped, added, split or rejoined. A handle that is byte-native (``hasByteStreams``) supplies
/// the bytes and gets the line port as an adapter over them (``ProcessLineAdapter``); a handle
/// that is not supplies lines and gets the byte port as a lossy adapter (a newline per line).
/// Consume one port of a stream, not both: each stream has one consumer.
public protocol ProcessHandle: Sendable {
    /// NDJSON-friendly: one line per element, newline stripped, partial trailing
    /// bytes held across pipe reads.
    var stdoutLines: AsyncThrowingStream<Data, Error> { get }
    var stderrLines: AsyncThrowingStream<Data, Error> { get }
    var processID: Int32 { get }
    func writeLine(_ data: Data) throws
    func closeStdin()
    func sendSignal(_ sig: Int32)
    func wait() async -> Int32
    /// Finish the stdout/stderr line streams immediately, independent of the process's exit, so a
    /// consumer blocked on `for await stdoutLines` is released. Only meaningful when the streams can
    /// outlive a killed process (a containerized handle, whose stream closure rides a guest RPC
    /// that can stall); a host pipe handle EOFs reliably on exit, so its default is a no-op.
    func forceCloseStreams()

    /// Monotonic uptime-nanoseconds (`DispatchTime`) of the most recent stdout/stderr chunk this
    /// process produced — or of launch, before any output. Drives the host's stall detection: a
    /// handle whose output has gone silent is a hang candidate. Default: "just now", so a handle
    /// that doesn't track activity never looks stalled.
    var lastActivityNanos: UInt64 { get }

    /// Whether ``processID`` is a real host pid whose CPU time can be sampled from this machine (a
    /// host child process). False for guest/VM handles, whose `processID` is a guest pid or a
    /// socket fd — for those stall detection falls back to the output-idle signal alone.
    var supportsHostCPUSampling: Bool { get }

    // MARK: Byte-stream port

    /// Whether the byte port is native: ``stdoutBytes`` / ``stderrBytes`` are the process's raw
    /// output chunks and ``writeBytes(_:)`` writes to its stdin as given. False (the default) for
    /// a handle that only has lines, whose byte port is then the line port with a newline per line.
    var hasByteStreams: Bool { get }

    /// The process's stdout / stderr exactly as written, in chunks of whatever size the pipe
    /// delivered (empty chunks are never yielded). Ends when the stream does, or on
    /// ``forceCloseStreams()``.
    var stdoutBytes: AsyncThrowingStream<Data, Error> { get }
    var stderrBytes: AsyncThrowingStream<Data, Error> { get }

    /// Write `data` to the process's stdin as given, with no framing added. A handle whose stdin
    /// is closed throws, or drops the bytes as its line port does. A handle without a byte-native stdin (``hasByteStreams`` false) writes whole lines
    /// instead: every newline-terminated line, and an unterminated tail as a line of its own.
    func writeBytes(_ data: Data) throws
}

extension ProcessHandle {
    /// Default: nothing to force. A host child process reads OS pipes that EOF the moment the
    /// process dies, so the line streams always finish on their own. A containerized handle
    /// overrides this because its streams close only when a guest wait RPC resolves.
    public func forceCloseStreams() {}

    /// Default: treat the handle as perpetually active, so a handle that opts out of activity
    /// tracking is never mistaken for a hang. The concrete host/container/VM handles override this.
    public var lastActivityNanos: UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Default: not host-CPU-samplable. Only a host child process overrides this to `true`.
    public var supportsHostCPUSampling: Bool { false }

    /// Default: line-only. A byte-native handle overrides this to `true`.
    public var hasByteStreams: Bool { false }

    /// Default: the line stream, a newline after every line. Lossy for a handle whose last line was
    /// unterminated (the newline is added) and for one whose lines were CR-trimmed; a byte-native
    /// handle supplies the true bytes.
    public var stdoutBytes: AsyncThrowingStream<Data, Error> { stdoutLines.terminatingEachLine() }
    public var stderrBytes: AsyncThrowingStream<Data, Error> { stderrLines.terminatingEachLine() }

    /// Default: lines. See ``ProcessHandle/writeBytes(_:)``; a caller that wants a fragment held
    /// until its newline uses ``ProcessLineStdin``.
    public func writeBytes(_ data: Data) throws {
        var stdin = ProcessLineStdin()
        try stdin.write(data, to: self)
        try stdin.finish(to: self)
    }
}

// MARK: - Line framing over bytes

/// Splits a byte stream into newline-delimited lines, holding a partial line across chunks. The
/// framing the line port has always had, with the stream's trailing unterminated bytes returned by
/// ``drain()``.
public struct ProcessLineFramer: Sendable {
    private var buffer = Data()
    /// Bytes at the front of `buffer` already searched for a newline: a multi-megabyte line
    /// arriving in small chunks is scanned once, not once per chunk.
    private var scanned = 0
    private let trimsCarriageReturn: Bool

    /// `trimsCarriageReturn` drops a CR before the newline (a CRLF line ending), as the host child
    /// process's line port always has. The raw byte port never trims.
    public init(trimsCarriageReturn: Bool = false) {
        self.trimsCarriageReturn = trimsCarriageReturn
    }

    /// Every line `chunk` completed, newline (and optionally CR) stripped.
    public mutating func push(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        var start = buffer.startIndex
        var search = buffer.index(buffer.startIndex, offsetBy: min(scanned, buffer.count))
        while search < buffer.endIndex, let newline = buffer[search...].firstIndex(of: 0x0A) {
            var line = Data(buffer[start..<newline])
            if trimsCarriageReturn, line.last == 0x0D { line.removeLast() }
            lines.append(line)
            start = buffer.index(after: newline)
            search = start
        }
        if start != buffer.startIndex { buffer = Data(buffer[start...]) }
        scanned = buffer.count
        return lines
    }

    /// The unterminated bytes held, once the stream ended; nil when none.
    public mutating func drain() -> Data? {
        guard !buffer.isEmpty else { return nil }
        defer {
            buffer = Data()
            scanned = 0
        }
        return buffer
    }
}

extension AsyncThrowingStream where Element == Data, Failure == Error {
    /// The line view of a byte stream: one element per line, newline stripped, an unterminated tail
    /// delivered at the end. It starts consuming the byte stream as soon as it is made (the byte
    /// stream has one consumer), and stops when its own consumer does.
    public func splittingLines(trimsCarriageReturn: Bool = false) -> AsyncThrowingStream<Data, Error> {
        let source = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                var framer = ProcessLineFramer(trimsCarriageReturn: trimsCarriageReturn)
                do {
                    for try await chunk in source {
                        for line in framer.push(chunk) { continuation.yield(line) }
                    }
                    if let rest = framer.drain() { continuation.yield(rest) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The byte view of a line stream: every line followed by a newline.
    public func terminatingEachLine() -> AsyncThrowingStream<Data, Error> {
        let source = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in source {
                        var framed = line
                        framed.append(0x0A)
                        continuation.yield(framed)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The line port of a byte-native handle: its byte stream as lines, made once on first use (the
/// stream has one consumer, so every read of `stdoutLines` is the same stream).
public final class ProcessLineAdapter: @unchecked Sendable {
    private let bytes: AsyncThrowingStream<Data, Error>
    private let trimsCarriageReturn: Bool
    private let lock = NSLock()
    private var made: AsyncThrowingStream<Data, Error>?

    public init(_ bytes: AsyncThrowingStream<Data, Error>, trimsCarriageReturn: Bool = false) {
        self.bytes = bytes
        self.trimsCarriageReturn = trimsCarriageReturn
    }

    public var lines: AsyncThrowingStream<Data, Error> {
        lock.withLock {
            if let made { return made }
            let stream = bytes.splittingLines(trimsCarriageReturn: trimsCarriageReturn)
            made = stream
            return stream
        }
    }
}

/// Stdin for a handle that has only the line port: bytes in, whole lines out. A fragment waits for
/// its newline (or ``finish(to:)``), so bytes written in pieces reach the process as the lines they
/// make. Byte-native handles do not need it.
public struct ProcessLineStdin: Sendable {
    private var partial = Data()

    public init() {}

    /// Bytes held until their newline.
    public var heldBytes: Int { partial.count }

    public mutating func write(_ data: Data, to handle: any ProcessHandle) throws {
        partial.append(data)
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = Data(partial[partial.startIndex..<newline])
            partial.removeSubrange(partial.startIndex...newline)
            try handle.writeLine(line)
        }
    }

    /// The end of stdin: an unterminated tail goes out as a line of its own.
    public mutating func finish(to handle: any ProcessHandle) throws {
        guard !partial.isEmpty else { return }
        let tail = partial
        partial = Data()
        try handle.writeLine(tail)
    }
}
