import Foundation
import Testing

@testable import HydrangeaProtocol

/// The outbound byte budget (S2 Brief A): per-peer and per-process reservation, the bulk/control
/// headroom split, FIFO waiters, and `OutboundBacklog`'s charge/release forwarding.
@Suite struct OutboundByteBudgetTests {
    /// Small numbers, zero headroom unless a test asks for it, so the arithmetic reads directly.
    private func makeBudget(
        process: Int = 1000, peer: Int = 400, processHeadroom: Int = 0, peerHeadroom: Int = 0,
        log: (@Sendable (String) -> Void)? = nil
    ) -> OutboundByteBudget {
        OutboundByteBudget(
            processLimit: process, peerLimit: peer, processHeadroom: processHeadroom,
            peerHeadroom: peerHeadroom, forcedGrowthLog: log)
    }

    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int] = []
        func append(_ v: Int) { lock.withLock { items.append(v) } }
        var values: [Int] { lock.withLock { items } }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    // MARK: Limits

    @Test func peerLimitUnderAtOver() {
        let budget = makeBudget(process: 10_000, peer: 400)
        let account = budget.account(peer: "A")
        let first = account.tryReserve(399)
        #expect(first != nil)
        #expect(account.tryReserve(2) == nil)  // 401 > 400
        let second = account.tryReserve(1)  // exactly at the limit
        #expect(second != nil)
        #expect(account.charged == 400)
        #expect(account.tryReserve(1) == nil)
        first?.release()
        #expect(account.tryReserve(399) != nil)
    }

    // MARK: Settle, grow, split

    @Test func releaseIsIdempotentAndDeinitReleases() {
        let budget = makeBudget()
        let account = budget.account(peer: "A")
        let reservation = account.tryReserve(100)!
        reservation.release()
        reservation.release()
        #expect(account.charged == 0)
        do {
            let scoped = account.tryReserve(200)
            #expect(account.charged == 200)
            _ = scoped
        }
        #expect(account.charged == 0)
        #expect(budget.snapshot().processCharged == 0)
    }

    // MARK: Waiters

    @Test func waitersAreGrantedInArrivalOrder() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let account = budget.account(peer: "A")
        // The budget grants FIFO under its lock, but tasks resume in scheduler order, so recording
        // tags after `await reserve` cannot show grant order when grants land together. Free one
        // slot per step instead: only the head waiter can fit, and its tag is recorded before the
        // next slot opens.
        let holderA = account.tryReserve(50)!
        let holderB = account.tryReserve(50)!
        let order = Order()
        let granted = LockedBox<[ByteReservation]>([])
        var tasks: [Task<Void, Never>] = []
        for tag in 1...3 {
            tasks.append(
                Task {
                    if let r = await account.reserve(50) {
                        granted.mutate { $0.append(r) }
                        order.append(tag)
                    }
                })
            // Register waiters one at a time so arrival order is deterministic.
            #expect(await waitUntil { budget.snapshot().peer("A")?.waiters == tag })
        }
        #expect(order.values.isEmpty)
        holderA.release()
        #expect(await waitUntil { order.values.count == 1 })
        #expect(order.values == [1])
        #expect(budget.snapshot().peer("A")?.waiters == 2)
        holderB.release()
        #expect(await waitUntil { order.values.count == 2 })
        #expect(order.values == [1, 2])
        #expect(budget.snapshot().peer("A")?.waiters == 1)
        // h3-sdk-fix-7 (class T): the waits above only record their failure; an index past the end ends the test process.
        guard granted.value.count >= 1 else {
            Issue.record("only \(granted.value.count) of the 1 expected reservations were granted (h3-sdk-fix-7: index after a wait)")
            return
        }
        granted.value[0].release()
        #expect(await waitUntil { order.values.count == 3 })
        #expect(order.values == [1, 2, 3])
        for task in tasks { await task.value }
        granted.value.forEach { $0.release() }
        #expect(account.charged == 0)
    }

    @Test func closeResolvesWaitersToNilAndRefusesNewReservations() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let account = budget.account(peer: "A")
        let holder = account.tryReserve(100)!
        let waiters = (0..<3).map { _ in Task { await account.reserve(10) } }
        #expect(await waitUntil { budget.snapshot().peer("A")?.waiters == 3 })
        account.close()
        for waiter in waiters { #expect(await waiter.value == nil) }
        #expect(account.isClosed)
        #expect(account.tryReserve(1) == nil)
        #expect(await account.reserve(1) == nil)
        // Closing does not forget what is still held; release still balances.
        #expect(account.charged == 100)
        holder.release()
        #expect(account.charged == 0)
        // The device registry hands out a fresh, open account afterwards.
        let fresh = budget.account(peer: "A")
        #expect(fresh !== account && !fresh.isClosed)
    }

    @Test func cancelledWaiterLeavesTheQueue() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let account = budget.account(peer: "A")
        let holder = account.tryReserve(100)!
        let waiter = Task { await account.reserve(10) }
        #expect(await waitUntil { budget.snapshot().peer("A")?.waiters == 1 })
        waiter.cancel()
        #expect(await waiter.value == nil)
        #expect(budget.snapshot().waiters == 0)
        holder.release()
        #expect(account.charged == 0)
    }

    // MARK: Peers vs process

    @Test func peerAndProcessLimitsWithThreeAccounts() {
        let budget = makeBudget(process: 100, peer: 60)
        let a = budget.account(peer: "A")
        let b = budget.account(peer: "B")
        let c = budget.account(peer: "C")
        let ra = a.tryReserve(50)!
        let rb = b.tryReserve(50)!
        #expect(budget.snapshot().processCharged == 100)
        #expect(c.tryReserve(1) == nil)  // process full though C is empty
        rb.release()
        #expect(a.tryReserve(11) == nil)  // peer: 61 > 60 although the process has room
        let rc = c.tryReserve(40)!
        let ra2 = a.tryReserve(10)!
        #expect(budget.snapshot().processCharged == 100)
        let snapshot = budget.snapshot()
        #expect(snapshot.peer("A")?.charged == 60)
        #expect(snapshot.peer("C")?.charged == 40)
        #expect(snapshot.peer("B")?.charged == 0)
        _ = (ra, rc, ra2)
    }

    // MARK: Control headroom

    // MARK: Kill switch

    // MARK: Accounts and snapshot

    // MARK: OutboundBacklog

    // MARK: Concurrency

    @Test func manyConcurrentTasksEndAtZero() async {
        let budget = makeBudget(process: 3000, peer: 1000)
        let accounts = (0..<4).map { budget.account(peer: "peer-\($0)") }
        let backlogs = accounts.map { account -> OutboundBacklog in
            let b = OutboundBacklog()
            b.bind(account)
            return b
        }
        let peakViolations = LockedBox(0)
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<64 {
                let account = accounts[task % accounts.count]
                let backlog = backlogs[task % backlogs.count]
                group.addTask {
                    var seed = UInt64(task) &* 2_654_435_761 &+ 1
                    for _ in 0..<40 {
                        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                        let estimate = Int(seed >> 33) % 300 + 1
                        guard let reservation = await account.reserve(estimate) else { return }
                        // Reservations alone never pass the limits (the hand-off below briefly
                        // double counts in-flight bytes, which the headroom exists for).
                        let snapshot = budget.snapshot()
                        if snapshot.processReserved > 3000
                            || (snapshot.peer(account.peer!)?.reserved ?? 0) > 1000
                        {
                            peakViolations.mutate { $0 += 1 }
                        }
                        let actual = max(1, estimate - Int(seed >> 20) % estimate)
                        reservation.settle(actual: actual)
                        if seed % 3 == 0 {
                            let halves = reservation.split(into: [actual / 2, actual - actual / 2])
                            backlog.enqueued(actual)
                            halves.forEach { $0.release() }
                            await Task.yield()
                            backlog.written(actual)
                        } else {
                            backlog.enqueued(actual)
                            reservation.release()
                            backlog.written(actual)
                        }
                    }
                }
            }
        }
        #expect(peakViolations.value == 0)
        let snapshot = budget.snapshot()
        #expect(snapshot.processCharged == 0)
        #expect(snapshot.waiters == 0)
        for peer in snapshot.peers { #expect(peer.charged == 0) }
        for account in accounts { #expect(account.charged == 0) }
    }
}

/// A tiny lock-protected value for collecting results from concurrent tasks and callbacks.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
