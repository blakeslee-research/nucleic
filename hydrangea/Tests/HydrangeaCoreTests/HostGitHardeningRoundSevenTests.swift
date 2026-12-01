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

// h3-sdk-fix-7, writer W2 (hardening): the removal of round six's look at a repository's includes, `config` reads with `--includes`, `--no-pager` on every
// `config` call, and the probes on the runner's own spawn. One test (or more) per item; the report
// (`.orchestra-notes/h3-sdk-fix-7-w2.md`) names for each the one-edit revert that makes it fail. Real git runs only in
// throwaway folders with made-up values; no test reads the developer's own git identity or files (every direct run and
// every runner call here gets an empty global file and no system file). Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round seven, hardening", .serialized)
struct HostGitHardeningRoundSevenTests {
    // MARK: C-2 (1): a `config` read asking for `--includes` runs under the profile

    /// Protects `isInertQuery`'s `config` arm: a read form holding `--includes` is not inert (it runs under the profile,
    /// whose config holds no repository include); the same read without it, or with `--no-includes`, stays inert.
    /// Fails with `&& !arguments.contains("--includes")` removed from the arm: the first row reads as inert.
    @Test func anInertConfigReadWithIncludesIsProfiled() {
        #expect(!HostGitHardening.isInertQuery(verb: "config", arguments: ["--includes", "--get", "a.b"]))
        #expect(!HostGitHardening.isInertQuery(verb: "config", arguments: ["--show-origin", "--includes", "--list"]))
        #expect(HostGitHardening.isInertQuery(verb: "config", arguments: ["--get", "a.b"]))
        #expect(HostGitHardening.isInertQuery(verb: "config", arguments: ["--no-includes", "--get-regexp", "x"]))
        // The other inert verbs are untouched.
        #expect(HostGitHardening.isInertQuery(verb: "rev-parse", arguments: ["--show-toplevel"]))
        #expect(HostGitHardening.isInertQuery(verb: "worktree", arguments: ["list", "--porcelain"]))
    }

    // MARK: C-2 (2): `prepare` refuses an inert `config` read that asks for `--includes`

    /// Protects the refusal in `prepare` (a direct caller passing such a read as inert) and the unconditional
    /// `--no-includes` after `config` for an inert read. A profiled read keeps its `--includes` and gets no
    /// `--no-includes`. Fails with the refusal removed: the inert `--includes` read is prepared (with `--no-includes`
    /// before it, which git's last-wins rule would undo).
    @Test func prepareRefusesAnInertConfigReadThatAsksForIncludes() throws {
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r7HandmadeRepository(at: root + "/handmade")
        let cwd = root + "/handmade"
        for args in [["config", "--includes", "--list"], ["config", "--get", "--includes", "a.b"]] {
            #expect(r7Prepare(args, cwd: cwd, commonDirectory: common).r7Failure == .verbRefusedInProfile, "\(args)")
        }
        func afterConfig(_ args: [String], profile: String? = nil) throws -> [String] {
            let prepared = try #require(r7Prepare(
                args, cwd: cwd, profileCommonDirectory: profile, commonDirectory: common).r7Success).arguments
            let index = try #require(prepared.lastIndex(of: "config"))
            return Array(prepared[(index + 1)...])
        }
        #expect(try afterConfig(["config", "--get", "a.b"]) == ["--no-includes", "--get", "a.b"])
        #expect(try afterConfig(["config", "--includes", "--get", "a.b"], profile: root + "/S")
            == ["--includes", "--get", "a.b"])
    }

    // MARK: B-9: every `config` call starts `git --no-pager`

    /// Protects the `--no-pager` `prepare` puts first for every `config` call (inert, profiled, no location), and only
    /// for those, and `userListingArguments` (the listing does not go through `prepare`). The prefix stays within
    /// `maxPrefixCount` with it. Fails with the insertion removed from `prepare` (`var arguments` then starts with `-c`),
    /// or with `--no-pager` removed from `userListingArguments`.
    @Test func everyConfigCallStartsWithNoPager() throws {
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r7HandmadeRepository(at: root + "/handmade")
        let cwd = root + "/handmade"
        let configCalls: [(args: [String], profile: String?, common: String?)] = [
            (["config", "--get", "a.b"], nil, common),   // inert
            (["config", "--get", "a.b"], root + "/S", common),   // profiled
            (["config", "a.b", "v"], root + "/S", common),   // profiled write
            (["-c", "core.quotePath=false", "config", "--get-regexp", "x"], nil, common),   // a caller's leading option
            (["config", "--file", root + "/f", "--list"], nil, nil),   // no location
        ]
        for call in configCalls {
            let prepared = try #require(r7Prepare(
                call.args, cwd: cwd, version: nil, profileCommonDirectory: call.profile, commonDirectory: call.common
            ).r7Success).arguments
            #expect(prepared.first == "--no-pager", "\(call.args)")
            #expect(prepared.filter { $0 == "--no-pager" }.count == 1, "\(call.args)")
            #expect(prepared.count - call.args.count <= HostGitHardening.maxPrefixCount, "\(call.args)")
        }
        let otherCalls: [(args: [String], profile: String?, common: String?)] = [
            (["rev-parse", "--show-toplevel"], nil, common),   // inert
            (["status"], root + "/S", common),   // profiled
            (["version"], nil, nil),   // no location
        ]
        for call in otherCalls {
            let prepared = try #require(r7Prepare(
                call.args, cwd: cwd, profileCommonDirectory: call.profile, commonDirectory: call.common
            ).r7Success).arguments
            #expect(prepared.first != "--no-pager", "\(call.args)")
            #expect(!prepared.contains("--no-pager"), "\(call.args)")
        }
        // A caller still cannot pass it itself (leading options other than -c, -C, --git-dir, --work-tree are refused).
        #expect(r7Prepare(["--no-pager", "config", "--get", "a.b"], cwd: cwd, commonDirectory: common).r7Failure
            == .verbRefusedInProfile)
        #expect(HostGitSDKVersionCache.userListingArguments.first == "--no-pager")
        #expect(Array(HostGitSDKVersionCache.userListingArguments.dropFirst())
            == ["config", "--show-scope", "--show-origin", "--includes", "--null", "--list"])
    }

    // MARK: C-2 (3): a profiled `config` read is not a write

    /// Protects `isConfigWriting`'s `config` arm (`!configIsReadForm`): a read asking for `--includes` (profiled since
    /// C-2 (1)) holds no builder gate as a write would; every other form answers as before. Fails with the arm back at
    /// `!isInertQuery(verb: "config", …)`: the `--includes` reads then count as writes.
    @Test func aProfiledConfigReadIsNotAWrite() {
        #expect(!HostGitHardening.isConfigWriting(["config", "--includes", "--get", "a.b"]))
        #expect(!HostGitHardening.isConfigWriting(["config", "--show-origin", "--includes", "--list"]))
        #expect(!HostGitHardening.isConfigWriting(["config", "--get", "a.b"]))
        #expect(HostGitHardening.isConfigWriting(["config", "a.b", "v"]))
        #expect(HostGitHardening.isConfigWriting(["config", "--unset", "a.b"]))
        #expect(HostGitHardening.isConfigWriting(["config", "--file", "/nucleic-tests/c", "--add", "a.b", "v"]))
        #expect(HostGitHardening.isConfigWriting(["config", "--edit"]))
    }

    // MARK: B-9 with real git: a paging `config` read never opens the repository's include

    /// Protects the `--no-pager` of an inert paging read through the runner: in a repository whose `.git/config`
    /// includes a FIFO (planted by writing the file, as an agent does; nothing ever writes to the FIFO, so an open of it
    /// blocks), `config --get-regexp '^user\.'` (a paging action: git sets up the pager, which reads the pager setting
    /// through the early config WITH includes before `--no-includes` applies) returns in under 40 s, whatever its status;
    /// so does `config --get user.name` (not a paging action). The runner's bound for reads without the profile is
    /// 45 s here. Fails with the `prepare` insertion removed IF git opens the include for the pager setting without
    /// `--no-pager` (plan F1): the read then waits on the FIFO and is refused `.readTimedOut` at 45 s (recorded as an
    /// issue, and past the 40 s). If F1 does not hold for a git version, this test passes either way there (a pin):
    /// returning at all is still what it asserts.
    ///
    /// h3-sdk-fix-8 (class T, h3-sdk-linux-3 open item 1): the bound was 10 s and the elapsed bound 5 s, which a loaded
    /// Linux box exceeded (11.6 s in a whole-target run; alone well under 1 s). The proof is that the read returns at
    /// all instead of being refused at the bound; the bound and the elapsed check now sit well above a slow honest
    /// return and well below the test's two-minute limit.
    @Test(.timeLimit(.minutes(2))) func aPagingConfigReadNeverOpensARepositoryInclude() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        #expect(mkfifo(root + "/fifo", 0o600) == 0)
        let own = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        try r7Write(own + "[include]\n\tpath = \(root)/fifo\n", to: repo + "/.git/config")
        let runner = GitRunner(executable: git)
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(45) {
            for args in [["config", "--get-regexp", #"^user\."#], ["config", "--get", "user.name"]] {
                let started = Date()
                do {
                    _ = try await runner.run(args, in: repo, env: r7Fixture, timeout: 60)
                } catch {
                    Issue.record("\(args): \(error) after \(Date().timeIntervalSince(started)) s")
                }
                #expect(Date().timeIntervalSince(started) < 40, "\(args): the included FIFO was opened")
            }
        }
        #endif
    }

    // MARK: B-2, B-12: no look before a read without the profile

    /// Protects the look's removal (with W1's removal of its call in `GitRunner.pointAtExecutable`): includes the
    /// look refused although git reads them without blocking (an honest file above 1 MiB, a `%(prefix)/` path that
    /// does not exist, which git skips) no longer refuse `rev-parse --show-toplevel` and `worktree list --porcelain`
    /// through the runner; both answer. Kept from round six's look test: an honest include runs the read. Fails with
    /// the look's call restored in the runner: both reads were refused before git ran.
    @Test(.timeLimit(.minutes(2))) func anIncludeTheLookRefusedNoLongerRefusesTheRead() async throws {
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        try r7Write("[a]\n\tb = 1\n" + String(repeating: "#", count: (1 << 20) + 1) + "\n", to: root + "/large.inc")
        try r7Write("[a]\n\tc = 1\n", to: root + "/honest.inc")
        let own = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        try r7Write(
            own + "[include]\n\tpath = \(root)/large.inc\n\tpath = %(prefix)/nucleic-tests-absent-r7.inc\n"
                + "\tpath = \(root)/honest.inc\n",
            to: repo + "/.git/config")
        let runner = GitRunner(executable: git)
        let toplevel = try await runner.run(["rev-parse", "--show-toplevel"], in: repo, env: r7Fixture, timeout: 60)
        #expect(toplevel.ok && toplevel.stdout.contains("/repo"), "\(toplevel.stderr)")
        let listing = try await runner.run(["worktree", "list", "--porcelain"], in: repo, env: r7Fixture, timeout: 60)
        #expect(listing.ok && listing.stdout.hasPrefix("worktree "), "\(listing.stderr)")
    }

    // MARK: D-2 (W2's part) and B-9: the probes on the runner's spawn, the listing with `--no-pager`

    /// Protects `spawnProbe` on `GitRunner.runProbeChild` and the user listing's arguments end to end: a stand-in `git`
    /// (POSIX sh) answers `version` and records the listing's arguments. The default probe gives the stand-in's version
    /// (the version probe ran, with its output read), and `userListing` runs it with exactly `userListingArguments`
    /// (`--no-pager` first) and returns its output. Fails with `--no-pager` removed from `userListingArguments`
    /// (first recorded argument `config`), and while `runProbeChild` gives no output (the W0 stub: version nil).
    @Test(.timeLimit(.minutes(2))) func theUsersListingRunsGitWithNoPager() async throws {
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r7HandmadeRepository(at: root + "/handmade")
        for name in ["objects", "refs"] {
            try FileManager.default.createDirectory(atPath: root + "/listing/" + name, withIntermediateDirectories: true)
        }
        let recorded = root + "/arguments"
        let standIn = root + "/bin/git"
        try FileManager.default.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
        try r7Write(
            """
            #!/bin/sh
            if [ "$1" = version ]; then
              echo 'git version 2.56.0'
              exit 0
            fi
            printf '%s\\n' "$@" > '\(recorded)'
            exit 0

            """, to: standIn)
        #expect(chmod(standIn, 0o755) == 0)
        let resolved = await HostGitSDKVersionCache.shared.resolve(
            standIn, inheritedEnvironment: ProcessInfo.processInfo.environment)
        #expect(resolved?.version == "2.56.0", "the default probe ran the stand-in and read its output")
        let output = await HostGitSDKVersionCache.userListing(
            git: standIn, gitDirectory: common, commonDirectory: common, listingCommon: root + "/listing",
            callerEnvironment: r7Fixture)
        #expect(output != nil)
        let text = try String(contentsOfFile: recorded, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        let arguments = Array(lines.dropLast())
        #expect(arguments == HostGitSDKVersionCache.userListingArguments)
        #expect(arguments.first == "--no-pager")
    }
}

// MARK: - Helpers (this file only)

/// The environment every runner call of this file passes: no system file, an empty global file (never the user's).
private let r7Fixture = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]

private func r7Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), version: String? = "2.56.0", caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profileCommonDirectory: String? = nil,
    commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: version,
        profileCommonDirectory: profileCommonDirectory, requiredFilters: [], commonDirectory: commonDirectory)
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r7Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r7-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r7Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r7HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r7Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// The machine's git for direct runs; nil when there is none.
private func r7Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// Whether a direct run finished; the bound's timer kills the child only while it has not.
private final class R7RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func killUnlessFinished(_ pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        if !finished { _ = kill(pid, SIGKILL) }
    }
}

private struct R7GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// git started directly (not through the runner), with no system or global config and a made-up identity, killed
/// after 60 s at most. Throws when git does not exit 0.
@discardableResult
private func r7Run(_ git: String, _ args: [String], in cwd: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid", "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let state = R7RunState()
    let pid = process.processIdentifier
    DispatchQueue.global().asyncAfter(deadline: .now() + 60) { state.killUnlessFinished(pid) }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    state.finish()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R7GitFailure(arguments: args, status: process.terminationStatus)
    }
    return String(decoding: data, as: UTF8.self)
}

/// A repository on `main` made with plain git, with a local made-up identity and one empty commit.
private func r7Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r7Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r7Run(git, ["config", "user.name", "t"], in: path)
    try r7Run(git, ["config", "user.email", "t@t.invalid"], in: path)
    try r7Run(git, ["commit", "-q", "--allow-empty", "-m", "one"], in: path)
}

extension Result {
    fileprivate var r7Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r7Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
