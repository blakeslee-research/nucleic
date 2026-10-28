import Foundation

/// The kill switch over every pass that *rewrites* a session archive
/// (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`, §3 D1-D3 and §4 action 2).
///
/// `nucleic.sessionStorage.archiveMutations` gates compression (`SessionStorageArchiver.compress`),
/// the one-time slim (`slimArchive`) and the runtime-prune recompress (`pruneHistoricCodexRuntime`
/// on an archived chat), and with them both funnels that kept cycling ~112 archives between
/// directory and `.tar.gz`: the idle/retention sweeps (`AppStore.sweepCompressibleSessionStorage`,
/// `sweepExpiredSessionData`) and the extract-and-consume unpack that hydration and the mesh read
/// used to share (`ensureUnpacked`).
///
/// **It is off by default, and stays off until D1, D2 and D3 land with fault-injection tests**:
/// compress must stop deleting the directory before the archive is proven complete, extraction
/// must stop writing into the canonical parent, and archive validation must compare members and
/// sizes instead of only proving the stream listable.
///
/// While it is off, archived chats stay readable. Reads go through the archive-preserving path
/// (`SessionStorageArchiver.withStagedSession` / `restoreForHydration`): the archive is extracted
/// into a staging directory beside it, checked against the archive's own listing, and handed to
/// the caller; neither the `.tar.gz` nor an existing session directory is ever deleted or replaced.
/// Turning it on restores the previous behaviour unchanged, so D1-D3 can be fixed in place.
public enum SessionStorageSettings {
    public static let archiveMutationsKey = "nucleic.sessionStorage.archiveMutations"

    private struct DefaultsBox: @unchecked Sendable { let defaults: UserDefaults }
    @TaskLocal private static var defaultsBox = DefaultsBox(defaults: .standard)
    @TaskLocal private static var skipLoggerOverride: SkippedPassLog?

    /// Whether archive-rewriting passes may run. Reads `UserDefaults.standard` (or the store a test
    /// bound with ``withDefaults(_:operation:)``) on every call, so flipping it takes effect on the
    /// next sweep with no relaunch. Absent means off.
    public static func archiveMutationsEnabled(in defaults: UserDefaults? = nil) -> Bool {
        (defaults ?? defaultsBox.defaults).bool(forKey: archiveMutationsKey)
    }

    public static func setArchiveMutationsEnabled(_ on: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: archiveMutationsKey)
    }

    /// Run `operation` with the switch read from `store` — the same task-local binding pattern as
    /// `ContainerServiceSettings.withDefaults`. Reads made in a task the binding does not reach
    /// (`Task.detached`) see `UserDefaults.standard`.
    nonisolated(nonsending) public static func withDefaults<R>(
        _ store: UserDefaults, operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        try await $defaultsBox.withValue(DefaultsBox(defaults: store), operation: operation)
    }

    /// Run `operation` with skipped-pass lines going to `logger` instead of the shared one.
    nonisolated(nonsending) public static func withSkipLog<R>(
        _ logger: SkippedPassLog, operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        try await $skipLoggerOverride.withValue(logger, operation: operation)
    }

    /// Gate for one archive-rewriting pass: `true` when the pass may run. When the switch is off it
    /// returns `false` and logs one line naming the pass, at most once an hour per pass.
    public static func permitsArchiveMutation(pass: String) -> Bool {
        if archiveMutationsEnabled() { return true }
        (skipLoggerOverride ?? SkippedPassLog.shared).noteSkipped(pass: pass)
        return false
    }
}

/// Rate-limited "this pass was skipped" logging: one line per pass name per `interval`, so a
/// per-minute maintenance loop leaves one line an hour rather than sixty.
public final class SkippedPassLog: @unchecked Sendable {
    public static let shared = SkippedPassLog()

    private let interval: TimeInterval
    private let clock: @Sendable () -> Date
    private let sink: @Sendable (String) -> Void
    private let lock = NSLock()
    private var lastLogged: [String: Date] = [:]

    public init(
        interval: TimeInterval = 3600,
        clock: @escaping @Sendable () -> Date = { Date() },
        sink: @escaping @Sendable (String) -> Void = { NSLog("%@", $0) }
    ) {
        self.interval = interval
        self.clock = clock
        self.sink = sink
    }

    /// Record that `pass` was skipped; emits a line unless one went out within `interval`.
    public func noteSkipped(pass: String) {
        let now = clock()
        lock.lock()
        if let last = lastLogged[pass], now.timeIntervalSince(last) < interval {
            lock.unlock()
            return
        }
        lastLogged[pass] = now
        lock.unlock()
        sink(
            "Session storage: skipped \(pass) — archive mutations are disabled "
                + "(\(SessionStorageSettings.archiveMutationsKey) is off until D1-D3 land)")
    }
}
