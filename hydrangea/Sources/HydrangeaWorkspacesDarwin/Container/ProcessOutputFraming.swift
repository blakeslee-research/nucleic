#if os(macOS)
import Foundation

// The output framing ``ContainerizedProcessHandle`` shares with the embedding app's host
// `ProcessHandle` (C1 W5 move): copied verbatim from the app's ProcessHost.swift, which keeps its own
// until its launcher moves into the SDK, so a guest's output is split into lines byte for byte as a
// host process's is. Module-internal, so nothing outside this target sees a second copy.

/// A thread-safe "last time output was seen" marker for one process, sampled by the host's stall
/// monitor to tell a busy-but-quiet command from a wedged one. Backed by `DispatchTime` uptime nanos
/// (monotonic — immune to wall-clock jumps). Bumped from the stdout/stderr chunk sinks.
final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = DispatchTime.now().uptimeNanoseconds
    func bump() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); nanos = now; lock.unlock()
    }
    var lastNanos: UInt64 { lock.lock(); defer { lock.unlock() }; return nanos }
}

/// Newline framing for raw byte chunks (guest stdio arrives over vsock in arbitrary pieces).
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    /// Number of bytes at the front of `buffer` already inspected for a newline. A native
    /// stream-json event can be several megabytes when a Write tool carries a large file, and
    /// pipe reads deliver that one line in many small chunks. Restarting the search at byte zero
    /// for every chunk makes framing quadratic in the tool input's length and can wedge the decode
    /// loop even though no bytes were lost.
    private var scannedCount = 0

    /// Append a chunk; return every complete line it produced (newline stripped, CR-trimmed).
    func push(_ chunk: Data) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        buffer.append(chunk)
        var lines: [Data] = []
        var start = buffer.startIndex
        // Everything before `scannedCount` was proven newline-free by an earlier push. Begin at
        // the first newly appended byte; after finding a newline, scan the remainder normally.
        var searchStart = buffer.index(
            buffer.startIndex, offsetBy: min(scannedCount, buffer.count))
        while searchStart < buffer.endIndex,
              let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
            var line = Data(buffer[start..<newline])
            if line.last == 0x0D { line.removeLast() }
            lines.append(line)
            start = buffer.index(after: newline)
            searchStart = start
        }
        // Rebase the unconsumed remainder so indices stay zero-based.
        buffer = start == buffer.startIndex ? buffer : Data(buffer[start...])
        // The entire remainder has now been searched. The next push only needs to inspect bytes
        // appended after it, making total scan work linear in the stream size.
        scannedCount = buffer.count
        return lines
    }

    /// Any trailing bytes with no terminating newline (flushed at EOF).
    func drain() -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        defer {
            buffer.removeAll()
            scannedCount = 0
        }
        return buffer
    }
}
#endif
