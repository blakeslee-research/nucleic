import Foundation

/// Keeps a write to a closed pipe or socket from killing the app.
///
/// SIGPIPE's default action terminates the process, and macOS files no crash report for it — the
/// only trace is RunningBoard's `Process exited: … SIGPIPE(13)` in the unified log. The app writes
/// raw to many fds whose reader can vanish at any moment: agent CLI stdin (`ProcessHost`), VM agent
/// vsock connections, and the vendored Containerization stdio and socket relays, which upstream runs
/// in a daemon that ignores SIGPIPE. Canary 0.10.0 died this way twice in one evening, each time
/// looking like the app had quietly closed itself.
///
/// The disposition is a no-op *handler* rather than `SIG_IGN`. Either way the write fails with
/// `EPIPE`, which every writer already handles. But an ignored signal is inherited across `exec`,
/// while a caught one is reset to the default. With `SIG_IGN`, every child that doesn't reset its
/// signals itself (SwiftTerm's `forkpty` shells, `GitRunner`'s `posix_spawn`) would start with
/// SIGPIPE ignored, and `yes | head` in a terminal would spew "Broken pipe" instead of ending quietly.
public enum BrokenPipeGuard {
    /// Install the process-wide handler. Idempotent; call it before anything opens a pipe or socket.
    public static func install() {
        #if !os(Windows)
        // A capture-free closure converts to the C handler `signal(2)` expects. Darwin and glibc
        // both give `signal` BSD semantics (handler stays installed, SA_RESTART).
        _ = signal(SIGPIPE) { _ in }
        #endif
    }
}
