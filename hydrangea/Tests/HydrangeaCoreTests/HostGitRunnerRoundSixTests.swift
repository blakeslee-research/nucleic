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

// h3-sdk-fix-6-r2: review sdk-3 (F-1 to F-5, F-9, S4-1) and the Linux pass (V1, a node with no git identity). One test
// (or more) per item; the report (`.orchestra-notes/h3-sdk-fix-6-r2.md`) says for each why it fails on the code before
// this round. Real git runs only in throwaway folders with made-up values; through the runner with the builder's DEBUG
// seams set to fixtures (never the real user's files). The follower's own cases (symbolic branch, replace refs, the
// bookkeeping identity) are in `HydrangeaConvergenceTests/ProjectConvergenceFollowerTests.swift`.

#if !os(Windows)
@Suite("Host git (SDK): round six of the package's fixes", .serialized)
struct HostGitRunnerRoundSixTests {
    // MARK: Item 1: the normalised remote keeps host and path only (review sdk-3 F-1)

    // MARK: Item 6: an identity read is cached only when git answered (review sdk-3 F-9)

    // MARK: Item 2: an `update-ref` never follows a symbolic ref (review sdk-3 F-2)

    /// Protects `updateRefNames` and `inspect`'s `alsoRefs` (step 5b for the ref an `update-ref` NAMES), and the
    /// `--no-deref` `prepare` inserts for `--stdin`. `refs/heads/feature` = `ref: refs/heads/main`: plain git's
    /// `update-ref` moves `main` (the control); through the runner every form naming `feature` is refused and `main`
    /// stays; a link at the named ref's reflog refuses too; an honest ref is written; a name that is no `refs/…` name
    /// (`ORIG_HEAD`, `MERGE_AUTOSTASH`, `main`) is refused. Fails before: the runner's `update-ref` moved `main` (5b only
    /// looked at the ref `HEAD` names).
    @Test func anUpdateRefNeverFollowsASymbolicRef() async throws {
        #if DEBUG
        guard let git = r6Git() else { return }
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: true)
        let first = try r6Run(git, ["rev-parse", "HEAD"], in: repo).output
        try r6Run(git, ["commit", "-q", "--allow-empty", "-m", "two"], in: repo)
        let second = try r6Run(git, ["rev-parse", "HEAD"], in: repo).output
        try r6Run(git, ["update-ref", "refs/heads/main", first], in: repo)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        try r6Write("ref: refs/heads/main\n", to: common + "/refs/heads/feature")

        // Control: plain git follows it.
        try r6Run(git, ["update-ref", "refs/heads/feature", second, first], in: repo)
        #expect(try r6Run(git, ["rev-parse", "refs/heads/main"], in: repo).output == second, "control: main moved")
        try r6Run(git, ["update-ref", "refs/heads/main", first], in: repo)

        try await r6WithFixtures(root) {
            let runner = GitRunner(executable: git)
            for call in [["update-ref", "refs/heads/feature", second, first],
                         ["update-ref", "--no-deref", "refs/heads/feature", second, first],
                         ["update-ref", "-d", "refs/heads/feature"], ["update-ref", "--no-deref", "-d", "refs/heads/feature"],
                         ["update-ref", "-m", "x", "--", "refs/heads/feature", second]] {
                await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(call)") {
                    _ = try await runner.run(call, in: repo, timeout: 60)
                }
                #expect(try r6Run(git, ["rev-parse", "refs/heads/main"], in: repo).output == first, "\(call)")
            }
            for name in ["ORIG_HEAD", "MERGE_AUTOSTASH", "main", "refs/heads/a..b"] {
                await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(name)") {
                    _ = try await runner.run(["update-ref", name, second], in: repo, timeout: 60)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: common + "/MERGE_AUTOSTASH"))
            #expect(try await runner.run(["update-ref", "--no-deref", "refs/heads/honest", second], in: repo, timeout: 60).ok)
            #expect(try await runner.run(["update-ref", "--no-deref", "HEAD", first], in: repo, timeout: 60).ok)
            try r6Run(git, ["symbolic-ref", "HEAD", "refs/heads/main"], in: repo)
        }
        // A link at the named ref's reflog (no `HEAD` names that ref).
        try FileManager.default.removeItem(atPath: common + "/refs/heads/feature")
        try FileManager.default.createDirectory(atPath: common + "/logs/refs/heads", withIntermediateDirectories: true)
        // h3-sdk-int-4 (class F): the control's plain `update-ref` above wrote a reflog for the symbolic ref itself
        // (`logs/refs/heads/feature`, E: git 2.47.3 and the Mac's git), so the link is planted in its place.
        try? FileManager.default.removeItem(atPath: common + "/logs/refs/heads/feature")
        #expect(symlink(root + "/outside-log", common + "/logs/refs/heads/feature") == 0)
        let record = HostGitHardening.writtenNames(
            gitDirectory: common, commonDirectory: common, packageRoot: nil,
            forCall: ["update-ref", "--no-deref", "refs/heads/feature", second])
        #expect(record.r6Failure == .linkBelowRoot)
        #expect(!FileManager.default.fileExists(atPath: root + "/outside-log"))
        // `--stdin`: the names are not in the arguments; `--no-deref` covers every update of the transaction.
        let prepared = try #require(r6Prepare(["update-ref", "--stdin", "-z"], cwd: repo, commonDirectory: common).r6Success)
        let verb = try #require(prepared.arguments.lastIndex(of: "update-ref"))
        #expect(Array(prepared.arguments[(verb + 1)...]) == ["--no-deref", "--stdin", "-z"])
        #expect(HostGitHardening.updateRefNames(["update-ref", "--stdin"], linkedWorktree: false).r6Success?.isEmpty == true)
        #expect(HostGitHardening.updateRefNames(["update-ref", "refs/bisect/x", "y"], linkedWorktree: true).r6Failure
            == .linkBelowRoot)
        #expect(HostGitHardening.updateRefNames(["update-ref", "--frobnicate", "refs/x", "y"], linkedWorktree: false)
            .r6Failure == .linkBelowRoot)
        #endif
    }

    // MARK: Item 3: replace refs are off for every call on a repository (review sdk-3 F-3)

    // MARK: Item 4 (a): the user's own listing runs outside the repository (review sdk-3 F-4)

    // MARK: Item 5: `symbolic-ref`'s reading forms are reads (review sdk-3 F-5)

    // MARK: Item 8: verbs that hand what follows the marker to a second command (h3-sdk-linux-1 V1)

    // MARK: Item 9 (a): the embedded copy of the app's option lists against the app's file (review sdk-3 S4-1)

}

// MARK: - Helpers (this file only)

private func r6Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), caller: [String: String] = [:],
    profileCommonDirectory: String? = nil, commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: ["PATH": "/usr/bin:/bin"], cwd: cwd,
        gitVersion: "2.56.0", profileCommonDirectory: profileCommonDirectory, requiredFilters: [],
        commonDirectory: commonDirectory)
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r6Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r6-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r6Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func r6Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config and a made-up identity; throws on
/// a non-zero exit. The trimmed standard output.
@discardableResult
private func r6Run(_ git: String, _ args: [String], in cwd: String) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
        "GIT_ALLOW_PROTOCOL": "file",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw R6GitFailure(arguments: args, status: process.terminationStatus) }
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

private struct R6GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// A repository on `main` made with plain git, with a local made-up identity; `committed`: one empty commit.
private func r6Repository(_ git: String, at path: String, committed: Bool) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r6Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r6Run(git, ["config", "user.name", "t"], in: path)
    try r6Run(git, ["config", "user.email", "t@t.invalid"], in: path)
    if committed { try r6Run(git, ["commit", "-q", "--allow-empty", "-m", "one"], in: path) }
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's).
private func r6WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r6Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {
    fileprivate var r6Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r6Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
