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

    private func freshDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("host-git-cap-\(UUID().uuidString)", isDirectory: true)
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
}
