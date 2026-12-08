import Foundation
import HydrangeaWorkspaces
import Testing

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

    // MARK: - The framer

}
