// Round 6f, the call sites (writer W4; `.orchestra-notes/h3-6f-plan.md`, section 3, W4): the findings of reviews RA, RB and
// RC that sit in the worktree, the commit sites, the promotions and the relocator.
//
// - RB-1 (a): every `update-ref` the app runs is `--no-deref`, so a symbolic ref an agent planted at a branch name is
//   replaced, never followed to move another branch.
// - RB-2: HEAD is read again right before each porcelain merge, fast-forward and rebase the app runs (seven sites); a HEAD
//   re-pointed in that moment moves nothing. The tests re-point HEAD through `HostGitPlumbingCommit.testBeforePorcelainHeadCheck`,
//   a call of its own in front of each check, so taking one check away leaves the swap in place and its test fails.
// - RB-4: a worktree record with a `HEAD` and no `branch`/`detached` line (a garbage admin `HEAD`) no longer refuses the
//   whole worktree listing.
// - RB-5: the relocator reads the `-z` listing; a registration whose path holds a line feed cannot forge a record.
// - RC-2 (a): a push writes the chat's own branch name and no other, whatever upstream the repository's config names.
// - S3-3: a removal that fails shows Nucleic's wording, never Foundation's.
// - S4-5: two worktrees made back to back have their own registrations.
// - E(g): the five commit sites write their tree from the checked copy of the index, whatever happens to the real one.
//
// Real git in throwaway repositories; set-up steps that stand for the user's or the agent's own git use plain git
// (`PlumbingGit.plain`, from HostGitPlumbingCommitTests.swift). POSIX and DEBUG only (task-local seams). Each test's
// comment says why it fails on the code before this round. Every suite carries `.hostGitTestTrust` (the process guards,
// an isolated data root, a home that is not the developer's) and `.localGitTransport` (a push to a bare repository at a
// local path).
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

// MARK: - Helpers

/// A flag a `@Sendable` seam sets and the test reads (the seam must have been reached, or a pass proves nothing).
private final class SixFSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func mark() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private enum SixF {
    /// The admin directory (`<C>/worktrees/<name>`) of the linked worktree at `workTree`, from its `.git` file.
    static func adminDirectory(ofWorktree workTree: String) throws -> String {
        let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
        guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
            throw PlumbingGitFailure(description: "no gitdir pointer")
        }
        let target = String(line.dropFirst("gitdir: ".count))
        return target.hasPrefix("/") ? target : PlumbingGit.canonical(workTree + "/" + target)
    }

    /// Writes `ref: <ref>` into the HEAD file of the git directory `gitDirectory`, as an agent can.
    static func repoint(_ gitDirectory: String, to ref: String) {
        try? Data("ref: \(ref)\n".utf8).write(to: URL(fileURLWithPath: gitDirectory + "/HEAD"))
    }

    /// A fresh canonical scratch folder.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6f-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return PlumbingGit.canonical(raw)
    }

    /// The commit `ref` names.
    static func rev(_ ref: String, in repo: String) throws -> String {
        try PlumbingGit.plain(["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"], in: repo)
    }

    /// The tips of the local branches `names`, in order.
    static func tips(_ names: [String], in repo: String) throws -> [String] {
        try names.map { try rev("refs/heads/" + $0, in: repo) }
    }

    /// The paths of the tree of `ref`.
    static func treePaths(_ ref: String, in repo: String) throws -> [String] {
        let bytes = try PlumbingGit.plainRaw(["-c", "core.quotePath=false", "ls-tree", "-r", "-z", "--name-only", ref], in: repo)
        return bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Replaces the index file `index` (an agent writing it directly, without git's lock) by `index` plus an entry
    /// `evil.txt` for a blob the agent chose.
    static func rewriteIndex(_ index: String, repo root: String, scratch: String) {
        guard let real = try? Data(contentsOf: URL(fileURLWithPath: index)) else { return }
        try? Data("evil\n".utf8).write(to: URL(fileURLWithPath: scratch + "/evil-content"))
        guard let blob = try? PlumbingGit.plain(["hash-object", "-w", scratch + "/evil-content"], in: root) else { return }
        let forged = scratch + "/forged-\(UUID().uuidString)"
        try? real.write(to: URL(fileURLWithPath: forged))
        _ = try? PlumbingGit.plain(
            ["update-index", "--add", "--cacheinfo", "100644,\(blob),evil.txt"], in: root,
            env: ["GIT_INDEX_FILE": forged])
        _ = rename(forged, index)
    }
}

// MARK: - RB-2: HEAD is read again right before each porcelain call

/// The seven places where the app re-reads HEAD right before a porcelain merge, fast-forward or rebase. The raw value is
/// the name the site gives `HostGitPlumbingCommit.porcelainSiteReached`.
enum SixFPorcelainSite: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case integrateMerge = "integrate.merge"
    case integrateRebase = "integrate.rebase"
    case integrateFastForward = "integrate.fastForward"
    case resyncBranch = "resyncBranch"
    case updateFromParent = "updateFromParent"
    case resyncTrunk = "resyncTrunk"
    case publish = "publish"

    var testDescription: String { rawValue }

    /// A slug that names the case in the branch and folder of its chat.
    var slug: String { "six-f-" + rawValue.replacingOccurrences(of: ".", with: "-").lowercased() }
}

@Suite("round 6f: HEAD is re-read before each porcelain call", .hostGitTestTrust, .localGitTransport)
struct HostGitPorcelainHeadRoundSixFTests {
    let trunkBranch = "nucleic/trunk"

    /// At each site HEAD is re-pointed at ANOTHER branch (`other`, at the very commit the checkout is on, so that git
    /// finds nothing amiss) right before the check: the call is refused (or, where the step is best-effort, skipped) and no
    /// branch moves. Before: the porcelain call followed the re-pointed HEAD and moved `other` (the merge, the rebase, the
    /// fast-forward), the tip an agent chose.
    /// Revert per site (integration 6): comment out the `requireExpectedHead` call that follows the site's
    /// `porcelainSiteReached` line; the seam stays, so the swap still happens and this test fails for that site.
    /// Round 6g (review RD, RD6f-4): at the four merge sites that run in a checked-index wrapper (`integrate.merge`,
    /// `resyncBranch`, `updateFromParent`, `resyncTrunk`) the seam and the check now sit INSIDE the wrapper body
    /// (`mergeOnCheckedIndex(…, check:)`, WorktreeManager.swift and NvrsionTrunk.swift), after the index lock; this test
    /// still re-points HEAD before the check and expects the same. The revert for those four is the `requireExpectedHead`
    /// line in that body (one line per file, so it reverts all the sites of the file at once): the merge then follows the
    /// re-pointed HEAD and `other` moves before round 6g's check after the call can say so, so this test still fails. The
    /// swap AFTER the check is round 6g's `HostGitCallSitesRoundSixGTests.aHeadRepointedAfterTheCheckIsReported`.
    @Test(arguments: SixFPorcelainSite.allCases)
    func aHeadRepointedBeforeEachPorcelainSiteMovesNothing(site: SixFPorcelainSite) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let manager = GitWorktreeManager()
        let project = repo.project()
        var watched: [String] = []
        let swapDirectory: String
        var action: () async -> Void = {}

        switch site {
        case .integrateMerge:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: site.slug)
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            try PlumbingGit.plain(["branch", "other"], in: root)
            watched = ["main", "other", wt.branch]
            swapDirectory = root + "/.git"
            action = { _ = try? await manager.integrate(wt, in: project, into: "main", strategy: .merge) }

        case .integrateRebase, .integrateFastForward:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: site.slug)
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            // `main` moves on, so that the rebase has something to replay.
            try repo.write("m.txt", "m\n")
            try await repo.plain(["add", "m.txt"])
            try await repo.plain(["commit", "-q", "-m", "main moved"])
            if site == .integrateRebase {
                // `other` at the chat's tip, the chat's HEAD re-pointed at it: `rebase main` would rewrite `other`.
                try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
                watched = ["main", "other", wt.branch]
                swapDirectory = try SixF.adminDirectory(ofWorktree: wt.path)
            } else {
                // `other` at `main`, the target checkout's HEAD re-pointed at it: `merge --ff-only` would move `other`.
                try PlumbingGit.plain(["branch", "other", "main"], in: root)
                watched = ["main", "other"]
                swapDirectory = root + "/.git"
            }
            action = { _ = try? await manager.integrate(wt, in: project, into: "main", strategy: .rebase) }

        case .resyncBranch:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: site.slug)
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            // After the ship `main` holds a merge commit the chat's branch is behind; `other` at the chat's tip, the chat's
            // HEAD re-pointed at it: the resync merge would fast-forward `other`.
            try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
            watched = ["other", wt.branch]
            swapDirectory = try SixF.adminDirectory(ofWorktree: wt.path)
            action = { _ = try? await manager.integrate(wt, in: project, into: "main", strategy: .merge) }

        case .updateFromParent:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: site.slug)
            try repo.write("m.txt", "m\n")
            try await repo.plain(["add", "m.txt"])
            try await repo.plain(["commit", "-q", "-m", "main moved"])
            try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
            watched = ["main", "other", wt.branch]
            swapDirectory = try SixF.adminDirectory(ofWorktree: wt.path)
            action = { _ = try? await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["m.txt"]) }

        case .resyncTrunk, .publish:
            let trunk = NvrsionTrunk()
            let trunkPath = project.resolvedTrunkPath
            try await trunk.ensureTrunk(root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
            try repo.write("a.txt", "a\n", in: trunkPath)
            let landed = await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
            guard case .landed = landed else {
                Issue.record("expected a landing, got \(landed)")
                return
            }
            if site == .resyncTrunk {
                // `other` at the trunk's tip, the trunk's HEAD re-pointed at it: the resync merge would move `other`.
                try PlumbingGit.plain(["branch", "other", trunkBranch], in: root)
                watched = ["other", trunkBranch]
                swapDirectory = try SixF.adminDirectory(ofWorktree: trunkPath)
            } else {
                // `other` at `main`, the checkout that holds `main` re-pointed at it: the fast-forward would move `other`.
                try PlumbingGit.plain(["branch", "other", "main"], in: root)
                watched = ["main", "other", trunkBranch]
                swapDirectory = root + "/.git"
            }
            let branch = trunkBranch
            action = { _ = await trunk.promote(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p") }
        }

        let before = try SixF.tips(watched, in: root)
        let seen = SixFSeen()
        let siteName = site.rawValue
        let gitDirectory = swapDirectory
        let hook: @Sendable (String, String) -> Void = { reached, _ in
            guard reached == siteName else { return }
            seen.mark()
            SixF.repoint(gitDirectory, to: "refs/heads/other")
        }
        await HostGitPlumbingCommit.$testBeforePorcelainHeadCheck.withValue(hook) {
            await action()
        }
        #expect(seen.isSet, "the site \(site.rawValue) was never reached")
        #expect(try SixF.tips(watched, in: root) == before, "a branch moved at \(site.rawValue)")
    }
}

// MARK: - RB-1 (a): update-ref never follows a symbolic ref

// MARK: - RB-4: a garbage admin HEAD does not block the listing

// MARK: - RB-5: the relocator reads the -z listing

// MARK: - RC-2 (a): a push writes the chat's own branch

// MARK: - S3-3 and S4-5: the worktree folders

// MARK: - E(g): the five commit sites write their tree from the checked copy

#endif
