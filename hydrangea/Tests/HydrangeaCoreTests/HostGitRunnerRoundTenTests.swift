import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-10, writer R10-WB (the runner): a git call that is not a read, with a location, whose captured output passes
// its limit is no longer killed there (P10-5, R9-4, H3-D228, the twin of the app's H3-D178): it drains to its end, its
// after-call steps run on git's real status, and then it throws `.readOutputTooLarge`; a read is still killed as round 9
// built it. A discarding streaming drain stops at the abort (TW-X6i-2). The report (`h3-sdk-fix-10-wb.md`) names for each
// test the one edit that makes it fail. Real git runs only in throwaway folders with made-up values, an empty global file
// and no system file; every child has a bound and every test a time limit. Floods are small (at most about 190 KiB, a
// few times a lowered limit of 64 KiB or less), never real-size.

#if !os(Windows)
@Suite("Host git (SDK): round ten, the drain of writes", .serialized)
struct DrainRoundTenTests {
    // MARK: WB-1: a write past its limit runs to its end

    /// Protects `GitRunner.drainsPastLimit` in `runCapturing` (P10-5, H3-D228): `rm -r -f --cached .` over 3,000 tracked
    /// files with 58-byte names prints one `rm '<path>'` line per file (about 188 KiB, three times the call's own limit
    /// of 64 KiB, and more than the limit plus a pipe's buffer). The call throws `.readOutputTooLarge` AND git ran to its
    /// end: `ls-files` afterwards lists nothing (git wrote the index after its last line). Fails with `drainsPastLimit`
    /// returning `false` (the readers close at the limit and the group is killed: git dies of SIGPIPE or SIGTERM before
    /// it writes the index, so `ls-files` still lists the files). Both platforms.
    @Test(.timeLimit(.minutes(5))) func aWriteThatFloodsRunsToItsEndAndThrowsAfter() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        for index in 0..<3000 {
            try r10Write("\(index)\n", to: repo + "/" + r10LongName(index, length: 58))
        }
        try r10Run(git, ["add", "-A"], in: repo)
        let before = try r10Output(git, ["ls-files"], in: repo, root: root)
        #expect(before.split(separator: "\n").count == 3000)

        let runner = GitRunner(executable: git)
        let started = ContinuousClock.now
        try await r10WithFixtures(root) {
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                _ = try await runner.run(
                    ["rm", "-r", "-f", "--cached", "."], in: repo, timeout: 120, outputLimit: 64 << 10)
            }
        }
        #expect(ContinuousClock.now - started < .seconds(110))
        let after = try r10Output(git, ["ls-files"], in: repo, root: root)
        #expect(after.isEmpty, "git did not run to its end: \(after.split(separator: "\n").count) entries left")
        #endif
    }

    // MARK: WB-2: a discarding drain stops at the abort

    // MARK: FC (RR2-7): the branches of the drain that the tests above leave alone
    //
    // A stand-in named `git` (POSIX `sh`, in the test's folder) stands for git where real git cannot be made to hold a
    // state at will: for the verbs `rm`, `pack-objects` and `hash-object` it prints 96 KiB (more than every limit the
    // tests lower) and then, by the word in the file `<root>/mode`, parks (`sleep 60`, bounded; it touches `flooded`
    // first), ends by itself with status 0 (`finish`), or closes its standard output, sleeps 3 s and ends with status 0
    // (`close`; it touches `ended` last); every other word is passed to the real git (`exec`), so the profile's own
    // calls work. The three verbs are located writes the profile accepts, one for each of the runner's three paths
    // (`run`, `runRedirected`, `runStreamingInput`). Nothing here sleeps to wait for the runner: a marker file or a hook
    // places each step; the one pause (1 s) lets a drain that has just been flooded count the bytes before a step that
    // would hide the count (the producer's error, a cancel) is taken. Whatever a test starts is ended on every path: a
    // call is ended by its own time limit or by the cancel of the task that runs it (`defer`), which kills the child's
    // group, and the stand-in's `sleep` is bounded at 60 s.

    #if DEBUG

    #endif

}

// MARK: helpers

/// A fresh folder under the temporary directory (`nucleic-tests-r10-<8 hex>`), canonical; the caller removes it.
private func r10Temporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-\(suffix)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r10Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A file name of exactly `length` bytes: `f<index, 5 digits>-` padded with `x`.
private func r10LongName(_ index: Int, length: Int) -> String {
    var digits = String(index)
    while digits.count < 5 { digits = "0" + digits }
    let stem = "f" + digits + "-"
    return stem + String(repeating: "x", count: max(0, length - stem.count))
}

/// The machine's git for direct runs; nil when there is none.
private func r10Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

private struct R10GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// git started directly (not through the runner), with no system or global config, `HOME` the folder itself and a
/// made-up identity; standard output to `stdoutPath` (else discarded); bounded at 60 s (then terminated). Throws on a
/// non-zero exit or the bound.
private func r10Run(_ git: String, _ args: [String], in cwd: String, stdoutPath: String? = nil) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    process.standardInput = FileHandle.nullDevice
    var output: FileHandle?
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        output = try FileHandle(forWritingTo: URL(fileURLWithPath: stdoutPath))
        process.standardOutput = output
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer { try? output?.close() }
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 60) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw R10GitFailure(arguments: args, status: -1)
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R10GitFailure(arguments: args, status: process.terminationStatus)
    }
}

/// `r10Run` returning what git printed on standard output (through a file under `root`, so no pipe can fill).
private func r10Output(_ git: String, _ args: [String], in cwd: String, root: String) throws -> String {
    let path = root + "/output-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try r10Run(git, args, in: cwd, stdoutPath: path)
    return String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
}

/// A repository on an unborn `main`, made with plain git, with a local made-up identity.
private func r10Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r10Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r10Run(git, ["config", "user.name", "t"], in: path)
    try r10Run(git, ["config", "user.email", "t@t.invalid"], in: path)
}

/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's), as round nine's tests do.
#if DEBUG
private func r10WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r10Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif
#endif
