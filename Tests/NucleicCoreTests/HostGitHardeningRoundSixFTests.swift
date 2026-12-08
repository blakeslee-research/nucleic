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

// Round 6f, writer W2 (`.orchestra-notes/h3-6f-plan.md` section 3 W2, report `.orchestra-notes/h3-6f-w2.md`): the rule,
// the user programs, the LFS walk's verb list.
// - `RoundSixFRuleTests`: no process (`prepare`, `signingPlan`, `parse`, the walk's verbs, the cache with an injected
//   probe).
// - `RoundSixFHardenedRunnerTests`: the app runner with a recording `git` in throwaway repositories, each test in its own
//   data root, trust snapshot and log capture (the round 6e fixture's shape).
// Each test names the code it protects and the revert that makes it fail.

// MARK: - The rule, pure

@Suite("Round 6f: the hardening rule and the user programs")
struct RoundSixFRuleTests {
    init() { TestProcessGuards.install() }

    // MARK: S2-3: a failed probe refuses commit-making calls

    /// While the user-programs probe failed (`probeFailed`), every commit-making verb at a location is refused with
    /// `.profileUnavailable(.unreadableConfig)` (M11); reads, pushes and calls with no location still run; with the probe
    /// answered, a commit runs. Fails with `prepare`'s probe-failed guard off (`if false`): the commit is prepared with
    /// `commit.gpgSign=false`. Protects `HostGitHardening.prepare` and `HostGitCommitVerbs`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func aFailedProbeRefusesCommitMakingCalls() throws {
        var failed = HostGitUserPrograms.none
        failed.probeFailed = true
        let hash = HostGitNotices.repositoryHash(commonDirectory: w2Common)
        let commits: [[String]] = [
            ["commit", "-m", "x"], ["merge", "--no-edit", "topic"], ["pull", "origin", "main"], ["rebase", "main"],
            ["cherry-pick", "abc"], ["revert", "abc"], ["am", "patch.mbox"],
            ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "x"], ["-c", "user.name=N", "commit", "-m", "x"],
        ]
        for call in commits {
            let result = HostGitHardening.prepare(w2Request(call, programs: failed))
            guard case .failure(.profileUnavailable(let failure, let repositoryHash)) = result else {
                Issue.record("\(call): expected profileUnavailable, got \(result)")
                continue
            }
            #expect(failure == .unreadableConfig, "\(call)")
            #expect(repositoryHash == hash, "\(call)")
        }
        for call in [["status", "--porcelain"], ["diff", "HEAD", "--"], ["push", "origin", "main"], ["fetch", "origin"],
                     ["rev-parse", "--git-dir"], ["update-ref", "refs/heads/x", "HEAD"]] {
            #expect((try? HostGitHardening.prepare(w2Request(call, programs: failed)).get()) != nil, "\(call)")
        }
        #expect((try? HostGitHardening.prepare(
            w2Request(["clone", "https://example.invalid/x.git"], programs: failed, located: false)).get()) != nil)
        #expect((try? HostGitHardening.prepare(w2Request(["commit", "-m", "x"])).get()) != nil)
    }

    #if DEBUG
    #endif

    // MARK: S2-4, S2-5, RB-8: the facts `parse` reads from the user's own files

    // MARK: S2-5: the default key is the caller's or the user's own identity

    // MARK: RB-3: replace refs

    // MARK: RB-7: the walk's verbs

    // MARK: D-2: options git forwards past a marker

    /// The package's 23 `prepare` cases (hydrangea/Tests/HydrangeaCoreTests/HostGitRunnerRoundSixTests.swift, same test
    /// name; h3-sdk-fix-6-r2): for `pull`, `remote update` and `remote add` an option after `--` or `--end-of-options` is
    /// scanned (with `fetch`'s table), and `worktree add` whose branch name would start with `-` is refused; the other
    /// verbs still stop at the marker. Fails with `forwardsPastMarkers` → false (the eight forwarded rows) and with
    /// `forwardedBranchName` → nil (the four `worktree add` rows). Protects `HostGitHardening.refusedUndoingOption`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

    // MARK: E(f): both caches watch the bound user files

    #if DEBUG
    #endif
}

// MARK: - The hardened runner

@Suite("Round 6f: the hardened runner (W2)")
struct RoundSixFHardenedRunnerTests {
    init() { TestProcessGuards.install() }

    /// An agent writes `refs/replace/<blob>` naming another blob; plain git shows the replacement, the runner shows the
    /// real object (`GIT_NO_REPLACE_OBJECTS=1` inside a root). Fails with the line removed from `baseEnvironment`.
    /// Protects RB-3.
    @Test func replaceRefsAreNeverReadInsideRoots() async throws {
        #if os(Windows)
        return
        #else
        let f = try F6Fixture()
        defer { f.cleanup() }
        let realFile = f.scratch + "/real.txt"
        let fakeFile = f.scratch + "/fake.txt"
        try "real content\n".write(toFile: realFile, atomically: true, encoding: .utf8)
        try "replaced content\n".write(toFile: fakeFile, atomically: true, encoding: .utf8)
        let real = try f.plain(["hash-object", "-w", realFile]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        let fake = try f.plain(["hash-object", "-w", fakeFile]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try f.plain(["replace", real, fake])
        #expect(try f.plain(["cat-file", "-p", real]).out == "replaced content\n", "control: plain git replaces")
        let shown = try await f.scope { try await f.runner.run(["cat-file", "-p", real], in: f.repo) }
        #expect(shown.ok, "\(shown.stderr)")
        #expect(shown.stdout == "real content\n")
        #endif
    }

}

// MARK: - Helpers (this file only)

private let w2WorkTree = "/nucleic-tests/w2/agent/project"
private let w2Common = "/nucleic-tests/w2/agent/project/.git"
private let w2Profile = "/nucleic-tests/w2/data/host-git/0123456789abcdef/main"

private func w2Location() -> HostGitLocation {
    HostGitLocation(workTree: w2WorkTree, gitDirectory: w2Common, commonDirectory: w2Common, isLinkedWorktree: false)
}

private func w2Trust(exempt: Bool = false) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [w2Common], agentWritableRoots: ["/nucleic-tests/w2/agent"],
                         exemptCommonDirectories: exempt ? [w2Common] : [])
}

/// A request for `prepare` at the fixed project (nil location when `located` is false).
private func w2Request(
    _ arguments: [String], programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
    inherited: [String: String] = [:], located: Bool = true, isGit: Bool = true, exempt: Bool = false
) -> HostGitSpawnRequest {
    let place = located ? w2Location() : nil
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: place != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: w2Profile, globalConfigPath: w2Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: isGit ? "/usr/bin/git" : "/opt/homebrew/bin/gh",
                                      version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: isGit, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited,
        cwd: located ? w2WorkTree : "/nucleic-tests/w2", location: place, profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/w2/data/host-git/global", userPrograms: programs, gitLFSPath: nil,
        policy: .standard, trust: w2Trust(exempt: exempt), extraPins: [], keepsRepositoryPrograms: exempt)
}

private struct F6Call {
    var args: [String] = []

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].utf8.first == 0x2D else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct F6Shell {
    let status: Int32
    let out: String
    let err: String
}

/// A throwaway agent root holding one repository, a data root, and a recording `git` that reports `version` (logs its
/// argv, then runs the real git): round 6e's `E6Fixture`. Used from one test task only.
private final class F6Fixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6f-w2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = F6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = F6Fixture.findRealGit() else {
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

    func directory(_ name: String) throws -> String {
        let folder = scratch + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    func script(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func lines(_ path: String) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
    }

    @discardableResult
    func plain(_ args: [String]) throws -> F6Shell {
        let environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let result = try F6Fixture.spawn(realGit, args, environment: environment, cwd: repo)
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [F6Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [F6Call] = []
        var current: F6Call?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = F6Call()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { $0.verb == verb }
    }

    /// Runs `executable` and returns its standard output; throws on a non-zero status.
    static func run(_ executable: String, _ args: [String], environment: [String: String], cwd: String) throws -> String {
        let result = try spawn(executable, args, environment: environment, cwd: cwd)
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git probe", status: result.status, stderr: result.err)
        }
        return result.out
    }

    /// A bounded child: killed after 60 s (no test here comes near it).
    static func spawn(_ executable: String, _ args: [String], environment: [String: String], cwd: String) throws -> F6Shell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = F6ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let errData = F6PipeDrain(err.fileHandleForReading)
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return F6Shell(status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
                       err: String(decoding: errData.finish(), as: UTF8.self))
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

/// Reads a pipe to its end on a thread of its own, so a child that fills standard error never blocks the reader of
/// standard output.
private final class F6PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private let handle: FileHandle
    private var data = Data()

    init(_ handle: FileHandle) {
        self.handle = handle
        let thread = Thread { [self] in self.drain() }
        thread.start()
    }

    private func drain() {
        let read = handle.readDataToEndOfFile()
        lock.withLock { data = read }
        done.signal()
    }

    /// Waits for the end of the pipe (the child's exit closes it; the spawn's 60 s watchdog bounds that).
    func finish() -> Data {
        done.wait()
        return lock.withLock { data }
    }
}

/// The child, for the watchdog's queue block.
private final class F6ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
