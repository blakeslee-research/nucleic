import Foundation
import Testing

@testable import NucleicCore

@Suite struct ProcessHostTests {
    /// A stdout line far larger than the OS pipe buffer must arrive intact, and the
    /// line after it must still be delivered. This is the regression behind a big
    /// tool-result truncating mid-line — which dropped everything the agent streamed
    /// afterward (its final answer + the result event), so the turn "never returned".
    @Test(.timeLimit(.minutes(1))) func largeLineIsNotTruncatedAndStreamContinues() async throws {
        let bigCount = 300_000  // well past a 64KB pipe buffer
        let script = "head -c \(bigCount) /dev/zero | tr '\\000' 'A'; printf '\\n'; printf 'done\\n'"
        let host = ProcessHost()
        let handle = try await host.launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", script],
                cwd: FileManager.default.temporaryDirectory.path, stdinMode: .closed))

        var lines: [Data] = []
        for try await line in handle.stdoutLines { lines.append(line) }

        #expect(lines.count == 2)
        #expect(lines.first?.count == bigCount)
        #expect(lines.first?.allSatisfy { $0 == UInt8(ascii: "A") } == true)
        #expect(lines.last.map { String(decoding: $0, as: UTF8.self) } == "done")
    }
}
