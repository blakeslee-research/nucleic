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

// Part R8 of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.2, 3.12.4, 3.12.7, 4.2): the SDK's
// profile. Two suites. `HostGitProfileOwnCodeTests` runs only part R8's own code (the lists and the matcher, the pure
// replay, pointer and refusal functions, the path arithmetic, the root rule, and the descriptor writes on temporary
// trees): no git runs, nothing reaches the SDK runner. `HostGitProfileRunnerTests` runs real git through the SDK runner
// (part E) and R8's builder, in throwaway repositories with marker programs that append a word.

@Suite("Host git profile (SDK): own code")
struct HostGitProfileOwnCodeTests {}

#if !os(Windows)

extension HostGitProfileOwnCodeTests {
    // MARK: The root, on disk

    @Test func tempRootOwnerChecked() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let fallback = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        #expect((fallback as NSString).lastPathComponent == "hydrangea-host-git-\(getuid())")
        let status = try #require(lstatOf(fallback))
        #expect(status.st_uid == geteuid())
        #expect((status.st_mode & S_IFMT) == S_IFDIR)
        #expect((status.st_mode & 0o777) == 0o700)

        // The same check for a handed-over root: a directory of the user's is made 0700; a link is refused; a
        // directory owned by another user (here `/`, unless the test runs as root) is refused.
        let open = scratch.path("open-root")
        try FileManager.default.createDirectory(
            atPath: open, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let key = HostGitSDKProfile.rootEnvironmentKey
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: open]) == open)
        let openStatus = try #require(lstatOf(open))
        #expect((openStatus.st_mode & 0o777) == 0o700)
        let linked = scratch.path("linked-root")
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: open)
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: linked]) == nil)
        if geteuid() != 0 {
            #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: "/"]) == nil)
        }
        // Created when absent, 0700.
        let fresh = scratch.path("fresh/root")
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: fresh]) == fresh)
        let freshStatus = try #require(lstatOf(fresh))
        #expect((freshStatus.st_mode & 0o777) == 0o700)
    }

    // MARK: HostGitSDKWorktreeAdmin (3.12.4, H3-D70, H3-D100, H3-D107)

    @Test func laneRemovalNeverDeletesOutsideTheRepository() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = scratch.path("repo")
        let common = try makeFakeCommon(repo)
        let keep = scratch.path("user/keep")
        try FileManager.default.createDirectory(atPath: keep, withIntermediateDirectories: true)
        try writeText("mine\n", to: keep + "/file")

        for name in ["..", ".", "", "a/b", "../../user/keep"] {
            #expect(throws: HostGitSDKRefusal.pointerMismatch) {
                try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: name, profileRoot: nil)
            }
        }
        // An entry that is a link to a folder of the user's: refused, and the folder keeps its file.
        try FileManager.default.createSymbolicLink(atPath: common + "/worktrees/evil", withDestinationPath: keep)
        #expect(throws: HostGitSDKRefusal.pointerMismatch) {
            try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "evil", profileRoot: nil)
        }
        #expect(FileManager.default.fileExists(atPath: keep + "/file"))
        // A common directory reached through a link, or with a linked child: refused.
        let alias = scratch.path("alias")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: repo)
        try makeAdminEntry(in: common + "/worktrees", name: "lane-a", gitdir: scratch.path("lane-a/.git"))
        #expect(throws: HostGitSDKRefusal.pointerMismatch) {
            try HostGitSDKWorktreeAdmin.removeAdminDirectory(
                commonDirectory: alias + "/.git", named: "lane-a", profileRoot: nil)
        }
        try FileManager.default.moveItem(atPath: common + "/objects", toPath: scratch.path("objects-elsewhere"))
        try FileManager.default.createSymbolicLink(
            atPath: common + "/objects", withDestinationPath: scratch.path("objects-elsewhere"))
        #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "lane-a", profileRoot: nil)
        }
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/lane-a/gitdir"))
        try FileManager.default.removeItem(atPath: common + "/objects")
        try FileManager.default.moveItem(atPath: scratch.path("objects-elsewhere"), toPath: common + "/objects")

        // The entry goes, with its profile folder under the root; the absent entry is nothing to do.
        let root = scratch.path("root")
        let profile = HostGitSDKProfile.profilePath(commonDirectory: common, adminDirectoryName: "lane-a", root: root)
        try FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: profile + "/objects", withDestinationPath: common + "/objects")
        try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "lane-a", profileRoot: root)
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/lane-a"))
        #expect(kindOf(profile) == nil)
        #expect(FileManager.default.fileExists(atPath: common + "/objects"))
        try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "lane-a", profileRoot: root)
        #expect(FileManager.default.fileExists(atPath: keep + "/file"))
    }

    @Test func laneLockedFileNeverTouchesOutsideWorktrees() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let common = try makeFakeCommon(scratch.path("repo"))
        let contents = Data("nucleic: lane moving\n".utf8)
        // Outside any `worktrees` folder of a common directory: nothing created.
        let user = scratch.path("user")
        try FileManager.default.createDirectory(atPath: user + "/worktrees/x", withIntermediateDirectories: true)
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: user, named: "x", contents: contents))
        #expect(!FileManager.default.fileExists(atPath: user + "/worktrees/x/locked"))
        // Not a registry entry: no `commondir`, or one naming another common directory.
        try FileManager.default.createDirectory(atPath: common + "/worktrees/bare", withIntermediateDirectories: false)
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "bare", contents: contents))
        try makeAdminEntry(in: common + "/worktrees", name: "foreign", gitdir: "/x/.git", commondir: user)
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "foreign", contents: contents))
        try writeText("theirs\n", to: common + "/worktrees/foreign/locked")
        #expect(!HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: common, named: "foreign"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/foreign/locked"))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/bare/locked"))

        // The registry entry: created once with the contents, then removed; absent counts as removed.
        try makeAdminEntry(in: common + "/worktrees", name: "lane-a", gitdir: "/lane/.git")
        #expect(HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "lane-a", contents: contents))
        #expect(FileManager.default.contents(atPath: common + "/worktrees/lane-a/locked") == contents)
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "lane-a", contents: Data()))
        #expect(FileManager.default.contents(atPath: common + "/worktrees/lane-a/locked") == contents)
        #expect(HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: common, named: "lane-a"))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/lane-a/locked"))
        #expect(HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: common, named: "lane-a"))

        // A directory called `locked`, or a link called `locked`: never removed, never created through.
        try FileManager.default.createDirectory(
            atPath: common + "/worktrees/lane-a/locked", withIntermediateDirectories: false)
        try writeText("mine\n", to: common + "/worktrees/lane-a/locked/file")
        #expect(!HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: common, named: "lane-a"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/lane-a/locked/file"))
        try FileManager.default.removeItem(atPath: common + "/worktrees/lane-a/locked")
        try writeText("user's\n", to: user + "/precious")
        try FileManager.default.createSymbolicLink(
            atPath: common + "/worktrees/lane-a/locked", withDestinationPath: user + "/precious")
        #expect(!HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: common, named: "lane-a"))
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "lane-a", contents: contents))
        #expect(try String(contentsOfFile: user + "/precious", encoding: .utf8) == "user's\n")
        #expect(kindOf(common + "/worktrees/lane-a/locked") == S_IFLNK)
    }

    // MARK: Descriptor writes of the replay and the fix-up that stop before any git runs

    @Test func sdkReplayNeverWritesThroughALinkedConfig() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let common = try makeFakeCommon(scratch.path("repo"))
        let userConfig = scratch.path("home/.gitconfig")
        try FileManager.default.createDirectory(atPath: scratch.path("home"), withIntermediateDirectories: true)
        try writeText("[user]\n\tname = me\n", to: userConfig)
        try FileManager.default.removeItem(atPath: common + "/config")
        try FileManager.default.createSymbolicLink(atPath: common + "/config", withDestinationPath: userConfig)
        let identity = try #require(identityOf(common))
        let installed = await HostGitSDKProfile.applyReplay(
            arguments: [["config", "--file", "/unused/config", "--add", "branch.main.remote", "origin"]],
            commonDirectory: common, commonIdentity: identity, gitExecutable: "git", scratchRoot: scratch.base)
        #expect(!installed)
        #expect(try String(contentsOfFile: userConfig, encoding: .utf8) == "[user]\n\tname = me\n")
        #expect(kindOf(common + "/config") == S_IFLNK)
        #expect(kindOf(common + "/config.lock") == nil)
        // Arguments of any other form give up before anything is opened.
        let other = await HostGitSDKProfile.applyReplay(
            arguments: [["config", "--global", "--add", "x.y", "z"]], commonDirectory: common,
            commonIdentity: identity, gitExecutable: "git", scratchRoot: scratch.base)
        #expect(!other)
        #expect(kindOf(common + "/config.lock") == nil)
        // A replay that gave up (review S3) is lost before anything is opened: the runner then fails the call.
        try FileManager.default.removeItem(atPath: common + "/config")
        try writeText("[core]\n\trepositoryformatversion = 0\n", to: common + "/config")
        let before = try Data(contentsOf: URL(fileURLWithPath: common + "/config"))
        let gaveUp = await HostGitSDKProfile.applyReplay(
            arguments: HostGitSDKProfile.replayGaveUp, commonDirectory: common, commonIdentity: identity,
            gitExecutable: "git", scratchRoot: scratch.base)
        #expect(!gaveUp)
        #expect(try Data(contentsOf: URL(fileURLWithPath: common + "/config")) == before)
        #expect(kindOf(common + "/config.lock") == nil)
    }

}

#endif

#if !os(Windows)

/// Real git, through part E's runner and part R8's builder. Runs once both parts are written.
@Suite("Host git profile (SDK): through the runner")
struct HostGitProfileRunnerTests {
    @Test func sdkProfileRunsNoRepositoryProgram() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let marker = scratch.path("marker.log")
        let program = try makeMarkerProgram(scratch.path("marker.sh"), marker: marker)
        // Attributes that select the repository's filter, diff and merge drivers for every text file (review: without
        // them the driver half proved nothing), committed with a conflicting change on `other`, before any driver exists.
        try writeText("*.txt filter=evil diff=evil merge=evil\n", to: repo + "/.gitattributes")
        try writeText("one\n", to: repo + "/a.txt")
        try plainGit(["add", ".gitattributes", "a.txt"], in: repo)
        try plainGit(["commit", "-q", "-m", "attributes"], in: repo)
        try plainGit(["checkout", "-q", "-b", "other"], in: repo)
        try writeText("two on other\n", to: repo + "/a.txt")
        try plainGit(["commit", "-q", "-am", "other"], in: repo)
        try plainGit(["checkout", "-q", "main"], in: repo)
        try writeText("two on main\n", to: repo + "/a.txt")
        try plainGit(["commit", "-q", "-am", "main"], in: repo)
        try FileManager.default.createDirectory(atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
        for event in ["pre-commit", "post-commit", "post-checkout", "post-index-change", "reference-transaction"] {
            let hook = repo + "/.git/hooks/" + event
            try writeText("#!/bin/sh\necho hook >> '\(marker)'\n", to: hook)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        }
        try appendText(
            """
            [core]
            \tfsmonitor = \(program)
            [hook "marker"]
            \tcommand = \(program)
            \tevent = pre-commit
            \tevent = post-checkout
            \tevent = reference-transaction
            [filter "evil"]
            \tclean = \(program)
            \tsmudge = \(program)
            [diff "evil"]
            \ttextconv = \(program)
            [merge "evil"]
            \tdriver = \(program)

            """, to: repo + "/.git/config")

        // The probe is live: plain git runs the repository's hooks, its clean filter on a stat-dirty file, and its
        // textconv for a diff, each selected as above.
        let stalePath = repo + "/a.txt"
        func makeStatDirty() throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: stalePath)
        }
        try plainGit(["commit", "--allow-empty", "-q", "-m", "live"], in: repo)
        #expect(FileManager.default.fileExists(atPath: marker), "plain git ran a hook")
        try? FileManager.default.removeItem(atPath: marker)
        try makeStatDirty()
        try plainGit(["status", "--porcelain"], in: repo)
        #expect(FileManager.default.fileExists(atPath: marker), "plain git ran the clean filter")
        try? FileManager.default.removeItem(atPath: marker)
        try plainGit(["diff", "other", "--", "a.txt"], in: repo)
        #expect(FileManager.default.fileExists(atPath: marker), "plain git ran the textconv")
        try? FileManager.default.removeItem(atPath: marker)

        let git = GitRunner()
        let index = scratch.path("snapshot-index")
        // Reads and the materialisation's config write: they succeed, and run nothing of the repository's.
        let reads: [(args: [String], env: [String: String])] = [
            (["status", "--porcelain=v2"], [:]),
            (["diff", "HEAD", "--"], [:]),
            (["diff", "other", "--", "a.txt"], [:]),
            (["log", "-p", "-1"], [:]),
            (["show", "other:a.txt"], [:]),
            (["write-tree"], [:]),
            (["remote", "add", "origin", "https://h.example/r.git"], [:]),  // materialisation
            (["remote", "add", "evil", "ext::\(program) %G"], [:]),
        ]
        for call in reads {
            try makeStatDirty()
            let result = try await git.run(call.args, in: repo, env: call.env, timeout: 120)
            #expect(result.ok, "\(call.args.joined(separator: " ")): \(result.stderr)")
        }
        // Staging, checkout, merge, the lanes' and transfers' worktrees, a commit, and a fetch over `ext::`: whatever their
        // outcome (the filter selected by the attributes is required and undefined in the profile, so git's own message
        // stops a staging verb that must run it), none runs a program of the repository's.
        let others: [(args: [String], env: [String: String])] = [
            (["add", "-A"], ["GIT_INDEX_FILE": index]),                     // snapshot capture
            (["read-tree", "-u", "-m", "HEAD"], [:]),                       // restore
            (["worktree", "add", "--no-checkout", "--detach", scratch.path("lane"), "HEAD"], [:]),  // lane
            (["worktree", "add", "--detach", scratch.path("transfer"), "HEAD"], [:]),               // transfer
            (["checkout", "other", "--", "a.txt"], [:]),
            (["merge", "--no-edit", "other"], [:]),
            (["commit", "--allow-empty", "-m", "through the profile"], [:]),
            (["fetch", "evil"], [:]),
        ]
        var stagedRefusal: String?
        for call in others {
            try makeStatDirty()
            let result = try? await git.run(call.args, in: repo, env: call.env, timeout: 120)
            if call.args.first == "add" { stagedRefusal = result?.stderr }
            #expect(!FileManager.default.fileExists(atPath: marker), "\(call.args.joined(separator: " ")) ran nothing")
        }
        // Row g: the attributes' filter is required and has no command in the profile, so `add` stops with git's own
        // message instead of storing unfiltered content.
        #expect(stagedRefusal?.contains("evil") == true, "\(stagedRefusal ?? "no result")")
        #expect(!FileManager.default.fileExists(atPath: marker), "no repository program ran")
    }

    // MARK: Integration finding I1: `<C>/worktrees` exists whenever a profiled call runs

    // MARK: Review M1: the user's own data keys reach `S/global`

    // MARK: Review S1: the repository's own excludes and attributes files

    @Test func sdkRepositoryNamedFilesCopiedOnlyFromInsideTheRepository() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let git = GitRunner()
        let index = scratch.path("index")
        func stage() async throws -> GitCommandResult {
            try await git.run(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": index])
        }
        func untracked() async throws -> String {
            let status = try await git.run(["status", "--porcelain", "--untracked-files=all"], in: repo)
            #expect(status.ok, "reads keep running: \(status.stderr)")
            return status.stdout
        }
        try writeText("x\n", to: repo + "/a.tmp")
        try writeText("x\n", to: repo + "/b.txt")

        // Inside the work tree (relative to it, as git resolves it): copied into `S/info`, effective, staging allowed.
        try writeText("*.tmp\nmy-excludes\n", to: repo + "/my-excludes")
        try plainGit(["config", "core.excludesFile", "my-excludes"], in: repo)
        let inside = try await untracked()
        #expect(inside.contains("b.txt") && !inside.contains("a.tmp"), "\(inside)")
        #expect(try await stage().ok)
        let profile = HostGitSDKProfile.profilePath(
            commonDirectory: repo + "/.git", adminDirectoryName: nil,
            root: try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil)))
        #expect(FileManager.default.contents(atPath: profile + "/info/excludes-repository") == Data("*.tmp\nmy-excludes\n".utf8))

        // Outside the repository, a FIFO, a directory, an oversize file, `~user/`, and `%(prefix)/`: staging refused,
        // reads keep running.
        let outside = scratch.path("outside-excludes")
        try writeText("*.tmp\n", to: outside)
        let fifo = repo + "/fifo-excludes"
        #expect(mkfifo(fifo, 0o600) == 0)
        let directory = repo + "/dir-excludes"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        let oversize = repo + "/big-excludes"
        try Data(repeating: 0x61, count: (64 << 10) + 1).write(to: URL(fileURLWithPath: oversize))
        for value in [outside, fifo, directory, oversize, "~nobody-hydrangea/x", "%(prefix)/x"] {
            for key in ["core.excludesFile", "core.attributesFile"] {
                try plainGit(["config", "--unset-all", "core.excludesFile"], in: repo, allowFailure: true)
                try plainGit(["config", "--unset-all", "core.attributesFile"], in: repo, allowFailure: true)
                try plainGit(["config", key, value], in: repo)
                _ = try await untracked()
                await #expect(throws: HostGitSDKRefusal.profileUnavailable, "\(key) = \(value)") {
                    _ = try await stage()
                }
            }
        }

        // A missing file inside the work tree gives no patterns, as in plain git: staging allowed again.
        try plainGit(["config", "--unset-all", "core.attributesFile"], in: repo, allowFailure: true)
        try plainGit(["config", "core.excludesFile", repo + "/missing-excludes"], in: repo)
        #expect(try await untracked().contains("a.tmp"))
        #expect(try await stage().ok)
        // A change to a copied file refreshes `S` without any config change.
        try plainGit(["config", "core.excludesFile", "my-excludes"], in: repo)
        #expect(try await !untracked().contains("a.tmp"))
        try writeText("my-excludes\n", to: repo + "/my-excludes")
        #expect(try await untracked().contains("a.tmp"))
    }

    // MARK: h3-sdk-fix-2, review SF1: the sources of a copied excludes or attributes file

    // MARK: Review S4: the `config.worktree` copy of the fix-up, ported from the app with its tests

    // MARK: Review S9: config writes and refreshes are serial per repository

}

#endif

// MARK: - Helpers (this file only)

#if !os(Windows)

/// A temporary directory, its path canonical (`realpath`), so that the structural rule's `realpath(C) == C` holds.
private struct ProfileScratch {
    let base: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-profile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        base = canonicalPath(url.path)
    }

    func path(_ relative: String) -> String { base + "/" + relative }
    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func lstatOf(_ path: String) -> stat? {
    var status = stat()
    return lstat(path, &status) == 0 ? status : nil
}

private func kindOf(_ path: String) -> mode_t? {
    lstatOf(path).map { $0.st_mode & S_IFMT }
}

private func identityOf(_ path: String) -> (device: UInt64, inode: UInt64)? {
    lstatOf(path).map {
        (device: UInt64(truncatingIfNeeded: $0.st_dev), inode: UInt64(truncatingIfNeeded: $0.st_ino))
    }
}

private func writeText(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func appendText(_ text: String, to path: String) throws {
    let existing = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
    try (existing + Data(text.utf8)).write(to: URL(fileURLWithPath: path))
}

/// A `.git` folder git would accept as a common directory, without running git: `HEAD`, `config`, `objects`, `refs`,
/// `worktrees`, `info`.
private func makeFakeCommon(_ repo: String) throws -> String {
    let common = repo + "/.git"
    for folder in ["objects", "refs/heads", "worktrees", "info"] {
        try FileManager.default.createDirectory(atPath: common + "/" + folder, withIntermediateDirectories: true)
    }
    try writeText("ref: refs/heads/main\n", to: common + "/HEAD")
    try writeText("[core]\n\trepositoryformatversion = 0\n", to: common + "/config")
    return common
}

/// An admin directory: `gitdir` naming `gitdir`, `commondir` naming `commondir` (git's own `../..` by default).
private func makeAdminEntry(in parent: String, name: String, gitdir: String, commondir: String = "../..") throws {
    let admin = parent + "/" + name
    try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
    try writeText(gitdir + "\n", to: admin + "/gitdir")
    try writeText(commondir + "\n", to: admin + "/commondir")
}

/// A marker program that appends a word to `marker` (and prints nothing).
private func makeMarkerProgram(_ path: String, marker: String) throws -> String {
    try writeText("#!/bin/sh\necho ran >> '\(marker)'\n", to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

/// Plain git, outside the SDK runner: fixtures and the comparisons with plain git. Throws on a non-zero exit; the
/// trimmed standard output.
@discardableResult
private func plainGit(
    _ args: [String], in cwd: String, environment extra: [String: String] = [:], allowFailure: Bool = false
) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-c", "user.name=Profile Test", "-c", "user.email=profile@example.invalid"] + args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var environment = ProcessInfo.processInfo.environment
    for (key, value) in extra { environment[key] = value }
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 || allowFailure else {
        throw PlainGitFailure(arguments: args, status: process.terminationStatus)
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

private struct PlainGitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// A throwaway repository on `main` with one commit and, unless `localIdentity` is false, an identity in its own config.
private func makeRepository(_ path: String, localIdentity: Bool = true) throws -> String {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try plainGit(["init", "-q", "-b", "main", path], in: path)
    try writeText("first\n", to: path + "/README")
    try plainGit(["add", "README"], in: path)
    try plainGit(["commit", "-q", "-m", "first"], in: path)
    if localIdentity {
        try appendText("[user]\n\tname = Profile Test\n\temail = profile@example.invalid\n", to: path + "/.git/config")
    }
    return canonicalPath(path)
}

#endif
