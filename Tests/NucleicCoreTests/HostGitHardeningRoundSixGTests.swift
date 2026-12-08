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

// Round 6g, writer W2 (`.orchestra-notes/h3-6g-plan.md` section 3 W2, report `.orchestra-notes/h3-6g-w2.md`): the answers
// to review RB of round 6f and the programs part of decision a1.
// - `RoundSixGRuleTests`: no process (`prepare`, `signingPlan`, `parse`, `verbClass`, the walk).
//   - RB6f-1 (H3-D127 revised): the pinned key is `<address>`; `pinned-identity` (M45) when the repository's own
//     committer address is another; ssh is never pinned.
//   - RB6f-4 (H3-D148): abbreviated `--textconv`/`--filters`/`--ext-diff` and `--reason`.
//   - RC6f-10: `symbolic-ref -qd`/`--del` are writes.
//   - RB-T3: S2-3 and the pin at an exempt location.
// - `RoundSixGProgramsRunnerTests`: real git through the app runner (a recording stand-in git), each test in its own
//   throwaway agent root, data root, trust snapshot, log capture and bound user global file (never the real home or the
//   real data root; the signing program is a stand-in script, no real key, gpg or agent).
//   - decision a1: inside a root, the programs probe never makes git open a file the repository's config includes.
//   - RB6f-1 end to end: the commit is signed with `<the user's address>` and M45 is told.
// Each test names the code it protects and the one-edit revert that makes it fail.

// MARK: - The rule, pure

// MARK: - The programs probe and the signing pin through real git

#if DEBUG && !os(Windows)
@Suite("Round 6g: the programs probe and the signing pin through the runner (W2)", .serialized)
struct RoundSixGProgramsRunnerTests {
    init() { TestProcessGuards.install() }

    /// Inside a root, the repository's own config includes a named pipe (`[include] path = <fifo>`); the user's global
    /// file (bound, never the real home) names `credential.helper = store`. The programs probe through the real runner
    /// (`inertProbe`, DEBUG probe bound 3 s) answers at once with the user's helper: git never opens the pipe (the user's
    /// scopes come from the empty folder and `--global`, the repository's own records from `--no-includes`, all with
    /// `--no-pager`). With the single `--includes` call git waits on the pipe until the 3 s bound and the result is
    /// `probeFailed`.
    /// Round 6h (review Y, Y-T2): the proof is a watcher on the pipe (`RoundSixHFifoWatch`, the listing test's own: its
    /// non-blocking write-open succeeds only while a reader is inside `open`, so it counts git's open and lets git go on)
    /// rather than the elapsed time, which a loaded Mac's process starts made flaky. Probe bound 60 s (the product's).
    /// Revert (proof): HostGitUserPrograms.swift `programs`, `if inside {` → `if false {` (the watcher counts git's open).
    @Test(.timeLimit(.minutes(3))) func aFifoIncludeNeverReachesTheProgramsProbe() async throws {
        let f = try G2Fixture()
        defer { f.cleanup() }
        let fifo = f.scratch + "/include-pipe"
        try f.plain(["config", "include.path", fifo])
        #expect(mkfifo(fifo, 0o600) == 0)
        let global = f.scratch + "/user-gitconfig"
        try "[credential]\n\thelper = store\n".write(toFile: global, atomically: true, encoding: .utf8)
        let watch = RoundSixHFifoWatch(fifo)
        watch.start()
        let programs = try await GitRunner.HostGitTestHooks.$probeTimeout.withValue(60) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope {
                    let probe = await f.runner.inertProbe(trust: f.trust())
                    return await HostGitUserProgramCache().programs(location: f.location, trust: f.trust(), probe: probe)
                }
            }
        }
        watch.stop()
        #expect(watch.opened == 0, "a process opened the pipe the repository's config includes")
        #expect(!programs.probeFailed)
        // `contains`: the machine's system file (read by the listing in the empty folder) may name its own helper.
        #expect(programs.credentialHelpers.contains(HostGitKeyValue(key: "credential.helper", value: "store")))
        // No probe call follows the repository's includes: every config call is `--global`, `--no-includes`, or runs
        // outside the repository (the empty folder).
        for call in f.calls(verb: "config") {
            #expect(call.contains("--no-pager"), "\(call)")
            let followsIncludes = call.contains("--includes") && !call.contains("--global")
            #expect(!followsIncludes || !call.contains("CWD " + f.repo), "\(call)")
        }
    }

}
#endif

// MARK: - Helpers (this file only)

#if DEBUG && !os(Windows)
/// A throwaway agent root holding one repository (inside the root, recorded), a data root, and a recording stand-in
/// `git` that answers `version`, logs `CWD <pwd -P>` and its arguments, then runs the real git. Used from one test task.
private final class G2Fixture {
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
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6g-w2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = G2Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin, repo] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = G2Fixture.findRealGit() else {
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

    func scope<T: Sendable>(capture: HostGitLogCapture? = nil, _ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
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
        return text.split(separator: "\n").map(String.init)
    }

    /// The logged calls whose verb is `verb`: each call's lines (`CWD <dir>` first, then its arguments).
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
            } else if line.hasPrefix("CWD ") {
                current?.append(line)
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { call in
            var index = call.first?.hasPrefix("CWD ") == true ? 1 : 0
            while index < call.count {
                guard call[index].utf8.first == 0x2D else { return call[index] == verb }
                index += withValue.contains(call[index]) ? 2 : 1
            }
            return false
        }
    }

    /// Plain git in the repository (never the runner); throws on a non-zero exit. Bounded: killed after 60 s.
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
        let box = G2ProcessBox(process)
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
private final class G2ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
