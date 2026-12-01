import Foundation

/// Where `HydrangeaNode.start()` spent its time, one lap per await on its critical path.
///
/// The 1033 soak showed `nodeStart=20163 ms` in `startSyncServer phases` while the mesh server was
/// running 18 s earlier: `node.start()` returned long after it had published `.running`, and
/// nothing said which await in the tail (the paired-devices refresh, the app's server-did-commit
/// fold, the committed-client start, the settings consumer) held it. The recorder is the answer:
/// `start()` creates one, the reconcile and the committed-client start lap into it
/// (`nodeStartLaps?.lap("…")`), and `start()` prints the whole line once, on its way out, to the
/// `mesh-lifecycle` category through the node's recovery-policy sink:
///
///     nodeStart laps: monitor=3 ms convergence=1 ms … client.runtimeStart=812 ms … total=1789 ms
///
/// A lap is the time since the previous lap, so the figures add up to `total` (bar the one sum
/// entry, `reconcile.prereqs`, see `prerequisiteKeys`) and a lap that is
/// absent was not reached (a bail-out names itself by the last lap present). A name that laps
/// twice (a generation retried inside one start) accumulates.
///
/// Work that runs beside the start — the detached server-commit follow-up — does not lap here:
/// concurrent laps would be measured against each other's marks. It times itself and logs its own
/// `nodeStart follow-up …` line.
final class HydrangeaNodeStartLaps: @unchecked Sendable {
    /// Every lap a start that reaches the end of the committed-client start can print, in order.
    /// The tests pin the line against it, and the 1034 soak's reader finds the legend here.
    static let keys: [String] = [
        "monitor", "convergence", "lanes", "workspaceLeases", "vault", "vaultFill",
        // `reconcile.prereqs` is the 1034 soak's 23.7 s lap; the laps before it say which await
        // held it, and it is printed as their sum (see `prerequisiteKeys`).
        "reconcile.persistenceGate", "reconcile.failureHandler", "reconcile.transferEngine",
        "reconcile.identity", "durability.install", "durability.runtimeHooks",
        "durability.lockAuthority", "durability.diagnostics",
        "reconcile.prereqs", "reconcile.generation", "reconcile.followUpSpawn",
        "client.rendezvous", "client.starting", "client.discovery", "client.runtimeMake",
        // `client.presenceSeed` is only the spawn of the read now (near 0 whatever the load).
        // The read's own time is split five ways (1037: SQL 0 ms yet 17.5 s elapsed):
        // `…Schedule` is the spawn to the detached task body running (the cooperative pool),
        // `…Acquire` the task body to the store's read closure starting on its reader queue
        // (reader acquisition), `…Read` the SQL inside that closure, `…Wait` the TOTAL of the
        // read's elapsed time beyond the SQL (it includes Schedule and Acquire; kept for grep
        // compatibility), and `…Hop` the time from the read's delivery (stamped on the store's
        // reader queue) to the node actor starting the merge (the cooperative resume and the node
        // actor's own queue, the 1035 cause). None of them adds to `total`.
        "client.handlers", "client.presenceSeed", "client.presenceSeedSchedule",
        "client.presenceSeedAcquire", "client.presenceSeedRead", "client.presenceSeedWait",
        "client.presenceSeedHop",
        "client.observer", "client.runtimeStart",
        "client.pathMonitor", "client.transferInstall", "client.replication",
        "client.durabilityDiagnostics", "client.mirror", "client.pathMonitorStart",
        "client.running", "client.commitHook",
        "settingsConsumer",
    ]

    /// The laps `reconcile.prereqs` sums, in the order they are taken. The sum also takes in the
    /// unlapped time between the last of them and the point it is closed, so it is the whole of
    /// the prerequisites. It is the one entry that repeats time the entries before it already
    /// name: the figures from `reconcile.persistenceGate` to `reconcile.prereqs` add up to
    /// `total` plus the `reconcile.prereqs` figure.
    static let prerequisiteKeys: [String] = [
        "reconcile.persistenceGate", "reconcile.failureHandler", "reconcile.transferEngine",
        "reconcile.identity", "durability.install", "durability.runtimeHooks",
        "durability.lockAuthority", "durability.diagnostics",
    ]

    /// Counters printed as `name=<n>` (no unit) after the laps, always, so a zero is a finding:
    /// `clientBeforeFold` is 1 when the committed client committed before the app's server-lease
    /// fold had landed (the follow-up then republished presence), 0 when the fold came first.
    static let counterKeys: [String] = ["clientBeforeFold"]

    static let linePrefix = "nodeStart laps:"

    private let lock = NSLock()
    private let clock = ContinuousClock()
    private let origin: ContinuousClock.Instant
    private var mark: ContinuousClock.Instant
    private var entries: [(name: String, milliseconds: Int)] = []
    private var counters: [String: Int] = [:]
    private var frozenTotal: Int?
    private var seedState = SeedState.notExpected
    private var deferredEmit: (@Sendable (String) -> Void)?
    private var printed = false
    // The late landing line: when the seed was spawned, when its read returned (off the node
    // actor), the sink the laps line was held for, and whether the fallback line already went out.
    private var seedSpawned: ContinuousClock.Instant?
    private var seedReturnedAt: ContinuousClock.Instant?
    private var lateEmit: (@Sendable (String) -> Void)?
    private var fallbackPrinted = false
    private var lateLinePrinted = false

    init() {
        let now = ContinuousClock().now
        origin = now
        mark = now
    }

    /// Closes the lap that ends now under `name` and returns its length in milliseconds.
    @discardableResult
    func lap(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let now = clock.now
        let milliseconds = Self.milliseconds(from: mark, to: now)
        mark = now
        if let index = entries.firstIndex(where: { $0.name == name }) {
            entries[index].milliseconds += milliseconds
        } else if name == "client.presenceSeed" {
            // The detached read may have landed before this lap (even before the laps between its
            // spawn and this one): its entries move to right after the lap, as `keys` has them.
            let seedEntries: Set<String> = [
                "client.presenceSeedSchedule", "client.presenceSeedAcquire",
                "client.presenceSeedRead", "client.presenceSeedWait", "client.presenceSeedHop",
            ]
            let landed = entries.filter { seedEntries.contains($0.name) }
            entries.removeAll { seedEntries.contains($0.name) }
            entries.append((name, milliseconds))
            entries.append(contentsOf: landed)
        } else {
            entries.append((name, milliseconds))
        }
        return milliseconds
    }

    /// Closes the lap that ends now under `name` as the sum of `components` plus the time since
    /// the previous lap, and returns it in milliseconds. The mark moves to now like any lap; the
    /// components keep their own entries.
    @discardableResult
    func lapSum(_ name: String, of components: [String]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let now = clock.now
        var milliseconds = Self.milliseconds(from: mark, to: now)
        mark = now
        for component in components {
            milliseconds += entries.first(where: { $0.name == component })?.milliseconds ?? 0
        }
        if let index = entries.firstIndex(where: { $0.name == name }) {
            entries[index].milliseconds += milliseconds
        } else {
            entries.append((name, milliseconds))
        }
        return milliseconds
    }

    /// Records a duration measured elsewhere under `name` without moving the mark: an entry that
    /// overlaps the laps around it (`client.presenceSeedRead` and `client.presenceSeedWait` are
    /// measured inside the detached seed read, which runs beside the laps after it), so it is not
    /// part of the figures that add to `total`. An entry that lands after later laps (the seed
    /// read lands whenever the store answers) is placed where `keys` puts it: right after
    /// `client.presenceSeed` (and, for the wait, after the read), not at the end of the line.
    func record(_ name: String, milliseconds: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let index = entries.firstIndex(where: { $0.name == name }) {
            entries[index].milliseconds += milliseconds
            return
        }
        let anchors: [String] = switch name {
        case "client.presenceSeedSchedule": ["client.presenceSeed"]
        case "client.presenceSeedAcquire": ["client.presenceSeedSchedule", "client.presenceSeed"]
        case "client.presenceSeedRead":
            ["client.presenceSeedAcquire", "client.presenceSeedSchedule", "client.presenceSeed"]
        case "client.presenceSeedWait":
            ["client.presenceSeedRead", "client.presenceSeedAcquire",
             "client.presenceSeedSchedule", "client.presenceSeed"]
        case "client.presenceSeedHop":
            ["client.presenceSeedWait", "client.presenceSeedRead", "client.presenceSeedAcquire",
             "client.presenceSeedSchedule", "client.presenceSeed"]
        default: []
        }
        for anchor in anchors {
            if let at = entries.firstIndex(where: { $0.name == anchor }) {
                entries.insert((name, milliseconds), at: at + 1)
                return
            }
        }
        entries.append((name, milliseconds))
    }

    /// Adds one to the counter `name` (one of `counterKeys`).
    func count(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        counters[name, default: 0] += 1
    }

    /// The whole line: each lap as `name=<n> ms`, each counter as `name=<n>`, then
    /// `total=<n> ms` from creation to now (or to `freeze()`). `seedPending` adds `presenceSeed=pending`
    /// before the total: the fallback line of a start whose seed read had not landed.
    func line(seedPending: Bool = false) -> String {
        lock.lock()
        defer { lock.unlock() }
        let total = frozenTotal ?? Self.milliseconds(from: origin, to: clock.now)
        let laps = entries.map { "\($0.name)=\($0.milliseconds) ms" }
        let counts = Self.counterKeys.map { "\($0)=\(counters[$0, default: 0])" }
        let pending = seedPending ? ["presenceSeed=pending"] : []
        return ([Self.linePrefix] + laps + counts + pending + ["total=\(total) ms"])
            .joined(separator: " ")
    }

    /// Fixes `total` at now. `start()` freezes it on its way out so a line printed later (when the
    /// presence seed lands) still reports how long the start took, not how long the seed did.
    func freeze() {
        lock.lock()
        defer { lock.unlock() }
        if frozenTotal == nil { frozenTotal = Self.milliseconds(from: origin, to: clock.now) }
    }

    // MARK: - Deferred print (the presence seed lands after the start)

    private enum SeedState { case notExpected, pending, landed }

    /// The committed-client start spawned the durable presence read: the line is held back until
    /// it lands (`emitWhenSeedLands`).
    func expectPresenceSeed() {
        lock.lock()
        defer { lock.unlock() }
        if seedState == .notExpected { seedState = .pending }
        if seedSpawned == nil { seedSpawned = clock.now }
    }

    /// The detached read returned, called from the read's own task BEFORE the hop onto the node
    /// actor: stamps the landing instant, then records the read's SQL and the rest of its elapsed
    /// time. The node actor's queue is in neither, and `presenceSeedEnteredNode()` measures it.
    ///
    /// `returnedAt` is the instant the store handed the read back (stamped on its own reader
    /// queue, before the cooperative resume), so the hop includes the resume; without it the
    /// instant is now. `scheduleMilliseconds`/`acquireMilliseconds` split the wait (nil: the port
    /// could not tell, no entry); they are parts of `waitMilliseconds`, not additions to it.
    func presenceSeedReturned(
        readMilliseconds: Int,
        waitMilliseconds: Int,
        scheduleMilliseconds: Int? = nil,
        acquireMilliseconds: Int? = nil,
        returnedAt: ContinuousClock.Instant? = nil
    ) {
        lock.lock()
        seedReturnedAt = returnedAt ?? clock.now
        lock.unlock()
        if let scheduleMilliseconds {
            record("client.presenceSeedSchedule", milliseconds: scheduleMilliseconds)
        }
        if let acquireMilliseconds {
            record("client.presenceSeedAcquire", milliseconds: acquireMilliseconds)
        }
        record("client.presenceSeedRead", milliseconds: readMilliseconds)
        record("client.presenceSeedWait", milliseconds: waitMilliseconds)
    }

    /// The node actor started the merge: records `client.presenceSeedHop`, the time since the read
    /// returned. A seed whose return was not stamped (the read never reported) records no hop.
    func presenceSeedEnteredNode() {
        lock.lock()
        let hop = seedReturnedAt.map { Self.milliseconds(from: $0, to: clock.now) }
        lock.unlock()
        if let hop { record("client.presenceSeedHop", milliseconds: hop) }
    }

    /// The read landed (its `Read`/`Wait`/`Hop` entries are recorded): prints the held line, if
    /// any. When the fallback line already went out marked `presenceSeed=pending`, prints the one
    /// late line instead (`presence seed landed: read=… wait=… hop=… after=…`), once.
    func presenceSeedLanded() {
        lock.lock()
        seedState = .landed
        let emit = takeDeferred()
        var late: (emit: @Sendable (String) -> Void, line: String)?
        if emit == nil, fallbackPrinted, !lateLinePrinted, let lateEmit {
            lateLinePrinted = true
            late = (lateEmit, lateLandingLine())
        }
        lock.unlock()
        if let emit { emit(line()) }
        if let late { late.emit(late.line) }
    }

    static let lateLinePrefix = "presence seed landed:"

    /// `presence seed landed: schedule=<n> ms acquire=<n> ms read=<n> ms wait=<n> ms hop=<n> ms
    /// after=<n> ms`, `after` being the time since the seed was spawned and `wait` the total of
    /// the elapsed time beyond the SQL (schedule and acquire are parts of it). `schedule` and
    /// `acquire` read `n/a` when the port could not tell (caller holds the lock).
    private func lateLandingLine() -> String {
        func figure(_ name: String) -> Int { entries.first(where: { $0.name == name })?.milliseconds ?? 0 }
        func optional(_ name: String) -> String {
            entries.first(where: { $0.name == name }).map { "\($0.milliseconds) ms" } ?? "n/a"
        }
        let after = Self.milliseconds(from: seedSpawned ?? origin, to: clock.now)
        return "\(Self.lateLinePrefix) schedule=\(optional("client.presenceSeedSchedule"))"
            + " acquire=\(optional("client.presenceSeedAcquire"))"
            + " read=\(figure("client.presenceSeedRead")) ms"
            + " wait=\(figure("client.presenceSeedWait")) ms"
            + " hop=\(figure("client.presenceSeedHop")) ms after=\(after) ms"
    }

    /// Prints the line through `emit` now when no seed is outstanding; otherwise holds it for
    /// `presenceSeedLanded()` or `emitFallback()`, whichever comes first. Returns true when held.
    @discardableResult
    func emitWhenSeedLands(_ emit: @escaping @Sendable (String) -> Void) -> Bool {
        lock.lock()
        if seedState != .pending {
            printed = true
            lock.unlock()
            emit(line())
            return false
        }
        deferredEmit = emit
        lateEmit = emit
        lock.unlock()
        return true
    }

    /// The seed did not land inside the bound: prints the held line, marked
    /// `presenceSeed=pending` so a hung store is visible in the line itself. The landing that
    /// follows is reported by one late line (`presenceSeedLanded()`).
    func emitFallback() {
        lock.lock()
        let emit = takeDeferred()
        if emit != nil { fallbackPrinted = true }
        lock.unlock()
        if let emit { emit(line(seedPending: true)) }
    }

    /// Hands out the held printer once (caller holds the lock).
    private func takeDeferred() -> (@Sendable (String) -> Void)? {
        guard !printed, let emit = deferredEmit else { return nil }
        printed = true
        deferredEmit = nil
        return emit
    }

    static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let parts = start.duration(to: end).components
        return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}
