#if os(Linux)
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesLinux

/// C5 §8.19 on the Linux process handles: the host-kernel exec is byte-native over real pipes, and
/// the micro-VM handle's stdio adapters pass bytes through unframed.
@Suite("Linux process handles: the byte-stream port", .serialized)
struct ProcessByteStreamLinuxTests {
    private func launch(
        _ executable: String, _ arguments: [String] = [], stdin: StdinMode = .closed
    ) throws -> HostKernelExecProcess {
        try HostKernelExecProcess(
            executable: executable, arguments: arguments,
            pidFile: "/tmp/hydrangea-byte-test-\(UUID().uuidString).pid", stdinMode: stdin)
    }

    private func drain(_ stream: AsyncThrowingStream<Data, Error>) -> Task<Data, Never> {
        Task {
            var all = Data()
            do { for try await chunk in stream { all.append(chunk) } } catch {}
            return all
        }
    }

    @Test("a host-kernel exec is byte-native, and its stdout is the bytes written: NUL, CRLF, no final newline")
    func hostKernelOutputIsExact() async throws {
        let process = try launch("/bin/sh", ["-c", #"printf 'a\000b\r\n\nc\r\rend'; printf 'e\0' >&2"#])
        #expect(process.hasByteStreams)
        let out = drain(process.stdoutBytes)
        let err = drain(process.stderrBytes)
        #expect(await process.wait() == 0)
        #expect(await out.value == Data([0x61, 0x00, 0x62, 0x0D, 0x0A, 0x0A, 0x63, 0x0D, 0x0D, 0x65, 0x6E, 0x64]))
        #expect(await err.value == Data([0x65, 0x00]))
    }

    @Test("the line port over a host-kernel exec splits at LF, keeps CR, and delivers the unterminated tail")
    func hostKernelLineAdapter() async throws {
        let process = try launch("/bin/sh", ["-c", #"printf 'one\r\ntwo\n\nlast'"#])
        var lines: [Data] = []
        for try await line in process.stdoutLines { lines.append(line) }
        #expect(lines == [Data("one\r".utf8), Data("two".utf8), Data(), Data("last".utf8)])
        #expect(await process.wait() == 0)
    }

    @Test("stdin bytes reach the process exactly: pieces without newlines, a NUL, then EOF")
    func hostKernelStdinIsExact() async throws {
        let process = try launch("/bin/cat", stdin: .pipe)
        let out = drain(process.stdoutBytes)
        let pieces = [Data("no newline".utf8), Data([0x00, 0x0D]), Data(), Data([0x0A, 0xFF]), Data("end".utf8)]
        for piece in pieces { try process.writeBytes(piece) }
        try process.writeLine(Data("L".utf8))
        process.closeStdin()
        #expect(await process.wait() == 0)
        #expect(await out.value == pieces.reduce(Data(), +) + Data("L\n".utf8))
    }

    @Test("several megabytes through a real pipe come back unchanged")
    func hostKernelLargeRoundTrip() async throws {
        var generator = SystemRandomNumberGenerator()
        let payload = Data((0..<(3 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let process = try launch("/bin/cat", stdin: .pipe)
        let out = drain(process.stdoutBytes)
        // Written from another task: cat's stdout fills while this one is still writing.
        let writing = Task.detached {
            var offset = 0
            while offset < payload.count {
                let end = min(offset + 300_007, payload.count)
                try? process.writeBytes(Data(payload[offset..<end]))
                offset = end
            }
            process.closeStdin()
        }
        await writing.value
        #expect(await process.wait() == 0)
        let received = await out.value
        #expect(received.count == payload.count)
        #expect(received == payload)
    }

    @Test("a closed stdin refuses bytes, as it refuses lines")
    func hostKernelClosedStdin() throws {
        let process = try launch("/bin/true")
        #expect(throws: (any Error).self) { try process.writeBytes(Data("x".utf8)) }
        #expect(throws: (any Error).self) { try process.writeLine(Data("x".utf8)) }
    }

    @Test("the micro-VM stdio adapters pass chunks through unframed and end the stream once")
    func microVMAdapters() async throws {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let writer = MicroVMOutputWriter(continuation)
        try writer.write(Data("par".utf8))
        try writer.write(Data())
        try writer.write(Data([0x00, 0x0D, 0x0A]))
        try writer.close()
        try writer.close()
        try writer.write(Data("late".utf8))
        var chunks: [Data] = []
        for try await chunk in stream { chunks.append(chunk) }
        #expect(chunks == [Data("par".utf8), Data([0x00, 0x0D, 0x0A])])

        let stdin = MicroVMStdin()
        stdin.write(Data("raw".utf8))
        stdin.write(Data())
        stdin.send(Data("line".utf8))
        stdin.write(Data([0x00]))
        stdin.finish()
        var written: [Data] = []
        for await chunk in stdin.stream() { written.append(chunk) }
        #expect(written == [Data("raw".utf8), Data("line\n".utf8), Data([0x00])])
    }
}
#endif
