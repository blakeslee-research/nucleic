import Foundation
import Testing

@testable import HydrangeaCore

/// The process-wide bound on live `GitRunner` children (`GitRunner.maxConcurrentSpawns`): launch
/// opened ~1,000 descriptors because ~60 git spawns ran at once. The gate type is exercised
/// directly, without spawning git; the integration cases at the bottom run `/bin/sh`.
@Suite("Git spawn gate", .serialized)
struct GitSpawnGateTests {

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
