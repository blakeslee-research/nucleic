// Round 6f (writer W1): the runner's other findings.
// - Review RA S3-2: what the autostash look cannot READ is `unreadableState` (M37), not `linkBelowRoot`; outside every
//   root every finding of the look is.
// - Review RB RB-11 (H3-D133; round 6g: no include look, H3-D133 revised): an inert located call inside a root runs with
//   the bound of a read without the profile; a kill at that bound, when it was the binding bound, is `readTimedOut` (M38).
// - Review RA S2-3 / S2-4: the plumbing signing answer refuses a failed user-programs probe; a commit tells once about the
//   user's repository-state conditional include (M36).
// - Integration 5a open item c, cause 2 (H3-D138): a git child inherits no stray descriptor (Darwin).
// A recording stand-in git answers `git version`, logs its arguments, runs an optional action, then the real git.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6f: the hardened runner", .serialized)
struct GitRunnerRoundSixFTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: S3-2, the autostash look

    /// A real `rebase-merge` folder that cannot be opened (mode 000) and a `packed-refs` that cannot be opened (mode 000)
    /// are `unreadableState`, with the look's codes. Before this round both were `linkBelowRoot` ("a link, or a file of a
    /// kind git doesn't write there"), which they are not. The identity is taken before the change, as the runner takes it
    /// right after the resolution. Protects `HostGitAutostash.find` and `packedRefsHoldAutostash`.
    /// Round 6g (review RA, RA-T4): as the superuser (a root container) mode 000 stops nothing, so the expectations are
    /// recorded as a known issue instead of the test returning early and passing silently.
    @Test func anUnreadableAutostashLookSaysUnreadable() throws {
        if geteuid() == 0 {
            withKnownIssue("root reads mode 000") { try lookAtUnreadableState() }
        } else {
            try lookAtUnreadableState()
        }
    }

    private func lookAtUnreadableState() throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        try f.plain(["pack-refs", "--all"])
        let location = HostGitLocation(
            workTree: f.repo, gitDirectory: f.common, commonDirectory: f.common, isLinkedWorktree: false)
        let before = try #require(HostGitLocationResolver.identity(of: location))

        let state = f.common + "/rebase-merge"
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: false)
        #expect(chmod(state, 0o000) == 0)
        let folder = GitRunner.HostGitTestHooks.autostashLook(location, taken: before)
        #expect(chmod(state, 0o755) == 0)
        try FileManager.default.removeItem(atPath: state)
        #expect(folder?.code == "unreadable-rebase-merge")
        #expect(folder?.refusal == .unreadableState)

        let packed = f.common + "/packed-refs"
        #expect(chmod(packed, 0o000) == 0)
        let file = GitRunner.HostGitTestHooks.autostashLook(location, taken: before)
        #expect(chmod(packed, 0o644) == 0)
        #expect(file?.code == "unreadable-packed-refs")
        #expect(file?.refusal == .unreadableState)
    }

    /// Outside every root, the gate refuses what the look found with `unreadableState`: a `rebase-merge` that is a file
    /// refuses a `commit` with M37, not `linkBelowRoot` (whose text speaks of agents). Nothing is spawned. Protects the
    /// gate's mapping in `prepareHardened`.
    @Test func outsideEveryRootTheLookSaysUnreadable() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        try "not a folder\n".write(toFile: f.common + "/rebase-merge", atomically: true, encoding: .utf8)
        let outside = HostGitTrustSnapshot(
            recordedCommonDirectories: [f.common], agentWritableRoots: [], exemptCommonDirectories: [])
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        var thrown: HostGitRefusal?
        do {
            _ = try await f.scope(trust: outside) {
                try await f.runner.run(["commit", "--allow-empty", "-m", "x"], in: f.repo)
            }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .location(.unreadableState, repositoryHash: hash))
        #expect(f.calls(verb: "commit").isEmpty)
    }

    // MARK: RB-11, reads without the profile inside a root

    /// Round 6g (restated; H3-D133 revised: no include look): the repository's config includes a named pipe. git starts
    /// (the runner no longer looks at includes), opens the pipe and waits; the read's bound (2 s here, 30 s in the app)
    /// kills it, and the call is refused with `readTimedOut` (M38, notice detail `read-timed-out`) well within 10 s,
    /// not `GitError.timedOut` after the caller's own bound. Without the bound the call waits on the pipe until the
    /// caller's bound. Protects the bound and its mapping in the three spawn paths.
    @Test func aFifoIncludeEndsAnInertReadAtItsBound() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        let fifo = f.scratch + "/include-pipe"
        try f.plain(["config", "include.path", fifo])
        #expect(mkfifo(fifo, 0o600) == 0)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        let started = Date()
        var thrown: HostGitRefusal?
        do {
            _ = try await GitRunner.HostGitTestHooks.$unprofiledReadTimeout.withValue(2) {
                try await f.scope(capture: capture) {
                    try await f.runner.run(["rev-parse", "--is-inside-work-tree"], in: f.repo, timeout: 60)
                }
            }
            Issue.record("expected the read to be refused at its bound")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .location(.readTimedOut, repositoryHash: hash))
        #expect(Date().timeIntervalSince(started) < 10, "the read was not ended at its bound")
        #expect(!f.calls(verb: "rev-parse").isEmpty, "git was not started")
        #expect(capture.notices.contains { $0.kind == .locationRefused && $0.detail == "read-timed-out" })
    }

    /// An inert read inside the root that never answers (the stand-in sleeps on `rev-parse`) is killed at the read's
    /// bound (2 s here, 30 s in the app) and refused with `readTimedOut` (LOG2 `read-timed-out`, M38's notice), not
    /// `GitError.timedOut` after the caller's 600 s. Without the bound the call returns git's answer after the 20 s sleep.
    @Test func anInertReadThatNeverAnswersIsRefusedWithinItsBound() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        try f.setAction("rev-parse", "sleep 20")
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        let started = Date()
        var thrown: HostGitRefusal?
        do {
            _ = try await GitRunner.HostGitTestHooks.$unprofiledReadTimeout.withValue(2) {
                try await f.scope(capture: capture) {
                    try await f.runner.run(["rev-parse", "--is-inside-work-tree"], in: f.repo)
                }
            }
            Issue.record("expected the include refusal")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .location(.readTimedOut, repositoryHash: hash))
        #expect(Date().timeIntervalSince(started) < 12)
        #expect(capture.lines.contains { $0.line.contains("reason=read-timed-out") })
        #expect(capture.notices.contains { $0.kind == .locationRefused && $0.detail == "read-timed-out" })
    }

    // MARK: S2-3 and S2-4, signing

    /// With the user-programs probe failing (DEBUG `HostGitUserProgramCache.testFailProbe`), the plumbing commit's signing
    /// answer is refused (`unreadableConfig`, M11), never `.unsigned`. Protects the guard in `signingDecision`.
    @Test func aFailedProbeRefusesThePlumbingSigningAnswer() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        var thrown: HostGitRefusal?
        do {
            let decision = try await HostGitUserProgramCache.$testFailProbe.withValue(true) {
                try await f.scope {
                    try await f.runner.signingDecision(commitArguments: ["commit-tree"], in: f.repo, env: [:])
                }
            }
            Issue.record("expected a refusal, got \(decision)")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .profileUnavailable(.unreadableConfig, repositoryHash: hash))
    }

    /// The user's own global config includes a file only on a branch (`includeIf "onbranch:main"`): two commits inside the
    /// root post `signingSkipped` with detail `conditional-include` (M36) once. Without the post there is none.
    @Test func aCommitTellsOnceAboutAConditionalInclude() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        let included = f.scratch + "/branch-settings"
        try "[core]\n\tquotepath = false\n".write(toFile: included, atomically: true, encoding: .utf8)
        let global = f.scratch + "/global-gitconfig"
        try """
            [user]
            \tname = Nucleic Tests
            \temail = nucleic-tests@example.invalid
            [includeIf "onbranch:main"]
            \tpath = \(included)

            """.write(toFile: global, atomically: true, encoding: .utf8)
        let capture = HostGitLogCapture()
        // Round 6g (review RA, RA-T6): both commits must have run and succeeded; a refusal after the post would
        // otherwise still count one notice.
        for message in ["one", "two"] {
            let result = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope(capture: capture) {
                    try await f.runner.run(["commit", "--allow-empty", "-m", message], in: f.repo)
                }
            }
            #expect(result.ok, "commit \(message): \(result.stderr)")
        }
        let told = capture.notices.filter { $0.kind == .signingSkipped && $0.detail == "conditional-include" }
        #expect(told.count == 1)
    }

    // MARK: The runner's held repository lock (W3's finding)

    /// Another holder of this process takes the repository's in-process lock right after the profile was built and before
    /// a config-writing call takes it for its spawn (DEBUG `beforeRepositoryLock`; the holder keeps it 8 s). With the
    /// call's one deadline at 1 s (`testWaitBound`), the call is refused with `repositoryBusy` (M26) within it, with the
    /// `site=in-process` line, and git is not started. Before, `HostGitHeldRepositoryLock.acquire` waited for the holder
    /// without a limit: the call then ran after 8 s. Protects the bounded wait in `acquire`.
    @Test func theHeldRepositoryLockWaitsNoLongerThanTheDeadline() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let holdAfterTheBuild: @Sendable (String) async -> Void = { key in
            let lock = HostGitRepositoryLock.forRepository(hash: key)
            Task.detached {
                await lock.withLock { try? await Task.sleep(nanoseconds: 8_000_000_000) }
            }
            for _ in 0..<100 where !lock.isHeld {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        let capture = HostGitLogCapture()
        let started = Date()
        var thrown: HostGitRefusal?
        do {
            _ = try await HostGitRepositoryFileLock.$testWaitBound.withValue(1) {
                try await GitRunner.HostGitTestHooks.$beforeRepositoryLock.withValue(holdAfterTheBuild) {
                    try await f.scope(capture: capture) {
                        try await f.runner.run(["config", "user.name", "Other Name"], in: f.repo)
                    }
                }
            }
            Issue.record("expected repositoryBusy")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .profileUnavailable(.repositoryBusy, repositoryHash: hash))
        #expect(Date().timeIntervalSince(started) < 6, "the call waited for the holder")
        #expect(capture.lines.contains { $0.line.contains("site=in-process") })
        #expect(f.calls(verb: "config").allSatisfy { !$0.contains("Other Name") })
    }

    // MARK: E(c) cause 2, spawn hygiene

    #if canImport(Darwin)
    /// The test holds a raw pipe (no `O_CLOEXEC`, as a Foundation `Pipe` of a concurrent probe has), its write end at a
    /// fixed high number, and makes one git call whose stand-in looks at its OWN descriptor table: it writes `inherited`
    /// when that number is open in it, `clean` otherwise. Without `POSIX_SPAWN_CLOEXEC_DEFAULT` the stand-in inherits the
    /// write end and writes `inherited`. Protects `launchPOSIX`.
    /// Round 6g (review RA, RA-T3): the raw pipe is made right before the one runner call and both ends are closed right
    /// after it, so it exists for one call, not for round 6f's 10 s start loop; and the answer comes from the child itself,
    /// so a child some parallel suite spawned meanwhile (which may inherit the pipe) cannot change it.
    @Test func aGitChildInheritsNoStrayDescriptor() async throws {
        let f = try RunnerFixture()
        defer { f.cleanup() }
        let plainFolder = f.scratch + "/plain"
        try FileManager.default.createDirectory(atPath: plainFolder, withIntermediateDirectories: true)
        let marker = f.scratch + "/descriptor"
        let outside = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])

        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        // The write end at the lowest free number from 200 up (`F_DUPFD`: atomic, no `FD_CLOEXEC`), far above what the
        // stand-in's shell uses for itself; the original number is closed at once.
        let high = fcntl(ends[1], F_DUPFD, Int32(200))
        close(ends[1])
        var outcome: Result<GitCommandResult, Error>?
        if high >= 0 {
            do {
                try f.setAction(
                    "--build-options",
                    "if [ -e /dev/fd/\(high) ]; then echo inherited > '\(marker)'; else echo clean > '\(marker)'; fi; exit 0")
                outcome = .success(try await f.scope(trust: outside) {
                    try await f.runner.run(["version", "--build-options"], in: plainFolder, timeout: 30)
                })
            } catch {
                outcome = .failure(error)
            }
            close(high)
        }
        close(ends[0])

        try #require(high >= 0, "F_DUPFD failed")
        let seen = (try? String(contentsOfFile: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seen else {
            Issue.record("the stand-in never ran: \(String(describing: outcome))")
            return
        }
        #expect(seen == "clean", "a git child inherited the test's raw pipe")
    }
    #endif

    // MARK: Integration 6a, finding S-T: a child starts with the default action for termination signals

    /// While this process ignores SIGTERM (nucleicd does so on purpose; the test host did, which is how a dead `git
    /// fetch` waited for ever on its `upload-pack`), a child of the runner still dies of SIGTERM: `launchPOSIX` sets
    /// `POSIX_SPAWN_SETSIGDEF` for SIGTERM, SIGINT, SIGHUP, SIGQUIT and SIGPIPE. Without it the shell inherits the ignored
    /// disposition, survives its own `kill -TERM $$`, and prints `survived` after 3 s. The disposition is process-wide:
    /// the suite is serialized, the old action is saved with `sigaction` and restored in a `defer`, and the window lasts
    /// one short child; a Foundation `Process` another suite spawns meanwhile would inherit what the host already gives
    /// it. (The mask half is not tested: the runner spawns on whatever thread the call runs on, so a mask the test sets
    /// on its own thread cannot be made to reach the spawn reliably.)
    @Test func aChildDiesOfSIGTERMWhileThisProcessIgnoresIt() async throws {
        var saved = sigaction()
        try #require(sigaction(SIGTERM, nil, &saved) == 0)
        _ = signal(SIGTERM, SIG_IGN)
        defer { _ = sigaction(SIGTERM, &saved, nil) }
        let started = ContinuousClock.now
        let result = try await GitRunner(executable: "/bin/sh").run(
            ["-c", "kill -TERM $$; sleep 3; echo survived"], in: NSTemporaryDirectory(), timeout: 20)
        #expect(!result.stdout.contains("survived"), "the child inherited the ignored SIGTERM")
        #expect(!result.ok)
        #expect(ContinuousClock.now - started < .seconds(2))
    }
}

// MARK: - Fixture

/// A throwaway agent root holding one repository (one commit on `main`, by plain git), a data root, and a recording
/// stand-in `git`. Used from one test task only.
private final class RunnerFixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6f-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = RunnerFixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = RunnerFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The logged calls whose verb (the first argument after the global options) is `verb`.
    func calls(verb: String) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { args in
            var index = 0
            while index < args.count {
                guard args[index].utf8.first == 0x2D else { return args[index] == verb }
                index += withValue.contains(args[index]) ? 2 : 1
            }
            return false
        }
    }

    /// Plain git in the repository (never the runner); throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}
#endif
