import Foundation
import HydrangeaWorkspaces
import Testing

/// A handle with only the line port: what every handle was before the byte-stream port.
private final class LineOnlyHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let out: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var written: [Data] = []

    init() {
        (stdoutLines, out) = AsyncThrowingStream<Data, Error>.makeStream()
        stderrLines = AsyncThrowingStream { $0.finish() }
    }

    var processID: Int32 { 1 }
    var lines: [Data] { lock.withLock { written } }
    func emit(_ line: String) { out.yield(Data(line.utf8)) }
    func end() { out.finish() }
    func writeLine(_ data: Data) throws { lock.withLock { written.append(data) } }
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A byte-native handle: stdout is whatever the test yields, stdin is recorded raw, and the line
/// port is the adapter.
private final class ByteNativeHandle: ProcessHandle, @unchecked Sendable {
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    let stderrBytes: AsyncThrowingStream<Data, Error>
    private let view: ProcessLineAdapter
    private let out: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var raw = Data()
    private var lineWrites: [Data] = []

    init(trimsCarriageReturn: Bool = false) {
        (stdoutBytes, out) = AsyncThrowingStream<Data, Error>.makeStream()
        stderrBytes = AsyncThrowingStream { $0.finish() }
        view = ProcessLineAdapter(stdoutBytes, trimsCarriageReturn: trimsCarriageReturn)
    }

    var hasByteStreams: Bool { true }
    var stdoutLines: AsyncThrowingStream<Data, Error> { view.lines }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 2 }
    var stdinBytes: Data { lock.withLock { raw } }
    var stdinLineWrites: [Data] { lock.withLock { lineWrites } }
    func emit(_ data: Data) { out.yield(data) }
    func end() { out.finish() }
    func writeLine(_ data: Data) throws {
        lock.withLock {
            lineWrites.append(data)
            raw.append(data)
            raw.append(0x0A)
        }
    }
    func writeBytes(_ data: Data) throws { lock.withLock { raw.append(data) } }
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

private func collect(_ stream: AsyncThrowingStream<Data, Error>) async throws -> [Data] {
    var chunks: [Data] = []
    for try await chunk in stream { chunks.append(chunk) }
    return chunks
}

private func joined(_ chunks: [Data]) -> Data { chunks.reduce(into: Data()) { $0.append($1) } }

@Suite("C5 byte-stream port on ProcessHandle (§8.19)")
struct ProcessByteStreamTests {
    // MARK: - The line-only default: the byte port is the line port with a newline per line

    @Test("a line-only handle's byte view puts a newline after every line, and is not byte-native")
    func lineOnlyBytesAreLinesWithNewlines() async throws {
        let handle = LineOnlyHandle()
        #expect(!handle.hasByteStreams)
        handle.emit("alpha")
        handle.emit("")
        handle.emit("beta")
        handle.end()
        #expect(joined(try await collect(handle.stdoutBytes)) == Data("alpha\n\nbeta\n".utf8))
    }

    @Test("a line-only handle gets bytes as whole lines, the fragment as a line of its own")
    func lineOnlyWriteBytes() throws {
        let handle = LineOnlyHandle()
        try handle.writeBytes(Data("one\ntwo\nthr".utf8))
        #expect(handle.lines == [Data("one".utf8), Data("two".utf8), Data("thr".utf8)])
    }

    @Test("ProcessLineStdin holds a fragment until its newline, and finish writes the tail")
    func lineStdinHoldsFragments() throws {
        let handle = LineOnlyHandle()
        var stdin = ProcessLineStdin()
        try stdin.write(Data("he".utf8), to: handle)
        #expect(handle.lines.isEmpty)
        #expect(stdin.heldBytes == 2)
        try stdin.write(Data("llo\nwor".utf8), to: handle)
        #expect(handle.lines == [Data("hello".utf8)])
        try stdin.write(Data("ld".utf8), to: handle)
        try stdin.finish(to: handle)
        #expect(handle.lines == [Data("hello".utf8), Data("world".utf8)])
        try stdin.finish(to: handle)
        #expect(handle.lines.count == 2, "finish is idempotent")
    }

    // MARK: - A byte-native handle: bytes are bytes

    @Test("output with no newline, an embedded NUL and a CRLF is delivered exactly as written")
    func bytesAreExact() async throws {
        let handle = ByteNativeHandle()
        #expect(handle.hasByteStreams)
        let text = Data([0x61, 0x00, 0x62, 0x0D, 0x0A, 0x63, 0x0D, 0x0D, 0x0A, 0x64, 0x00])
        handle.emit(Data(text.prefix(3)))
        handle.emit(Data(text.dropFirst(3)))
        handle.end()
        let received = joined(try await collect(handle.stdoutBytes))
        #expect(received == text)
        #expect(received.last == 0x00, "no newline was added")
    }

    @Test("the line port over a byte-native handle splits at newlines only; CR is kept unless trimmed")
    func lineAdapterOverBytes() async throws {
        let text = Data("a\u{0}b\r\nc\n\nd".utf8)
        let plain = ByteNativeHandle()
        plain.emit(Data(text.prefix(2)))
        plain.emit(Data(text.dropFirst(2)))
        plain.end()
        #expect(try await collect(plain.stdoutLines)
            == [Data("a\u{0}b\r".utf8), Data("c".utf8), Data(), Data("d".utf8)])

        let trimming = ByteNativeHandle(trimsCarriageReturn: true)
        trimming.emit(text)
        trimming.end()
        #expect(try await collect(trimming.stdoutLines)
            == [Data("a\u{0}b".utf8), Data("c".utf8), Data(), Data("d".utf8)])
    }

    @Test("the line port is one stream however often it is read")
    func lineViewIsMemoized() async throws {
        let handle = ByteNativeHandle()
        handle.emit(Data("x\ny\n".utf8))
        handle.end()
        var first = handle.stdoutLines.makeAsyncIterator()
        var second = handle.stdoutLines.makeAsyncIterator()
        #expect(try await first.next() == Data("x".utf8))
        #expect(try await second.next() == Data("y".utf8), "a second read continues the same stream")
    }

    @Test("a stream that ends with a partial line delivers it, and nothing after the close")
    func streamCloseFlushesTheTail() async throws {
        let handle = ByteNativeHandle()
        handle.emit(Data("done\npartial".utf8))
        handle.end()
        handle.emit(Data("late".utf8))
        #expect(try await collect(handle.stdoutLines) == [Data("done".utf8), Data("partial".utf8)])
    }

    @Test("a stream failure reaches the line port after the lines before it")
    func failureIsPropagated() async throws {
        struct Boom: Error {}
        let (bytes, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(Data("ok\nhalf".utf8))
        continuation.finish(throwing: Boom())
        var lines: [Data] = []
        await #expect(throws: Boom.self) {
            for try await line in bytes.splittingLines() { lines.append(line) }
        }
        #expect(lines == [Data("ok".utf8)])
    }

    @Test("multi-megabyte chunks pass through whole and split into the right lines")
    func largeChunks() async throws {
        // 3 MiB of pseudo-random bytes (NULs, CRs and LFs included), in uneven pieces.
        var generator = SystemRandomNumberGenerator()
        let payload = Data((0..<(3 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let handle = ByteNativeHandle()
        var offset = 0
        for size in [1, 4_093, 1_048_576, 7, 2_000_000] where offset < payload.count {
            let end = min(offset + size, payload.count)
            handle.emit(Data(payload[offset..<end]))
            offset = end
        }
        handle.emit(Data(payload[offset...]))
        handle.end()
        let chunks = try await collect(handle.stdoutBytes)
        #expect(joined(chunks) == payload)
        #expect(chunks.map(\.count).max() ?? 0 >= 1_048_576, "a big chunk is not re-cut")

        var framer = ProcessLineFramer()
        var lines: [Data] = []
        for chunk in chunks { lines += framer.push(chunk) }
        let tail = framer.drain()
        var rebuilt = Data()
        for line in lines { rebuilt.append(line); rebuilt.append(0x0A) }
        if let tail { rebuilt.append(tail) }
        #expect(rebuilt == payload, "lines and tail rejoin to the original bytes")
    }

    @Test("a byte-native handle's stdin gets the bytes as written, line writes add their newline")
    func nativeStdin() throws {
        let handle = ByteNativeHandle()
        try handle.writeBytes(Data("no newline".utf8))
        try handle.writeBytes(Data([0x00, 0x0D, 0x0A]))
        try handle.writeBytes(Data())
        try handle.writeLine(Data("tail".utf8))
        #expect(handle.stdinBytes == Data("no newline".utf8) + Data([0x00, 0x0D, 0x0A]) + Data("tail\n".utf8))
    }

    // MARK: - The framer

    @Test("the framer finds a newline across chunk boundaries and scans each byte once")
    func framerAcrossChunks() {
        var framer = ProcessLineFramer(trimsCarriageReturn: true)
        #expect(framer.push(Data("ab\r".utf8)).isEmpty)
        #expect(framer.push(Data("\ncd".utf8)) == [Data("ab".utf8)])
        #expect(framer.push(Data("\r\n\r\n".utf8)) == [Data("cd".utf8), Data()])
        #expect(framer.drain() == nil)
        #expect(framer.push(Data("tail".utf8)).isEmpty)
        #expect(framer.drain() == Data("tail".utf8))
        #expect(framer.drain() == nil)
    }
}
