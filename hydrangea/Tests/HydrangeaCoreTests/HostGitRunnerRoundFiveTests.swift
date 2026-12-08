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

// h3-sdk-fix-5-q2: the package's hardened git brought to the app's rounds 6d/6e and to review sdk-2 (A-1, P-1). One
// test (or more) per item; each fails on the code before this round (the report, `.orchestra-notes/h3-sdk-fix-5-q2.md`,
// says why for each). Real git runs only in throwaway folders with made-up values, and through the runner with the
// builder's DEBUG seams set to fixtures. Item 6 (the Codex plugin's rollout paths) is tested in
// `HydrangeaPluginCodexTests/CodexRolloutPathRoundFiveTests.swift`: this target cannot import the plugin.

#if !os(Windows)
@Suite("Host git (SDK): round five of the package's fixes", .serialized)
struct HostGitRunnerRoundFiveTests {
    // MARK: Item 1: the autostash named in `packed-refs` (review sdk-2 A-1)

    /// Protects `autostashFinding`'s `packed-refs` search and its use in `prepare` and through the runner, for a main
    /// checkout (C is `<repo>/.git`) and a linked worktree (C is the main `.git`, G is `<C>/worktrees/<id>`): a line
    /// `<id> MERGE_AUTOSTASH` with no loose file refuses the follower's `merge --ff-only`, and nothing is applied. A line
    /// that merely contains the name inside another ref's name is no match. The control at the end, plain git in the
    /// linked worktree, applies the very same plant ("Applied autostash.", the file appears): the setup is the one that
    /// was applied. Before this round the gate never read `packed-refs`, so both merges ran and applied the stash.
    @Test func anAutostashNamedOnlyInPackedRefsIsRefusedInAMainAndALinkedWorktree() async throws {
        #if DEBUG
        guard let git = r5Git() else { return }
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r5Repository(git, at: repo)
        try r5Write("one\n", to: repo + "/a")
        try r5Run(git, ["add", "a"], in: repo)
        try r5Run(git, ["commit", "-q", "-m", "one"], in: repo)
        try r5Run(git, ["checkout", "-q", "-b", "ahead"], in: repo)
        try r5Write("two\n", to: repo + "/a")
        try r5Run(git, ["commit", "-q", "-am", "two"], in: repo)
        try r5Run(git, ["checkout", "-q", "main"], in: repo)
        try r5Run(git, ["worktree", "add", "-q", root + "/wt", "-b", "wtb", "main"], in: repo)
        try r5Write("stashed\n", to: repo + "/s")
        try r5Run(git, ["add", "s"], in: repo)
        let stash = try r5Run(git, ["stash", "create"], in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!stash.isEmpty)
        try r5Run(git, ["reset", "-q", "--hard"], in: repo)
        try? FileManager.default.removeItem(atPath: repo + "/s")
        let packed = repo + "/.git/packed-refs"
        try r5Write(stash + " MERGE_AUTOSTASH\n", to: packed)
        #expect(!FileManager.default.fileExists(atPath: repo + "/.git/MERGE_AUTOSTASH"))

        let main = try #require(r5Location(repo))
        let linked = try #require(r5Location(root + "/wt"))
        #expect(linked.commonDirectory == main.commonDirectory && linked.gitDirectory != main.gitDirectory)
        let merge = ["merge", "--ff-only", "--quiet", "ahead"]
        #expect(r5Prepare(merge, cwd: repo, commonDirectory: main.commonDirectory).failureValue == .autostashPresent)
        #expect(r5Prepare(merge, cwd: root + "/wt", commonDirectory: linked.commonDirectory).failureValue
            == .autostashPresent)
        #expect(HostGitHardening.autostashFinding(gitDirectory: linked.gitDirectory, commonDirectory: linked.commonDirectory)
            == .autostash("packed-refs"))

        let before = try r5Run(git, ["rev-parse", "HEAD"], in: repo).output
        try await r5WithFixtures(root) {
            for place in [repo, root + "/wt"] {
                await #expect(throws: HostGitSDKRefusal.autostashPresent) {
                    _ = try await GitRunner(executable: git).run(merge, in: place, timeout: 120)
                }
                #expect(!FileManager.default.fileExists(atPath: place + "/s"), "the planted stash was not applied")
                #expect(try r5Run(git, ["rev-parse", "HEAD"], in: place).output == before)
            }
            // The name inside another ref's name is no match: the same merge runs.
            try r5Write(stash + " refs/heads/xMERGE_AUTOSTASH\n", to: packed)
            #expect(HostGitHardening.autostashFinding(gitDirectory: main.gitDirectory, commonDirectory: main.commonDirectory)
                == nil)
            #expect(try await GitRunner(executable: git).run(merge, in: repo, timeout: 120).ok)
        }
        // Control: plain git applies the same plant in the linked worktree. h3-sdk-linux-1: from git 2.44 on only (the
        // autostash became a ref there); 2.39.5 and 2.43.7 read only the loose `MERGE_AUTOSTASH` file and leave a packed
        // line alone (seen on Linux with both). On those the control is that plain git does NOT apply it.
        try r5Write(stash + " MERGE_AUTOSTASH\n", to: packed)
        try r5Run(git, ["merge", "--ff-only", "--quiet", "ahead"], in: root + "/wt")
        let gitVersion = HostGitHardening.parsedVersion(try r5Run(git, ["version"], in: root).output)
        if let gitVersion, gitVersion.major == 2, gitVersion.minor < 44 {
            #expect(!FileManager.default.fileExists(atPath: root + "/wt/s"),
                    "control: git before 2.44 never applies an autostash named only in packed-refs")
        } else {
            #expect(FileManager.default.fileExists(atPath: root + "/wt/s"), "control: plain git applies the packed autostash")
        }
        #endif
    }

    // MARK: Item 2: the forms the gate refuses (the app's round 6e)

    // MARK: Item 3: the option table (review sdk-2 P-1)

    // MARK: Item 4: new repositories are files repositories (the app's round 6e, A2-6)

    // MARK: Item 5: a repository's includes are not followed by a call without the profile

    // MARK: h3-sdk-int-3: a remote's URL is read under the profile (the supervisor's decision)

}

// MARK: - Helpers (this file only)

private func r5Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), version: String? = "2.56.0", caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profileCommonDirectory: String? = nil,
    commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: version,
        profileCommonDirectory: profileCommonDirectory, requiredFilters: [], commonDirectory: commonDirectory)
}

/// The location the runner would find from `cwd`; nil when there is none or it is refused.
private func r5Location(_ cwd: String) -> (workTree: String?, gitDirectory: String, commonDirectory: String)? {
    if case .success(let found) = HostGitHardening.location(cwd: cwd, args: ["status"]) { return found }
    return nil
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r5Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r5Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func r5Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config.
@discardableResult
private func r5Run(_ git: String, _ args: [String], in cwd: String) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        "GIT_TERMINAL_PROMPT": "0",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// A repository on `main` made with plain git, with a local identity (the profile carries `user.*`).
private func r5Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r5Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r5Run(git, ["config", "user.name", "t"], in: path)
    try r5Run(git, ["config", "user.email", "t@t"], in: path)
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's).
private func r5WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r5Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {

    fileprivate var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
