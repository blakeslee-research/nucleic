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

// Round 6d of slice H3, worker W2 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.2, 3.5, 3.10, 3.11): the
// location resolver's new refusal causes, the separate git directory outside every root, the autostash and `lfs/` checks,
// the byte-exact walks and comparisons of the resolver and the trust snapshot, the quarantine's volume rule, and the
// descriptor helpers' component check. Each test says what it would have found on the code before this round. Everything
// lives in a fresh temporary folder; real git runs only there, with no system or global configuration.

#if DEBUG && !os(Windows)

@Suite("Host git round 6d: resolver, trust snapshot, quarantine, descriptor files")
struct HostGitRoundSixDResolverTests {
    // MARK: Item 3 (honest-use review H2-1, T2): a `.git` file pointing elsewhere

    /// Inside a root it stays refused: a recorded project whose `.git` points at a separate git directory gets its own
    /// case, `separateGitDirectory` (was `unsupportedLayout`); a work tree outside every root whose pointer target lies
    /// inside one is refused the same way; an unrecorded work tree inside a root (a chat worktree whose pointer was
    /// rewritten) keeps `pointerMismatch`. Fails before this round: the case did not exist.
    @Test func separateGitDirectoryInsideARootIsRefused() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("agent")
        let project = root + "/proj"
        let gitDirectory = scratch.path("gd")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try SixDGit.run(["init", "-q", "-b", "main", "--separate-git-dir", gitDirectory, project], in: project)
        try SixDGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: project)
        let recorded = sixDTrust(recorded: [project + "/.git"], roots: [root])
        #expect(sixDResolve(project, recorded) == .failure(.separateGitDirectory))
        #expect(HostGitLocationResolver.checkWorkTree(project, trust: recorded) == .failure(.separateGitDirectory))
        let unrecorded = sixDTrust(recorded: [], roots: [root])
        #expect(sixDResolve(project, unrecorded) == .failure(.pointerMismatch))

        // The work tree outside every root, its git directory inside one.
        let outsideTree = scratch.path("mine")
        try FileManager.default.createDirectory(atPath: outsideTree, withIntermediateDirectories: true)
        let insideGit = root + "/hidden.git"
        try SixDGit.run(["init", "-q", "-b", "main", "--separate-git-dir", insideGit, outsideTree], in: outsideTree)
        #expect(sixDResolve(outsideTree, unrecorded) == .failure(.separateGitDirectory))
    }

    // MARK: Item 2: the entry bound of `objects/pack`

    // MARK: Item 4: the autostash files

    // MARK: Item 8b: the `lfs/` folder at every depth

    /// A link anywhere below `<C>/lfs` (here at `lfs/objects/ab/cd`, where git-lfs writes `<oid>` after `MkdirAll`) refuses
    /// a call that can start git-lfs in a location inside a root; real folders and files pass; outside every root nothing
    /// is walked, while `HostGitLFS.storageHoldsNoLink` answers for the LFS step anywhere. Before round 6d only `lfs`
    /// itself was checked (step 5a).
    ///
    /// Changed on purpose in round 6e (review A2, A2-4): the walk left `ResolverNames.inspect` (it ran on every
    /// inspection, at least five times per call). `resolve`, the identity and the after-call check no longer walk `lfs/`;
    /// the one walk is `HostGitLocationResolver.lfsStorageRefusal`, which the runner asks once per call that can start
    /// git-lfs. So `resolve` now succeeds with the link, and a link planted during a call is no longer a change after it
    /// (the next call that can start git-lfs refuses).
    @Test func linkAnywhereBelowLFSIsRefused() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let layout = try SixDLayout(scratch)
        let objects = layout.common + "/lfs/objects/ab"
        try FileManager.default.createDirectory(atPath: objects + "/cd", withIntermediateDirectories: true)
        try sixDWrite("blob\n", to: objects + "/cd/abcd0000")
        try FileManager.default.createDirectory(atPath: layout.common + "/lfs/tmp", withIntermediateDirectories: true)
        let checkout = ["checkout", "main"]
        #expect(sixDResolve(layout.repo, layout.trust) == .success(layout.main))
        #expect(HostGitLFS.storageHoldsNoLink(commonDirectory: layout.common))
        #expect(HostGitLocationResolver.lfsStorageRefusal(
            for: layout.main, arguments: checkout, filterReachesGit: true, trust: layout.trust) == nil)
        let identity = try #require(HostGitLocationResolver.identity(of: layout.main))

        let elsewhere = try scratch.directory("elsewhere")
        try FileManager.default.createSymbolicLink(atPath: layout.common + "/lfs/tmp/x", withDestinationPath: elsewhere)
        #expect(HostGitLocationResolver.change(after: layout.main, since: identity) == nil, "round 6e: no walk after")
        #expect(HostGitLocationResolver.lfsStorageRefusal(
            for: layout.main, arguments: checkout, filterReachesGit: true, trust: layout.trust) == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: layout.common + "/lfs/tmp/x")

        try FileManager.default.removeItem(atPath: objects + "/cd")
        try FileManager.default.createSymbolicLink(atPath: objects + "/cd", withDestinationPath: elsewhere)
        #expect(sixDResolve(layout.repo, layout.trust) == .success(layout.main), "round 6e: resolve no longer walks")
        #expect(HostGitLocationResolver.lfsStorageRefusal(
            for: layout.main, arguments: checkout, filterReachesGit: true, trust: layout.trust) == .linkBelowRoot)
        #expect(!HostGitLFS.storageHoldsNoLink(commonDirectory: layout.common))
        let outside = sixDTrust(recorded: [layout.common], roots: [])
        #expect(sixDResolve(layout.repo, outside).isSuccess, "outside every root, as before")
    }

    // MARK: Item 12: bytes

    // MARK: Item 7: the quarantine's keys

    // MARK: Item 11: descriptor files

    // MARK: Item 12: the user-program snapshot's names

    // MARK: Item 12: the gitdir pointer parser

}

// MARK: - Helpers (private to this file)

private struct SixDError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct SixDScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6d-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw SixDError(description: "realpath failed") }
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
private enum SixDGit {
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
            throw SixDError(description: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/r` with one commit.
private struct SixDLayout {
    let root: String
    let repo: String

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot { sixDTrust(recorded: [common], roots: [root]) }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: SixDScratch) throws {
        root = try scratch.directory("q")
        repo = root + "/r"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try SixDGit.run(["init", "-q", "-b", "main", repo], in: repo)
        try SixDGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

private func sixDTrust(recorded: [String], roots: [String], exempt: [String] = []) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(
        recordedCommonDirectories: Set(recorded), agentWritableRoots: roots, exemptCommonDirectories: Set(exempt))
}

private func sixDResolve(
    _ cwd: String, _ trust: HostGitTrustSnapshot, args: [String] = ["status"]
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: args, callerEnvironment: [:], trust: trust)
}

private func sixDWrite(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

#endif
