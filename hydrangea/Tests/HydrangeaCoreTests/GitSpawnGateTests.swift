import Foundation
import Testing

@testable import HydrangeaCore

/// The process-wide bound on live `GitRunner` children (`GitRunner.maxConcurrentSpawns`): launch
/// opened ~1,000 descriptors because ~60 git spawns ran at once. The gate type is exercised
/// directly, without spawning git; the integration cases at the bottom run `/bin/sh`.
@Suite("Git spawn gate", .serialized)
struct GitSpawnGateTests {
    private actor Tracker {
        private(set) var current = 0
        private(set) var peak = 0
        private(set) var finished = 0
        private(set) var order: [Int] = []

        func enter() {
            current += 1
            peak = max(peak, current)
        }
        func leave() {
            current -= 1
            finished += 1
        }
        func record(_ index: Int) { order.append(index) }
    }

    /// Poll until `condition` holds; a bounded wait so a broken gate fails rather than hangs.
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

    @Test func launchesLimitPlusFourRunLimitAtATime() async throws {
        let limit = 4
        let launches = limit + 4
        let gate = GitSpawnGate(limit: limit)
        let tracker = Tracker()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<launches {
                group.addTask {
                    try await gate.withSlot {
                        await tracker.enter()
                        try await Task.sleep(nanoseconds: 30_000_000)
                        await tracker.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await tracker.finished == launches)
        #expect(await tracker.peak == limit)  // never more than 4, and the 4 really did overlap
        #expect(gate.inUse == 0)
        #expect(gate.waiting == 0)
    }

    @Test func waitersAreServedInArrivalOrder() async throws {
        let gate = GitSpawnGate(limit: 1)
        let tracker = Tracker()
        try await gate.acquire()  // hold the only slot while everyone queues

        let count = 6
        var tasks: [Task<Void, Error>] = []
        for index in 0..<count {
            tasks.append(Task {
                try await gate.acquire()
                await tracker.record(index)
                gate.release()
            })
            // Arrival order is only defined once the previous caller is parked.
            let parked = await eventually { gate.waiting == index + 1 }
            #expect(parked, "caller \(index) never queued")
        }
        gate.release()
        for task in tasks { try await task.value }
        #expect(await tracker.order == Array(0..<count))
        #expect(gate.inUse == 0)
    }

    @Test func aCancelledWaiterLeavesTheQueueWithoutHoldingASlot() async throws {
        let gate = GitSpawnGate(limit: 1)
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        #expect(await eventually { gate.waiting == 1 })
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(gate.waiting == 0)
        #expect(gate.inUse == 1)  // still only the original holder

        gate.release()
        #expect(gate.inUse == 0)
        try await gate.acquire()  // the slot was never lost or double-counted
        #expect(gate.inUse == 1)
        gate.release()
    }

    @Test func aWaiterCancelledBeforeParkingThrowsAndTakesNothing() async throws {
        let gate = GitSpawnGate(limit: 1)
        try await gate.acquire()
        let task = Task {
            // Cancelled before the first suspension point inside `acquire`.
            withUnsafeCurrentTask { $0?.cancel() }
            try await gate.acquire()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(gate.waiting == 0)
        gate.release()
        #expect(gate.inUse == 0)
    }

    @Test func theSlotIsReleasedWhenTheBodyThrows() async {
        struct Boom: Error {}
        let gate = GitSpawnGate(limit: 2)
        for _ in 0..<5 {
            await #expect(throws: Boom.self) {
                try await gate.withSlot { throw Boom() }
            }
        }
        #expect(gate.inUse == 0)
        #expect(gate.waiting == 0)
    }

    // MARK: - GitRunner policy

    @Test func theLimitIsSix() {
        #expect(GitRunner.maxConcurrentSpawns == 6)
    }

    /// Explicit long timeouts (fetch/gc class) and "no deadline" take no slot; short ones and the
    /// unspecified default do.
    @Test func longTimeoutsBypassTheGate() {
        #expect(GitRunner.takesSpawnSlot(timeout: 1))
        #expect(GitRunner.takesSpawnSlot(timeout: 30))
        #expect(GitRunner.takesSpawnSlot(timeout: 120))
        #expect(GitRunner.takesSpawnSlot(timeout: GitRunner.defaultTimeout))
        #expect(!GitRunner.takesSpawnSlot(timeout: 121))
        #expect(!GitRunner.takesSpawnSlot(timeout: 300))
        #expect(!GitRunner.takesSpawnSlot(timeout: 3600))
        #expect(!GitRunner.takesSpawnSlot(timeout: 0))
        #expect(!GitRunner.takesSpawnSlot(timeout: -1))
    }

    /// With every slot of the real gate pinned, a long-timeout call still runs and a gated one
    /// waits — then runs the moment a slot frees.
    @Test func aPinnedGateStopsShortCallsButNotLongOnes() async throws {
        let gate = GitRunner.spawnGate
        try await SpawnGatePinLock.lock.acquire()  // h3-sdk-linux-1 (H1): see `SpawnGatePinLock`
        defer { SpawnGatePinLock.lock.release() }
        var held = 0
        defer { for _ in 0..<held { gate.release() } }
        for _ in 0..<GitRunner.maxConcurrentSpawns {
            try await gate.acquire()
            held += 1
        }
        let sh = GitRunner(executable: "/bin/sh")
        let cwd = FileManager.default.temporaryDirectory.path

        let long = try await sh.run(["-c", "exit 0"], in: cwd, timeout: 300)
        #expect(long.ok)  // no slot needed

        let short = Task { try await sh.run(["-c", "exit 0"], in: cwd, timeout: 30) }
        #expect(await eventually { gate.waiting >= 1 })
        // Parked, not running: nothing has completed while every slot is held.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(gate.waiting >= 1)

        gate.release()
        held -= 1
        let result = try await short.value
        #expect(result.ok)
    }

    @Test func aCancelledGatedCallThrowsCancellationAndFreesItsPlace() async throws {
        let gate = GitRunner.spawnGate
        try await SpawnGatePinLock.lock.acquire()  // h3-sdk-linux-1 (H1): see `SpawnGatePinLock`
        defer { SpawnGatePinLock.lock.release() }
        var held = 0
        defer { for _ in 0..<held { gate.release() } }
        for _ in 0..<GitRunner.maxConcurrentSpawns {
            try await gate.acquire()
            held += 1
        }
        let sh = GitRunner(executable: "/bin/sh")
        let cwd = FileManager.default.temporaryDirectory.path
        let call = Task { try await sh.run(["-c", "exit 0"], in: cwd, timeout: 30) }
        #expect(await eventually { gate.waiting >= 1 })
        call.cancel()
        await #expect(throws: CancellationError.self) { _ = try await call.value }
        // Every slot is still ours: the cancelled call neither took one nor gave one back. (The
        // gate is process-wide, so only `inUse` — not `waiting` — is ours alone to assert.)
        #expect(gate.inUse == GitRunner.maxConcurrentSpawns)
    }
}
