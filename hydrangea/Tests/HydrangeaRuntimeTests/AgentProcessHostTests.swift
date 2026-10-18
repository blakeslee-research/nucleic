import Foundation
import Testing
import HydrangeaRuntime

#if !os(Windows)
@Suite struct AgentProcessHostTests {
    /// A large Write arrives as one newline-free JSON object split across many pipe reads. Framing
    /// must inspect each byte once rather than rescanning the growing prefix after every chunk.
    /// Keep this direct (rather than relying on OS pipe chunk sizes) so the regression reliably
    /// exercises thousands of boundaries, then prove the delimiter and following event stay intact.
    @Test(.timeLimit(.minutes(1))) func lineSplitterHandlesMultiMegabyteWriteIncrementally() throws {
        let splitter = LineSplitter()
        let chunk = Data(repeating: UInt8(ascii: "W"), count: 1_024)
        let chunkCount = 4_096  // 4 MiB spread across 4,096 native-stream chunks

        for _ in 0..<chunkCount {
            #expect(splitter.push(chunk).isEmpty)
        }

        let lines = splitter.push(Data("\nnext-event\n".utf8))
        try #require(lines.count == 2)
        #expect(lines[0].count == chunk.count * chunkCount)
        #expect(lines[0].first == UInt8(ascii: "W"))
        #expect(lines[0].last == UInt8(ascii: "W"))
        #expect(String(decoding: lines[1], as: UTF8.self) == "next-event")
        #expect(splitter.drain() == nil)
    }

    /// A stdout line far larger than the OS pipe buffer must arrive intact, and the
    /// line after it must still be delivered. This is the regression behind a big
    /// tool-result truncating mid-line — which dropped everything the agent streamed
    /// afterward (its final answer + the result event), so the turn "never returned".
    @Test(.timeLimit(.minutes(1))) func largeLineIsNotTruncatedAndStreamContinues() async throws {
        let bigCount = 300_000  // well past a 64KB pipe buffer
        let script = "head -c \(bigCount) /dev/zero | tr '\\000' 'A'; printf '\\n'; printf 'done\\n'"
        let host = AgentProcessHost()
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

    /// Stop must always settle, even when the process's `wait()` never resolves — the case behind the
    /// "inconsistent Stop" on containerized sessions, where the guest wait/stdio RPC can wedge so the
    /// line streams never EOF and the decode loop hangs. `terminate` escalates SIGTERM → SIGKILL and,
    /// when the kill still doesn't resolve `wait()`, force-closes the streams so a consumer blocked on
    /// `stdoutLines` is released.
    @Test(.timeLimit(.minutes(1))) func terminateForceClosesStreamsWhenWaitNeverResolves() async {
        let handle = StallingHandle()
        let grace: UInt64 = 50_000_000  // 50ms
        await handle.terminate(graceNanos: grace)

        #expect(handle.didForceClose)
        #expect(handle.deliveredSignals.contains(SIGTERM))
        #expect(handle.deliveredSignals.contains(SIGKILL))
        // The streams must be finished — a consumer iterating them now completes instead of hanging.
        var produced = 0
        do { for try await _ in handle.stdoutLines { produced += 1 } } catch {}
        #expect(produced == 0)
    }

    /// A responsive process that exits on the first signal must NOT be force-killed or have its
    /// streams force-closed — the escalation is only for a wedged wait.
    @Test(.timeLimit(.minutes(1))) func terminateLeavesAResponsiveProcessAlone() async {
        let handle = StallingHandle(exitsAfterFirstSignal: true)
        await handle.terminate(graceNanos: 1_000_000_000)
        #expect(handle.deliveredSignals == [SIGTERM])  // exited on SIGTERM; no SIGKILL escalation
        #expect(!handle.didForceClose)
    }

}

private final class StallingHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let outCont: AsyncThrowingStream<Data, Error>.Continuation
    private let errCont: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var signals: [Int32] = []
    private var forceClosed = false
    private let exitsAfterFirstSignal: Bool

    init(exitsAfterFirstSignal: Bool = false) {
        self.exitsAfterFirstSignal = exitsAfterFirstSignal
        (stdoutLines, outCont) = AsyncThrowingStream.makeStream()
        (stderrLines, errCont) = AsyncThrowingStream.makeStream()
    }

    var deliveredSignals: [Int32] { lock.withLock { signals } }
    var didForceClose: Bool { lock.withLock { forceClosed } }

    var processID: Int32 { 4242 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) { lock.withLock { signals.append(sig) } }

    func wait() async -> Int32 {
        if exitsAfterFirstSignal {
            while lock.withLock({ signals.isEmpty }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return 0
        }
        while true { try? await Task.sleep(nanoseconds: 50_000_000) }  // never exits
    }

    func forceCloseStreams() {
        lock.withLock { forceClosed = true }
        outCont.finish()
        errCont.finish()
    }
}
#endif
