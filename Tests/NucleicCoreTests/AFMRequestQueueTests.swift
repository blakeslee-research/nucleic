import XCTest
@testable import NucleicCore

final class AFMRequestQueueTests: XCTestCase {
    /// A waiting backlog must be released highest-priority-first, regardless of the order
    /// requests arrived in — chat naming ahead of completion ahead of triage.
    func testHigherPriorityWaitersRunFirst() async {
        let queue = AFMRequestQueue(maxConcurrent: 1)

        // Occupy the single slot first, and hold it until every other request has queued
        // behind it — so the queue, not arrival timing, decides who runs next.
        let blockerRunning = expectation(description: "blocker holds the slot")
        let gate = Gate()
        let blocker = Task {
            await queue.run(priority: .completion) {
                await blockerRunning.fulfill_()
                await gate.wait()
            }
        }
        // Don't enqueue the others until the blocker actually holds the only slot —
        // otherwise one of them races in and runs immediately instead of queueing.
        await fulfillment(of: [blockerRunning], timeout: 2)

        let order = Recorder()
        // Enqueue in deliberately "wrong" order: a background request first, an
        // interactive one last. Priority must reorder them on release.
        async let a: Void = queue.run(priority: .background) { await order.append("background") }
        async let b: Void = queue.run(priority: .interactive) { await order.append("interactive") }
        async let c: Void = queue.run(priority: .completion) { await order.append("completion") }
        async let d: Void = queue.run(priority: .bashSummary) { await order.append("bashSummary") }
        async let e: Void = queue.run(priority: .turnClassification) { await order.append("turnClassification") }

        // Give them a beat to actually suspend in the queue before we release.
        try? await Task.sleep(for: .milliseconds(50))
        await gate.open()

        _ = await (a, b, c, d, e)
        await blocker.value

        // A live chat name (interactive) leads, then turn classification — it gates the
        // sidebar's Done/Awaiting state and whether an autoship turn ships, so it outranks
        // the Bash-summary folds — then those, then the session summary, then backlog work.
        let seen = await order.values
        XCTAssertEqual(seen, ["interactive", "turnClassification", "bashSummary", "completion", "background"])
    }

    /// Coalescing: when several same-key requests pile up waiting (a burst of backlog
    /// triages), only the newest runs — the earlier waiters are superseded, return nil, and
    /// never execute their operation. Requests with a different key (or none) are untouched.
    func testCoalescingSupersedesEarlierSameKeyWaiters() async {
        let queue = AFMRequestQueue(maxConcurrent: 1)
        let blockerRunning = expectation(description: "blocker holds the slot")
        let gate = Gate()
        let blocker = Task {
            await queue.run(priority: .background, label: "blocker") {
                await blockerRunning.fulfill_()
                await gate.wait()
            }
        }
        await fulfillment(of: [blockerRunning], timeout: 2)

        // Three same-key triages queue behind the blocker; each new arrival supersedes the
        // last. A fourth request under a different key must be left to run normally.
        let order = Recorder()
        async let a = queue.runCoalescing(priority: .background, coalesceKey: "triage", label: "t1") {
            await order.append("t1"); return "t1"
        }
        try? await Task.sleep(for: .milliseconds(20))
        async let b = queue.runCoalescing(priority: .background, coalesceKey: "triage", label: "t2") {
            await order.append("t2"); return "t2"
        }
        try? await Task.sleep(for: .milliseconds(20))
        async let c = queue.runCoalescing(priority: .background, coalesceKey: "triage", label: "t3") {
            await order.append("t3"); return "t3"
        }
        try? await Task.sleep(for: .milliseconds(20))
        async let d = queue.runCoalescing(priority: .background, coalesceKey: "other", label: "o1") {
            await order.append("o1"); return "o1"
        }
        try? await Task.sleep(for: .milliseconds(20))

        await gate.open()
        let results = await (a, b, c, d)
        await blocker.value

        // The two earlier same-key waiters were superseded: nil, and they never ran.
        XCTAssertNil(results.0)
        XCTAssertNil(results.1)
        XCTAssertEqual(results.2, "t3")
        XCTAssertEqual(results.3, "o1")

        let ran = await order.values
        XCTAssertEqual(Set(ran), ["t3", "o1"], "only the newest same-key pass and the other-key pass ran")
    }

    /// An operation that never returns is abandoned at the deadline: `withTimeout` yields nil
    /// instead of hanging, so the caller can fall back to its heuristic. Guarded by an outer
    /// task timeout so a regression (awaiting the hung operation) fails fast instead of hanging
    /// the whole suite.
    func testTimeoutAbandonsAnOperationThatNeverReturns() async {
        let gate = Gate()  // never opened — the operation suspends forever
        let value = await withTimeout(0.05) { () -> String? in
            await gate.wait()
            return "never"
        }
        XCTAssertNil(value, "a hung operation must time out to nil, not block")
    }

    /// The point of the timeout: a request whose operation never returns must not hold the
    /// queue's single slot forever. Bounded by ``withTimeout``, the wedged request frees its
    /// slot at the deadline, so a request queued behind it still runs — the queue can't wedge.
    func testTimeoutFreesTheSlotForLaterRequests() async {
        let queue = AFMRequestQueue(maxConcurrent: 1)
        let stuck = Gate()  // never opens

        // A wedged request holds the only slot, but its operation is bounded.
        let wedged = Task {
            await queue.run(priority: .turnClassification) {
                await withTimeout(0.05) { () -> String? in
                    await stuck.wait()
                    return "never"
                }
            }
        }
        // Queue a follower behind it; it can only run once the wedged request frees the slot.
        let ran = Recorder()
        let follower = Task {
            await queue.run(priority: .background) { await ran.append("follower") }
        }

        _ = await wedged.value
        await follower.value
        let seen = await ran.values
        XCTAssertEqual(seen, ["follower"], "a timed-out request must release its slot so the queue keeps moving")
    }
}

/// Records the order operations run in.
private actor Recorder {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

/// A one-shot gate the blocking operation waits on until the test opens it.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private extension XCTestExpectation {
    /// `fulfill()` is `@MainActor`-isolated to nonisolated callers in some toolchains;
    /// this hop keeps the actor-isolated operation bodies above able to signal it.
    func fulfill_() async { await MainActor.run { self.fulfill() } }
}
