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

    @Test func processLimitUnderAtOver() {
        let budget = makeBudget(process: 300, peer: 300)
        let a = budget.account(peer: "A")
        let b = budget.account(peer: "B")
        let held = a.tryReserve(299)
        #expect(held != nil)
        #expect(b.tryReserve(2) == nil)
        let last = b.tryReserve(1)
        #expect(last != nil)
        #expect(budget.snapshot().processCharged == 300)
        #expect(b.tryReserve(1) == nil)
        _ = held
        _ = last
    }

    @Test func requestLargerThanTheBulkLimitNeverFits() async {
        let budget = makeBudget(process: 1000, peer: 400)
        let account = budget.account(peer: "A")
        #expect(account.tryReserve(401) == nil)
        #expect(await account.reserve(401) == nil)  // would otherwise wait forever
        #expect(account.tryReserve(.max) == nil)
        #expect(await account.reserve(.max) == nil)
        #expect(account.charged == 0)
    }

    @Test func zeroAndNegativeRequestsChargeNothing() {
        let account = makeBudget().account(peer: "A")
        let zero = account.tryReserve(0)
        let negative = account.tryReserve(-5)
        #expect(zero != nil && zero?.bytes == 0)
        #expect(negative?.bytes == 0)
        #expect(account.charged == 0)
    }

    // MARK: Settle, grow, split

    @Test func settleOnlyShrinksAndFreesCapacity() {
        let budget = makeBudget(process: 10_000, peer: 400)
        let account = budget.account(peer: "A")
        let reservation = account.tryReserve(300)!
        reservation.settle(actual: 500)  // never grows
        #expect(reservation.bytes == 300 && account.charged == 300)
        reservation.settle(actual: 120)
        #expect(reservation.bytes == 120 && account.charged == 120)
        reservation.settle(actual: -3)  // clamps to zero
        #expect(reservation.bytes == 0 && account.charged == 0)
        #expect(budget.snapshot().processCharged == 0)
    }

    @Test func growIsForcedAndLogged() {
        let logged = LockedBox<[String]>([])
        let budget = makeBudget(process: 1000, peer: 100) { line in logged.mutate { $0.append(line) } }
        let account = budget.account(peer: "A")
        let reservation = account.tryReserve(100)!
        reservation.grow(by: 50)  // past the peer limit, by design
        #expect(reservation.bytes == 150 && account.charged == 150)
        #expect(account.tryReserve(1) == nil)
        let snapshot = budget.snapshot()
        #expect(snapshot.forcedGrowths == 1 && snapshot.forcedGrowBytes == 50)
        #expect(logged.value.count == 1)
        reservation.release()
        #expect(account.charged == 0)
    }

    @Test func splitMovesTheChargeAndReleasesTheRemainder() {
        let budget = makeBudget(process: 10_000, peer: 1000)
        let account = budget.account(peer: "A")
        let whole = account.tryReserve(300)!
        let parts = whole.split(into: [100, 50, 25])
        #expect(parts.map(\.bytes) == [100, 50, 25])
        #expect(whole.bytes == 0)
        #expect(account.charged == 175)  // the 125 B remainder went back
        parts[1].release()
        #expect(account.charged == 125)
        parts[0].settle(actual: 40)
        #expect(account.charged == 65)
        #expect(budget.snapshot().forcedGrowths == 0)
    }

    @Test func splitBeyondTheClaimGrowsAndLogs() {
        let budget = makeBudget(process: 10_000, peer: 1000)
        let account = budget.account(peer: "A")
        let whole = account.tryReserve(100)!
        let parts = whole.split(into: [80, 60, -4])
        #expect(parts.map(\.bytes) == [80, 60, 0])
        #expect(account.charged == 140)
        #expect(budget.snapshot().forcedGrowBytes == 40)
        parts.forEach { $0.release() }
        #expect(account.charged == 0)
    }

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

    @Test func tryReserveDoesNotOvertakeQueuedWaiters() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let account = budget.account(peer: "A")
        let holder = account.tryReserve(90)!
        let waiter = Task { await account.reserve(50) }
        #expect(await waitUntil { budget.snapshot().peer("A")?.waiters == 1 })
        #expect(account.tryReserve(5) == nil)  // fits numerically, but the waiter is ahead
        holder.release()
        let granted = await waiter.value
        #expect(granted?.bytes == 50)
        #expect(account.tryReserve(5) != nil)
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

    @Test func budgetCloseClosesEveryAccount() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let a = budget.account(peer: "A")
        let anon = budget.anonymousAccount()
        let holder = a.tryReserve(100)!
        let waiter = Task { await a.reserve(10) }
        #expect(await waitUntil { budget.snapshot().waiters == 1 })
        budget.close()
        #expect(await waiter.value == nil)
        #expect(a.isClosed && anon.isClosed)
        _ = holder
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

    @Test func processBlockedWaiterIsNotOvertakenAcrossAccounts() async {
        let budget = makeBudget(process: 100, peer: 100)
        let a = budget.account(peer: "A")
        let b = budget.account(peer: "B")
        let c = budget.account(peer: "C")
        let ra = a.tryReserve(60)!
        let rb = b.tryReserve(10)!
        let big = Task { await c.reserve(80) }  // process-blocked: 70 + 80
        #expect(await waitUntil { budget.snapshot().waiters == 1 })
        let small = Task { await b.reserve(5) }  // would fit (75), but arrived after `big`
        #expect(await waitUntil { budget.snapshot().waiters == 2 })
        ra.release()  // 10 charged: big (80) fits, then small (5) does too
        #expect(await big.value?.bytes == 80)
        #expect(await small.value?.bytes == 5)
        _ = rb
    }

    @Test func releasingOnAnotherAccountWakesAProcessBlockedWaiter() async {
        let budget = makeBudget(process: 100, peer: 100)
        let a = budget.account(peer: "A")
        let b = budget.account(peer: "B")
        let ra = a.tryReserve(100)!
        let waiter = Task { await b.reserve(40) }
        #expect(await waitUntil { budget.snapshot().peer("B")?.waiters == 1 })
        ra.settle(actual: 60)
        #expect(await waiter.value?.bytes == 40)
    }

    // MARK: Control headroom

    @Test func controlPassesWhereBulkFails() {
        let budget = makeBudget(process: 1000, peer: 100, processHeadroom: 200, peerHeadroom: 20)
        let account = budget.account(peer: "A")
        #expect(account.tryReserve(81) == nil)  // bulk limit 80
        let bulk = account.tryReserve(80)!
        #expect(account.tryReserve(1) == nil)
        #expect(account.admitsControl(20))
        #expect(!account.admitsControl(21))
        #expect(account.charged == 80)  // admitsControl never charges
        _ = bulk
    }

    @Test func controlHonoursTheProcessLimitToo() {
        let budget = makeBudget(process: 100, peer: 100, processHeadroom: 30, peerHeadroom: 0)
        let a = budget.account(peer: "A")
        let b = budget.account(peer: "B")
        let held = a.tryReserve(70)!
        #expect(b.tryReserve(1) == nil)  // process bulk limit 70
        #expect(b.admitsControl(30))
        #expect(!b.admitsControl(31))
        _ = held
    }

    /// Canary 1036: a lane frame's own bulk reservation is still held when the connection's
    /// control admission checks that very frame. Counted twice, a frame near the control budget
    /// closed a slow consumer whose real backlog was zero; handed off, it counts once.
    @Test func aFrameHandedOffIsAdmittedAgainstTheChargeWithoutItsOwnReservation() {
        let budget = makeBudget(process: 1000, peer: 120, peerHeadroom: 50)
        let account = budget.account(peer: "A")
        let other = budget.account(peer: "B")
        let frame = account.tryReserve(60)!  // the frame's own reservation
        let neighbour = account.tryReserve(10)!  // another lane's frame, bulk limit 70
        // The real post-send charge is 10 + 60 = 70, well under 120; counted twice it is 130.
        #expect(!account.admitsControl(60))
        #expect(ByteReservation.$handingOff.withValue(frame) { account.admitsControl(60) })
        // Only the handed-off reservation is credited, and only on its own account.
        #expect(!ByteReservation.$handingOff.withValue(frame) { account.admitsControl(111) })
        #expect(ByteReservation.$handingOff.withValue(frame) { account.admitsControl(110) })
        #expect(ByteReservation.$handingOff.withValue(frame) { account.admitsControl(61) })
        #expect(!ByteReservation.$handingOff.withValue(neighbour) { account.admitsControl(61) })
        let foreign = other.tryReserve(60)!
        #expect(!ByteReservation.$handingOff.withValue(foreign) { account.admitsControl(60) })
        // A released reservation credits nothing, and admission never charges.
        frame.release()
        #expect(ByteReservation.$handingOff.withValue(frame) { account.admitsControl(110) })
        #expect(!ByteReservation.$handingOff.withValue(frame) { account.admitsControl(111) })
        #expect(account.charged == 10)
        _ = (neighbour, foreign)
    }

    /// Sent, the handed-off frame's bytes move from its reservation into flight in one step: never
    /// both at once, so the peak stays the real charge, and the reservation's later release (the
    /// outbox's, once the sink returns) gives back only what the send did not take.
    @Test func aHandedOffFrameMovesFromItsReservationIntoFlightInOneStep() {
        let budget = makeBudget(process: 1000, peer: 120, peerHeadroom: 50)
        let account = budget.account(peer: "A")
        let frame = account.tryReserve(64)!  // an estimate a little over the frame
        let neighbour = account.tryReserve(6)!
        ByteReservation.$handingOff.withValue(frame) { account.addInFlight(60) }
        #expect(frame.bytes == 4)
        #expect(account.reservedBytes == 10 && account.inFlightBytes == 60)
        #expect(budget.snapshot().peer("A")?.peakCharged == 70)
        frame.release()
        #expect(account.charged == 66)
        // Without a hand-off (or another account's), in-flight bytes are charged on top.
        let other = budget.account(peer: "B")
        let foreign = other.tryReserve(10)!
        ByteReservation.$handingOff.withValue(foreign) { account.addInFlight(5) }
        account.addInFlight(5)
        #expect(account.charged == 76 && foreign.bytes == 10)
        _ = neighbour
    }

    /// The hand-off reaches the connection the way a lane outbox's sink call reaches it: in a task
    /// started inside the scope, through an actor hop.
    @Test func theHandOffFollowsTheSinkTaskThroughAnActorHop() async {
        let budget = makeBudget(process: 1000, peer: 120, peerHeadroom: 50)
        let account = budget.account(peer: "A")
        let frame = account.tryReserve(60)!
        let held = account.tryReserve(10)!
        let connection = HandOffTestConnection(account)
        let task = ByteReservation.$handingOff.withValue(frame) {
            Task { await connection.admits(60) }
        }
        #expect(await task.value)
        #expect(!(await connection.admits(60)))
        _ = (frame, held)
    }

    // MARK: Kill switch

    @Test func killSwitchLiftsLimitsButKeepsAccounting() {
        let off = OutboundByteBudget(environment: [OutboundByteBudget.environmentKey: "off"])
        #expect(off.processLimit == .max && off.peerLimit == .max && !off.enforcesLimits)
        let account = off.account(peer: "A")
        let huge = account.tryReserve(8 * 1024 * 1024 * 1024)
        #expect(huge != nil)
        #expect(account.admitsControl(1 << 40))
        #expect(off.snapshot().processCharged == 8 * 1024 * 1024 * 1024)
        #expect(off.snapshot().processPeakCharged == 8 * 1024 * 1024 * 1024)
        huge?.release()
        #expect(off.snapshot().processCharged == 0)

        let on = OutboundByteBudget(environment: [:])
        #expect(on.processLimit == 1024 * 1024 * 1024 && on.peerLimit == 256 * 1024 * 1024)
        #expect(on.peerHeadroom == 32 * 1024 * 1024 && on.processHeadroom == 64 * 1024 * 1024)
        #expect(on.enforcesLimits)
        let other = OutboundByteBudget(environment: [OutboundByteBudget.environmentKey: "on"])
        #expect(other.enforcesLimits)
    }

    @Test func productionHeadroomLeavesRoomForControl() {
        let budget = OutboundByteBudget()
        let account = budget.account(peer: "A")
        let bulk = account.tryReserve(256 * 1024 * 1024 - 32 * 1024 * 1024)
        #expect(bulk != nil)
        #expect(account.tryReserve(1) == nil)
        #expect(account.admitsControl(32 * 1024 * 1024))
        #expect(!account.admitsControl(32 * 1024 * 1024 + 1))
    }

    // MARK: Accounts and snapshot

    @Test func oneAccountPerDeviceAndAnonymousCountsInTheProcess() {
        let budget = makeBudget(process: 1000, peer: 400)
        #expect(budget.account(peer: "A") === budget.account(peer: "A"))
        #expect(budget.account(peer: "A") !== budget.account(peer: "B"))
        let anon = budget.anonymousAccount()
        let reservation = anon.tryReserve(100)!
        let snapshot = budget.snapshot()
        #expect(snapshot.processCharged == 100)
        #expect(snapshot.peers.last?.peer == nil && snapshot.peers.last?.charged == 100)
        _ = reservation
    }

    @Test func accountsAreForgottenWhenNothingHoldsThem() {
        let budget = makeBudget()
        do {
            let account = budget.account(peer: "gone")
            _ = account.tryReserve(10)
        }
        #expect(budget.snapshot().peer("gone") == nil)
        #expect(budget.snapshot().processCharged == 0)
    }

    @Test func snapshotReportsPerPeerSplitAndPeaks() {
        let budget = makeBudget(process: 10_000, peer: 1000)
        let account = budget.account(peer: "A")
        let reservation = account.tryReserve(300)!
        account.addInFlight(100)
        var snapshot = budget.snapshot()
        let peer = snapshot.peer("A")
        #expect(peer?.reserved == 300 && peer?.inFlight == 100 && peer?.charged == 400)
        #expect(snapshot.processReserved == 300 && snapshot.processInFlight == 100)
        #expect(snapshot.processLimit == 10_000 && snapshot.peerLimit == 1000)
        reservation.release()
        account.removeInFlight(100)
        snapshot = budget.snapshot()
        #expect(snapshot.processCharged == 0)
        #expect(snapshot.processPeakCharged == 400)
        #expect(snapshot.peer("A")?.peakCharged == 400)
    }

    @Test func removeInFlightClampsToWhatIsInFlight() {
        let budget = makeBudget()
        let account = budget.account(peer: "A")
        account.addInFlight(10)
        account.removeInFlight(500)
        #expect(account.inFlightBytes == 0 && budget.snapshot().processCharged == 0)
    }

    // MARK: OutboundBacklog

    @Test func backlogWithoutAnAccountBehavesAsBefore() {
        let backlog = OutboundBacklog()
        backlog.enqueued(100)
        backlog.written(30)
        #expect(backlog.bytes == 70)
        backlog.written(500)
        #expect(backlog.bytes == 0)
    }

    @Test func backlogBindMovesPendingAndForwards() {
        let budget = makeBudget()
        let account = budget.account(peer: "A")
        let backlog = OutboundBacklog()
        backlog.enqueued(100)
        backlog.bind(account)
        #expect(account.inFlightBytes == 100)
        backlog.enqueued(50)
        #expect(account.inFlightBytes == 150 && backlog.bytes == 150)
        backlog.written(120)
        #expect(account.inFlightBytes == 30 && backlog.bytes == 30)
        backlog.written(500)  // clamped: cannot release more than this backlog charged
        #expect(account.inFlightBytes == 0 && backlog.bytes == 0)
    }

    @Test func backlogRebindMovesTheCharge() {
        let budget = makeBudget()
        let anon = budget.anonymousAccount()
        let real = budget.account(peer: "A")
        let backlog = OutboundBacklog()
        backlog.bind(anon)
        backlog.enqueued(64)
        #expect(anon.inFlightBytes == 64)
        backlog.bind(real)
        #expect(anon.inFlightBytes == 0 && real.inFlightBytes == 64)
        #expect(budget.snapshot().processCharged == 64)
    }

    @Test func sharedAccountSumsBacklogsAndOneBacklogCannotReleaseAnothers() {
        let budget = makeBudget()
        let account = budget.account(peer: "A")
        let lan = OutboundBacklog()
        let relay = OutboundBacklog()
        lan.bind(account)
        relay.bind(account)
        lan.enqueued(100)
        relay.enqueued(40)
        lan.written(1000)
        #expect(account.inFlightBytes == 40)
        relay.close()
        #expect(account.inFlightBytes == 0)
    }

    @Test func backlogCloseReleasesPendingAndIgnoresLateTraffic() {
        let budget = makeBudget()
        let account = budget.account(peer: "A")
        let backlog = OutboundBacklog()
        backlog.bind(account)
        backlog.enqueued(200)
        backlog.close()
        #expect(account.inFlightBytes == 0 && backlog.bytes == 0)
        backlog.close()  // idempotent
        backlog.written(200)  // a late completion does not double-release
        backlog.enqueued(80)  // a late send on a closed channel holds nothing
        #expect(account.inFlightBytes == 0 && backlog.bytes == 0)
        #expect(budget.snapshot().processCharged == 0)
    }

    @Test func closingABacklogWakesAWaiter() async {
        let budget = makeBudget(process: 10_000, peer: 100)
        let account = budget.account(peer: "A")
        let backlog = OutboundBacklog()
        backlog.bind(account)
        backlog.enqueued(100)
        let waiter = Task { await account.reserve(60) }
        #expect(await waitUntil { budget.snapshot().peer("A")?.waiters == 1 })
        backlog.close()
        #expect(await waiter.value?.bytes == 60)
    }

    @Test func reservationThenEnqueueHandOffChargesBeforeRelease() {
        let budget = makeBudget(process: 10_000, peer: 1000)
        let account = budget.account(peer: "A")
        let backlog = OutboundBacklog()
        backlog.bind(account)
        let reservation = account.tryReserve(300)!
        reservation.settle(actual: 250)
        backlog.enqueued(250)  // charge-then-release
        #expect(account.charged == 500)
        reservation.release()
        #expect(account.charged == 250)
        backlog.written(250)
        #expect(account.charged == 0)
    }

    @Test func channelDefaultsAreNoOps() {
        final class Plain: FrameChannel, @unchecked Sendable {
            var peerDescription: String { "plain" }
            func frames() -> AsyncStream<Data> { AsyncStream { $0.finish() } }
            func send(_ frame: Data) {}
            func close() {}
        }
        let budget = makeBudget()
        let channel = Plain()
        channel.bindOutboundAccount(budget.account(peer: "A"))
        #expect(channel.outboundBacklogBytes == nil)
    }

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

/// A connection's control admission behind an actor, as `ConnectionHandler.sendChecked` runs it.
private actor HandOffTestConnection {
    let account: OutboundByteAccount
    init(_ account: OutboundByteAccount) { self.account = account }
    func admits(_ n: Int) -> Bool { account.admitsControl(n) }
}
