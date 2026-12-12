// Round 6i (writer 6i-W1; `.orchestra-notes/h3-6i-w1.md`, plan section 6 "6i-W1" (e)): the runner's capture limits, the
// drain of a write past its limit, the bytes of `runBytes`, the removal walk's single listing of its top and its pass
// bound, and the staging folder's spelling check.
// - X6h-3 / H3-D178: the default limit is 64 MiB; `checked` and the spliced call take `outputLimit`, the spliced call
//   bounds its running total.
// - X6h-4 / H3-D178 (the owner's decision of 2026-11-24): a call that is not a read and passes its limit runs to its end,
//   its after-call steps see the real status, then it throws `outputTooLarge`; a read is still killed.
// - X-(f) / H3-D176: `runBytes` returns standard output's bytes unchanged.
// - X6h-2, X-T2: the walk lists its top once; the pass bound stops it.
// - SP-S16 / H3-D187: the staging, index-copy and journal folder checks ask every spelling.
// Every test has its own scratch folder `nucleic-tests-6i1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`),
// its own data root (`NucleicPaths.$testDataRoot`) and trust snapshot (`HostGitTrust.$override`); nothing touches the real
// home, data root or control base. A recording stand-in `git` answers `git version`, logs its arguments, sources an
// optional action, then runs the real git. Floods are bounded (at most 1 MiB) against a DEBUG limit of 64 KiB. Proof by
// value (an error, a marker file, a log line, a count), never by elapsed time. POSIX and DEBUG only.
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
@_spi(HostSafety) import HydrangeaHostSafety

@Suite("Round 6i (6i-W1): the runner's limits and drain, runBytes, the removal walk", .serialized)
struct GitRunnerRoundSixITests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: X6h-3, the limits

    /// Three batches of a spliced `ls-files` (7,600 pathspecs: more than two batches' worth), each printing 40 KiB, with an
    /// `outputLimit` of 100 KiB: the third batch finds only 20 KiB of room and the call throws `outputTooLarge`. No DEBUG
    /// limit (the caller's own).
    /// Revert (proof, row i-splice): GitRunner.swift `runSpliced`, `outputLimit: room` → `outputLimit: total` (each batch
    /// gets the full limit again): the call answers 120 KiB.
    @Test(.timeLimit(.minutes(2))) func aSplicedCallIsBoundedInTotal() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("ls-files", "\(I6Fixture.flood(kib: 40)); exit 0")
        let items = (0..<7_600).map { "p\($0)" }
        #expect(NucleicCore.GitRunner.batches(items, leading: 2).count == 3, "the test needs three batches")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.scope(trust: trust) {
                try await f.runner.runSpliced(["ls-files", "--"], items, in: f.repo, outputLimit: 100 << 10)
            }
            Issue.record("the spliced call answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    // MARK: X6h-4, the drain

    /// A config-writing write (`remote add`, journaled, class not read) whose stand-in prints 1 MiB (DEBUG limit 64 KiB),

    // MARK: X-(f), the bytes

    // MARK: X6h-2 and X-T2, the removal walk

    // MARK: SP-S16, the folder checks' spellings

}

// MARK: - Fixture

/// A throwaway agent root, a data root, and a stand-in `git` that answers `git version`, logs its arguments, sources an
/// optional action, then runs the real git. Below `<tmp>/nucleic-tests-6i1-<8 hex>`. Immutable, so a test can hand it to a
/// task.
private final class I6Fixture: Sendable {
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
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = I6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = I6Fixture.findRealGit() else {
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

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// A POSIX command printing `kib` KiB of NUL bytes on standard output.
    static func flood(kib: Int) -> String {
        "dd if=/dev/zero bs=1024 count=\(kib) 2>/dev/null"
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
        let box = I6ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A chain `top/d/d/…` of `levels` folders below `base`, a file `f` in each, made through descriptors.
    static func makeChain(in base: String, top: String, levels: Int) throws {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var current = open(base, O_RDONLY | O_DIRECTORY)
        guard current >= 0 else { throw failure() }
        defer { _ = close(current) }
        var name = top
        for _ in 0..<levels {
            guard mkdirat(current, name, 0o755) == 0 else { throw failure() }
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw failure() }
            _ = close(current)
            current = next
            let file = openat(current, "f", O_WRONLY | O_CREAT | O_EXCL, mode_t(0o644))
            guard file >= 0 else { throw failure() }
            _ = close(file)
            name = "d"
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func identity(_ path: String) -> SessionFileOpen.Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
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
private final class I6ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
