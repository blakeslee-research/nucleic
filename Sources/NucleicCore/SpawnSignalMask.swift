#if os(Linux)
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Gives a child process an empty signal mask, on Linux. The root package's own copy of the
/// hydrangea package's `SpawnSignalMask` (its `package` declarations are not visible here); keep
/// the two behaving the same.
///
/// A child inherits the signal mask of the thread that spawns it, through `posix_spawn` and through
/// Foundation's `Process` alike. In a Swift program every thread but the main one has SIGHUP,
/// SIGINT and SIGTERM blocked (a libdispatch worker blocks nearly everything), so a child spawned
/// from a task or a queue never *receives* the SIGTERM sent to stop it, even with a handler
/// installed. Only the mask is reset: dispositions and `SIGPIPE` are left alone. Darwin children
/// already start unblocked, so every call site is `#if os(Linux)`.
enum SpawnSignalMask {
    /// Sets `POSIX_SPAWN_SETSIGMASK` with an empty set on `attributes`, keeping the flags it
    /// already carries. Returns 0 or the `errno` value.
    static func applyEmptyMask(to attributes: inout posix_spawnattr_t) -> Int32 {
        var empty = sigset_t()
        guard sigemptyset(&empty) == 0 else { return errno }
        var code = posix_spawnattr_setsigmask(&attributes, &empty)
        guard code == 0 else { return code }
        var flags: Int16 = 0
        code = posix_spawnattr_getflags(&attributes, &flags)
        guard code == 0 else { return code }
        return posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_SETSIGMASK))
    }

    /// Runs `body` with the *calling thread's* mask emptied and restores it straight after: for a
    /// launcher that cannot take spawn attributes (`Process.run()` spawns on the calling thread and
    /// the child takes the mask the thread has at that moment). Keep `body` to the spawn itself: a
    /// thread created inside it inherits the open mask.
    static func withEmptyMaskForSpawn<T>(_ body: () throws -> T) rethrows -> T {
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
