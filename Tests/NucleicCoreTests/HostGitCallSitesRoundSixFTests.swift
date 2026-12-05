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

/// A `git` that appends its argv to a log and then runs the real one (it answers `version` itself, as the other
/// recording fixtures do). Used from one test task only.
private final class SixFRecordingGit: @unchecked Sendable {
    struct Call {
        var args: [String] = []
    }

    let scratch: String
    let log: String
    let executable: String

    var runner: GitRunner { GitRunner(executable: executable) }

    init() throws {
        scratch = try SixF.scratch("rec")
        log = scratch + "/calls.log"
        executable = scratch + "/git"
        guard let real = Self.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            exec '\(real)' "$@"

            """
        try script.write(toFile: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// Every call that ran the verb `verb` (the first argument equal to it names the verb: the runner's own `-c` pairs
    /// stand before it, and no value of those pairs is a verb's name).
    func calls(verb: String) -> [Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [Call] = []
        var current: Call?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = Call()
            } else if line == "END", let call = current {
                if call.args.contains(verb) { calls.append(call) }
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return PlumbingGit.canonical(candidate) }
        }
        return nil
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

@Suite("round 6f: update-ref is --no-deref", .hostGitTestTrust, .localGitTransport)
struct HostGitUpdateRefRoundSixFTests {
    /// Every `update-ref` the app runs names `--no-deref` right after the verb: the commit's swap of a branch and of a
    /// detached HEAD (`HostGitPlumbingCommit.advanceHead`), the recovery pin and its removal
    /// (`GitStashLedger.pin`/`unpin`), and the promotion's compare-and-swap (`GitPromotionTransaction.publish`, base not
    /// checked out). Before: the four lists had no `--no-deref` (the detached swap had it).
    /// Revert (integration 6): remove `"--no-deref"` from one of the four lists: HostGitPlumbingCommit.swift `advanceHead`
    /// (the `.branch` line), GitPromotionSafety.swift `publish`, GitOperationJournal.swift `pin` and `unpin`.
    @Test func everyAppUpdateRefIsNoDeref() async throws {
        let recording = try SixFRecordingGit()
        defer { recording.cleanup() }
        let runner = recording.runner

        // The commit's two swaps.
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        try PlumbingGit.write("f2.txt", "one\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f2.txt"], in: fixture.app)
        let first = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: runner, workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:],
                paragraphs: ["one"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                occasion: .turnEnd)
        }
        guard case .committed(let committed) = first else {
            Issue.record("expected a commit, got \(first)")
            return
        }
        try PlumbingGit.plain(["checkout", "-q", "--detach"], in: fixture.app)
        try PlumbingGit.write("f3.txt", "two\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f3.txt"], in: fixture.app)
        _ = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: runner, workTree: fixture.app, expecting: .detached, indexEnvironment: [:],
                paragraphs: ["two"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                occasion: .promote)
        }

        // The recovery pin and its removal.
        let ref = GitOperationJournal.recoveryRef("gop-six-f-test", "pin")
        try await fixture.withTrust {
            let ledger = GitStashLedger(git: runner)
            try await ledger.pin(committed, as: ref, in: fixture.app)
            try await ledger.unpin(ref, expecting: committed, in: fixture.app)
        }

        // The promotion's publication onto a branch no checkout holds.
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try PlumbingGit.plain(["branch", "release"], in: repo.root)
        let trunk = NvrsionTrunk(git: runner)
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: "nucleic/trunk", base: "release")
        try repo.write("a.txt", "a\n", in: trunkPath)
        let landed = await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
        guard case .landed = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        let promoted = await trunk.promote(
            root: repo.root, trunkPath: trunkPath, trunkBranch: "nucleic/trunk", base: "release", message: "p")
        guard case .promoted = promoted else {
            Issue.record("expected a promotion, got \(promoted)")
            return
        }

        let updates = recording.calls(verb: "update-ref")
        var operands: [String] = []
        for call in updates {
            guard let verbIndex = call.args.firstIndex(of: "update-ref") else { continue }
            let rest = Array(call.args[(verbIndex + 1)...])
            #expect(rest.first == "--no-deref", "update-ref without --no-deref: \(rest.prefix(4))")
            // The operand of interest: the first argument after the options and their values.
            var index = 0
            while index < rest.count {
                let word = rest[index]
                if word == "-m" { index += 2; continue }
                if word == "-d" || word == "--no-deref" || word == "--end-of-options" { index += 1; continue }
                operands.append(word)
                break
            }
        }
        #expect(operands.contains("refs/heads/main"), "the branch swap of the commit was not run through the recording git")
        #expect(operands.contains("HEAD"), "the detached swap of the commit was not run through the recording git")
        #expect(operands.contains(ref), "the recovery pin was not run through the recording git")
        #expect(operands.contains("refs/heads/release"), "the promotion's publication was not run through the recording git")
    }

    /// A symbolic ref planted at the expected branch's name between the one read of HEAD and the swap (the seam of review
    /// B1) moves no other branch: `main` stays where it was, whether the swap is refused or replaces the planted ref.
    /// With `insideRoots` the repository is inside an agent-writable root, where the location rule's own check of the
    /// operand (round 6f, RB-1 (b)) refuses it as well; without, `--no-deref` alone stops it.
    /// Before: `update-ref refs/heads/chat <new> <old>` followed the planted ref, the old value (the commit both branches
    /// name) matched, and `main` moved to the new commit.
    /// Revert (integration 6): (a) `--no-deref` off in `advanceHead`'s `.branch` list: the `insideRoots: false` case fails;
    /// `true` passes even with (b) off too: the planted ref is HEAD's own branch, refused by the HEAD-target check (6a).
    @Test(arguments: [false, true])
    func aSymbolicBranchPlantedBeforeTheSwapMovesNothingElse(insideRoots: Bool) async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        try PlumbingGit.plain(["checkout", "-q", "-b", "chat"], in: fixture.app)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app)
        try PlumbingGit.write("f.txt", "work\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let gitDirectory = fixture.app + "/.git"
        let trust = insideRoots
            ? HostGitTrustSnapshot(
                recordedCommonDirectories: [gitDirectory], agentWritableRoots: [fixture.scratch],
                exemptCommonDirectories: [])
            : fixture.trust
        let planted = SixFSeen()
        let app = fixture.app
        let outcome: String = await HostGitTrust.$override.withValue(trust) {
            await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
                planted.mark()
                // The branch's loose ref becomes a symbolic ref to `main`, as an agent can write it.
                try? Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: gitDirectory + "/refs/heads/chat"))
            }) {
                do {
                    _ = try await HostGitPlumbingCommit.commit(
                        git: GitRunner(), workTree: app, expecting: .branch("chat"), indexEnvironment: [:],
                        paragraphs: ["work"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                        occasion: .turnEnd)
                    return "committed"
                } catch {
                    return "refused"
                }
            }
        }
        #expect(planted.isSet, "the seam was never reached (\(outcome))")
        #expect(try PlumbingGit.plain(["rev-parse", "refs/heads/main"], in: fixture.app) == main, "main moved (\(outcome))")
    }
}

// MARK: - RB-4: a garbage admin HEAD does not block the listing

@Suite("round 6f: the worktree listing", .hostGitTestTrust, .localGitTransport)
struct HostGitWorktreeListingRoundSixFTests {
    /// A linked worktree whose admin `HEAD` holds garbage is listed by git with its `HEAD` line and neither `branch` nor
    /// `detached` ("holds no branch"). The listing is read, the entry holds no branch, and the main checkout still holds
    /// `main`. Before: `worktreesUnreadable`, which stopped every ship, promotion and relocation of the project for as
    /// long as the entry stood (an agent can plant it in the common directory).
    /// Revert (integration 6): GitPromotionSafety.swift `parseWorktreesZ`, `complete`: the non-bare line back to
    /// `entry.head != nil && (entry.branch != nil) != seen.contains("detached")`.
    @Test func aGarbageAdminHeadDoesNotBlockTheListing() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixF.scratch("garbage-head")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let linked = scratch + "/wt"
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "side", linked, "main"], in: repo.root)
        let admin = try SixF.adminDirectory(ofWorktree: linked)
        try Data("garbage\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))

        let entries = try await GitPromotionSafety.worktrees(in: repo.root, git: GitRunner())
        #expect(entries.count == 2)
        let entry = entries.first { PlumbingGit.canonical($0.path) == PlumbingGit.canonical(linked) }
        #expect(entry != nil)
        #expect(entry?.branch == nil)
        #expect(GitPromotionSafety.holders(of: "refs/heads/main", in: entries).count == 1)

        // The parser itself: the record without a branch is accepted; every other break of the form still refuses.
        let zeros = String(repeating: "0", count: 40)
        let any = String(repeating: "a", count: 40)
        let noBranch = GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0HEAD \(zeros)\0\0".utf8))
        #expect(noBranch?.count == 1)
        #expect(noBranch?.first?.branch == nil)
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0\0".utf8)) == nil, "no HEAD")
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0HEAD x\0\0".utf8)) == nil, "a HEAD that is no id")
        #expect(GitPromotionSafety.parseWorktreesZ(
            Array("worktree /a\0HEAD \(any)\0branch refs/heads/m\0detached\0\0".utf8)) == nil, "branch and detached")
        #expect(GitPromotionSafety.parseWorktreesZ(
            Array("worktree /a\0HEAD \(any)\0branch refs/heads/m\0branch refs/heads/n\0\0".utf8)) == nil, "a repeated attribute")
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0HEAD \(any)\0branch heads/m\0\0".utf8)) == nil, "a branch outside refs/")
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0HEAD \(any)\0branch refs/heads/m".utf8)) == nil, "not ended")
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree a\0HEAD \(any)\0\0".utf8)) == nil, "a path that is not absolute")
    }
}

// MARK: - RB-5: the relocator reads the -z listing

@Suite("round 6f: the relocator", .hostGitTestTrust, .localGitTransport)
struct HostGitRelocatorRoundSixFTests {
    /// A worktree registered at a path that holds a line feed followed by `worktree <victim>` (a folder of the user's,
    /// not a worktree): the line form read the second half as a record of its own, so the victim counted as a linked
    /// worktree (and `verify` accepted it). With `-z` the path stays whole: `linkedWorktrees` lists the forged
    /// registration under its own path and never the victim, and `verify` names the victim as not linked.
    /// Before: `linkedWorktrees` listed the victim and `verify` passed the link check (it then failed in `git status`, a
    /// different error).
    /// Revert (integration 6): ProjectRelocator.swift `linkedWorktrees` and `verify` back to
    /// `git.checked(["worktree", "list", "--porcelain"], …)` and `GitWorktreeManager.parseWorktreeList`.
    @Test func theRelocatorListsWithZ() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixF.scratch("relocator")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let victim = scratch + "/victim"
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        let forged = scratch + "/w\nworktree " + victim
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "side", forged, "main"], in: repo.root)

        let relocator = ProjectRelocator()
        let linked = try await relocator.linkedWorktrees(in: repo.root)
        let canonicalVictim = GitWorktreeManager.canonical(victim)
        #expect(!linked.contains { HostPathBytes.same($0, canonicalVictim) }, "the victim counted as a worktree")
        #expect(linked.count == 1)
        #expect(linked.first?.contains("\nworktree ") == true, "the forged registration is listed whole")

        do {
            try await relocator.verify(newRoot: repo.root, worktreePaths: [victim])
            Issue.record("expected verify to refuse a folder that is not a linked worktree")
        } catch GitError.commandFailed(let command, _, let stderr) {
            #expect(command == "git worktree verify")
            #expect(stderr.hasPrefix("worktree not linked after move"))
        }
    }
}

// MARK: - RC-2 (a): a push writes the chat's own branch

@Suite("round 6f: a push goes to the chat's own branch", .hostGitTestTrust, .localGitTransport)
struct HostGitPushRoundSixFTests {
    /// The repository's config names `main` as the chat branch's upstream (`branch.<chat>.merge=refs/heads/main`), as an
    /// agent can write it: the push writes `refs/heads/<chat>` on the remote and `main` stays; the upstream is re-pointed
    /// at the chat's own branch (`-u`). Before: `remoteBranch = upstream?.branch`, so `HEAD:refs/heads/main` moved the
    /// remote's `main` (here a fast-forward the remote accepted).
    /// Revert (integration 6): WorktreeManager.swift `push`: `let remoteBranch = worktree.branch` back to
    /// `upstream?.branch ?? worktree.branch`, and `if !tracksOwnBranch` back to `if upstream == nil`.
    @Test func aPushGoesToTheChatsOwnBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let remote = try await repo.addBareRemote()
        try PlumbingGit.plain(["push", "-q", "origin", "main"], in: repo.root)
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-f-push")
        try repo.write("feature.txt", "f\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))
        let mainBefore = try PlumbingGit.plain(["rev-parse", "refs/heads/main"], in: remote)
        try PlumbingGit.plain(["config", "branch.\(wt.branch).remote", "origin"], in: repo.root)
        try PlumbingGit.plain(["config", "branch.\(wt.branch).merge", "refs/heads/main"], in: repo.root)

        let outcome = try await manager.push(wt, pin: nil)
        guard case .pushed(_, let branch, let commit) = outcome else {
            Issue.record("expected a push, got \(outcome)")
            return
        }
        #expect(branch == wt.branch)
        #expect(try PlumbingGit.plain(["rev-parse", "refs/heads/main"], in: remote) == mainBefore, "the remote's main moved")
        #expect(try PlumbingGit.plain(["rev-parse", "refs/heads/\(wt.branch)"], in: remote) == commit)
        #expect(try PlumbingGit.plain(["config", "--get", "branch.\(wt.branch).merge"], in: repo.root) == "refs/heads/\(wt.branch)")
    }

    /// An upstream that names another branch says nothing about the chat's own: with the remote's `main` at the chat's
    /// tip (the chat's commit was shipped to `main` and pushed there) and the chat's branch never pushed, the chat has
    /// unpushed work. Before: the comparison was with the upstream's branch (`main`), equal to HEAD, so "nothing to
    /// push".
    /// Revert (integration 6): WorktreeManager.swift `hasUnpushedWork`: the `HostPathBytes.same(upstream.branch,
    /// worktree.branch)` condition dropped.
    @Test func anUpstreamOfAnotherNameSaysNothingAboutTheChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        _ = try await repo.addBareRemote()
        try PlumbingGit.plain(["push", "-q", "origin", "main"], in: repo.root)
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-f-unpushed")
        try repo.write("feature.txt", "f\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))
        try PlumbingGit.plain(["push", "-q", "origin", "\(wt.branch):refs/heads/main"], in: repo.root)
        try PlumbingGit.plain(["config", "branch.\(wt.branch).remote", "origin"], in: repo.root)
        try PlumbingGit.plain(["config", "branch.\(wt.branch).merge", "refs/heads/main"], in: repo.root)
        #expect(try await manager.hasUnpushedWork(wt, pin: nil) == true)
    }
}

// MARK: - S3-3 and S4-5: the worktree folders

@Suite("round 6f: worktree folders", .hostGitTestTrust, .localGitTransport)
struct HostGitWorktreeFoldersRoundSixFTests {
    /// The worktree's folder is swapped for a link to itself (moved aside) after the removal holds it: the registration
    /// still matches (the link leads to the held folder), the removal finds a link where it holds a folder and removes
    /// nothing. The answer is Nucleic's wording, with no Foundation text. Before: `failed to delete '<path>':` and the
    /// error's `localizedDescription`.
    /// Revert (integration 6): WorktreeManager.swift `removeWorktree`: the `catch` that names `ESTALE`/`ENOTDIR` and the
    /// plain `catch` back to one `catch` returning `"fatal: failed to delete '\(path)': \(error.localizedDescription)\n"`.
    @Test func aRemovalFailureNeverShowsFoundationText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-f-removal")
        let swap: @Sendable (String) -> Void = { path in
            guard !FileManager.default.fileExists(atPath: path + ".moved") else { return }
            try? FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".moved")
        }
        let result = try await WorktreeFolders.TestHooks.$afterFolderCheck.withValue(swap) {
            try await WorktreeFolders.removeWorktree(git: repo.git, root: repo.root, path: wt.path)
        }
        #expect(!result.ok)
        #expect(result.stderr == "fatal: '\(wt.path)' was replaced while it was being removed\n")
        #expect(!result.stderr.contains("localized") && !result.stderr.contains("operation"))
        #expect(FileManager.default.fileExists(atPath: wt.path + ".moved/README.md"), "the folder was removed")
    }

    /// Two worktrees made back to back (the checkout runs with `.` as its path, so git names the registrations by itself)
    /// each have their own registration whose back-link names their own folder. Pin: passes before and after.
    @Test func twoWorktreesBackToBackGetTheirOwnEntries() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let first = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-f-one")
        let second = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-f-two")
        let firstAdmin = try SixF.adminDirectory(ofWorktree: first.path)
        let secondAdmin = try SixF.adminDirectory(ofWorktree: second.path)
        #expect(firstAdmin != secondAdmin)
        for (worktree, admin) in [(first, firstAdmin), (second, secondAdmin)] {
            let backLink = try String(contentsOfFile: admin + "/gitdir", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(PlumbingGit.canonical((backLink as NSString).deletingLastPathComponent) == PlumbingGit.canonical(worktree.path))
        }
        let registry = repo.root + "/.git/worktrees"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: registry)) ?? []).count == 2)
        #expect(FileManager.default.fileExists(atPath: first.path + "/README.md"))
        #expect(FileManager.default.fileExists(atPath: second.path + "/README.md"))
    }
}

// MARK: - E(g): the five commit sites write their tree from the checked copy

/// The commit sites that stage on a checked copy of the index and commit the copy's tree.
enum SixFCommitSite: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case finalizeAuto
    case finalizeForShip
    case land
    case recover

    var testDescription: String { rawValue }
}

@Suite("round 6f: the commit tree comes from the copy", .hostGitTestTrust, .localGitTransport)
struct HostGitCommitTreeRoundSixFTests {
    let trunkBranch = "nucleic/trunk"

    /// The REAL index file of the checkout is rewritten (an extra entry, `evil.txt`) at EVERY `write-tree` and
    /// `commit-tree` spawn of the call, whatever number of them the site makes: the commit holds the staged file and not
    /// `evil.txt`. `commitStaged` (the commit of both `finalize` sites) is reached through the first two cases.
    /// Before the copy, or with a site passing the real index: the site's `write-tree` read the real index and
    /// committed `evil.txt`.
    /// Revert per site (integration 6), the one small edit that makes the site read the real index:
    /// - `commitStaged` (fails `finalizeAuto` and `finalizeForShip`): WorktreeManager.swift `commitStaged`'s call of
    ///   `HostGitPlumbingCommit.commit`, `indexEnvironment: env` → `indexEnvironment: [:]`;
    /// - `finalize(.auto)` alone: its `self.commitStaged(… env: env …)` → `env: [:]` (the `write-tree` then reads the real
    ///   index; fails `finalizeAuto` only);
    /// - `finalizeForShip` alone: the same edit in its `self.commitStaged(… env: env …)`;
    /// - `land`: NvrsionTrunk.swift `stageLanding`'s `write-tree`, `env: ["GIT_INDEX_FILE": only]` → `env: [:]`;
    /// - `recover`: NvrsionTrunk.swift `recover`'s `write-tree`, `env: staging` → `env: [:]`.
    @Test(arguments: SixFCommitSite.allCases)
    func theCommitTreeComesFromTheCopy(site: SixFCommitSite) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixF.scratch("copy-tree")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let root = repo.root
        let manager = GitWorktreeManager()
        let project = repo.project()
        let realIndex: String
        let committedRef: String
        let expectedFile: String
        var action: () async throws -> Void = {}

        switch site {
        case .finalizeAuto, .finalizeForShip:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-f-tree-\(site.rawValue.lowercased())")
            try repo.write("work.txt", "w\n", in: wt.path)
            realIndex = try SixF.adminDirectory(ofWorktree: wt.path) + "/index"
            committedRef = "refs/heads/" + wt.branch
            expectedFile = "work.txt"
            if site == .finalizeAuto {
                action = { try await manager.finalize(wt, commit: .auto(message: "work")) }
            } else {
                action = { _ = try await manager.finalizeForShip(wt, against: "main", message: "ship") }
            }

        case .land, .recover:
            let trunk = NvrsionTrunk()
            let trunkPath = project.resolvedTrunkPath
            try await trunk.ensureTrunk(root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
            realIndex = try SixF.adminDirectory(ofWorktree: trunkPath) + "/index"
            committedRef = "refs/heads/" + trunkBranch
            if site == .land {
                try repo.write("a.txt", "a\n", in: trunkPath)
                expectedFile = "a.txt"
                let branch = trunkBranch
                action = {
                    let result = await trunk.land(
                        trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A", trunkBranch: branch)
                    guard case .landed = result else { throw PlumbingGitFailure(description: "expected a landing, got \(result)") }
                }
            } else {
                try repo.write("residue.txt", "r\n", in: trunkPath)
                expectedFile = "residue.txt"
                let branch = trunkBranch
                action = { await trunk.recover(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main") }
            }
        }

        let index = realIndex
        let planter: @Sendable (String) -> Void = { verb in
            guard verb == "write-tree" || verb == "commit-tree" else { return }
            SixF.rewriteIndex(index, repo: root, scratch: scratch)
        }
        try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(planter) {
            try await action()
        }
        let paths = try SixF.treePaths(committedRef, in: root)
        #expect(paths.contains(expectedFile), "\(site.rawValue): the staged file is not in the commit")
        #expect(!paths.contains("evil.txt"), "\(site.rawValue): the commit holds the real index's entry")
    }
}
#endif
