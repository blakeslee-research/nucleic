import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// A release must not wait on the NEXT agent's worktree. Update-on-grant is `git merge <parent>`
/// in the granted waiter's checkout; awaiting it inline made the Control tab's Release button
/// take as long as the merge. The grant is recorded in the table before the hook runs either way,
/// so releasing returns once the table and ledger are settled and the waiter wakes on its own.
@Suite("Hydrangea lock release latency", .serialized)
struct HydrangeaLockReleaseLatencyTests {
    private let dev = LockDomain("dev")
    private func sid(_ s: String) -> SessionID { SessionID(rawValue: s) }

    /// Holds update-on-grant open until the test opens the gate, and records which sessions are
    /// inside the hook at once.
    private actor Gate {
        private(set) var entered: [String] = []
        private(set) var peak = 0
        private var inside = 0
        private var open = false
        private var parked: [CheckedContinuation<Void, Never>] = []

        func enter(_ session: String) async {
            entered.append(session)
            inside += 1
            peak = max(peak, inside)
            if !open { await withCheckedContinuation { parked.append($0) } }
            inside -= 1
        }

        func openGate() {
            open = true
            for c in parked { c.resume() }
            parked = []
        }
    }

    private func waitUntil(_ cond: @Sendable @escaping () async -> Bool) async {
        for _ in 0..<400 {
            if await cond() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func releaseReturnsWhileGrantedWaiterIsStillUpdating() async {
        let lm = HydrangeaLockManager()
        let gate = Gate()
        await lm.setUpdateOnGrant { session, _ in
            if session.rawValue == "waiter" { await gate.enter("waiter") }
            return .clean
        }
        #expect(await lm.acquire(sid("holder"), domain: dev, files: ["f.swift"]) == .granted)
        let waiter = Task { await lm.acquire(sid("waiter"), domain: dev, files: ["f.swift"]) }
        await waitUntil { await lm.isWaiting(sid("waiter")) }

        // The gate is shut, so the waiter's update-on-grant cannot finish. If `releaseAll` still
        // awaited it, this line would never return.
        await lm.releaseAll(sid("holder"))

        #expect(await lm.heldPaths(sid("holder")).isEmpty)
        #expect(await lm.heldPaths(sid("waiter")) == ["f.swift"])  // grant is already in the table
        await waitUntil { await gate.entered == ["waiter"] }
        #expect(await gate.entered == ["waiter"])                  // the hook did start, off the releaser

        await gate.openGate()
        #expect(await waiter.value == .granted)                    // and the waiter still wakes
    }

    @Test func partialReleaseAlsoReturnsWhileGrantedWaiterIsStillUpdating() async {
        let lm = HydrangeaLockManager()
        let gate = Gate()
        await lm.setUpdateOnGrant { session, _ in
            if session.rawValue == "waiter" { await gate.enter("waiter") }
            return .clean
        }
        #expect(await lm.acquire(sid("holder"), domain: dev, files: ["a", "b"]) == .granted)
        let waiter = Task { await lm.acquire(sid("waiter"), domain: dev, files: ["a"]) }
        await waitUntil { await lm.isWaiting(sid("waiter")) }

        await lm.release(sid("holder"), paths: ["a"])

        #expect(await lm.heldPaths(sid("holder")) == ["b"])
        #expect(await lm.heldPaths(sid("waiter")) == ["a"])
        await gate.openGate()
        #expect(await waiter.value == .granted)
    }

    @Test func differentSessionsUpdateOnGrantConcurrently() async {
        let lm = HydrangeaLockManager()
        let gate = Gate()
        await lm.setUpdateOnGrant { session, _ in
            if session.rawValue != "holder" { await gate.enter(session.rawValue) }
            return .clean
        }
        #expect(await lm.acquire(sid("holder"), domain: dev, files: ["x", "y"]) == .granted)
        let first = Task { await lm.acquire(sid("w1"), domain: dev, files: ["x"]) }
        let second = Task { await lm.acquire(sid("w2"), domain: dev, files: ["y"]) }
        await waitUntil { await lm.isWaiting(sid("w1")) }
        await waitUntil { await lm.isWaiting(sid("w2")) }

        await lm.releaseAll(sid("holder"))

        // Both merges are in flight together: one waiter's git work does not queue behind the
        // other's, so N granted waiters cost one merge of wall-clock, not N.
        await waitUntil { await gate.peak == 2 }
        #expect(await gate.peak == 2)

        await gate.openGate()
        #expect(await first.value == .granted)
        #expect(await second.value == .granted)
    }
}
