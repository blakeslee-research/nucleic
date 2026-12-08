// Round 6j (writer 6j-W1; `.orchestra-notes/h3-6j-w1.md`, plan section 4 "6j-W1" (g)): the runner's drain and its seams.
// - X6i-2 / H3-D210: a discarding streaming drain observes the abort at once (`StreamingAbortSignal.hasFired`).
// - X6i-3: the drain of a write past its limit, proved on the legs round 6i proved none of: the stderr leg of `run`,
//   `runRedirected` (stderr), `runStreamingInput` (stdout) and the set-up target (`clone`).
// - X6i-4 / SP-S16: the checked index copies' folder and the write-back journal's folder ask every spelling.
// - The supervisor's addenda: P5 (`HostGitTestHooks.spawnedArguments`) and P6 (`capturedOutputLimitSparesProbes`).
// Every test has its own scratch folder `nucleic-tests-6j1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`),
// its own data root (`NucleicPaths.$testDataRoot`) and trust snapshot (`HostGitTrust.$override`); nothing touches the real
// home, data root or control base. A stand-in `git` answers `git version`, sources an optional action, then runs the real
// git. Floods are at most 1 MiB against a DEBUG limit of 64 KiB (the files of the size tests are sparse). Proof by value
// (an error, a marker file, a file offset, a list of arguments), never by elapsed time or a ratio. Each test names the
// one-edit revert that makes it fail. POSIX and DEBUG only.
#if DEBUG && !os(Windows)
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

@Suite("Round 6j (6j-W1): the runner's drain legs and seams", .serialized)
struct GitRunnerRoundSixJTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: X6i-2, the abort of a discarding drain

    /// A streaming non-read call (`apply --3way` from standard input) whose stand-in prints through a background writer
    /// that outlives it (`( while :; do printf xxxxxxxx; done ) &`, then exits 0), DEBUG limit 64 KiB: the call returns
    /// `outputTooLarge` (the abort fires 2 s after git exited, the drain stops, the group is killed) instead of waiting for
    /// the writer. Bounded by the test's time limit.
    /// Revert (row j-drain-abort, end to end): the same edit as above. The deterministic proof is the test above; this
    /// one only hangs when the drain never meets an `EAGAIN` (a writer that stays ahead of the reader), so it can pass
    /// under the revert on a machine where the reader keeps up.
    @Test(.timeLimit(.minutes(1))) func aDrainingStreamEndsWhenAWriterOutlivesGit() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("apply", "( while :; do printf xxxxxxxx; done ) & exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.limited {
                try await f.scope(trust: trust) {
                    try await f.runner.runStreamingInput(["apply", "--3way"], in: f.repo, timeout: 30) { _ in }
                }
            }
            Issue.record("the call answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    // MARK: X6i-3, the drain on the legs round 6i proved none of

    // MARK: X6i-4 / SP-S16, the two folders' spellings

    // MARK: The supervisor's addenda P5 and P6

}

// MARK: - Fixture

/// A throwaway agent root, a data root, and a stand-in `git` that answers `git version`, sources an optional action, then
/// runs the real git. Below `<tmp>/nucleic-tests-6j1-<8 hex>`. Immutable, so a test can hand it to a task.
private final class J1Fixture: Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = J1Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = J1Fixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust(recorded: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// `body` with every captured stream limited to 64 KiB and the runner's own probes spared (P6), so only the CALL floods.
    func limited<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
            try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimitSparesProbes.withValue(true) {
                try await body()
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// A POSIX command printing `kib` KiB of NUL bytes on standard output.
    static func flood(kib: Int) -> String {
        "dd if=/dev/zero bs=1024 count=\(kib) 2>/dev/null"
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    /// `repo` inside the agent root, with one commit on `main` (plain git).
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try plain(["config", "user.name", "Runner Test"], in: repo)
        try plain(["config", "user.email", "runner@test.invalid"], in: repo)
        try plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: repo)
        try plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit. Bounded: 60 s, then killed.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = J1ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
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

/// The child, for the watchdog's queue block.
private final class J1ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
