import Foundation
import Testing
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import NucleicCore

private let dev = LockDomain("dev")
private func sid(_ s: String) -> SessionID { SessionID(rawValue: s) }

/// Poll `cond` until true or the timeout — for asserting that a backgrounded `acquire` has
/// parked in the queue before we trigger the release that should grant it.
private func waitUntil(_ cond: @Sendable @escaping () async -> Bool, _ timeoutMs: Int = 2000) async {
    var elapsed = 0
    while elapsed < timeoutMs {
        if await cond() { return }
        try? await Task.sleep(for: .milliseconds(5))
        elapsed += 5
    }
}

@Suite("LockManager — dedicated file locks", .serialized)
struct LockManagerTests {
    @Test func sameSessionOwnershipInAnotherDomainDoesNotSatisfyAnAcquire() async {
        let other = LockDomain("other")
        let lm = LockManager()
        #expect(await lm.acquire(sid("worker"), domain: dev, files: ["x"]) == .granted)
        #expect(await lm.acquire(sid("holder"), domain: other, files: ["x"]) == .granted)
        let acquire = Task { await lm.acquire(sid("worker"), domain: other, files: ["x"]) }
        await waitUntil { await lm.isWaiting(sid("worker")) }
        #expect(
            await lm.state(in: other).waiters == [
                .init(session: sid("worker"), delta: ["x"])
            ])
        await lm.release(sid("holder"), paths: ["x"])
        #expect(await acquire.value == .granted)
    }

    @Test func sameFileBlocksThenGrantsOnRelease() async {
        let lm = LockManager()
        #expect(await lm.acquire(sid("a"), domain: dev, files: ["x"]) == .granted)
        let asker = Task { await lm.acquire(sid("b"), domain: dev, files: ["x"]) }
        await waitUntil { await lm.isWaiting(sid("b")) }
        #expect(await lm.heldPaths(sid("b")).isEmpty)        // holds nothing while blocked
        await lm.release(sid("a"), paths: ["x"])
        #expect(await asker.value == .granted)
        #expect(await lm.heldPaths(sid("b")) == ["x"])
    }

    /// A fresh session needing {a, b} where b is held holds **neither** while queued — so it
    /// never blocks another session from the free file `a`.
    @Test func freshAcquisitionIsAllOrNothing() async {
        let lm = LockManager()
        #expect(await lm.acquire(sid("a"), domain: dev, files: ["b.swift"]) == .granted)
        let asker = Task { await lm.acquire(sid("b"), domain: dev, files: ["a.swift", "b.swift"]) }
        await waitUntil { await lm.isWaiting(sid("b")) }
        #expect(await lm.heldPaths(sid("b")).isEmpty)        // not even the free a.swift
        // Another session still takes the free a.swift — the queued one isn't holding it.
        #expect(await lm.acquire(sid("c"), domain: dev, files: ["a.swift"]) == .granted)
        await lm.release(sid("a"), paths: ["b.swift"])
        await lm.release(sid("c"), paths: ["a.swift"])
        #expect(await asker.value == .granted)
        #expect(await lm.heldPaths(sid("b")) == ["a.swift", "b.swift"])
    }

    @Test func directoryLockBlocksFileUnderItButNotSiblings() async {
        let lm = LockManager()
        #expect(await lm.acquire(sid("a"), domain: dev, files: ["src/"]) == .granted)
        let asker = Task { await lm.acquire(sid("b"), domain: dev, files: ["src/auth/Login.swift"]) }
        await waitUntil { await lm.isWaiting(sid("b")) }
        #expect(await lm.acquire(sid("c"), domain: dev, files: ["src2/Other.swift"]) == .granted)
        await lm.release(sid("a"), paths: ["src/"])
        #expect(await asker.value == .granted)
    }

    /// Two sessions each holding a file the other is queued for is a true deadlock: A holds x and
    /// waits for y, B holds y and waits for x. Both sessions are flagged.
    @Test func mutualHoldAndWaitIsDeadlock() async {
        let lm = LockManager()
        #expect(await lm.acquire(sid("a"), domain: dev, files: ["x"]) == .granted)
        #expect(await lm.acquire(sid("b"), domain: dev, files: ["y"]) == .granted)
        let wa = Task { await lm.acquire(sid("a"), domain: dev, files: ["x", "y"]) }
        let wb = Task { await lm.acquire(sid("b"), domain: dev, files: ["x", "y"]) }
        await waitUntil { await lm.deadlockedSessions().count == 2 }
        #expect(await lm.deadlockedSessions() == [sid("a"), sid("b")])
        // Releasing one holder breaks the cycle and lets the other proceed.
        await lm.releaseAll(sid("a"))
        #expect(await wb.value == .granted)
        wa.cancel()
    }

    /// An update-on-grant conflict keeps the lock and surfaces `.updateConflict` to the caller.
    @Test func updateConflictKeepsLockAndSignalsCaller() async {
        let lm = LockManager()
        await lm.setUpdateOnGrant { _, _ in .conflicted(["x"]) }
        _ = await lm.acquire(sid("a"), domain: dev, files: ["x"])
        let w = Task { await lm.acquire(sid("b"), domain: dev, files: ["x"]) }
        await waitUntil { await lm.isWaiting(sid("b")) }
        await lm.release(sid("a"), paths: ["x"])
        #expect(await w.value == .updateConflict(["x"]))
        #expect(await lm.heldPaths(sid("b")) == ["x"])            // lock kept despite the conflict
    }

    // MARK: Reconcile-loop liveness (LOCKING §4.4)

    // MARK: Chat-log lifecycle events (host hook)

}
