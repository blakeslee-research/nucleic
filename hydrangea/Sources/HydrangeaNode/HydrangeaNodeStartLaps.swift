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
        "monitor", "convergence", "lanes", "workspaceLeases",
        // `reconcile.prereqs` is the 1034 soak's 23.7 s lap; the laps before it say which await
        // held it, and it is printed as their sum (see `prerequisiteKeys`).
        "reconcile.persistenceGate", "reconcile.failureHandler", "reconcile.transferEngine",
        "reconcile.identity", "durability.install", "durability.runtimeHooks",
        "durability.lockAuthority", "durability.diagnostics",
        "reconcile.prereqs", "reconcile.generation", "reconcile.followUpSpawn",
        "client.rendezvous", "client.starting", "client.discovery", "client.runtimeMake",
        "client.handlers", "client.presenceSeed", "client.presenceSeedRead", "client.observer", "client.runtimeStart",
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
    /// overlaps the laps around it (`client.presenceSeedRead` is the time inside the seed task
    /// that `client.presenceSeed` waits on), so it is not part of the figures that add to `total`.
    func record(_ name: String, milliseconds: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let index = entries.firstIndex(where: { $0.name == name }) {
            entries[index].milliseconds += milliseconds
        } else {
            entries.append((name, milliseconds))
        }
    }

    /// Adds one to the counter `name` (one of `counterKeys`).
    func count(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        counters[name, default: 0] += 1
    }

    /// The whole line: each lap as `name=<n> ms`, each counter as `name=<n>`, then
    /// `total=<n> ms` from creation to now.
    func line() -> String {
        lock.lock()
        defer { lock.unlock() }
        let total = Self.milliseconds(from: origin, to: clock.now)
        let laps = entries.map { "\($0.name)=\($0.milliseconds) ms" }
        let counts = Self.counterKeys.map { "\($0)=\(counters[$0, default: 0])" }
        return ([Self.linePrefix] + laps + counts + ["total=\(total) ms"]).joined(separator: " ")
    }

    static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let parts = start.duration(to: end).components
        return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}
