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

    /// Outside every root, a project made with `git init --separate-git-dir` (and a submodule-style relative pointer)
    /// resolves as git uses it: the target is the git directory and the common directory. Before this round:
    /// `pointerMismatch` (the target is not `<C>/worktrees/<name>`).
    @Test func separateGitDirectoryOutsideEveryRootResolves() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let project = scratch.path("mine/proj")
        let gitDirectory = scratch.path("mine/proj.git")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try SixDGit.run(["init", "-q", "-b", "main", "--separate-git-dir", gitDirectory, project], in: project)
        try SixDGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: project)
        let elsewhere = try scratch.directory("agent")
        let trust = sixDTrust(recorded: [project + "/.git"], roots: [elsewhere])
        let expected = HostGitLocation(
            workTree: project, gitDirectory: gitDirectory, commonDirectory: gitDirectory, isLinkedWorktree: false)
        #expect(sixDResolve(project, trust) == .success(expected))
        #expect(HostGitLocationResolver.checkWorkTree(project, trust: trust) == .success(expected))
        #expect(HostGitLocationResolver.identity(of: expected) != nil)

        // A relative pointer, as a submodule checkout has (`gitdir: ../.git/modules/x`).
        try sixDWrite("gitdir: ../proj.git\n", to: project + "/.git")
        #expect(sixDResolve(project, trust) == .success(expected))
        // A target that is no git directory: no repository; one that is a linked worktree's admin elsewhere: as before.
        try sixDWrite("gitdir: ../nothing\n", to: project + "/.git")
        #expect(sixDResolve(project, trust) == .failure(.noRepository))
    }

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

    /// More entries in `objects/pack` than `packFolderEntryLimit` is `tooManyPacks` (M25: `git repack -a -d`), was
    /// `linkBelowRoot`; exactly the limit passes. The resolver's bound is the constant the text quotes.
    @Test func packFolderOverTheBoundIsTooManyPacks() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let layout = try SixDLayout(scratch)
        let pack = layout.common + "/objects/pack"
        try FileManager.default.createDirectory(atPath: pack, withIntermediateDirectories: true)
        let limit = HostGitLocationRefusal.packFolderEntryLimit
        for index in 0..<limit { #expect(close(open(pack + "/p\(index).keep", O_CREAT | O_WRONLY, 0o644)) == 0) }
        #expect(sixDResolve(layout.repo, layout.trust) == .success(layout.main), "exactly the limit")
        #expect(close(open(pack + "/one-more.keep", O_CREAT | O_WRONLY, 0o644)) == 0)
        #expect(sixDResolve(layout.repo, layout.trust) == .failure(.tooManyPacks))
        #expect(HostGitLocationRefusal.refEntryLimit == 50_000)
    }

    // MARK: Item 4: the autostash files

    /// `MERGE_AUTOSTASH` and `rebase-merge/autostash`, `rebase-apply/autostash` are names git writes and reads: absent or
    /// regular files. A FIFO at `MERGE_AUTOSTASH`, a link at `rebase-merge/autostash`, or `rebase-apply` as a file refuse
    /// (`linkBelowRoot`); an honest regular file passes. Before this round all three passed (the names were unknown and
    /// the rebase folders were not looked into).
    @Test func autostashFilesAreKnownNames() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let layout = try SixDLayout(scratch)
        let git = layout.common
        try sixDWrite("0123456789abcdef0123456789abcdef01234567\n", to: git + "/MERGE_AUTOSTASH")
        #expect(sixDResolve(layout.repo, layout.trust) == .success(layout.main), "a regular file")
        try FileManager.default.removeItem(atPath: git + "/MERGE_AUTOSTASH")
        #expect(mkfifo(git + "/MERGE_AUTOSTASH", 0o600) == 0)
        #expect(sixDResolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "a FIFO")
        try FileManager.default.removeItem(atPath: git + "/MERGE_AUTOSTASH")

        try FileManager.default.createDirectory(atPath: git + "/rebase-merge", withIntermediateDirectories: true)
        let outside = scratch.path("outside-file")
        try sixDWrite("x\n", to: outside)
        try FileManager.default.createSymbolicLink(atPath: git + "/rebase-merge/autostash", withDestinationPath: outside)
        #expect(sixDResolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "a link at rebase-merge/autostash")
        try FileManager.default.removeItem(atPath: git + "/rebase-merge")

        try sixDWrite("x\n", to: git + "/rebase-apply")
        #expect(sixDResolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "rebase-apply a file")
        #expect(HostGitLocationResolver.autostashFileNames.contains("MERGE_AUTOSTASH"))
    }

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

    /// The checked-out branch `refs/heads/a/\u{301}b`: `a` is a component of its own (cut at 0x2F), so a link at
    /// `refs/heads/a` is found. Before this round a `Character` split merged `a/\u{301}b` into one name and checked only
    /// the final path, through the link.
    @Test func branchComponentStartingWithAMarkIsChecked() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let layout = try SixDLayout(scratch)
        let elsewhere = try scratch.directory("elsewhere")
        try FileManager.default.createSymbolicLink(
            atPath: layout.common + "/refs/heads/a", withDestinationPath: elsewhere)
        try sixDWrite("ref: refs/heads/a/\u{301}b\n", to: layout.common + "/HEAD")
        #expect(sixDResolve(layout.repo, layout.trust) == .failure(.linkBelowRoot))
    }

    /// Review 10 S2-5: a root whose name ends in a prepended mark (U+0600) and a link directly below it. The walk takes
    /// `proj\u{600}` and `l` as two components and refuses the link; before this round they merged into one cluster, the
    /// "below the root" test ran on the folder above the root, and the link was followed. `linkFreePath`'s contract.
    @Test func linkBelowAPrependEndedRootIsNotFollowed() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("proj\u{600}")
        let elsewhere = try scratch.directory("elsewhere/x")
        try FileManager.default.createSymbolicLink(atPath: root + "/l", withDestinationPath: scratch.path("elsewhere"))
        let trust = sixDTrust(recorded: [], roots: [root])
        #expect(HostGitLocationResolver.linkFreePath(root + "/l/x", trust: trust) == nil)
        // Above the root a link is followed, and a missing tail outside every root is kept as written.
        #expect(HostGitLocationResolver.linkFreePath(elsewhere + "/missing", trust: trust) == elsewhere + "/missing")
        // Below the root a missing component refuses.
        #expect(HostGitLocationResolver.linkFreePath(root + "/missing", trust: trust) == nil)
        // A `..` above `/` is refused (the old normaliser clamped it).
        #expect(HostGitLocationResolver.linkFreePath("/../" + root, trust: trust) == nil)
    }

    /// The trust snapshot's containment and fold (review 10 S1-2, S2-7): a name below a root that starts with a
    /// combining mark is inside it (by bytes; `hasPrefix` said outside); a root in the precomposed spelling holds a path in
    /// the decomposed one (the APFS fold, applied to both sides: one folder on a default macOS volume); `ſ` folds to `s`
    /// (`lowercased()` missed it). The exemption is compared by bytes (plain equality is right there: it names one recorded
    /// folder exactly; `Set.contains` took the other normal form for it). Fails before: the first, third and fourth.
    @Test func snapshotComparesByBytesAndFoldsLikeAPFS() {
        let trust = sixDTrust(recorded: [], roots: ["/x/caf\u{E9}", "/x/projects"], exempt: ["/y/caf\u{E9}/.git"])
        #expect(trust.isInsideAgentWritableRoot("/x/caf\u{E9}/\u{36F}evil"))
        #expect(trust.isInsideAgentWritableRoot("/x/cafe\u{301}/a"))
        #expect(trust.isInsideAgentWritableRoot("/x/project\u{17F}/a"))
        #expect(!trust.keepsRepositoryPrograms(commonDirectory: "/y/cafe\u{301}/.git"))
        #expect(trust.keepsRepositoryPrograms(commonDirectory: "/y/caf\u{E9}/.git"))
        #expect(!trust.isInsideAgentWritableRoot("/x/caf\u{E9}x/a"))
    }

    // MARK: Item 7: the quarantine's keys

    /// The identity key only on APFS or HFS (`statfs`), by volume id and inode: a repository on a volume of another type
    /// (here the type `statfs` reports is replaced by `exfat`) is not found by its identity after a rename; the path keys
    /// still find it at its path. The folded key takes `ſ` for `s`. Before this round the identity counted on every Darwin
    /// volume and the fold missed `ſ`.
    @Test func quarantineIdentityOnlyOnAPFSOrHFS() throws {
        #expect(HostGitQuarantineVolumeKey.keepsIdentities(typeName: "apfs"))
        #expect(HostGitQuarantineVolumeKey.keepsIdentities(typeName: "hfs"))
        for other in ["exfat", "msdos", "smbfs", "nfs", "APFS", "apfs\u{301}"] {
            #expect(!HostGitQuarantineVolumeKey.keepsIdentities(typeName: other), "\(other)")
        }
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let common = try scratch.directory("Projects/r/.git")
        let key = "q6d-" + UUID().uuidString
        HostGitQuarantine.$testVolumeTypeName.withValue("exfat") {
            #expect(HostGitQuarantine.identity(ofCommonDirectory: common).flatMap {
                HostGitQuarantine.volumeKey($0, at: common)
            } == nil)
            HostGitQuarantine.add(repositoryHash: key, commonDirectory: common)
        }
        #expect(HostGitQuarantine.contains(repositoryHash: "other-" + key, commonDirectory: common), "path key")
        #expect(!HostGitQuarantine.contains(
            repositoryHash: "other-" + key, commonDirectory: scratch.path("Projectz/r/.git")), "another folder")
        #expect(HostGitQuarantine.contains(
            repositoryHash: "other-" + key, commonDirectory: scratch.path("project\u{17F}/r/.git")), "the fold takes ſ")
        // Renamed: on a non-APFS volume no identity was recorded, so only an APFS/HFS run could find it again.
        let renamed = scratch.path("Renamed/r/.git")
        try FileManager.default.moveItem(atPath: scratch.path("Projects"), toPath: scratch.path("Renamed"))
        #expect(!HostGitQuarantine.contains(repositoryHash: "other-" + key, commonDirectory: renamed))
    }

    // MARK: Item 11: descriptor files

    /// `openDirectory(named:)` takes one component by bytes: `l/\u{301}x` holds the byte `/` and is refused, never
    /// opened through a link `l`. Before this round `String.contains("/")` answered false and `openat` followed `l`.
    @Test func componentCheckIsByBytes() throws {
        let scratch = try SixDScratch()
        defer { scratch.remove() }
        let folder = try scratch.directory("folder")
        try scratch.directory("elsewhere/\u{301}x")
        try FileManager.default.createSymbolicLink(atPath: folder + "/l", withDestinationPath: scratch.path("elsewhere"))
        let handle = try HostGitDescriptorFiles.openDirectory(folder, expected: nil)
        defer { HostGitDescriptorFiles.close(handle) }
        #expect(throws: SessionFileOpen.Failure.self) {
            let opened = try HostGitDescriptorFiles.openDirectory(named: "l/\u{301}x", in: handle)
            HostGitDescriptorFiles.close(opened)
        }
        for name in ["", ".", "..", "a/b", "a\u{0}b"] {
            #expect(throws: SessionFileOpen.Failure.self, "\(name)") {
                _ = try HostGitDescriptorFiles.readRegularFile(named: name, in: handle, limit: 16)
            }
        }
    }

    // MARK: Item 12: the user-program snapshot's names

    /// `credential.<url>.helper` whose subsection starts with a combining mark is still a helper (the kind test is by
    /// bytes; `hasPrefix("credential.")` compared clusters and the dot merged with the mark, so the user's helper was
    /// dropped), and `credential.helper` itself still is. Pure.
    @Test func helperKindIsDecidedByBytes() {
        let location = HostGitLocation(
            workTree: "/w/r", gitDirectory: "/w/r/.git", commonDirectory: "/w/r/.git", isLinkedWorktree: false)
        let trust = sixDTrust(recorded: [], roots: [])
        let output = "global\u{0}file:/h/.gitconfig\u{0}credential.\u{301}x.helper\nstore\u{0}"
            + "global\u{0}file:/h/.gitconfig\u{0}credential.helper\ncache\u{0}"
        let programs = HostGitUserProgramCache.parse(zOutput: output, location: location, trust: trust)
        #expect(programs.credentialHelpers.count == 2)
    }

    // MARK: Item 12: the gitdir pointer parser

    /// `GitDirResolver.parseGitdirPointer` cuts by bytes: `a/\u{301}b/..` pops `\u{301}b`, not `a/\u{301}b` (a
    /// `Character`-level standardiser on Linux lost a level), and a pointer that climbs above `/` is refused.
    @Test func gitdirPointerIsStandardisedByBytes() {
        #expect(GitDirResolver.parseGitdirPointer("gitdir: /r/a/\u{301}b/../c\n", relativeTo: "/x") == "/r/a/c")
        #expect(GitDirResolver.parseGitdirPointer("gitdir: ../../../..\n", relativeTo: "/a") == nil)
        #expect(GitDirResolver.parseGitdirPointer("gitdir: w\r\n", relativeTo: "/a/b") == "/a/b/w")
    }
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
