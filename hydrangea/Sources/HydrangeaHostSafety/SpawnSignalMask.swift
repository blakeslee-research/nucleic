#if os(Linux)
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Gives a child process an empty signal mask, on Linux.
///
/// A child inherits the signal mask of the thread that spawns it, through `posix_spawn` and through
/// Foundation's `Process` alike. In a Swift program every thread but the main one has SIGHUP,
/// SIGINT and SIGTERM blocked (a libdispatch worker blocks nearly everything), and every spawn site
/// runs off the main thread, so without this a child never *receives* SIGTERM, SIGINT or SIGHUP, even
/// if it installs a handler: a git timeout waits out its whole grace before the SIGKILL, an
/// interrupted agent is killed instead, and a lease's forwarded SIGTERM does nothing at all.
///
/// Only the mask is reset here; dispositions are left as they are for this helper's users (a handler is
/// reset by `exec` anyway; `SIGPIPE` stays ignored in their children on purpose). A caller that also
/// needs default dispositions sets them itself in its spawn attributes (decision H3-D153). Darwin
/// children already start unblocked, so the whole file is Linux-only and the call sites are
/// `#if os(Linux)`.
///
/// Visibility: the type and two of its functions are `HostSafety` SPI (approved list entries A1 to A3
/// in `SPI-APPROVED.txt`), so the embedding host reaches them with
/// `@_spi(HostSafety) import HydrangeaHostSafety`; `withEmptyMaskAttributes` stays `package`.
@_spi(HostSafety) public enum SpawnSignalMask {
    /// Sets `POSIX_SPAWN_SETSIGMASK` with an empty set on `attributes`, keeping whatever flags the
    /// attributes already carry (`POSIX_SPAWN_SETPGROUP`, ...). Returns 0 or the `errno` value.
    @_spi(HostSafety) public static func applyEmptyMask(to attributes: inout posix_spawnattr_t) -> Int32 {
        var empty = sigset_t()
        guard sigemptyset(&empty) == 0 else { return errno }
        var code = posix_spawnattr_setsigmask(&attributes, &empty)
        guard code == 0 else { return code }
        var flags: Int16 = 0
        code = posix_spawnattr_getflags(&attributes, &flags)
        guard code == 0 else { return code }
        return posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_SETSIGMASK))
    }

    /// Creates spawn attributes carrying an empty signal mask, runs `body` with them and destroys
    /// them. For a launcher that passes no attributes of its own: `body` is the `posix_spawn` call
    /// and returns its result, which is also what this returns, or the code of the setup step that
    /// failed (only `ENOMEM` in practice), so the caller's error mapping is unchanged.
    package static func withEmptyMaskAttributes(
        _ body: (UnsafePointer<posix_spawnattr_t>) -> Int32
    ) -> Int32 {
        var attributes = posix_spawnattr_t()
        var code = posix_spawnattr_init(&attributes)
        guard code == 0 else { return code }
        defer { posix_spawnattr_destroy(&attributes) }
        code = applyEmptyMask(to: &attributes)
        guard code == 0 else { return code }
        return body(&attributes)
    }

    /// Runs `body` with the *calling thread's* mask emptied and restores it straight after. For a
    /// launcher that cannot take spawn attributes (Foundation's `Process.run()` spawns on the
    /// calling thread and offers no hook): the child takes the mask the thread has at that moment.
    ///
    /// While the mask is open a process-directed signal may be delivered to this thread rather than
    /// to another one, for the length of the spawn. That changes nothing observable: such a signal
    /// is delivered to *some* thread that does not block it (the main thread never blocks them) and
    /// runs the same handler. Keep `body` to the spawn itself: a thread created inside it inherits
    /// the open mask.
    @_spi(HostSafety) public static func withEmptyMaskForSpawn<T>(_ body: () throws -> T) rethrows -> T {
        var empty = sigset_t()
        sigemptyset(&empty)
        var saved = sigset_t()
        let replaced = pthread_sigmask(SIG_SETMASK, &empty, &saved) == 0
        defer {
            if replaced { pthread_sigmask(SIG_SETMASK, &saved, nil) }
        }
        return try body()
    }
}
#endif
