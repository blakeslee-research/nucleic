import Foundation
import Testing

@testable import NucleicCore

@Suite struct BrokenPipeGuardTests {
    /// A write whose reader has gone must come back as EPIPE. Unguarded, this write delivers
    /// SIGPIPE and the test runner (like the app) dies on the spot.
    @Test func writeToClosedPipeFailsWithEPIPE() throws {
        BrokenPipeGuard.install()
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        // Close-on-exec, so a child spawned by a concurrent test can't keep the read end for good.
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        defer { close(fds[1]) }
        close(fds[0])

        // It can still hold it briefly: `posix_spawn` copies the fd table before it applies
        // close-on-exec, so a write racing someone else's spawn finds a reader and succeeds.
        // Retry until that copy is gone; the write that finally hits EPIPE is the one that would
        // have raised SIGPIPE.
        var byte: UInt8 = 0x41
        var written = write(fds[1], &byte, 1)
        var error = errno
        let deadline = Date().addingTimeInterval(5)
        while written == 1, Date() < deadline {
            usleep(10_000)
            written = write(fds[1], &byte, 1)
            error = errno
        }
        #expect(written == -1)
        #expect(error == EPIPE)
    }

    /// Children must still start with SIGPIPE at its default, so `yes | head` ends quietly. The
    /// spawn deliberately sets no `POSIX_SPAWN_SETSIGDEF`, matching `GitRunner`'s `posix_spawn` and
    /// SwiftTerm's `forkpty`: only the exec-time reset of a *caught* signal makes this pass, where
    /// an inherited `SIG_IGN` would let the shell survive its own SIGPIPE and exit 0.
    @Test func spawnedChildGetsDefaultSIGPIPE() throws {
        BrokenPipeGuard.install()
        let argv = ["/bin/sh", "-c", "kill -PIPE $$; exit 0"]
        var cArgs = argv.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) } }

        // CLOEXEC_DEFAULT only stops the child holding other tests' fds open; it doesn't reset
        // signal dispositions.
        var attributes: posix_spawnattr_t?
        try #require(posix_spawnattr_init(&attributes) == 0)
        defer { posix_spawnattr_destroy(&attributes) }
        try #require(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0)

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, "/bin/sh", nil, &attributes, &cArgs, environ)
        try #require(spawned == 0)
        var status: Int32 = 0
        try #require(waitpid(pid, &status, 0) == pid)

        let signaled = (status & 0x7F) != 0 && (status & 0x7F) != 0x7F
        #expect(signaled)
        #expect(status & 0x7F == SIGPIPE)
    }
}
