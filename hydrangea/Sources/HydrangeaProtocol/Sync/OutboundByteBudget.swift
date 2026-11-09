import Foundation

#if canImport(os)
import os

private let outboundBudgetLog = Logger(subsystem: "com.nucleic", category: "outbound-budget")
#endif

/// A hard cap on the bytes this process holds for outbound sync traffic: per peer device and for
/// the whole process, across every transport (LAN, tailnet, relay, direct, multipath).
///
/// Owner decision: bytes are reserved *before* a frame is produced, so a slow peer stalls its own
/// producer instead of growing a queue. Protocol order and wire format are untouched; this type
/// only counts and gates.
///
/// Each ``OutboundByteAccount`` tracks two figures: `reserved` (an estimate claimed before the
/// frame exists, held by a ``ByteReservation``) and `inFlight` (handed to a transport, not yet
/// written or acknowledged — charged and released by ``OutboundBacklog``). `charged` is both.
/// The process total is the sum over every live account, anonymous pre-handshake ones included.
///
/// Two admission classes:
///  - **Bulk** (lane frames, transcript batches): ``OutboundByteAccount/tryReserve(_:)`` /
///    ``OutboundByteAccount/reserve(_:)`` succeed only while the post-admission charge stays below
///    the limit *minus headroom* (peer `peerLimit - peerHeadroom`, process
///    `processLimit - processHeadroom`). The headroom is what control traffic and the brief
///    double counting around a hand-off (reservation and `enqueued` both charged) live in.
///  - **Control** (pings, acks, events, replies): ``OutboundByteAccount/admitsControl(_:)`` is a
///    synchronous check against the full limits. Control sends are never queued; a caller that
///    gets `false` sheds the connection.
///
/// The type is a lock-based class, not an actor: `FrameChannel.send` must stay synchronous to
/// keep the Noise nonce order identical to the wire order, and transport completions arrive on
/// NW / NIO / URLSession queues. Async waiters park as `CheckedContinuation`s, FIFO per account.
public final class OutboundByteBudget: @unchecked Sendable {
    public static let defaultProcessLimit = 1024 * 1024 * 1024
    public static let defaultPeerLimit = 256 * 1024 * 1024
    /// Twice the largest frame, so one frame may be both reserved and enqueued at once.
    public static let defaultPeerHeadroom = 2 * WireFraming.maxFrameSize
    public static let defaultProcessHeadroom = 4 * WireFraming.maxFrameSize
    /// `HYDRANGEA_OUTBOUND_BUDGET=off` lifts every limit (accounting stays on) — the rollback.
    public static let environmentKey = "HYDRANGEA_OUTBOUND_BUDGET"

    /// The shared process-wide budget.
    public static let process = OutboundByteBudget(environment: ProcessInfo.processInfo.environment)

    public let processLimit: Int
    public let peerLimit: Int
    public let processHeadroom: Int
    public let peerHeadroom: Int

    fileprivate let lock = NSLock()
    fileprivate let forcedGrowthLog: (@Sendable (String) -> Void)?
    fileprivate var processReserved = 0
    fileprivate var processInFlight = 0
    fileprivate var processPeak = 0
    fileprivate var forcedGrowths = 0
    fileprivate var forcedGrowBytes = 0
    fileprivate var named: [String: WeakAccount] = [:]
    fileprivate var anonymous: [WeakAccount] = []
    fileprivate var waiters: [Waiter] = []
    fileprivate var nextWaiterID: UInt64 = 0

    fileprivate struct WeakAccount {
        weak var account: OutboundByteAccount?
    }

    fileprivate struct Waiter {
        let id: UInt64
        let account: OutboundByteAccount
        let bytes: Int
        let continuation: CheckedContinuation<ByteReservation?, Never>
    }

    public init(
        processLimit: Int = OutboundByteBudget.defaultProcessLimit,
        peerLimit: Int = OutboundByteBudget.defaultPeerLimit,
        processHeadroom: Int = OutboundByteBudget.defaultProcessHeadroom,
        peerHeadroom: Int = OutboundByteBudget.defaultPeerHeadroom,
        forcedGrowthLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.processLimit = max(0, processLimit)
        self.peerLimit = max(0, peerLimit)
        self.processHeadroom = max(0, processHeadroom)
        self.peerHeadroom = max(0, peerHeadroom)
        self.forcedGrowthLog = forcedGrowthLog
    }

    /// The default budget unless `HYDRANGEA_OUTBOUND_BUDGET` is `off` (also `0`/`false`), in which
    /// case both limits are `Int.max` and only the accounting remains.
    public convenience init(environment: [String: String]) {
        let flag = environment[OutboundByteBudget.environmentKey]?
            .trimmingCharacters(in: .whitespaces).lowercased()
        if let flag, ["off", "0", "false"].contains(flag) {
            self.init(processLimit: .max, peerLimit: .max)
        } else {
            self.init()
        }
    }

    /// False when the kill switch lifted the limits.
    public var enforcesLimits: Bool { processLimit != .max || peerLimit != .max }

    // MARK: Accounts

    /// The account for a peer device — one per device ID, shared by every connection and
    /// transport to that device. The registry holds it weakly: it lives as long as a backlog or
    /// reservation does, and a new call after that returns a fresh zeroed account.
    public func account(peer deviceID: String) -> OutboundByteAccount {
        lock.withLock {
            if let existing = named[deviceID]?.account { return existing }
            let created = OutboundByteAccount(budget: self, peer: deviceID)
            named[deviceID] = WeakAccount(account: created)
            if named.count > 256 { named = named.filter { $0.value.account != nil } }
            return created
        }
    }

    /// A pre-handshake account: counted in the process total, with its own peer-sized allowance,
    /// until its backlog is re-bound to the real device account (`OutboundBacklog.bind`).
    public func anonymousAccount() -> OutboundByteAccount {
        lock.withLock {
            let created = OutboundByteAccount(budget: self, peer: nil)
            anonymous.removeAll { $0.account == nil }
            anonymous.append(WeakAccount(account: created))
            return created
        }
    }

    /// Closes every live account: waiters resolve to nil and new reservations are refused.
    public func close() {
        let all: [OutboundByteAccount] = lock.withLock {
            named.values.compactMap(\.account) + anonymous.compactMap(\.account)
        }
        for account in all { account.close() }
    }

    // MARK: Snapshot

    public struct PeerSnapshot: Sendable, Equatable {
        /// nil for the anonymous (pre-handshake) accounts, which are aggregated into one entry.
        public var peer: String?
        public var charged: Int
        public var reserved: Int
        public var inFlight: Int
        public var peakCharged: Int
        public var waiters: Int
    }

    public struct Snapshot: Sendable, Equatable {
        public var processLimit: Int
        public var peerLimit: Int
        public var processCharged: Int
        public var processReserved: Int
        public var processInFlight: Int
        public var processPeakCharged: Int
        public var waiters: Int
        /// Reservations that had to grow past their estimate, and the bytes added.
        public var forcedGrowths: Int
        public var forcedGrowBytes: Int
        /// Live accounts, named first (sorted by device ID), then one aggregated anonymous entry
        /// when any anonymous account is alive.
        public var peers: [PeerSnapshot]

        public func peer(_ id: String) -> PeerSnapshot? { peers.first { $0.peer == id } }
    }

    public func snapshot() -> Snapshot {
        lock.withLock {
            var entries: [PeerSnapshot] = []
            for (id, weak) in named.sorted(by: { $0.key < $1.key }) {
                guard let account = weak.account else { continue }
                entries.append(
                    PeerSnapshot(
                        peer: id, charged: account.chargedLocked, reserved: account.reserved,
                        inFlight: account.inFlight, peakCharged: account.peakCharged,
                        waiters: waiters.reduce(0) { $0 + ($1.account === account ? 1 : 0) }))
            }
            let anon = anonymous.compactMap(\.account)
            if !anon.isEmpty {
                entries.append(
                    PeerSnapshot(
                        peer: nil, charged: anon.reduce(0) { $0 + $1.chargedLocked },
                        reserved: anon.reduce(0) { $0 + $1.reserved },
                        inFlight: anon.reduce(0) { $0 + $1.inFlight },
                        peakCharged: anon.reduce(0) { $0 + $1.peakCharged },
                        waiters: waiters.reduce(0) { sum, w in
                            sum + (anon.contains { $0 === w.account } ? 1 : 0)
                        }))
            }
            return Snapshot(
                processLimit: processLimit, peerLimit: peerLimit,
                processCharged: processReserved + processInFlight,
                processReserved: processReserved, processInFlight: processInFlight,
                processPeakCharged: processPeak, waiters: waiters.count,
                forcedGrowths: forcedGrowths, forcedGrowBytes: forcedGrowBytes, peers: entries)
        }
    }

    // MARK: Internals (all `...Locked` helpers require `lock`)

    fileprivate var processBulkLimit: Int { max(0, processLimit - processHeadroom) }
    fileprivate var peerBulkLimit: Int { max(0, peerLimit - peerHeadroom) }
    fileprivate var processCharged: Int { processReserved + processInFlight }

    fileprivate enum Admission { case admitted, peerBlocked, processBlocked }

    /// `n <= limit - charged` rather than `charged + n <= limit` so an enormous `n` cannot overflow.
    fileprivate func bulkAdmissionLocked(_ account: OutboundByteAccount, _ n: Int) -> Admission {
        if n > peerBulkLimit - account.chargedLocked { return .peerBlocked }
        if n > processBulkLimit - processCharged { return .processBlocked }
        return .admitted
    }

    /// Whether a new request must queue behind existing waiters rather than be admitted on the
    /// spot: someone is already queued on this account (FIFO), or an earlier waiter is blocked on
    /// the process limit and must not be overtaken by later arrivals.
    fileprivate func mustQueueLocked(_ account: OutboundByteAccount) -> Bool {
        waiters.contains {
            $0.account === account || bulkAdmissionLocked($0.account, $0.bytes) == .processBlocked
        }
    }

    /// A request that no amount of waiting can satisfy.
    fileprivate func neverFits(_ n: Int) -> Bool { n > peerBulkLimit || n > processBulkLimit }

    fileprivate func notePeakLocked(_ account: OutboundByteAccount) {
        account.peakCharged = max(account.peakCharged, account.chargedLocked)
        processPeak = max(processPeak, processCharged)
    }

    fileprivate func chargeReservedLocked(_ account: OutboundByteAccount, _ n: Int) {
        guard n > 0 else { return }
        account.reserved += n
        processReserved += n
        notePeakLocked(account)
    }

    fileprivate func releaseReservedLocked(_ account: OutboundByteAccount, _ n: Int) {
        let n = min(max(0, n), account.reserved)
        account.reserved -= n
        processReserved -= n
    }

    /// Grants queued waiters that now fit and returns them to resume *outside* the lock. Walks in
    /// arrival order and only considers the head waiter of each account (FIFO per account). A head
    /// blocked on the process limit stops the walk so later arrivals cannot overtake it; one
    /// blocked only on its own peer limit does not hold anyone else up.
    fileprivate func drainWaitersLocked() -> [(Waiter, ByteReservation)] {
        var granted: [(Waiter, ByteReservation)] = []
        var progress = !waiters.isEmpty
        while progress {
            progress = false
            var seen = Set<ObjectIdentifier>()
            for (index, waiter) in waiters.enumerated() {
                guard seen.insert(ObjectIdentifier(waiter.account)).inserted else { continue }
                switch bulkAdmissionLocked(waiter.account, waiter.bytes) {
                case .admitted:
                    chargeReservedLocked(waiter.account, waiter.bytes)
                    let reservation = ByteReservation(account: waiter.account, bytes: waiter.bytes)
                    waiters.remove(at: index)
                    granted.append((waiter, reservation))
                    progress = true
                case .peerBlocked:
                    continue
                case .processBlocked:
                    break
                }
                break
            }
        }
        return granted
    }

    /// Runs a mutation under the lock, then hands freed capacity to queued waiters.
    @discardableResult
    fileprivate func mutate<T>(_ body: () -> T) -> T {
        let (result, granted) = lock.withLock { () -> (T, [(Waiter, ByteReservation)]) in
            let result = body()
            return (result, drainWaitersLocked())
        }
        for (waiter, reservation) in granted { waiter.continuation.resume(returning: reservation) }
        return result
    }

    fileprivate func cancelWaiter(id: UInt64) {
        let (waiter, granted) = lock.withLock { () -> (Waiter?, [(Waiter, ByteReservation)]) in
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return (nil, []) }
            let waiter = waiters.remove(at: index)
            return (waiter, drainWaitersLocked())
        }
        waiter?.continuation.resume(returning: nil)
        for (waiter, reservation) in granted { waiter.continuation.resume(returning: reservation) }
    }

    fileprivate func closeAccount(_ account: OutboundByteAccount) {
        let (dropped, granted) = lock.withLock { () -> ([Waiter], [(Waiter, ByteReservation)]) in
            account.closed = true
            let dropped = waiters.filter { $0.account === account }
            waiters.removeAll { $0.account === account }
            if let id = account.peer, named[id]?.account === account { named[id] = nil }
            return (dropped, drainWaitersLocked())
        }
        for waiter in dropped { waiter.continuation.resume(returning: nil) }
        for (waiter, reservation) in granted { waiter.continuation.resume(returning: reservation) }
    }

    fileprivate func noteForcedGrowthLocked(_ account: OutboundByteAccount, _ n: Int) {
        forcedGrowths += 1
        forcedGrowBytes += n
        let line =
            "reservation grew \(n) B past its estimate (peer \(account.peer ?? "anonymous"), charged \(account.chargedLocked) B, process \(processCharged) B)"
        forcedGrowthLog?(line)
        #if canImport(os)
        outboundBudgetLog.notice("\(line, privacy: .public)")
        #endif
    }
}

/// The byte allowance of one peer device (or one anonymous pre-handshake connection). Shared by
/// every connection and transport to that device; created through
/// ``OutboundByteBudget/account(peer:)`` / ``OutboundByteBudget/anonymousAccount()``.
public final class OutboundByteAccount: @unchecked Sendable {
    public let budget: OutboundByteBudget
    /// The device ID, or nil for an anonymous account.
    public let peer: String?

    // Guarded by `budget.lock`.
    fileprivate var reserved = 0
    fileprivate var inFlight = 0
    fileprivate var peakCharged = 0
    fileprivate var closed = false
    fileprivate var chargedLocked: Int { reserved + inFlight }

    fileprivate init(budget: OutboundByteBudget, peer: String?) {
        self.budget = budget
        self.peer = peer
    }

    /// Reserved plus in-flight bytes.
    public var charged: Int { budget.lock.withLock { chargedLocked } }
    public var reservedBytes: Int { budget.lock.withLock { reserved } }
    public var inFlightBytes: Int { budget.lock.withLock { inFlight } }
    public var isClosed: Bool { budget.lock.withLock { closed } }

    /// Bulk admission without waiting. Nil when the post-admission charge would pass the bulk
    /// limits, when requests are already queued ahead on this account (FIFO), when `n` can never
    /// fit, or when the account is closed.
    public func tryReserve(_ n: Int) -> ByteReservation? {
        let n = max(0, n)
        return budget.lock.withLock {
            guard !closed, !budget.neverFits(n), !budget.mustQueueLocked(self),
                budget.bulkAdmissionLocked(self, n) == .admitted
            else { return nil }
            budget.chargeReservedLocked(self, n)
            return ByteReservation(account: self, bytes: n)
        }
    }

    /// Bulk admission, waiting FIFO for capacity. Nil when the account is closed (before or
    /// while waiting), the task is cancelled, or `n` can never fit under the bulk limits.
    public func reserve(_ n: Int) async -> ByteReservation? {
        let n = max(0, n)
        let budget = self.budget
        let id: UInt64 = budget.lock.withLock {
            budget.nextWaiterID += 1
            return budget.nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ByteReservation?, Never>) in
                let immediate: ByteReservation?? = budget.lock.withLock {
                    if closed || budget.neverFits(n) || Task.isCancelled { return .some(nil) }
                    if !budget.mustQueueLocked(self), budget.bulkAdmissionLocked(self, n) == .admitted {
                        budget.chargeReservedLocked(self, n)
                        return .some(ByteReservation(account: self, bytes: n))
                    }
                    budget.waiters.append(
                        .init(id: id, account: self, bytes: n, continuation: continuation))
                    return .none
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            budget.cancelWaiter(id: id)
        }
    }

    /// Control admission: whether `n` more bytes fit under the *full* limits. Synchronous, does
    /// not charge, and ignores the queue — control traffic is never parked. A `false` means the
    /// caller drops the send and sheds the connection, which is what keeps the cap strict.
    ///
    /// A frame whose bulk reservation the current task is handing off
    /// (``ByteReservation/handingOff``, on this account) is admitted against the charge without
    /// that reservation: the reservation is the frame's own bytes, released as soon as the send
    /// counts them in flight, so they are counted once, not twice. Canary 1036: counted twice, a
    /// lane frame near the control budget closed a slow consumer with `backlog 0 bytes` the moment
    /// a held reset's chunk fill resumed.
    public func admitsControl(_ n: Int) -> Bool {
        let n = max(0, n)
        let handOff = ByteReservation.handingOff
        return budget.lock.withLock {
            let credit = handOff.map { $0.account === self ? $0.heldLocked : 0 } ?? 0
            return n <= budget.peerLimit - (chargedLocked - credit)
                && n <= budget.processLimit - (budget.processCharged - credit)
        }
    }

    /// Bytes handed to a transport and not yet written/acknowledged. Used by
    /// ``OutboundBacklog``; charged unconditionally (the data already exists).
    ///
    /// The frame whose reservation the current task is handing off (``ByteReservation/handingOff``,
    /// on this account) moves out of that reservation in the same step: its bytes are charged
    /// once, as in flight, never reserved and in flight at once (canary 1036: the soak's slow
    /// peer peaked past its limit by that overlap).
    public func addInFlight(_ n: Int) {
        guard n > 0 else { return }
        let handOff = ByteReservation.handingOff
        budget.mutate {
            if let handOff, handOff.account === self { handOff.moveIntoFlightLocked(upTo: n) }
            inFlight += n
            budget.processInFlight += n
            budget.notePeakLocked(self)
        }
    }

    /// The transport finished `n` bytes. Clamped to what is in flight.
    public func removeInFlight(_ n: Int) {
        guard n > 0 else { return }
        budget.mutate {
            let n = min(n, inFlight)
            inFlight -= n
            budget.processInFlight -= n
        }
    }

    /// Fails every queued ``reserve(_:)`` with nil and refuses new reservations. Bytes already in
    /// flight or reserved stay accounted until released. The device registry drops the account, so
    /// the next `account(peer:)` starts a fresh one.
    public func close() { budget.closeAccount(self) }
}

/// A claim on an account's bytes made before a frame is produced. Releases on `release()` or
/// deinit, so a producer that drops the reservation on any path never leaks budget.
public final class ByteReservation: @unchecked Sendable {
    public let account: OutboundByteAccount
    // Guarded by `account.budget.lock`.
    private var held: Int

    fileprivate init(account: OutboundByteAccount, bytes: Int) {
        self.account = account
        self.held = bytes
    }

    deinit { release() }

    /// The bulk reservation of the frame the current task is handing to a transport (a lane
    /// outbox's frame on its way through a connection's sink), or nil. Control admission of that
    /// frame credits it back (``OutboundByteAccount/admitsControl(_:)``).
    @TaskLocal public static var handingOff: ByteReservation?

    /// Bytes currently held.
    public var bytes: Int { account.budget.lock.withLock { held } }

    /// ``bytes`` for a caller already holding `account.budget.lock`.
    fileprivate var heldLocked: Int { held }

    /// Gives up to `n` held bytes back to the account as they are charged in flight instead
    /// (caller holds `account.budget.lock`, and charges the in-flight bytes in the same step).
    fileprivate func moveIntoFlightLocked(upTo n: Int) {
        let moved = min(held, max(0, n))
        guard moved > 0 else { return }
        account.budget.releaseReservedLocked(account, moved)
        held -= moved
    }

    /// Shrinks the claim to `actual` once the real size is known. Never grows: an `actual` at or
    /// above the held amount changes nothing (use ``grow(by:)`` when the estimate was low).
    public func settle(actual: Int) {
        let budget = account.budget
        budget.mutate {
            let target = max(0, actual)
            guard target < held else { return }
            budget.releaseReservedLocked(account, held - target)
            held = target
        }
    }

    /// Forced, logged growth for an estimate that came in low — admission was already granted,
    /// so this ignores the limits (frames are ≤ 16 MiB, covered by the headroom).
    public func grow(by n: Int) {
        guard n > 0 else { return }
        let budget = account.budget
        budget.mutate {
            budget.chargeReservedLocked(account, n)
            held += n
            budget.noteForcedGrowthLocked(account, n)
        }
    }

    /// Divides the claim into one reservation per entry of `parts`, in order. The charge moves, it
    /// is not duplicated: this reservation ends empty. A remainder (`held - sum`) is released; a
    /// shortfall (`sum > held`) is a forced, logged growth. Negative parts count as zero.
    public func split(into parts: [Int]) -> [ByteReservation] {
        let budget = account.budget
        return budget.mutate {
            let sizes = parts.map { max(0, $0) }
            let sum = sizes.reduce(0, +)
            if sum > held {
                let shortfall = sum - held
                budget.chargeReservedLocked(account, shortfall)
                held += shortfall
                budget.noteForcedGrowthLocked(account, shortfall)
            }
            // Charge stays in `reserved`; only ownership moves to the new reservations.
            let children = sizes.map { ByteReservation(account: account, bytes: $0) }
            budget.releaseReservedLocked(account, held - sum)
            held = 0
            return children
        }
    }

    /// Returns the bytes to the account. Idempotent.
    public func release() {
        let budget = account.budget
        budget.mutate {
            guard held > 0 else { return }
            budget.releaseReservedLocked(account, held)
            held = 0
        }
    }
}
