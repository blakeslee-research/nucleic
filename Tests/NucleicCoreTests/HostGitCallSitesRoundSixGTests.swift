// Round 6g, the call sites (writer W4; `.orchestra-notes/h3-6g-plan.md`, section 3, W4): the findings of review RD that sit
// in the porcelain call sites, the relocator, the move's repair and the worktree removal.
//
// - RD6f-4 (H3-D143): after each porcelain merge, fast-forward and rebase the app runs (seven sites), HEAD and the expected
//   branch are read again; a HEAD re-pointed AFTER the pre-check (the agent watches for `index.lock`) is reported (the
//   after-call refusal, M17c's banner `branch-after`, `.needsAttention` in the journal where the operation is journaled),
//   never as success. The tests re-point HEAD through `HostGitPlumbingCommit.testAfterPorcelainHeadCheck`, which fires
//   right after the pre-check passed, so they prove the window is closed, not only that a check exists. The four merge
//   sites run their pre-check inside the checked-index wrapper, under its lock.
// - RD6f-2 (H3-D137 revised): "recorded" is decided after resolving only links above every root, in the APFS fold; a
//   recorded worktree that is a link never lets a planted registration through, and the repair writes nothing there.
// - RD6f-6: the move's removals go through descriptors with an identity check, never by path.
// - RD6f-9 b: a removed worktree whose registration could not be removed says exactly that.
//
// Real git in throwaway repositories; set-up steps that stand for the user's or the agent's own git use plain git
// (`PlumbingGit.plain`, from HostGitPlumbingCommitTests.swift). POSIX and DEBUG only (task-local seams). Each test's comment
// says why it fails on the code before this round and names the revert. Suites that run the app's git carry
// `.hostGitTestTrust` (the process guards, an isolated data root, a home that is not the developer's) and
// `.localGitTransport`; the relocator suite injects its trust snapshot with `HostGitTrust.$override` (and the pending root
// with `HostGitTrust.$pending`), as the round-R7 suites do, and also carries `.hostGitTestTrust` for its data root.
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
private final class SixGSeen: @unchecked Sendable {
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

/// What a site's action ended with.
private enum SixGOutcome: CustomStringConvertible {
    case integrated(IntegrationResult)
    case updated(ParentUpdate)
    case promoted(NvrPromoteResult)
    case threw(any Error)

    /// True for the refusal raised AFTER a porcelain call (round 6g).
    var isAfterCallRefusal: Bool {
        guard case .threw(let error) = self, let refusal = error as? HostGitUnexpectedHead else { return false }
        return refusal.afterCall
    }

    var description: String {
        switch self {
        case .integrated(let result): return "integrated(\(result))"
        case .updated(let update): return "updated(\(update.changedFiles))"
        case .promoted(let result): return "promoted(\(result))"
        case .threw(let error): return "threw(\(type(of: error)))"
        }
    }
}

/// One site's set-up: the action that reaches it, and the git directory whose HEAD the agent re-points (the work tree's
/// own: `<root>/.git` for the main checkout, `<C>/worktrees/<name>` for a linked one), where the wrapper's `index.lock`
/// also lives.
private struct SixGScenario {
    let action: () async -> SixGOutcome
    let gitDirectory: String
}

private enum SixG {
    static let trunkBranch = "nucleic/trunk"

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
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6g-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return PlumbingGit.canonical(raw)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func entries(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// The journal's records of `kind` for the repository at `root`.
    static func records(kind: String, in root: String) async throws -> [GitOperationRecord] {
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        return try journal.entries().compactMap { entry in
            if case .record(let record) = entry, record.kind == kind { return record }
            return nil
        }
    }

    /// The set-up of `site` in `repo` (as round 6f's RB-2 test builds it): `other` is a branch at the very commit the
    /// work tree is on, so git finds nothing amiss when HEAD names it. Nil (after recording an issue) when the set-up's
    /// own landing failed.
    static func scenario(
        _ site: SixFPorcelainSite, repo: GitTestRepo, onSync: SixGSeen
    ) async throws -> SixGScenario? {
        let root = repo.root
        let manager = GitWorktreeManager()
        let project = repo.project()
        switch site {
        case .integrateMerge:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-g-merge")
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            try PlumbingGit.plain(["branch", "other"], in: root)
            return SixGScenario(
                action: {
                    do { return .integrated(try await manager.integrate(wt, in: project, into: "main", strategy: .merge)) }
                    catch { return .threw(error) }
                },
                gitDirectory: root + "/.git")

        case .integrateRebase, .integrateFastForward:
            let slug = site == .integrateRebase ? "six-g-rebase" : "six-g-ff"
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: slug)
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            // `main` moves on, so that the rebase has something to replay.
            try repo.write("m.txt", "m\n")
            try await repo.plain(["add", "m.txt"])
            try await repo.plain(["commit", "-q", "-m", "main moved"])
            let gitDirectory: String
            if site == .integrateRebase {
                // `other` at the chat's tip; the chat's HEAD re-pointed at it after the check: the rebase rewrites `other`.
                try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
                gitDirectory = try adminDirectory(ofWorktree: wt.path)
            } else {
                // `other` at `main`; the target checkout's HEAD re-pointed at it after the check: the fast-forward moves
                // `other`.
                try PlumbingGit.plain(["branch", "other", "main"], in: root)
                gitDirectory = root + "/.git"
            }
            return SixGScenario(
                action: {
                    do { return .integrated(try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)) }
                    catch { return .threw(error) }
                },
                gitDirectory: gitDirectory)

        case .resyncBranch:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-g-resync")
            try repo.write("feature.txt", "f\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "feature"))
            // After the ship `main` holds a merge commit the chat's branch is behind; `other` at the chat's tip, the chat's
            // HEAD re-pointed at it after the check: the resync merge fast-forwards `other`.
            try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
            let gitDirectory = try adminDirectory(ofWorktree: wt.path)
            return SixGScenario(
                action: {
                    do {
                        return .integrated(try await manager.integrate(
                            wt, in: project, into: "main", strategy: .merge, onSync: { onSync.mark() }))
                    } catch { return .threw(error) }
                },
                gitDirectory: gitDirectory)

        case .updateFromParent:
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-g-update")
            try repo.write("m.txt", "m\n")
            try await repo.plain(["add", "m.txt"])
            try await repo.plain(["commit", "-q", "-m", "main moved"])
            try PlumbingGit.plain(["branch", "other", wt.branch], in: root)
            let gitDirectory = try adminDirectory(ofWorktree: wt.path)
            return SixGScenario(
                action: {
                    do { return .updated(try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["m.txt"])) }
                    catch { return .threw(error) }
                },
                gitDirectory: gitDirectory)

        case .resyncTrunk, .publish:
            let trunk = NvrsionTrunk()
            let trunkPath = project.resolvedTrunkPath
            try await trunk.ensureTrunk(root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
            try repo.write("a.txt", "a\n", in: trunkPath)
            let landed = await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
            guard case .landed = landed else {
                Issue.record("expected a landing, got \(landed)")
                return nil
            }
            let gitDirectory: String
            if site == .resyncTrunk {
                // `other` at the trunk's tip; the trunk's HEAD re-pointed at it after the check: the resync merges into
                // `other`.
                try PlumbingGit.plain(["branch", "other", trunkBranch], in: root)
                gitDirectory = try adminDirectory(ofWorktree: trunkPath)
            } else {
                // `other` at `main`; the checkout that holds `main` re-pointed at it after the check: the fast-forward
                // moves `other`.
                try PlumbingGit.plain(["branch", "other", "main"], in: root)
                gitDirectory = root + "/.git"
            }
            let branch = trunkBranch
            return SixGScenario(
                action: {
                    .promoted(await trunk.promote(
                        root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p"))
                },
                gitDirectory: gitDirectory)
        }
    }
}

// MARK: - RD6f-4: the check after each porcelain call

@Suite("round 6g: a HEAD re-pointed after the pre-check is reported", .hostGitTestTrust, .localGitTransport)
struct HostGitPorcelainOutcomeRoundSixGTests {
    /// At each site HEAD is re-pointed at ANOTHER branch (`other`, at the very commit the work tree is on) right AFTER the
    /// pre-check passed (`testAfterPorcelainHeadCheck`), in the window the agent can hit by watching for `index.lock`. git
    /// then moves `other`. The app must not report success: the after-call refusal (`HostGitUnexpectedHead.afterCall`) is
    /// thrown or recorded, M17c's banner (`branch-after`) is posted, and the journal says `.needsAttention` with the app's
    /// fixed reason where the operation is journaled (`integrate`, the promotion's publication). The resync steps are
    /// best-effort: the ship (or promotion) itself still stands, with one log line and the banner in both. Round 6h
    /// (Z6g-11, H3-D162): the resync of the branch no longer records attention in the ship's journal (its record runs to
    /// its end, so set-aside changes are restored); (Z6g-19) the publication's refusal is `journaled`.
    /// Before (round 6f): nothing was checked after the call; `integrate` reported `.clean` with `rev-parse HEAD` (the
    /// commit on `other`), the promotion reported `.promoted`, the resyncs and the update passed silently.
    /// Revert per site (integration 6b; the test fails for that site):
    /// - `integrate.merge`: WorktreeManager.swift `integrate`, the `.merge` arm's `landed = try await checkedOutcome(…)`
    ///   → `landed = try await git.checked(["rev-parse", "HEAD"], in: mergeDir)`;
    /// - `integrate.rebase`: comment out the `.rebase` arm's `_ = try await checkedOutcome(in: worktree.path, …)`;
    /// - `integrate.fastForward`: the `.rebase` arm's `landed = try await checkedOutcome(in: mergeDir, …)` → `rev-parse
    ///   HEAD` as above;
    /// - `resyncBranch`: its `requireExpectedOutcome(…)` → `git.checked(["rev-parse", "HEAD"], in: worktree.path)`;
    /// - `updateFromParent`: comment out `_ = try await HostGitPlumbingCommit.requireExpectedOutcome(…)`;
    /// - `resyncTrunk` (NvrsionTrunk.swift): comment out `_ = try await HostGitPlumbingCommit.requireExpectedOutcome(…)`;
    /// - `publish` (GitPromotionSafety.swift): comment out `_ = try await HostGitPlumbingCommit.requireExpectedOutcome(…)`.
    @Test(arguments: SixFPorcelainSite.allCases)
    func aHeadRepointedAfterTheCheckIsReported(site: SixFPorcelainSite) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let synced = SixGSeen()
        guard let scenario = try await SixG.scenario(site, repo: repo, onSync: synced) else { return }
        let seen = SixGSeen()
        let siteName = site.rawValue
        let gitDirectory = scenario.gitDirectory
        let hook: @Sendable (String, String) -> Void = { reached, _ in
            guard reached == siteName else { return }
            seen.mark()
            SixG.repoint(gitDirectory, to: "refs/heads/other")
        }
        let capture = HostGitLogCapture()
        let outcome = await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
                await scenario.action()
            }
        }
        #expect(seen.isSet, "the site \(site.rawValue) was never reached")
        #expect(capture.notices.contains {
            $0.kind == .operationInProgress && $0.verb == HostGitUnexpectedHead.afterCallNoticeVerb
        }, "no branch-after banner at \(site.rawValue): \(outcome)")

        switch site {
        case .integrateMerge, .integrateRebase, .integrateFastForward:
            #expect(outcome.isAfterCallRefusal, "\(site.rawValue): \(outcome)")
            let records = try await SixG.records(kind: GitOperationRecord.integrateKind, in: repo.root)
            #expect(records.contains {
                $0.phase == .needsAttention && $0.attention?.reason == HostGitUnexpectedHead.attentionReason
            }, "\(site.rawValue): \(records.map(\.phase))")

        case .resyncBranch:
            // The ship landed; the resync's outcome is the banner (asserted above) and one log line. Round 6h (Z6g-11,
            // H3-D162; class T, was: an integrate record left `.needsAttention` with the attention reason): the resync
            // records nothing in the ship's journal, so the record runs to its end (`.completed`, removed). This fixture
            // sets nothing aside (the target checkout is clean); that the set-aside changes ARE restored after such a
            // refusal is proven by `HostGitCallSitesRoundSixHTests.aResyncRefusalStillRestoresTheSetAsideChanges`.
            guard case .integrated(.clean) = outcome else {
                Issue.record("expected the ship to stand, got \(outcome)")
                return
            }
            #expect(!synced.isSet, "the resync was reported as having advanced the chat's branch")
            let records = try await SixG.records(kind: GitOperationRecord.integrateKind, in: repo.root)
            #expect(!records.contains { $0.phase == .needsAttention }, "resyncBranch: \(records.map(\.phase))")
            #expect(records.isEmpty, "resyncBranch: the ship's record did not complete: \(records.map(\.phase))")

        case .updateFromParent:
            #expect(outcome.isAfterCallRefusal, "updateFromParent: \(outcome)")

        case .resyncTrunk:
            // The promotion is published and concluded; the resync's outcome is the banner and one log line.
            guard case .promoted(.promoted) = outcome else {
                Issue.record("expected the promotion to stand, got \(outcome)")
                return
            }

        case .publish:
            guard case .promoted(.failed(let why)) = outcome else {
                Issue.record("expected the publication to fail, got \(outcome)")
                return
            }
            // The text the promotion reports is the unexpected-head refusal in its after-call form (M17c), for the checkout
            // git lists as holding `main`. Round 6h (Z6g-19; class T, was: without `journaled`): the publication is
            // journaled, so M17c says it stays in the recovery list; HEAD named `other`, so the cause is HEAD (not
            // `branchMoved`).
            let expected = HostGitUnexpectedHead(
                expected: .branch("main"), found: "refs/heads/other", occasion: .promote,
                workTree: PlumbingGit.canonical(repo.root), afterCall: true, journaled: true)
            #expect(why == expected.description)
            // The record stays (round 6g: `finish()` does not conclude a `.needsAttention` record) with the app's reason,
            // and the recovery list lists it.
            let records = try await SixG.records(kind: GitOperationRecord.promoteKind, in: repo.root)
            let kept = records.first {
                $0.phase == .needsAttention && $0.attention?.reason == HostGitUnexpectedHead.attentionReason
            }
            #expect(kept != nil, "publish: \(records.map(\.phase)) \(records.map { $0.attention?.reason ?? "-" })")
            if let kept {
                let scanned = await GitRecoveryScanner.scan(repositories: [repo.root], git: GitRunner())
                #expect(scanned.items.contains { $0.id == kept.operationID }, "the recovery list does not list it")
            }
        }
    }

    /// The control of the `finish()` guard: an ordinary publication (no seam) still ends with its record concluded and
    /// removed, and reports `.promoted`. Pins that the guard only keeps `.needsAttention` records.
    @Test func anOrdinaryPublicationIsConcludedAndRemoved() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let synced = SixGSeen()
        guard let scenario = try await SixG.scenario(.publish, repo: repo, onSync: synced) else { return }
        let outcome = await scenario.action()
        guard case .promoted(.promoted) = outcome else {
            Issue.record("expected a promotion, got \(outcome)")
            return
        }
        #expect(try await SixG.records(kind: GitOperationRecord.promoteKind, in: repo.root).isEmpty)
    }

    /// The four merge sites that run in a checked-index wrapper read HEAD INSIDE it, after `<GIT_DIR>/index.lock` is held:
    /// the round-6f seam in front of the check (`testBeforePorcelainHeadCheck`) sees the lock. Before (round 6f): the check
    /// ran before the wrapper, so the whole set-up (probe, profile, copy, lock) was a window after it.
    /// Revert (integration 6b): at one site remove the `check:` argument and restore the round-6f lines in front of the
    /// call (`porcelainSiteReached`, `requireExpectedHead`): that site fails.
    @Test(arguments: [SixFPorcelainSite.integrateMerge, .resyncBranch, .updateFromParent, .resyncTrunk])
    func thePreCheckRunsUnderTheIndexLock(site: SixFPorcelainSite) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let synced = SixGSeen()
        guard let scenario = try await SixG.scenario(site, repo: repo, onSync: synced) else { return }
        let seen = SixGSeen()
        let locked = SixGSeen()
        let siteName = site.rawValue
        let lockPath = scenario.gitDirectory + "/index.lock"
        let hook: @Sendable (String, String) -> Void = { reached, _ in
            guard reached == siteName else { return }
            seen.mark()
            if SixG.exists(lockPath) { locked.mark() }
        }
        let outcome = await HostGitPlumbingCommit.$testBeforePorcelainHeadCheck.withValue(hook) {
            await scenario.action()
        }
        #expect(seen.isSet, "the site \(site.rawValue) was never reached: \(outcome)")
        #expect(locked.isSet, "the pre-check at \(site.rawValue) ran without the index lock held")
    }
}

// MARK: - RD6f-2, RD6f-6: the relocator

/// A repository `Q/r` (one empty commit on `main`) inside the agent-writable root `Q` = `<scratch>/q`, and a folder of the
/// user's at `<scratch>/outside`, outside every root. Every path is canonical.
private struct SixGMoveFixture {
    let scratch: String
    let root: String
    let work: String
    let outside: String

    var common: String { work + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }

    init(repository: Bool) throws {
        scratch = try SixG.scratch("move")
        root = scratch + "/q"
        work = root + "/r"
        outside = scratch + "/outside"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            if repository {
                try PlumbingGit.plain(["init", "-q", "-b", "main", work], in: work)
                try PlumbingGit.plain(["config", "user.name", "Nucleic Test"], in: work)
                try PlumbingGit.plain(["config", "user.email", "test@nucleic.invalid"], in: work)
                try PlumbingGit.plain(["config", "commit.gpgsign", "false"], in: work)
                try PlumbingGit.plain(["commit", "-q", "--allow-empty", "-m", "initial"], in: work)
            }
        } catch {
            try? FileManager.default.removeItem(atPath: scratch)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trusted<T>(_ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    func inPendingScope<T>(_ newRoot: String, _ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) {
            try await HostGitTrust.$pending.withValue(newRoot) { try await body() }
        }
    }

    func folder(_ path: String, holding file: String? = nil) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        if let file { try Data("kept\n".utf8).write(to: URL(fileURLWithPath: path + "/" + file)) }
    }
}

@Suite("round 6g: the move's recorded worktrees, repair and removals", .hostGitTestTrust, .localGitTransport)
struct HostGitRelocatorRoundSixGTests {
    /// A recorded path matches git's listing of the same folder across spellings: the decomposed form git records for a
    /// descriptor-made worktree against the precomposed form a session records, and (where `/var` is a link, as on macOS)
    /// `/var/…` against `/private/var/…`. A recorded path that is a link below a root never matches the folder it points
    /// to. Paths come back as recorded.
    /// Before: the stub returned nothing; the round-6f filter compared through every link (`resolvingSymlinksInPath`).
    /// Revert (integration 6b): `ProjectRelocator.recordedAndListed` comparing raw bytes
    /// (`Set(listed.map(HostPathBytes.PathKey.init))` and `recorded.filter { set.contains(PathKey($0)) }`): the spelling
    /// cases fail; back to the canonical comparison: the link case fails.
    @Test func aRecordedPathMatchesItsListingAcrossSpellings() throws {
        let fixture = try SixGMoveFixture(repository: false)
        defer { fixture.remove() }
        let trust = fixture.trust

        // Precomposed record, decomposed listing.
        let composed = fixture.outside + "/caf\u{E9}"
        try fixture.folder(composed)
        let decomposed = fixture.outside + "/cafe\u{301}"
        #expect(ProjectRelocator.recordedAndListed(recorded: [composed], listed: [decomposed], trust: trust) == [composed])

        // A recorded worktree that is a link below the root `Q` to a folder of the user's: never "recorded and listed".
        let user = fixture.outside + "/user"
        try fixture.folder(user, holding: "notes.txt")
        let linked = fixture.root + "/wt"
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: user)
        #expect(ProjectRelocator.recordedAndListed(recorded: [linked], listed: [user], trust: trust).isEmpty)

        // `/var/…` against `/private/var/…`, where the temporary folder's spelling goes through a link above every root.
        let rawTemporary = FileManager.default.temporaryDirectory.appendingPathComponent("h-6g-var-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: rawTemporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: rawTemporary) }
        let resolved = PlumbingGit.canonical(rawTemporary)
        if !HostPathBytes.same(resolved, rawTemporary) {
            #expect(ProjectRelocator.recordedAndListed(
                recorded: [rawTemporary], listed: [resolved], trust: trust) == [rawTemporary])
        }
    }

    /// The 6f-RD scenario at the relocator: the chat's worktree folder is swapped for a link to a user folder `X` outside
    /// every root, and an admin entry naming `X/.git` is planted. Driven as the move drives it (git's listing, the
    /// recorded filter, the rewrite, the repair in the pending scope), nothing is written into `X`, while an honest
    /// recorded worktree beside it is repaired.
    /// Before (round 6f): the filter compared canonical forms, so the link's target `X` counted as recorded, the rewrite
    /// left it as is (outside the tree), and the repair wrote `X/.git` naming the planted entry.
    /// Revert (integration 6b): `recordedAndListed` back to the canonical comparison
    /// (`GitWorktreeManager.canonical` on both sides, returning the canonical path): `X/.git` appears.
    @Test func theRepairWritesOnlyIntoTheRecordedFolder() async throws {
        let fixture = try SixGMoveFixture(repository: true)
        defer { fixture.remove() }
        let kept = fixture.work + "/.nucleic/worktrees/kept"
        let chat = fixture.work + "/.nucleic/worktrees/chat"
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "six-g/kept", kept], in: fixture.work)
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "six-g/chat", chat], in: fixture.work)
        // The agent: the chat folder moved aside, a link to the user's folder in its place, and a planted registration.
        let user = fixture.outside + "/user"
        try fixture.folder(user, holding: "notes.txt")
        try FileManager.default.moveItem(atPath: chat, toPath: chat + "-aside")
        try FileManager.default.createSymbolicLink(atPath: chat, withDestinationPath: user)
        let planted = fixture.common + "/worktrees/planted"
        try fixture.folder(planted)
        try Data("\(user)/.git\n".utf8).write(to: URL(fileURLWithPath: planted + "/gitdir"))
        try Data("../..\n".utf8).write(to: URL(fileURLWithPath: planted + "/commondir"))
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: planted + "/HEAD"))

        let relocator = ProjectRelocator()
        let listed = try await fixture.trusted { try await relocator.linkedWorktrees(in: fixture.work) }
        let repaired = ProjectRelocator.recordedAndListed(recorded: [chat, kept], listed: listed, trust: fixture.trust)
        #expect(repaired == [kept])

        let moved = fixture.root + "/moved/r"
        try FileManager.default.createDirectory(atPath: fixture.root + "/moved", withIntermediateDirectories: true)
        try relocator.copyTree(from: fixture.work, to: moved)
        let newPaths = repaired.map { ProjectRelocator.rewrite(path: $0, oldRoot: fixture.work, newRoot: moved) }
        try await fixture.inPendingScope(moved) {
            try await relocator.repairGit(newRoot: moved, worktreePaths: newPaths)
        }

        #expect(!SixG.exists(user + "/.git"), "the repair wrote into the user's folder")
        #expect(SixG.entries(user) == ["notes.txt"])
        let newKept = moved + "/.nucleic/worktrees/kept"
        #expect(SixG.read(newKept + "/.git") == "gitdir: \(moved)/.git/worktrees/kept\n")
        #expect(SixG.read(moved + "/.git/worktrees/kept/gitdir") == "\(newKept)/.git\n")
    }

    /// The move's removal goes only while the folder is the one whose identity was taken: an unchanged folder is removed;
    /// a folder swapped in at the name after the identity was taken is kept with its content (and so is the original,
    /// renamed away).
    /// Before (round 6f): `ProjectRelocator.remove(_:)` was `FileManager.removeItem` by path: the swapped-in folder went.
    /// Revert (integration 6b): `remove(_:expected:)`'s POSIX body → `try FileManager.default.removeItem(atPath: path)`.
    @Test func aRemovalKeepsAFolderSwappedAfterItsIdentityWasTaken() async throws {
        let fixture = try SixGMoveFixture(repository: false)
        defer { fixture.remove() }
        try await fixture.trusted {
            // The honest case.
            let plain = fixture.root + "/copy"
            try fixture.folder(plain + "/deep", holding: "a.txt")
            let plainIdentity = try #require(ProjectRelocator.folderIdentity(plain))
            try ProjectRelocator().remove(plain, expected: plainIdentity)
            #expect(!SixG.exists(plain))

            // The swap.
            let target = fixture.root + "/original"
            try fixture.folder(target, holding: "a.txt")
            let identity = try #require(ProjectRelocator.folderIdentity(target))
            try FileManager.default.moveItem(atPath: target, toPath: target + "-renamed")
            try fixture.folder(target, holding: "victim.txt")
            #expect(throws: (any Error).self) { try ProjectRelocator().remove(target, expected: identity) }
            #expect(SixG.entries(target) == ["victim.txt"])
            #expect(SixG.entries(target + "-renamed") == ["a.txt"])
        }
    }

    /// A removal whose parent was swapped for a link below a root (another project's agent, during the copy) follows no
    /// link: the folder of the same name behind the link, outside every root, keeps its content.
    /// Before (round 6f): `removeItem("<Q>/outer/sub/inner")` went through the link and deleted the user's folder.
    /// Revert (integration 6b): as for the test above (`FileManager.removeItem` by path).
    @Test func aRemovalNeverFollowsALinkedParent() async throws {
        let fixture = try SixGMoveFixture(repository: false)
        defer { fixture.remove() }
        try await fixture.trusted {
            let sub = fixture.root + "/outer/sub"
            let inner = sub + "/inner"
            try fixture.folder(inner, holding: "a.txt")
            let identity = try #require(ProjectRelocator.folderIdentity(inner))
            let projects = fixture.outside + "/projects"
            try fixture.folder(projects + "/inner", holding: "victim.txt")
            try FileManager.default.moveItem(atPath: sub, toPath: sub + "-aside")
            try FileManager.default.createSymbolicLink(atPath: sub, withDestinationPath: projects)
            #expect(throws: (any Error).self) { try ProjectRelocator().remove(inner, expected: identity) }
            #expect(SixG.entries(projects + "/inner") == ["victim.txt"])
            #expect(SixG.entries(sub + "-aside/inner") == ["a.txt"])
            // With its parent a link below the root, the path has no folder identity either.
            #expect(ProjectRelocator.folderIdentity(inner) == nil)
        }
    }
}

// MARK: - RD6f-9 b: a registration that cannot be removed

@Suite("round 6g: the worktree removal's wording", .hostGitTestTrust, .localGitTransport)
struct HostGitWorktreeRemovalRoundSixGTests {
    /// The worktree's folder is removed, but its registration under `<C>/worktrees` cannot be (that folder made read-only):
    /// the answer says exactly that, in its own stderr line, never that the folder was "replaced".
    /// Before (round 6f): one `catch` covered both removals, so the registration's failure was reported as the folder's
    /// ("replaced" for ESTALE/ENOTDIR, else "could not be removed completely").
    /// Revert (integration 6b): WorktreeManager.swift `WorktreeFolders.removeWorktree`, the two `do` blocks merged back
    /// into one.
    /// Round 6h (review Z, Z-T4): as the superuser (a root container) the permission bits stop nothing, so the
    /// expectations are recorded as a known issue instead of the test returning early and passing silently.
    @Test func aRegistrationThatCannotBeRemovedIsSaidSo() async throws {
        if geteuid() == 0 {
            await withKnownIssue("root removes it") { try await registrationThatCannotBeRemoved() }
        } else {
            try await registrationThatCannotBeRemoved()
        }
    }

    private func registrationThatCannotBeRemoved() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let path = repo.container + "/wts/chat"
        try FileManager.default.createDirectory(atPath: repo.container + "/wts", withIntermediateDirectories: true)
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "six-g/chat", path], in: repo.root)
        let registrations = repo.root + "/.git/worktrees"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: registrations)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: registrations) }

        let result = try await WorktreeFolders.removeWorktree(git: GitRunner(), root: repo.root, path: path)

        #expect(result.status == 128)
        #expect(result.stderr
            == "fatal: '\(path)' was removed, but its registration in the repository couldn't be removed\n")
        #expect(!SixG.exists(path), "the folder itself should be gone")
    }
}
#endif
