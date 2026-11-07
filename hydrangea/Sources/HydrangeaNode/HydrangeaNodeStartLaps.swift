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
/// A lap is the time since the previous lap, so the figures add up to `total` and a lap that is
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
        "reconcile.prereqs", "reconcile.generation", "reconcile.followUpSpawn",
        "client.rendezvous", "client.starting", "client.discovery", "client.runtimeMake",
        "client.handlers", "client.presenceSeed", "client.observer", "client.runtimeStart",
        "client.pathMonitor", "client.transferInstall", "client.replication",
        "client.durabilityDiagnostics", "client.mirror", "client.pathMonitorStart",
        "client.running", "client.commitHook",
        "settingsConsumer",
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
