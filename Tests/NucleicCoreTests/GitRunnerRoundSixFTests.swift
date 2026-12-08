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

    // MARK: S2-3 and S2-4, signing

    // MARK: The runner's held repository lock (W3's finding)

    // MARK: E(c) cause 2, spawn hygiene

    #if canImport(Darwin)
    #endif

    // MARK: Integration 6a, finding S-T: a child starts with the default action for termination signals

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
