import Foundation
import HydrangeaWorkspaces

/// One leased command's stdin on the grantor (lease stdin flow control, stage 1, decision C): the
/// bytes the grantor received for the command, in order, and a drain that writes them to the
/// command OFF the grantor's actor. The actor only appends and returns, so a command that does not
/// read its stdin stalls only itself: never another command, another lease, or a heartbeat.
///
/// - A handle that paces (``ProcessStdinPacing``, the Containerization engines) is awaited per
///   element: it returns once the engine's relay has written the bytes into the guest.
/// - Any other handle (the host-kernel pipe, whose write blocks while the pipe is full; a line-only
///   handle) is written with its synchronous port on a DEDICATED thread started for that one write
///   and ended with it: never a thread of the Swift concurrency pool or of a dispatch pool. At most
///   one write per command is in flight, so the threads blocked at once are at most the commands
///   whose engine is not reading. Every blocked write ends when its command's stdin ends: the
///   command exits or is killed (the grantor kills it when the lease ends or the node stops), and
///   the pipe then fails the write (EPIPE; `hydrangead` ignores SIGPIPE).
/// - A write that throws (the command closed its stdin, or exited) ends the writer: the queue is
///   dropped and the grantor is told, which closes the command's stdin and reports it closed.
/// - The end of stdin is queued behind the bytes: the command's stdin is closed once every byte
///   before it was written.
///
/// The queue is bounded by ``maxQueuedBytes`` when set: an input that would pass it is refused
/// (``append(_:)`` returns false) and the grantor drops it like a gap, so its cursor does not move
/// and the borrower's own rules send it again. Nil: unbounded, as the paced engines' streams were
/// before stage 1.
final class HydrangeaLeaseStdinWriter: @unchecked Sendable {
    /// The bound for a handle that does not pace (the host-kernel pipe): what the grantor holds for
    /// a command that does not read, instead of blocking its actor. A paced handle gets none in
    /// stage 1 (the supervisor's ruling of 2026-12-14, pending the owner).
    static let unpacedQueueBytes = 64 * 1024 * 1024

    let maxQueuedBytes: Int?
    private let handle: any ProcessHandle
    private let paced: (any ProcessStdinPacing)?
    private let broken: @Sendable (HydrangeaLeaseStdinWriter, any Error) -> Void

    private let lock = NSLock()
    private var queue: [Data] = []
    private var head = 0
    private var queued = 0
    private var peak = 0
    private var written: UInt64 = 0
    private var closeAfterDrain = false
    private var draining = false
    private var writing = false
    /// Closed, broken or stopped: nothing more is written.
    private var done = false
    /// A line-only handle's unterminated tail. Touched only by the drain (one step at a time, on
    /// the write's thread).
    private final class LineState: @unchecked Sendable {
        var stdin = ProcessLineStdin()
    }
    private let lines = LineState()

    /// - Parameter broken: called once, off the caller's thread, when a write threw.
    init(
        handle: any ProcessHandle, maxQueuedBytes: Int?,
        broken: @escaping @Sendable (HydrangeaLeaseStdinWriter, any Error) -> Void
    ) {
        self.handle = handle
        self.maxQueuedBytes = maxQueuedBytes
        let paced = handle as? any ProcessStdinPacing
        self.paced = paced?.pacesStdin == true && handle.hasByteStreams ? paced : nil
        self.broken = broken
    }

    /// Whether the engine paces this command's stdin.
    var isPaced: Bool { paced != nil }

    /// Queue `data` behind what is queued. False: the bound refuses it (nothing is queued), or
    /// the writer has ended.
    func append(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let start = lock.withLock { () -> Bool? in
            guard !done, !closeAfterDrain else { return nil }
            if let maxQueuedBytes, queued > 0, queued + data.count > maxQueuedBytes { return nil }
            queue.append(data)
            queued += data.count
            peak = max(peak, queued)
            guard !draining else { return false }
            draining = true
            return true
        }
        guard let start else { return false }
        if start { startDrain() }
        return true
    }

    /// Close the command's stdin once everything queued was written.
    func closeWhenDrained() {
        let start = lock.withLock { () -> Bool in
            guard !done, !closeAfterDrain else { return false }
            closeAfterDrain = true
            guard !draining else { return false }
            draining = true
            return true
        }
        if start { startDrain() }
    }

    /// The command is gone (exited, killed, forgotten): drop what is queued. A write in flight
    /// ends with the command's stdin.
    func stop() {
        lock.withLock {
            done = true
            queue = []
            head = 0
            queued = 0
        }
    }

    // MARK: - Observation (tests, diagnostics)

    /// Bytes received and not yet taken by the engine (the one in flight included).
    var queuedBytes: Int { lock.withLock { queued } }
    /// The most bytes ever queued at once.
    var peakQueuedBytes: Int { lock.withLock { peak } }
    /// Bytes the engine took.
    var writtenBytes: UInt64 { lock.withLock { written } }
    /// A write is in flight (blocked in a pipe, or waiting for a paced engine).
    var isWriting: Bool { lock.withLock { writing } }
    /// Nothing is queued and no write is in flight.
    var isIdle: Bool { lock.withLock { !draining } }

    // MARK: - The drain

    private enum Step {
        case write(Data)
        case close
        case idle
    }

    private func startDrain() {
        Task.detached { [self] in await self.drain() }
    }

    private func nextStep() -> Step {
        lock.withLock {
            if !done, head < queue.count {
                let data = queue[head]
                head += 1
                if head > 64, head * 2 > queue.count {
                    queue.removeFirst(head)
                    head = 0
                }
                writing = true
                return .write(data)
            }
            if !done, closeAfterDrain {
                done = true
                writing = true
                return .close
            }
            draining = false
            return .idle
        }
    }

    private func drain() async {
        while true {
            switch nextStep() {
            case .idle:
                return
            case .write(let data):
                do {
                    try await write(data)
                } catch {
                    let first = lock.withLock { () -> Bool in
                        defer {
                            done = true
                            queue = []
                            head = 0
                            queued = 0
                            writing = false
                            draining = false
                        }
                        return !done
                    }
                    if first { broken(self, error) }
                    return
                }
                lock.withLock {
                    queued = max(0, queued - data.count)
                    written += UInt64(data.count)
                    writing = false
                }
            case .close:
                let handle = handle
                let lineOnly = !handle.hasByteStreams
                if lineOnly {
                    let lines = lines
                    try? await Self.onThread { try lines.stdin.finish(to: handle) }
                }
                handle.closeStdin()
                lock.withLock {
                    writing = false
                    draining = false
                }
                return
            }
        }
    }

    private func write(_ data: Data) async throws {
        if let paced {
            try await paced.writeStdinPaced(data)
            return
        }
        let handle = handle
        if handle.hasByteStreams {
            try await Self.onThread { try handle.writeBytes(data) }
        } else {
            // A line-only handle gets whole lines; an unterminated tail waits for its newline or
            // the end of stdin (§8.19). The drain is the only user of `lines`, one step at a time.
            let lines = lines
            try await Self.onThread { try lines.stdin.write(data, to: handle) }
        }
    }

    /// Run a synchronous write on a thread of its own, started for it and ended with it.
    private static func onThread(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let thread = Thread {
                do {
                    try body()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.name = "hydrangea.lease.stdin"
            thread.start()
        }
    }
}
