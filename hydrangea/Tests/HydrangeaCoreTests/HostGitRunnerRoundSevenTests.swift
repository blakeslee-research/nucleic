import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-7, writer W1 (the runner): the cap for reads without the profile (B-1, B-8), the spawn rule (D-1), the
// probe child (D-2) and the held `init` directory (E-1). One test (or more) per item; the writer's report for this round
// names for each the one edit that makes it fail. Real git runs only in throwaway
// folders with made-up values; stand-ins are POSIX `sh` scripts. Every child has a bound; nothing depends on the
// developer's git identity or HOME.

#if !os(Windows)
@Suite("Host git (SDK): round seven, the runner", .serialized)
struct HostGitRunnerRoundSevenTests {
    // MARK: B-1: a FIFO include ends an inert read at the runner's cap (the look is gone)

    // MARK: B-8: the cap and its tie rule

    // MARK: D-1: every child starts with the default action for termination signals and (Darwin) no stray descriptor

    #if canImport(Darwin)
    /// The test holds a raw pipe (no `O_CLOEXEC`, as a Foundation `Pipe` of a concurrent probe has) and starts a call
    /// whose child sleeps. Once the child runs, the test closes its write end: the read end must see end of file at once,
    /// which it does only when no child holds a copy of the write end. Without `POSIX_SPAWN_CLOEXEC_DEFAULT` the shell and
    /// its `sleep` inherit it, and the read end stays open until they exit (6 s). The pipe is made immediately before the
    /// call starts, so a child another suite starts is unlikely to hold it (the app's RA-T3 lesson).
    @Test func aChildInheritsNoStrayDescriptor() async throws {
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let marker = root + "/started"
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let readEnd = ends[0]
        let writeEnd = ends[1]
        defer { close(readEnd) }
        let call = Task {
            try await GitRunner(executable: "/bin/sh").run(
                ["-c", "touch '\(marker)'; sleep 6; exit 0"], in: root, timeout: 30)
        }
        var running = false
        for _ in 0..<200 where !running {
            running = FileManager.default.fileExists(atPath: marker)
            if !running { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        close(writeEnd)
        guard running else {
            let outcome = await call.result
            Issue.record("the child never started: \(outcome)")
            return
        }
        var endOfFile = false
        for _ in 0..<50 where !endOfFile {
            var waiting = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            if poll(&waiting, 1, 0) > 0 {
                var byte: UInt8 = 0
                endOfFile = read(readEnd, &byte, 1) == 0
                if !endOfFile { break }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        #expect(endOfFile, "a child kept a copy of the test's pipe open")
        _ = await call.result
    }
    #endif

    // MARK: D-2: the probe child runs on the runner's spawn path

    // MARK: E-1: `init` runs in the folder it checked

}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r7Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r7-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

#endif
