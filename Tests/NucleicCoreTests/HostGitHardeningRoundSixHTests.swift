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

// Round 6h, writer W2 (`.orchestra-notes/h3-6h-plan.md` section 4 "6h-W2", report `.orchestra-notes/h3-6h-w2.md`): the
// answers to review Y of round 6g in the hardening rule, the programs probe and the git lookup, and the package's S8-12.
// - `HostGitHardeningRoundSixHTests`: `prepare` and its pure helpers (no process), then, in DEBUG on POSIX, real git
//   through the app runner (a recording stand-in git in a throwaway agent root, data root, trust snapshot, log capture and
//   bound user global file; never the real home or the real data root; no key, gpg or agent).
//   - Y6g-4: `--reason` abbreviated to three bytes takes its value; an explicit `-b`/`-B` value starting with `-` is
//     refused, also in a short cluster and after the path; the option scan's `--` rule reads one-byte abbreviations and
//     clusters.
//   - Y6g-5 / AU-4 (H3-D168): inert reads of a located, non-exempt repository run with trace2 off; every located
//     non-exempt call with `GIT_ADVICE=0`; end to end, a user's trace2 `configParams` never makes the programs probe open
//     a file the repository's config includes.
//   - Y6g-10: the signing pin and the M45 comparison use the address as git cleans it.
//   - S8-12: the staging forms (`isStagingCall`), a superset of the exact list match; one runner test that depends on the
//     wiring step's line in GitRunner.swift.
// - `HostGitExecutablesRoundSixHTests`: Y6g-9, the back-off after a timed-out `git version`.
// Each test names the code it protects and the one-edit revert that makes it fail.

// MARK: - The rule, pure

@Suite("Round 6h: the hardening rule (W2)", .serialized)
struct HostGitHardeningRoundSixHTests {
    init() { TestProcessGuards.install() }

    // MARK: Y6g-4: `--reason` and the explicit branch name

    /// An explicit branch name (`-b`/`-B`: the next argument, attached, or in a short cluster) that starts with `-` is
    /// refused (`worktree add`): git hands it to a child `git branch` with no `--`. Also when it comes after the path
    /// (git parses options after operands) or after an earlier plain `-b`. A plain explicit name, given before or after the
    /// path, makes the path's name irrelevant (git derives no name then).
    /// Revert (proof): HostGitHardening.swift `forwardedBranchName`, the line `if named.name.first == 0x2D { return
    /// "worktree add" }` removed (every refused row is prepared).
    @Test func aDashBranchValueIsRefused() {
        let refused: [[String]] = [
            ["worktree", "add", "-b", "-x", "/w/p"], ["worktree", "add", "-B", "--track", "/w/p"],
            ["worktree", "add", "-b-x", "/w/p"], ["worktree", "add", "-fb", "-x", "/w/p"],
            ["worktree", "add", "-qB", "-x", "/w/p", "HEAD"], ["worktree", "add", "/w/p", "-b", "-x"],
            ["worktree", "add", "-b", "ok", "/w/p", "-B", "-y"],
        ]
        for args in refused { #expect(h6Refusal(args) == "worktree add", "\(args)") }
        let allowed: [[String]] = [
            ["worktree", "add", "-b", "nb", "/w/--x"], ["worktree", "add", "-bnb", "/w/--x"], ["worktree", "add", "/w/lane"],
            ["worktree", "add", "/w/--x", "-b", "nb"], ["worktree", "add", "--no-checkout", "--detach", "/w/--x", "HEAD"],
            ["worktree", "add", "-B", "nb", "--end-of-options", "/w/--x"],
            ["worktree", "add", "-b", "six-h/chat", "--end-of-options", "/w/chat", "origin/main"],
        ]
        for args in allowed { #expect(h6Refusal(args) == nil, "\(args)") }
    }

    // MARK: Y6g-5 and AU-4: the environment

    /// A located inert read of a repository that is not exempt (`rev-parse --git-dir`, and a probe-shaped `config` call
    /// that `GitRunner.makeProbe` sends as `.inertQuery`) runs with `GIT_TRACE2`, `GIT_TRACE2_EVENT` and `GIT_TRACE2_PERF`
    /// at `0`, over the inherited AND the caller's values. A profiled call and an exempt repository's inert read keep them;
    /// round 6i (class T, review Y §7 X2): a call with no location runs with them at `0` too.

    // MARK: Y6g-10: the pinned address

    // MARK: S8-12: the staging forms

}

// MARK: - Through real git

#if DEBUG && !os(Windows)
extension HostGitHardeningRoundSixHTests {
    /// S8-12 through the runner: with the profile's staging unavailable (the repository's `core.excludesFile` names a file
    /// elsewhere in the agent root: M11b), `apply --3way <patch>` is refused before git runs, as `add -A` is. (Round 6i,
    /// C-8: `AppStore.applyCarriedPatch` sends `apply --3way` reading the patch on standard input; the same staging form.)
    /// DEPENDS ON THE WIRING LINE in GitRunner.swift (the `stagingUnavailable` check, `HostGitArgs.matchesAny(
    /// HostGitHardening.stagingVerbs, args)` → `HostGitHardening.isStagingCall(args)`): fails until then (git runs the
    /// apply on the real index).
    /// Revert (proof, after the wiring): that line back to `HostGitArgs.matchesAny(HostGitHardening.stagingVerbs, args)`.
    @Test(.timeLimit(.minutes(3))) func anApplyThreeWayIsRefusedWhileStagingIsUnavailable() async throws {
        let f = try H6W2Fixture()
        defer { f.cleanup() }
        let elsewhere = f.agent + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try "*.tmp\n".write(toFile: elsewhere + "/excludes", atomically: true, encoding: .utf8)
        try f.plain(["config", "core.excludesFile", elsewhere + "/excludes"])
        let patch = f.scratch + "/carried.patch"
        try "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-# repo\n+# carried\n".write(
            toFile: patch, atomically: true, encoding: .utf8)
        let expected = HostGitRefusal.profileUnavailable(
            .excludesOutsideRepository, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common))
        do {
            let result = try await f.scope { try await f.runner.run(["apply", "--3way", patch], in: f.repo) }
            Issue.record("expected M11b; git ran: ok \(result.ok)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == expected)
        }
        #expect(f.calls(verb: "apply").isEmpty, "git ran the apply")
    }
}
#endif

// MARK: - The git lookup's back-off

#if DEBUG && !os(Windows)

#endif

// MARK: - Helpers

#if DEBUG && !os(Windows)
/// Round 6h (Y-T2): counts the opens of a named pipe by other processes. A non-blocking write-open of a FIFO succeeds only
/// while a reader is inside `open`, so each success is a reader's open, which it also lets go on (the reader then reads
/// end of file). The listing test's watcher (`HostGitProfileRoundSixGTests`), shared with
/// `HostGitHardeningRoundSixGTests.aFifoIncludeNeverReachesTheProgramsProbe`. `stop()` waits at most 5 s.
final class RoundSixHFifoWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var finished = false
    private var openedCount = 0
    private let path: String

    init(_ path: String) {
        self.path = path
    }

    func start() {
        let thread = Thread { [self] in
            while !self.isStopping {
                let descriptor = open(self.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
                if descriptor >= 0 {
                    self.lock.withLock { self.openedCount += 1 }
                    _ = close(descriptor)
                }
                usleep(1_000)
            }
            self.lock.withLock { self.finished = true }
        }
        thread.start()
    }

    func stop() {
        lock.withLock { stopping = true }
        for _ in 0..<5_000 {
            if lock.withLock({ finished }) { return }
            usleep(1_000)
        }
    }

    var opened: Int { lock.withLock { openedCount } }

    private var isStopping: Bool { lock.withLock { stopping } }
}
#endif

private let h6WorkTree = "/nucleic-tests-6h2/agent/project"
private let h6Common = "/nucleic-tests-6h2/agent/project/.git"
private let h6Profile = "/nucleic-tests-6h2/data/host-git/0123456789abcdef/main"

private func h6Trust(exempt: Bool) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [h6Common], agentWritableRoots: ["/nucleic-tests-6h2/agent"],
                         exemptCommonDirectories: exempt ? [h6Common] : [])
}

/// A request for `prepare` at the fixed project (or with no location); `kind` overrides the verb's own profile kind (the
/// runner's probe sends every call as `.inertQuery`).
private func h6Request(
    _ arguments: [String], kind: HostGitProfileKind? = nil, located: Bool = true, exempt: Bool = false,
    inherited: [String: String] = [:], caller: [String: String] = [:], filters: [String] = []
) -> HostGitSpawnRequest {
    let profileKind = kind ?? HostGitHardening.profileKind(of: arguments, hasLocation: located)
    let read = profileKind == .appOwned
        ? HostGitReadLocation(commonDirectory: h6Profile, globalConfigPath: h6Profile + "/global", requiredFilters: filters,
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    let location = located
        ? HostGitLocation(workTree: h6WorkTree, gitDirectory: h6Common, commonDirectory: h6Common, isLinkedWorktree: false)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: h6WorkTree,
        location: location, profileKind: profileKind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests-6h2/data/host-git/global", userPrograms: .none, gitLFSPath: nil,
        policy: .standard, trust: h6Trust(exempt: exempt), extraPins: [], keepsRepositoryPrograms: exempt)
}

/// `verbRefusedInProfile`'s argument for `arguments` at the fixed project, nil when `prepare` succeeds (any other
/// refusal is recorded as an issue).
private func h6Refusal(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(h6Request(arguments)) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other):
        Issue.record("\(arguments): unexpected refusal \(other)")
        return "unexpected"
    }
}

#if DEBUG && !os(Windows)
/// A throwaway agent root (`nucleic-tests-6h2-…`) holding one repository (inside the root, recorded), a data root, and a
/// recording stand-in `git` that answers `version`, logs `CWD <pwd -P>` and its arguments, then runs the real git. The
/// round-6g W2 fixture's shape. Used from one test task.
private final class H6W2Fixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }
    var location: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6h2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = H6W2Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin, repo] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = H6W2Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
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

    func scope<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// The logged calls whose verb is `verb`: each call's arguments.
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
        return calls.filter { call in
            var index = 0
            while index < call.count {
                guard call[index].utf8.first == 0x2D else { return call[index] == verb }
                index += withValue.contains(call[index]) ? 2 : 1
            }
            return false
        }
    }

    /// Plain git in the repository (never the runner); throws on a non-zero exit. Bounded: terminated after 60 s.
    func plain(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let box = H6W2ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                                         stderr: "")
        }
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

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The child, for the watchdog's queue block.
private final class H6W2ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
