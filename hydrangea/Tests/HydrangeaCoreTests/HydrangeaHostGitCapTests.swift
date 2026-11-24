import Foundation
import Testing

@testable import HydrangeaCore

/// The host-wide git cap (node tenancy §3.11 "Git", T0): processes sharing a slot directory
/// never run more gated git children together than the cap, and every failure falls back to the
/// in-process gate. Separate `HydrangeaHostGitCap` instances stand in for separate processes:
/// each opens its own descriptors, and `flock(2)` excludes per open file description. The shared
/// process cap (`HydrangeaHostGitCap.shared`) is never configured here, so `GitRunner`'s own gate
/// and its suite are untouched.
@Suite("Host git cap", .serialized)
struct HydrangeaHostGitCapTests {
    private actor Tracker {
        private(set) var current = 0
        private(set) var peak = 0
        private(set) var finished = 0

        func enter() {
            current += 1
            peak = max(peak, current)
        }
        func leave() {
            current -= 1
            finished += 1
        }
    }

    private func freshDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("host-git-cap-\(UUID().uuidString)", isDirectory: true)
    }

    private func eventually(
        timeout: TimeInterval = 5, _ condition: @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return condition()
    }

    @Test func twoCapsSharingADirectoryTakeAtMostLimitSlots() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HydrangeaHostGitCap(directory: directory, limit: 2, maxWait: 0)
        let second = HydrangeaHostGitCap(directory: directory, limit: 2, maxWait: 0)
        let a = try #require(first.tryAcquire())
        let b = try #require(second.tryAcquire())
        #expect(a.index != b.index)
        #expect(first.tryAcquire() == nil)
        #expect(second.tryAcquire() == nil)
        first.release(a)
        let c = try #require(second.tryAcquire())
        #expect(c.index == a.index)
        second.release(b)
        second.release(c)
        second.release(c)  // releasing twice does nothing
        #expect(first.heldCount == 0)
        #expect(second.heldCount == 0)
    }

    @Test func twoGatesSharingADirectoryNeverExceedTheHostCap() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostLimit = 3
        // Two "processes", each with an in-process gate wider than the host cap.
        let capA = HydrangeaHostGitCap(directory: directory, limit: hostLimit, maxWait: 30)
        let capB = HydrangeaHostGitCap(directory: directory, limit: hostLimit, maxWait: 30)
        let gateA = GitSpawnGate(limit: 4, hostCap: { capA })
        let gateB = GitSpawnGate(limit: 4, hostCap: { capB })
        let tracker = Tracker()
        let launches = 16
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<launches {
                let gate = index.isMultiple(of: 2) ? gateA : gateB
                group.addTask {
                    try await gate.withSlot {
                        await tracker.enter()
                        try await Task.sleep(nanoseconds: 20_000_000)
                        await tracker.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await tracker.finished == launches)
        #expect(await tracker.peak <= hostLimit)
        #expect(capA.fallbacks == 0)
        #expect(capB.fallbacks == 0)
        #expect(capA.heldCount == 0)
        #expect(capB.heldCount == 0)
        #expect(gateA.inUse == 0)
        #expect(gateB.inUse == 0)
        #expect(gateA.hostSlotsHeld == 0)
    }

    @Test func aSmallerLimitUsesOnlyTheLowSlots() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let wide = HydrangeaHostGitCap(directory: directory, limit: 6, maxWait: 0)
        let narrow = HydrangeaHostGitCap(directory: directory, limit: 2, maxWait: 0)
        var held: [HydrangeaHostGitCap.Slot] = []
        while let slot = narrow.tryAcquire() { held.append(slot) }
        #expect(held.map(\.index).sorted() == [0, 1])
        var wideHeld: [HydrangeaHostGitCap.Slot] = []
        while let slot = wide.tryAcquire() { wideHeld.append(slot) }
        // Together never more than the larger limit.
        #expect(held.count + wideHeld.count == 6)
        for slot in held { narrow.release(slot) }
        for slot in wideHeld { wide.release(slot) }
    }

    @Test func aFullCapFallsBackAfterTheBoundedWait() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0)
        let slot = try #require(holder.tryAcquire())
        defer { holder.release(slot) }
        let waiter = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0.2)
        let started = Date()
        let got = try await waiter.acquire()
        #expect(got == nil)
        #expect(Date().timeIntervalSince(started) >= 0.2)
        #expect(waiter.fallbacks == 1)
        #expect(waiter.unusable == nil)  // busy, not broken
    }

    @Test func anUnusableDirectoryFallsBackAtOnce() async throws {
        let parent = freshDirectory()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        // A regular file where the slot directory must go.
        let blocked = parent.appendingPathComponent("slots")
        try Data("x".utf8).write(to: blocked)
        let cap = HydrangeaHostGitCap(directory: blocked, limit: 2, maxWait: 30)
        let started = Date()
        #expect(try await cap.acquire() == nil)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(cap.unusable != nil)
        #expect(cap.fallbacks == 1)

        // Through a gate: the call still runs, on the in-process slot alone.
        let gate = GitSpawnGate(limit: 2, hostCap: { cap })
        let ran = try await gate.withSlot { true }
        #expect(ran)
        #expect(gate.inUse == 0)
        #expect(gate.hostSlotsHeld == 0)
    }

    @Test func aCancelledHostWaitGivesTheInProcessSlotBack() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0)
        let slot = try #require(holder.tryAcquire())
        defer { holder.release(slot) }
        let cap = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 30)
        let gate = GitSpawnGate(limit: 1, hostCap: { cap })
        let waiter = Task { try await gate.acquire() }
        // Parked on the host cap while holding the gate's only in-process slot.
        #expect(await eventually { gate.inUse == 1 })
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(gate.inUse == 0)
        #expect(gate.hostSlotsHeld == 0)
        #expect(cap.heldCount == 0)
    }

    @Test func aGateWithoutACapBehavesAsBefore() async throws {
        let gate = GitSpawnGate(limit: 2)
        try await gate.acquire()
        #expect(gate.inUse == 1)
        #expect(gate.hostSlotsHeld == 0)
        gate.release()
        #expect(gate.inUse == 0)
    }

    @Test func theDefaultDirectoryIsPerUserAndShort() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        #expect(HydrangeaHostGitCap.defaultDirectory(home: home).path
            == "/Users/someone/.hydrangea/run/git-slots")
    }

    // MARK: - Across processes

    /// The child first clears its signal mask: on Linux, Foundation's `Process` passes on the mask of
    /// the spawning thread, and a test's pool thread blocks SIGTERM, which `terminate()` sends.
    private static func lockingChild(path: String) -> (executable: String, arguments: [String])? {
        let fm = FileManager.default
        for python in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
        where fm.isExecutableFile(atPath: python) {
            return (python, [
                "-c",
                "import fcntl,signal,sys,time\nsignal.pthread_sigmask(signal.SIG_SETMASK,[])\n"
                    + "f=open(sys.argv[1],'a')\nfcntl.flock(f,fcntl.LOCK_EX)\n"
                    + "print('locked',flush=True)\ntime.sleep(60)\n",
                path,
            ])
        }
        for perl in ["/usr/bin/perl", "/usr/local/bin/perl"] where fm.isExecutableFile(atPath: perl) {
            return (perl, [
                "-e",
                "use Fcntl qw(:flock); use POSIX (); "
                    + "POSIX::sigprocmask(POSIX::SIG_SETMASK(), POSIX::SigSet->new) or exit 5; "
                    + "$|=1; open(my $f, '>>', $ARGV[0]) or exit 3; "
                    + "flock($f, LOCK_EX) or exit 4; print \"locked\\n\"; sleep 60;",
                path,
            ])
        }
        return nil
    }

    // MARK: - Waiting on a child without a run loop

    /// A child wait that ran out; thrown so the test fails saying what it was waiting for.
    private struct ChildWaitFailed: Error, CustomStringConvertible {
        let description: String
    }

    /// Carries a result from a thread that may block (a pipe read) to the awaiting test.
    private final class ChildReadResult: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> Bool? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Makes sure `process` is dead and cannot outlive the test: SIGTERM, then SIGKILL by pid while the
    /// pid still names a process.
    private static func ensureDead(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        if process.isRunning { process.terminate() }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// Whether the child has exited. `isRunning` is Foundation's own bookkeeping; a pid that no
    /// longer exists (`ESRCH`) proves the exit even if that bookkeeping is stale.
    private static func hasExited(_ process: Process) -> Bool {
        if !process.isRunning { return true }
        return kill(process.processIdentifier, 0) == -1 && errno == ESRCH
    }

    /// Waits until the child has really exited, bounded and independent of any run loop
    /// (`Process.waitUntilExit()` spins the calling thread's run loop and, from a test on a
    /// cooperative-pool thread, can miss the termination notification and wait for ever). On the
    /// bound the child is killed and the wait throws.
    private static func waitForExit(
        of process: Process, _ what: String, bound: Duration = .seconds(30)
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while !hasExited(process) {
            if ContinuousClock.now >= deadline {
                ensureDead(process)
                throw ChildWaitFailed(
                    description: "timed out after \(bound) waiting for \(what) to exit; the child was killed")
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Waits, bounded, for the child to print `locked` (the slot is then held). False when it exits
    /// without printing, or on the bound (the child is then killed, which also ends the read).
    private static func waitForLockedLine(
        _ process: Process, output: Pipe, bound: Duration = .seconds(30)
    ) async -> Bool {
        let reader = output.fileHandleForReading
        let result = ChildReadResult()
        DispatchQueue.global().async {
            var seen = Data()
            while !String(decoding: seen, as: UTF8.self).contains("locked") {
                let chunk = reader.availableData
                if chunk.isEmpty { result.set(false); return }
                seen.append(chunk)
            }
            result.set(true)
        }
        let deadline = ContinuousClock.now.advanced(by: bound)
        while true {
            if let done = result.get() { return done }
            if ContinuousClock.now >= deadline {
                ensureDead(process)
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aSlotHeldByAnotherProcessCountsAndFreesWhenItDies() async throws {
        let directory = freshDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let child = Self.lockingChild(path: directory.appendingPathComponent("slot-0.lock").path)
        else {
            print("skipped: neither python3 nor perl is available to hold a slot from a child")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: child.executable)
        process.arguments = child.arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { Self.ensureDead(process) }
        let ready = await Self.waitForLockedLine(process, output: output)
        try #require(ready, "the child never took the slot")

        let cap = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0.1)
        #expect(try await cap.acquire() == nil)
        #expect(cap.fallbacks == 1)

        // Wait until the child has really exited (bounded, no run loop) before asserting.
        process.terminate()
        try await Self.waitForExit(of: process, "the slot-holding child after terminate()")
        let slot = try #require(try await cap.acquire())
        #expect(slot.index == 0)
        cap.release(slot)
    }
}

// MARK: - The cap made observable (Canary 1040 launch investigation)

/// `git host cap: waited <n> ms (slots <held>/<limit>)`: a slow or fallen-back host wait is
/// reported through the gate, at most once per interval, with the waits in between counted into
/// the next line; a free cap says nothing.
extension HydrangeaHostGitCapTests {
    @Test func aSlowHostWaitIsReportedOncePerIntervalThroughTheGate() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0)
        let held = try #require(holder.tryAcquire())
        defer { holder.release(held) }
        let waiter = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0.3)
        let lines = HostCapNoticeLines()
        let gate = GitSpawnGate(
            limit: 2, hostCap: { waiter },
            hostCapNotices: GitHostCapWaitNotices(sink: { lines.add($0) }))

        try await gate.withSlot {}
        #expect(lines.all.count == 1, "lines: \(lines.all)")
        let line = try #require(lines.all.first)
        #expect(line.hasPrefix("git host cap: waited "), "line: \(line)")
        #expect(line.hasSuffix(" ms (slots 0/1) fallback=in-process"), "line: \(line)")
        let waited = line.dropFirst("git host cap: waited ".count).prefix { $0.isNumber }
        #expect((Int(waited) ?? 0) >= 300, "line: \(line)")

        // Inside the interval: counted, not logged.
        try await gate.withSlot {}
        #expect(lines.all.count == 1)
        #expect(gate.inUse == 0)
        #expect(gate.hostSlotsHeld == 0)
    }

    @Test func aFreeHostCapIsSilent() async throws {
        let directory = freshDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cap = HydrangeaHostGitCap(directory: directory, limit: 2, maxWait: 5)
        let lines = HostCapNoticeLines()
        let gate = GitSpawnGate(
            limit: 2, hostCap: { cap },
            hostCapNotices: GitHostCapWaitNotices(sink: { lines.add($0) }))
        try await gate.acquire()
        #expect(gate.hostSlotsHeld == 1)
        gate.release()
        #expect(cap.heldCount == 0)
        #expect(lines.all.isEmpty)
    }

    @Test func waitsInsideTheIntervalAreCountedIntoTheNextLine() {
        let notices = GitHostCapWaitNotices()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(notices.record(
            waitedMilliseconds: 5, held: 1, limit: 6, fellBack: false, now: start) == nil)
        #expect(notices.record(
            waitedMilliseconds: 250, held: 3, limit: 6, fellBack: false, now: start)
            == "git host cap: waited 250 ms (slots 3/6)")
        #expect(notices.record(
            waitedMilliseconds: 450, held: 6, limit: 6, fellBack: false,
            now: start.addingTimeInterval(1)) == nil)
        #expect(notices.record(
            waitedMilliseconds: 2_000, held: 6, limit: 6, fellBack: true,
            now: start.addingTimeInterval(2)) == nil)
        // A fast wait is neither logged nor counted.
        #expect(notices.record(
            waitedMilliseconds: 3, held: 2, limit: 6, fellBack: false,
            now: start.addingTimeInterval(3)) == nil)
        #expect(notices.record(
            waitedMilliseconds: 120, held: 4, limit: 6, fellBack: false,
            now: start.addingTimeInterval(11))
            == "git host cap: waited 120 ms (slots 4/6) (+2 more since the last line, max 2000 ms)")
    }
}

private final class HostCapNoticeLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
