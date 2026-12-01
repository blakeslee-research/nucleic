import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6g, writer W2 (review RB of round 6f, RB6f-2 and RB6f-7; report `.orchestra-notes/h3-6g-w2.md`): the git lookups'
// time-out.
// - RB6f-2: the `hostgit.executable.timeout what=<what>` line is written by the task that awaited the lookup, so a test's
//   log capture (a task-local) sees it; it was written from a dispatch block, which has none.
// - RB6f-7: a timed-out child gets SIGKILL when SIGTERM did not end it within the grace, and is reaped; a timed-out
//   `version` probe is not remembered (the next lookup probes again).
// Every stand-in program is a temporary script in the test's own folder (a new file identity and xcrun key for the
// process-wide caches); the lookup's bound is the DEBUG task-local `HostGitExecutables.testCaptureTimeout` (0.5 s), so no
// test waits for the 10 s bound. No real git, gpg or home is used.

#if DEBUG && !os(Windows)
@Suite("Round 6g: the git lookups' time-out (W2)")
struct HostGitExecutablesRoundSixGTests {
    init() { TestProcessGuards.install() }

    /// A cold lookup whose `git version` does not answer within the bound (the stand-in sleeps 3 s; bound 0.5 s) gives
    /// no version and writes `hostgit.executable.timeout what=version` into the caller's log capture.
    /// Revert (proof): HostGitExecutables.swift, the `HostGitExecutables.logTimeout(what: "version")` call moved back
    /// into `HostGitExecutableProcess.capture`'s timer block (a dispatch block: no task-local capture).
    @Test func aLookupTimeoutIsLoggedToTheCapture() async throws {
        let folder = try G2ExecScratch()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        try folder.script(bin + "/git", "#!/bin/sh\nif [ \"$1\" = version ]; then exec /bin/sleep 3; fi\n")
        let capture = HostGitLogCapture()
        let started = Date()
        let found = await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitExecutables.$testCaptureTimeout.withValue(0.5) {
                await HostGitExecutables.git(searchPath: [bin], trust: g2NoRoots())
            }
        }
        #expect(Date().timeIntervalSince(started) < 2.5, "the lookup did not end at its bound")
        #expect(found?.version == nil)
        #expect(capture.lines.contains { $0.line == "hostgit.executable.timeout what=version" }, "\(capture.lines)")
    }

    #if os(macOS)
    /// Behind the Apple shim (DEBUG `testAppleShim`), an `xcrun --find git` that does not answer within the bound gives
    /// no git and writes `hostgit.executable.timeout what=xcrun` into the caller's log capture.
    /// Revert (proof): HostGitExecutables.swift `resolveThroughXcrun`, the `logTimeout(what: "xcrun")` call moved back into
    /// the timer block.
    @Test func anXcrunTimeoutIsLoggedToTheCapture() async throws {
        let folder = try G2ExecScratch()
        defer { folder.remove() }
        let shimBin = try folder.directory("usr-bin")
        try folder.script(shimBin + "/git", "#!/bin/sh\necho 'git version 2.39.5'\n")
        let xcrun = folder.path + "/xcrun"
        try folder.script(xcrun, "#!/bin/sh\nexec /bin/sleep 3\n")
        let selection = folder.path + "/xcode_select_link"
        try FileManager.default.createSymbolicLink(atPath: selection, withDestinationPath: "/Applications/Xcode-W2G.app")
        let paths = HostGitAppleShimPaths(shim: shimBin + "/git", xcrun: xcrun, selectionLink: selection)
        let capture = HostGitLogCapture()
        let found = await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitExecutables.$testCaptureTimeout.withValue(0.5) {
                await HostGitExecutables.$testAppleShim.withValue(paths) {
                    await HostGitExecutables.git(searchPath: [shimBin], trust: g2NoRoots())
                }
            }
        }
        #expect(found == nil)
        #expect(capture.lines.contains { $0.line == "hostgit.executable.timeout what=xcrun" }, "\(capture.lines)")
    }
    #endif

    /// The first `git version` of a stand-in sleeps past the bound; the second answers at once. The second lookup of
    /// the same file identity probes again and gets the version: a time-out is not remembered as "unknown" for the
    /// app's lifetime (only a completed run whose output did not parse is). A third lookup is served from the cache.
    /// Revert (proof): HostGitExecutables.swift `git(searchPath:trust:)`, the `guard let completed = captured.result`
    /// branch recording `nil` (`HostGitExecutableCache.shared.record(version: nil, forIdentity: identity)`) before it
    /// returns.
    ///
    /// Round 6h (review Y, Y-T5; class T): no timing race. The stand-in answers only once the TEST has made its answer
    /// file, which the test makes after the first lookup returned, so the first run always sleeps past the bound and the
    /// second always answers, however slowly `/bin/sh` starts (it had to write its marker before the 3 s SIGTERM). The
    /// second lookup runs with the DEBUG back-off at 0 s (round 6h, Y6g-9: a time-out now holds the identity's lookups at
    /// "version unknown" for 60 s; `aTimedOutVersionBacksOff` proves that window). "Cached" is now "the third lookup
    /// starts no run" rather than "two runs in all" (the first run may be killed before it logs).
    @Test(.timeLimit(.minutes(1))) func aTimedOutVersionIsNotRemembered() async throws {
        let folder = try G2ExecScratch()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let answer = folder.path + "/answer"
        let runs = folder.path + "/runs.log"
        try folder.script(bin + "/git", """
            #!/bin/sh
            if [ "$1" = version ]; then
              echo run >> '\(runs)'
              if [ -e '\(answer)' ]; then echo 'git version 2.50.1'; exit 0; fi
              exec /bin/sleep 20
            fi

            """)
        // Integration 6b (class T): bounds of 3 s / 10 s, not 0.5 s / 5 s (the build Mac starts a `/bin/sh` script in
        // 0.4-1.2 s).
        let first = await HostGitExecutables.$testCaptureTimeout.withValue(3) {
            await HostGitExecutables.git(searchPath: [bin], trust: g2NoRoots())
        }
        #expect(first?.version == nil, "the first probe timed out")
        try Data("yes\n".utf8).write(to: URL(fileURLWithPath: answer))
        let second = await HostGitExecutables.$testVersionBackoff.withValue(0) {
            await HostGitExecutables.$testCaptureTimeout.withValue(10) {
                await HostGitExecutables.git(searchPath: [bin], trust: g2NoRoots())
            }
        }
        #expect(second?.version == HostGitVersion(major: 2, minor: 50, patch: 1))
        let afterSecond = folder.lines(runs).count
        #expect(afterSecond >= 1)
        let third = await HostGitExecutables.git(searchPath: [bin], trust: g2NoRoots())
        #expect(third?.version == HostGitVersion(major: 2, minor: 50, patch: 1))
        #expect(folder.lines(runs).count == afterSecond, "the completed probe is cached")
    }

    /// A stand-in `git version` that ignores SIGTERM (`trap '' TERM`, then `exec sleep 30`: the same process id) times
    /// out; the product's own kill ends it within the grace (SIGKILL 1 s after SIGTERM) and it is reaped: its process id
    /// answers ESRCH within 5 s. The test kills it itself only if the product did not (so the failing case leaves no
    /// process behind either).
    /// Revert (proof): HostGitExecutables.swift `capture`, the `kill(box.process.processIdentifier, SIGKILL)` line
    /// removed (SIGTERM only, as in round 6f): the child lives 30 s.
    @Test func aTimedOutChildThatIgnoresTermIsKilled() async throws {
        let folder = try G2ExecScratch()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let pidFile = folder.path + "/child.pid"
        try folder.script(bin + "/git", """
            #!/bin/sh
            if [ "$1" = version ]; then
              echo $$ > '\(pidFile)'
              trap '' TERM
              exec /bin/sleep 30
            fi

            """)
        // Integration 6b (class T): a 3 s bound (was 0.5 s), so the stand-in has started (0.4-1.2 s on the build Mac)
        // and set its `trap` before the time-out's SIGTERM.
        _ = await HostGitExecutables.$testCaptureTimeout.withValue(3) {
            await HostGitExecutables.git(searchPath: [bin], trust: g2NoRoots())
        }
        let text = try #require(try? String(contentsOfFile: pidFile, encoding: .utf8), "the stand-in never ran")
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try #require(pid > 1)
        var gone = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if kill(pid, 0) == -1 && errno == ESRCH {
                gone = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if !gone { _ = kill(pid, SIGKILL) }   // only the failing case: leave nothing behind
        #expect(gone, "the timed-out child that ignores SIGTERM was not killed and reaped")
    }
}
#endif

// MARK: - Helpers (this file only)

private func g2NoRoots() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

/// A temporary folder in the file system's spelling, removed by `remove()`.
private struct G2ExecScratch {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-6g-exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let resolved = realpath(url.path, nil) else {
            path = url.path
            return
        }
        defer { free(resolved) }
        path = String(cString: resolved)
    }

    func directory(_ relative: String) throws -> String {
        let directory = path + "/" + relative
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    func script(_ file: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func lines(_ file: String) -> [String] {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}
