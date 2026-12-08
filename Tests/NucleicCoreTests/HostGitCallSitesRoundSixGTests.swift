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

#endif
