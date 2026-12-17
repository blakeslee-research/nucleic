// A wait for tests that suspends instead of blocking. A test (or a helper an async test calls) that waits for a
// dedicated thread or a child process with a `DispatchSemaphore` holds a thread of Swift's cooperative pool for the
// whole wait; with more such tests running at once than the machine has cores, the pool starves and unrelated tests
// miss their deadlines (`opt-preexisting-failures`, 2026-12-10). Swift Testing runs a non-async `@Test` on that pool
// too, so every helper here is async.
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A one-shot signal: `signal()` from any thread (a dedicated thread's end, a process's termination handler);
/// `wait(seconds:)` suspends the calling task, without holding a thread, until the signal or the bound. The bound is an
/// async sleep too, cancelled as soon as the signal wins. Every waiter's continuation is resumed exactly once: by the
/// signal or by its own timer, whichever removes it from the table first.
final class AsyncTestLatch: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        var timer: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var signalled = false
    private var waiters: [UInt64: Waiter] = [:]
    private var nextID: UInt64 = 0

    init() {}

    var isSignalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signalled
    }

    /// Wakes every waiter with `true`; later waits return `true` at once. A second signal does nothing.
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

    /// True when the latch was signalled (before or during the wait); false when `seconds` passed first.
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

    #if !os(Windows)
    /// Starts `process` (configured, not yet run; its `terminationHandler` is replaced) and waits for its exit without
    /// holding a thread. True when it exited within `seconds`. Otherwise the process this call started is ended by its
    /// own pid: SIGTERM (`terminate()`), up to 5 s, then SIGKILL if it is still running, up to 5 s more; false.
    static func runProcess(_ process: Process, within seconds: Double) async throws -> Bool {
        let exited = AsyncTestLatch()
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if await exited.wait(seconds: seconds) { return true }
        process.terminate()
        if !(await exited.wait(seconds: 5)), process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = await exited.wait(seconds: 5)
        }
        return false
    }
    #endif
}

@Suite("AsyncTestLatch — a wait that suspends", .timeLimit(.minutes(1)))
struct AsyncTestLatchTests {
    @Test func aSignalBeforeTheWaitReturnsTrueAtOnce() async {
        let latch = AsyncTestLatch()
        latch.signal()
        let started = ContinuousClock.now
        #expect(await latch.wait(seconds: 30))
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func aSignalDuringTheWaitWakesItBeforeTheBound() async {
        let latch = AsyncTestLatch()
        let started = ContinuousClock.now
        Thread.detachNewThread {
            usleep(50_000)
            latch.signal()
        }
        #expect(await latch.wait(seconds: 30))
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    @Test func noSignalReturnsFalseAtTheBound() async {
        let latch = AsyncTestLatch()
        let started = ContinuousClock.now
        #expect(!(await latch.wait(seconds: 0.2)))
        #expect(ContinuousClock.now - started >= .milliseconds(200))
        #expect(!latch.isSignalled)
        // A signal after a timed-out wait reaches nobody (that continuation was resumed once, by its timer) and
        // makes the next wait return at once.
        latch.signal()
        #expect(await latch.wait(seconds: 30))
    }

    @Test func aSecondSignalAndManyWaitersAreEachResumedOnce() async {
        let latch = AsyncTestLatch()
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 { group.addTask { await latch.wait(seconds: 30) } }
            Thread.detachNewThread {
                usleep(50_000)
                latch.signal()
                latch.signal()
            }
            var woken = 0
            for await value in group where value { woken += 1 }
            #expect(woken == 16)
        }
        latch.signal()
        #expect(await latch.wait(seconds: 0))
    }

    #if !os(Windows)
    @Test func aProcessThatOutlivesItsBoundIsEndedByItsPid() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        let started = ContinuousClock.now
        #expect(!(try await AsyncTestLatch.runProcess(process, within: 0.3)))
        #expect(!process.isRunning)
        #expect(ContinuousClock.now - started < .seconds(25))

        let quick = Process()
        quick.executableURL = URL(fileURLWithPath: "/bin/sh")
        quick.arguments = ["-c", "exit 3"]
        #expect(try await AsyncTestLatch.runProcess(quick, within: 30))
        #expect(quick.terminationStatus == 3)
    }
    #endif
}
