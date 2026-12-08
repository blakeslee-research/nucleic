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

// Round 6e of slice H3, worker E2 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.5, 3.10, 3.11, 3.12.2): review
// A2's findings on the location resolver, the LFS endpoint check and folder walk, and the user's own excludes and
// attributes files. Each test says what it would have found on the code before this round (round 6d). Everything lives in
// a fresh temporary folder; real git runs only there, with no system or global configuration; no test reads the
// developer's own configuration (the user-file decisions run under `HostGitReadRepository.$testUserFileEnvironment`).

#if DEBUG && !os(Windows)

@Suite("Host git round 6e: resolver, LFS walk and endpoints, the user's own files")
struct HostGitRoundSixEResolverTests {
    // MARK: Item 1 (review A2, A2-1): any `reftable` entry inside a root

    /// The review's exact shape: a repository inside an agent-writable root whose `<C>/config` declares
    /// `core.repositoryformatversion=1` and `extensions.refStorage=reftable`, whose `HEAD` is a normal `ref:
    /// refs/heads/main` (not git's stub), and whose `reftable/tables.list` names another repository's table through `../`.
    /// Measured on 2.47.3: a plain `git worktree list --porcelain` there printed the OTHER repository's `HEAD`. Every call
    /// is refused now, the unprofiled ones included (`worktree list`, `rev-parse`, `config`, `remote`), with `.reftable`
    /// (M15). An undeclared folder spelled `REFTABLE` is refused too (the listing's fold). Outside every root it resolves
    /// as before. Fails before this round: `resolve` succeeded for all of them inside the root (only the stub was asked).
    @Test func reftableEntryInsideARootIsRefusedForEveryCall() throws {
        let scratch = try SixEScratch()
        defer { scratch.remove() }
        let layout = try SixELayout(scratch)
        try sixEAppend(
            "[core]\n\trepositoryformatversion = 1\n[extensions]\n\trefStorage = reftable\n", to: layout.common + "/config")
        try FileManager.default.createDirectory(atPath: layout.common + "/reftable", withIntermediateDirectories: true)
        try sixEWrite(
            "../../../victim/.git/reftable/0x000000000001-0x000000000001-00000000.ref\n",
            to: layout.common + "/reftable/tables.list")
        #expect(try String(contentsOfFile: layout.common + "/HEAD", encoding: .utf8) == "ref: refs/heads/main\n")
        let calls: [[String]] = [
            ["worktree", "list", "--porcelain"], ["rev-parse", "--show-toplevel"], ["config", "--get", "remote.origin.url"],
            ["remote", "get-url", "origin"], ["status"], ["commit", "-m", "x"],
        ]
        for args in calls {
            #expect(sixEResolve(layout.repo, layout.trust, args: args) == .failure(.reftable), "\(args)")
        }
        #expect(HostGitLocationResolver.checkWorkTree(layout.repo, trust: layout.trust) == .failure(.reftable))
        #expect(HostGitLocationResolver.identity(of: layout.main) == nil)
        let outside = sixETrust(recorded: [layout.common], roots: [])
        #expect(sixEResolve(layout.repo, outside, args: ["worktree", "list"]).isSuccess, "outside every root, as before")

        // Undeclared, in another letter case: refused as well (the listing keys by folded name).
        let plain = try SixELayout(scratch, name: "p")
        try FileManager.default.createDirectory(atPath: plain.common + "/REFTABLE", withIntermediateDirectories: true)
        #expect(sixEResolve(plain.repo, plain.trust, args: ["worktree", "list"]) == .failure(.reftable))
    }

    // MARK: Item 1's audit: the `worktree` verbs read every admin directory

    /// `worktree list` runs without a profile and prints every linked worktree's `HEAD`; `worktree prune` (refused in
    /// the profile) empties the folder a link at `<C>/worktrees/<n>` names (both measured on 2.47.3). For the `worktree`
    /// verbs inside a root, no link may be at any depth below `<C>/worktrees`: `resolve` refuses (`linkBelowRoot`), the
    /// identity for such a call refuses, and one planted after the identity is a change. Other verbs are unchanged (the
    /// main checkout's `status` does not read other admin directories). Fails before this round: every one resolved.
    @Test func worktreeVerbsRefuseALinkBelowWorktrees() throws {
        let scratch = try SixEScratch()
        defer { scratch.remove() }
        let layout = try SixELayout(scratch)
        let victim = try scratch.directory("victim")
        try sixEWrite("keep\n", to: victim + "/precious")
        let admin = layout.common + "/worktrees/x"
        try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
        try sixEWrite("ref: refs/heads/main\n", to: admin + "/HEAD")
        let list = ["worktree", "list", "--porcelain"]
        let add = ["worktree", "add", "--end-of-options", scratch.path("q/w2"), "HEAD"]
        #expect(sixEResolve(layout.repo, layout.trust, args: list) == .success(layout.main), "real folders and files")

        // A link inside an admin directory (what `worktree list` reads through).
        try FileManager.default.removeItem(atPath: admin + "/HEAD")
        try FileManager.default.createSymbolicLink(atPath: admin + "/HEAD", withDestinationPath: victim + "/precious")
        #expect(sixEResolve(layout.repo, layout.trust, args: list) == .failure(.linkBelowRoot))
        #expect(sixEResolve(layout.repo, layout.trust, args: add) == .failure(.linkBelowRoot))
        #expect(HostGitLocationResolver.identity(of: layout.main, forCall: add) == nil)
        #expect(sixEResolve(layout.repo, layout.trust) == .success(layout.main), "status: as before")
        try FileManager.default.removeItem(atPath: admin + "/HEAD")

        // A link AT an admin directory (what `worktree prune` would empty).
        try FileManager.default.createSymbolicLink(atPath: layout.common + "/worktrees/evil", withDestinationPath: victim)
        #expect(sixEResolve(layout.repo, layout.trust, args: list) == .failure(.linkBelowRoot))
        try FileManager.default.removeItem(atPath: layout.common + "/worktrees/evil")

        // Planted after the identity of a `worktree` call: a change after it; the identity of `status` does not walk.
        let walked = try #require(HostGitLocationResolver.identity(of: layout.main, forCall: add))
        let plain = try #require(HostGitLocationResolver.identity(of: layout.main, forCall: ["status"]))
        try FileManager.default.createSymbolicLink(atPath: admin + "/HEAD", withDestinationPath: victim + "/precious")
        #expect(HostGitLocationResolver.change(after: layout.main, since: walked) == .commonChildIdentity)
        #expect(HostGitLocationResolver.change(after: layout.main, since: plain) == nil)
        #expect(try String(contentsOfFile: victim + "/precious", encoding: .utf8) == "keep\n")
    }

    // MARK: Item 2 (review A2, A2-2): the LFS endpoint by bytes

    // MARK: Item 4 (review A2, A2-4): the `lfs/` walk once per call, only where git-lfs can start

    // MARK: Items 3 and 5 (review A2, A2-3 and A2-7): the user's own excludes and attributes files

    // MARK: Item 7: the quarantine finds a renamed repository by its identity

}

// MARK: - Helpers (private to this file)

private struct SixEError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct SixEScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6e-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw SixEError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`), with no system or global config and no hooks.
private enum SixEGit {
    static func run(_ args: [String], in directory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SixEError(description: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/<name>` with one commit.
private struct SixELayout {
    let root: String
    let repo: String

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot { sixETrust(recorded: [common], roots: [root]) }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: SixEScratch, name: String = "r") throws {
        root = try scratch.directory("q")
        repo = root + "/" + name
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try SixEGit.run(["init", "-q", "-b", "main", repo], in: repo)
        try SixEGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

private func sixETrust(recorded: [String], roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: roots, exemptCommonDirectories: [])
}

private func sixEResolve(
    _ cwd: String, _ trust: HostGitTrustSnapshot, args: [String] = ["status"]
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: args, callerEnvironment: [:], trust: trust)
}

private func sixEWrite(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func sixEAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

private extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

#endif
