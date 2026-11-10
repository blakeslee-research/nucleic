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

    private static func lockingChild(path: String) -> (executable: String, arguments: [String])? {
        let fm = FileManager.default
        for python in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
        where fm.isExecutableFile(atPath: python) {
            return (python, [
                "-c",
                "import fcntl,sys,time\nf=open(sys.argv[1],'a')\nfcntl.flock(f,fcntl.LOCK_EX)\n"
                    + "print('locked',flush=True)\ntime.sleep(60)\n",
                path,
            ])
        }
        for perl in ["/usr/bin/perl", "/usr/local/bin/perl"] where fm.isExecutableFile(atPath: perl) {
            return (perl, [
                "-e",
                "use Fcntl qw(:flock); $|=1; open(my $f, '>>', $ARGV[0]) or exit 3; "
                    + "flock($f, LOCK_EX) or exit 4; print \"locked\\n\"; sleep 60;",
                path,
            ])
        }
        return nil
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
        defer { if process.isRunning { process.terminate() } }
        let reader = output.fileHandleForReading
        let ready = await Task.detached { () -> Bool in
            var seen = Data()
            while !String(decoding: seen, as: UTF8.self).contains("locked") {
                let chunk = reader.availableData
                if chunk.isEmpty { return false }
                seen.append(chunk)
            }
            return true
        }.value
        try #require(ready, "the child never took the slot")

        let cap = HydrangeaHostGitCap(directory: directory, limit: 1, maxWait: 0.1)
        #expect(try await cap.acquire() == nil)
        #expect(cap.fallbacks == 1)

        process.terminate()
        process.waitUntilExit()
        let slot = try #require(try await cap.acquire())
        #expect(slot.index == 0)
        cap.release(slot)
    }
}
