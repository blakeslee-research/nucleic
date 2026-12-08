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
}
#endif
