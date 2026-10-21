import Foundation
import HydrangeaConvergence
import HydrangeaHostSensing
import HydrangeaProtocol
#if canImport(os)
import os
#endif

/// The process's one tree watcher (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §12). The
/// node's convergence capture and its served lanes each ask the delegate for a source; both get
/// this registry, so every project root, chat worktree and lane shares one FSEvents stream per
/// distinct root and one delivery queue. Before it, each asked for its own source and each watch
/// opened its own stream and thread (53 `hydrangea.fsevents` threads in Canary 0.10.1 (1019)).
extension AppStore {
    /// Nil where the platform has no watcher; the node then scans with `git status`.
    nonisolated static let sharedTreeWatchRegistry: HydrangeaTreeWatchRegistry? = {
        #if os(macOS)
        return TreeWatchDiagnosticsLog.registry(over: DarwinFSEventsTreeChangeSource())
        #elseif os(Linux)
        return TreeWatchDiagnosticsLog.registry(over: LinuxInotifyTreeChangeSource())
        #else
        return nil
        #endif
    }()

    /// The watcher's counts as one line, for a CPU-runaway or hang report's "Watcher counts"
    /// (nil before anything was watched). Callable from any thread.
    nonisolated public static func treeWatchDiagnosticsLine() -> String? {
        guard let registry = sharedTreeWatchRegistry else { return nil }
        let diagnostics = registry.diagnostics
        guard diagnostics.events > 0 || diagnostics.subscribers > 0 else { return nil }
        return TreeWatchDiagnosticsLog.line(diagnostics)
    }
}

/// The `TREEWATCH` log line: watcher (stream) count, subscriber count, buffered paths, dropped
/// bursts, and the queue's busy time, so the next file-event storm leaves evidence in the log.
/// The registry calls `emit` at most once a minute after activity, sooner for a new burst.
enum TreeWatchDiagnosticsLog {
    #if canImport(os)
    private static let log = Logger(subsystem: "com.nucleic", category: "tree-watch")
    #endif

    /// A registry over `backend` that logs its diagnostics here.
    static func registry(over backend: any HydrangeaTreeWatchBackend) -> HydrangeaTreeWatchRegistry {
        HydrangeaTreeWatchRegistry(backend: backend) { emit($0) }
    }

    static func line(_ diagnostics: HydrangeaTreeWatchRegistry.Diagnostics) -> String {
        "TREEWATCH \(diagnostics.description)"
    }

    static func emit(_ diagnostics: HydrangeaTreeWatchRegistry.Diagnostics) {
        let text = line(diagnostics)
        #if canImport(os)
        log.notice("\(text, privacy: .public)")
        #else
        print(text)
        #endif
    }
}
