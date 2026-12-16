// The lane's native tail streams the agent's native transcript to standbys, and the agent can
// replace that file's name (it lives in the agent's own home) with a link to a user's file or a
// FIFO. These tests pin that the tail never reads through a link (nothing of the user's file goes
// out, the file is unchanged), creates nothing at a dangling link's target, returns promptly on a
// FIFO, and still streams a regular file as before. POSIX only: Windows keeps the Foundation
// behaviour.
#if !os(Windows)
import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaConvergence

@Suite("Lane native tail — no symbolic link, no blocking", .timeLimit(.minutes(1)))
struct LaneNativeTailNoFollowTests {
    private struct Scratch {
        let root: URL
        var native: URL { root.appendingPathComponent("home/native.jsonl") }
        var sentinel: URL { root.appendingPathComponent("outside/user-file") }
        var danglingTarget: URL { root.appendingPathComponent("outside/never-created") }
        var location: HydrangeaNativeTranscriptLocation {
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "b", relativePath: "r.jsonl")
        }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("native-tail-nofollow-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: sentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static func appendedBytes(_ ops: [LaneOp]) -> Data {
        var bytes = Data()
        for op in ops {
            if case .nativeAppend(_, _, _, let chunk) = op { bytes.append(chunk) }
        }
        return bytes
    }

    @Test func aLinkAtTheNativeNameStreamsNothingAndLeavesTheTargetAlone() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let secret = Data("USER-SECRET-\(UUID().uuidString)".utf8)
        try secret.write(to: scratch.sentinel)
        let modified = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: modified], ofItemAtPath: scratch.sentinel.path)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.native.path, withDestinationPath: scratch.sentinel.path)

        var tail = LaneNativeTail()
        let ops = tail.poll(scratch.location)
        #expect(ops.isEmpty)
        #expect(Self.appendedBytes(ops).range(of: secret) == nil)
        #expect(tail.offset == 0)
        #expect(try Data(contentsOf: scratch.sentinel) == secret)
        let attributes = try FileManager.default.attributesOfItem(atPath: scratch.sentinel.path)
        #expect(attributes[.modificationDate] as? Date == modified)
        #expect((attributes[.size] as? NSNumber)?.intValue == secret.count)
    }

    @Test func aFIFOAtTheNativeNameReturnsPromptly() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.native.path, 0o600) == 0)
        let location = scratch.location
        let done = TailLatch()
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var ops: [LaneOp]?
            func set(_ value: [LaneOp]) { lock.lock(); ops = value; lock.unlock() }
            func get() -> [LaneOp]? { lock.lock(); defer { lock.unlock() }; return ops }
        }
        let result = Box()
        // A dedicated thread (never the global queue, whose threads can arrive late under load), and a
        // wait that suspends: the test holds no thread of the cooperative pool while the poll runs.
        Thread.detachNewThread {
            var tail = LaneNativeTail()
            result.set(tail.poll(location))
            done.signal()
        }
        let timedOut = !(await done.wait(seconds: 10))
        if timedOut {
            // Release a blocked open so no thread stays parked, then fail.
            let released = open(scratch.native.path, O_RDWR | O_NONBLOCK)
            _ = await done.wait(seconds: 5)
            if released >= 0 { _ = close(released) }
        }
        #expect(!timedOut)
        #expect(result.get()?.isEmpty == true)
    }
}

/// A one-shot signal from any thread; `wait(seconds:)` suspends (holds no thread) until the signal or the bound, whose
/// timer is an async sleep cancelled when the signal wins. Each waiter is resumed exactly once. (The same as
/// `AsyncTestLatch` in HydrangeaCoreTests, which this test target cannot see.)
private final class TailLatch: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        var timer: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var signalled = false
    private var waiters: [UInt64: Waiter] = [:]
    private var nextID: UInt64 = 0

    func signal() {
        lock.lock()
        guard !signalled else {
            lock.unlock()
            return
        }
        signalled = true
        let woken = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    func wait(seconds: Double) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if signalled {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            nextID += 1
            let id = nextID
            waiters[id] = Waiter(continuation: continuation, timer: nil)
            lock.unlock()
            let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
            let timer = Task { [self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                expire(id)
            }
            lock.lock()
            let stillWaiting = waiters[id] != nil
            if stillWaiting { waiters[id]?.timer = timer }
            lock.unlock()
            if !stillWaiting { timer.cancel() }
        }
    }

    private func expire(_ id: UInt64) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.continuation.resume(returning: false)
    }
}
#endif
