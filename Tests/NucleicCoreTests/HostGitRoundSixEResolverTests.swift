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

    /// The format declared with no `reftable` entry at all (git then reads and writes no table: measured, a commit fails
    /// with an I/O error) is still refused by the profile builder as the extension `refstorage`; its text is now M15's
    /// (`git refs migrate --ref-format=files`), in the refusal and in the banner, no longer "until an update supports it"
    /// (review A2, S5-3). Other extensions keep T6's named text. Fails before: the T6 text.
    @Test func declaredRefStorageGetsTheReftableText() {
        let m15 = HostGitLocationRefusal.reftable.text(subject: HostGitRefusal.thisRepository)
        #expect(HostGitRefusal.unknownExtension(name: "refstorage", repositoryHash: "0badc0de").description == m15)
        #expect(HostGitRefusal.unknownExtension(name: "refStorage", repositoryHash: "0badc0de").description == m15)
        // Round 6h (H3-D159): the command is for the chat's agent, right after the fixed lead.
        #expect(m15.contains(HostGitRefusal.agentCommandLead + "`git refs migrate --ref-format=files`"))
        let banner = HostGitNoticeTexts.text(
            HostGitNotice(
                kind: .profileUnavailable, commonDirectory: "/nucleic-tests/6e/.git", workTree: nil,
                redactedKeys: ["extensions.refstorage"], verb: "status", detail: "unknown-extension"),
            subject: "\u{201C}Demo\u{201D}", ownTools: "")
        #expect(banner == HostGitLocationRefusal.reftable.text(subject: "\u{201C}Demo\u{201D}"))
        let other = HostGitRefusal.unknownExtension(name: "submodulepathconfig", repositoryHash: "0badc0de").description
        #expect(other.contains("`submodulepathconfig`") && other.contains("until an update supports it"))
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

    /// `x/` + U+0301 + `:/../../../victim` was an scp-like `host:path` to the old `Character` search (the slash and the
    /// mark are one cluster), and git-lfs takes it as a LOCAL path once the agent creates that folder in the work tree.
    /// Now every byte outside printable ASCII is refused, anywhere, inside a root or not. Inside a root also every form
    /// git-lfs's `NewEndpoint` looks up with `os.Stat` first: a text Go's `url.Parse` reads with a scheme it does not know
    /// (`example.com:team/repo.git`, `x:../../victim`), or with no scheme and no `:` before its first `/`. What git-lfs can
    /// only take as SSH stays allowed: `user@host:path`, `[host]:path`, a host that starts with a digit. Fails before this
    /// round: the first URL was allowed, and inside a root so were the stat-able forms.
    @Test func lfsEndpointIsCheckedByBytes() {
        func allowed(_ url: String, inside: Bool) -> Bool {
            HostGitLFS.endpointSchemesAllowed([url], insideRoot: inside)
        }
        for inside in [false, true] {
            #expect(!allowed("x/\u{301}:/../../../victim", inside: inside))
            #expect(!allowed("x\u{301}:repo", inside: inside))
            #expect(!allowed("git@h\u{E9}.example:team/repo.git", inside: inside))
            #expect(!allowed("https://example.com/caf\u{E9}", inside: inside))
            #expect(!allowed("ssh://example.com/a b", inside: inside))
            #expect(!allowed("\u{FF0F}x:repo", inside: inside))
            #expect(allowed("https://example.com/caf%C3%A9", inside: inside))
            #expect(allowed("https://xn--caf-dma.example/team/repo", inside: inside))
            #expect(allowed("HTTPS://Example.com/x", inside: inside))
            #expect(allowed("ssh://git@example.com/team/repo.git", inside: inside))
            #expect(allowed("git@example.com:team/repo.git", inside: inside))
            #expect(allowed("[::1]:team/repo.git", inside: inside))
            #expect(allowed("192.0.2.1:team/repo.git", inside: inside))
            #expect(allowed("user@host:~/repo", inside: inside))
        }
        // The forms git-lfs stats first: refused inside a root only (outside, the work tree is the user's own).
        for url in ["example.com:team/repo.git", "x:../../../victim", "myhost:repo", "a-b.c:x"] {
            #expect(!allowed(url, inside: true), "\(url)")
            #expect(allowed(url, inside: false), "\(url)")
        }
    }

    // MARK: Item 4 (review A2, A2-4): the `lfs/` walk once per call, only where git-lfs can start

    /// Which verbs can start git-lfs, from the runner's own classification (`HostGitHardening.verbClass`): the
    /// work-tree verbs and the read forms that convert work-tree files walk; the pure object and ref queries, the
    /// network verbs but `pull`, and the ref-only writers do not. Fails before: the function did not exist (every
    /// inspection walked).
    @Test func onlyVerbsThatCanStartGitLFSWalk() {
        let walking: [[String]] = [
            ["checkout", "main"], ["switch", "-c", "x"], ["merge", "--no-edit", "x"], ["rebase", "main"],
            ["cherry-pick", "abc"], ["revert", "abc"], ["stash", "push"], ["stash", "pop"], ["reset", "--hard", "HEAD"],
            ["add", "-A"], ["commit", "-m", "x"], ["status", "--porcelain"], ["diff"], ["diff-index", "HEAD"],
            ["diff-files"], ["ls-files", "-m"], ["blame", "f"], ["hash-object", "f"], ["pull"], ["read-tree", "-m", "-u", "x"],
            ["worktree", "add", "p"], ["restore", "f"], ["cat-file", "--filters", "HEAD:f"], ["-c", "a=b", "checkout", "x"],
        ]
        let quiet: [[String]] = [
            ["rev-parse", "HEAD"], ["cat-file", "-p", "HEAD"], ["for-each-ref"], ["ls-tree", "HEAD"], ["merge-base", "a", "b"],
            ["log", "-p"], ["show", "HEAD"], ["config", "--get", "x.y"], ["update-ref", "refs/heads/x", "abc"],
            ["commit-tree", "abc", "-m", "x"], ["write-tree"], ["fetch", "origin"], ["push", "origin", "main"],
            ["ls-remote", "origin"], ["branch", "-d", "x"], ["read-tree", "x"], ["remote", "-v"], ["worktree", "list"],
            ["--version"],
        ]
        for args in walking { #expect(HostGitLFS.callMayStartGitLFS(args), "\(args)") }
        // `worktree list` is a read form (and unprofiled): no filter.
        for args in quiet { #expect(!HostGitLFS.callMayStartGitLFS(args), "\(args)") }

        var programs = HostGitUserPrograms.none
        #expect(!HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: "/opt/git-lfs"))
        programs.repositoryDefinesLFS = true
        #expect(!HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: nil), "pinned empty without git-lfs")
        #expect(HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: "/opt/git-lfs"))
        programs = .none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.process", value: "git-lfs filter-process")]
        #expect(HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: nil), "the user's own filter")
    }

    /// The one walk (`lfsStorageRefusal`): nil without a walk unless the location lies inside a root, an LFS filter
    /// reaches git and the verb can start one; a link anywhere below `lfs/` is `linkBelowRoot`; a store over the bound
    /// is `lfsStoreTooLarge` (M34: `git lfs prune`), no longer `linkBelowRoot`'s text about links (A2-4c). The bound is
    /// made small here through the DEBUG seam `HostGitLFS.$testStorageEntryLimit`. `resolve` and the identity no longer
    /// walk. Fails before: `resolve` refused with the link, and the bound read as `linkBelowRoot`.
    @Test func theLFSWalkRunsOnceAndTellsTheBoundApart() throws {
        let scratch = try SixEScratch()
        defer { scratch.remove() }
        let layout = try SixELayout(scratch)
        let objects = layout.common + "/lfs/objects/ab/cd"
        try FileManager.default.createDirectory(atPath: objects, withIntermediateDirectories: true)
        for index in 0..<8 { try sixEWrite("blob\n", to: objects + "/abcd\(index)") }
        func refusal(_ args: [String], filter: Bool = true, trust: HostGitTrustSnapshot? = nil) -> HostGitLocationRefusal? {
            HostGitLocationResolver.lfsStorageRefusal(
                for: layout.main, arguments: args, filterReachesGit: filter, trust: trust ?? layout.trust)
        }
        #expect(refusal(["checkout", "main"]) == nil)
        // Over a bound of 5 entries (lfs/objects, ab, cd and eight files are 11).
        HostGitLFS.$testStorageEntryLimit.withValue(5) {
            #expect(refusal(["checkout", "main"]) == .lfsStoreTooLarge)
            #expect(HostGitLFS.storageRefusal(commonDirectory: layout.common) == .lfsStoreTooLarge)
            #expect(refusal(["rev-parse", "HEAD"]) == nil, "a ref query: no walk")
            #expect(refusal(["checkout", "main"], filter: false) == nil, "no filter reaches git: no walk")
        }
        let text = HostGitRefusal.location(.lfsStoreTooLarge, repositoryHash: "0badc0de").description
        // Round 6h (H3-D159): the command is for the chat's agent, right after the fixed lead.
        #expect(text.contains(HostGitRefusal.agentCommandLead + "`git lfs prune`") && text.contains("200,000")
            && !text.contains("link"))

        let elsewhere = try scratch.directory("elsewhere")
        try FileManager.default.createSymbolicLink(atPath: layout.common + "/lfs/objects/ef", withDestinationPath: elsewhere)
        #expect(refusal(["commit", "-m", "x"]) == .linkBelowRoot)
        #expect(refusal(["status"]) == .linkBelowRoot, "status may run the clean filter")
        #expect(refusal(["for-each-ref"]) == nil)
        #expect(sixEResolve(layout.repo, layout.trust) == .success(layout.main), "resolve no longer walks lfs/")
        #expect(HostGitLocationResolver.identity(of: layout.main, forCall: ["checkout", "main"]) != nil)
    }

    // MARK: Items 3 and 5 (review A2, A2-3 and A2-7): the user's own excludes and attributes files

    /// A2-3: the default excludes file does not exist yet, and a folder on its way is a link INTO an agent-writable root
    /// (`~/.config/git` -> a sandboxed dotfiles project). The decision is taken on the deepest existing ancestor,
    /// resolved: staging unavailable (`usersExcludesInsideRoot`), as for an existing file. A missing file below folders
    /// outside every root stays available. Fails before: round 6d decided on the path as written (outside), so the agent
    /// could create the file during a call.
    @Test func aMissingDefaultFileIsDecidedOnItsResolvedAncestor() throws {
        let scratch = try SixEScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("agent")
        let dotfiles = try scratch.directory("agent/dotfiles/git")
        let home = try scratch.directory("home")
        try FileManager.default.createDirectory(atPath: home + "/.config", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/.config/git", withDestinationPath: dotfiles)
        let trust = sixETrust(recorded: [], roots: [root])
        #expect(!FileManager.default.fileExists(atPath: dotfiles + "/ignore"))
        HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home]) {
            #expect(HostGitReadRepository.usersFileDecision("core.excludesfile", users: [], trust: trust)
                    == .usersExcludesInsideRoot)
            #expect(HostGitReadRepository.usersFileDecision("core.attributesfile", users: [], trust: trust)
                    == .usersExcludesInsideRoot)
        }
        let other = try scratch.directory("other-home")
        HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": other]) {
            #expect(HostGitReadRepository.usersFileDecision("core.excludesfile", users: [], trust: trust) == nil)
        }
        // A link deeper in the missing tail's way: `.config` itself a link into the root.
        let otherHome = try scratch.directory("third-home")
        let config = try scratch.directory("agent/config")
        try FileManager.default.createSymbolicLink(atPath: otherHome + "/.config", withDestinationPath: config)
        HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": otherHome]) {
            #expect(HostGitReadRepository.usersFileDecision("core.excludesfile", users: [], trust: trust)
                    == .usersExcludesInsideRoot)
        }
    }

    /// A2-7: the user's own `core.excludesFile` (or `core.attributesFile`) written as `~<name>/…`, with `%(prefix)`, as a
    /// relative path or with no value makes staging unavailable with a text that names the setting (M35); an empty
    /// value is git's "no file" and an absolute path is placed. Fails before: every unplaceable value gave an empty file
    /// and staging stayed available (nil), so the user's global ignores silently stopped applying.
    @Test func anUnplaceableSpellingStopsStagingAndSaysWhich() {
        let trust = sixETrust(recorded: [], roots: ["/nucleic-tests-6e/agent"])
        func decision(_ key: String, _ value: String?) -> HostGitProfileFailure? {
            HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": "/nucleic-tests-6e/home"]) {
                HostGitReadRepository.usersFileDecision(key, users: [HostGitKeyValue(key: key, value: value)], trust: trust)
            }
        }
        for value in ["~someone/ignore", "%(prefix)/etc/gitignore", "relative/ignore", "ignore"] as [String?] + [nil] {
            #expect(decision("core.excludesfile", value) == .usersExcludesFileForm, "\(value ?? "nil")")
            #expect(decision("core.attributesfile", value) == .usersAttributesFileForm, "\(value ?? "nil")")
        }
        #expect(decision("core.excludesfile", "") == nil, "empty: git reads no file")
        #expect(decision("core.excludesfile", "/nucleic-tests-6e/outside/ignore") == nil)
        #expect(decision("core.excludesfile", "/nucleic-tests-6e/agent/ignore") == .usersExcludesInsideRoot)
        #expect(HostGitProfileFailure.usersExcludesFileForm.refusesStagingOnly)

        let excludes = HostGitRefusal.profileUnavailable(.usersExcludesFileForm, repositoryHash: "0badc0de").description
        let attributes = HostGitRefusal.profileUnavailable(.usersAttributesFileForm, repositoryHash: "0badc0de").description
        #expect(excludes.contains("`core.excludesFile`") && attributes.contains("`core.attributesFile`"))
        #expect(excludes.contains("`%(prefix)`") && excludes.contains("relative path"))
        #expect(!excludes.contains("/") && !attributes.contains("/"))
        let banner = HostGitNoticeTexts.text(
            HostGitNotice(
                kind: .excludesOutside, commonDirectory: "/nucleic-tests/6e/.git", workTree: nil, redactedKeys: [],
                verb: "commit", detail: "users-attributes-form"),
            subject: "\u{201C}Demo\u{201D}", ownTools: "")
        #expect(banner == HostGitRefusal.usersFileFormText(.usersAttributesFileForm, subject: "\u{201C}Demo\u{201D}"))
    }

    // MARK: Item 7: the quarantine finds a renamed repository by its identity

    /// A repository quarantined and THEN renamed (its folder moved) is still found by its identity key, through the
    /// path it has now and through the identity alone, on a volume where that key applies (APFS or HFS). Runs only where
    /// the temporary folder's volume reports such a type (`volumeKey` non-nil: Darwin, APFS or HFS); elsewhere (Linux,
    /// another volume) it returns at once, and round 6d's `quarantineIdentityOnlyOnAPFSOrHFS` covers the negative.
    @Test func aRenamedQuarantinedRepositoryIsFoundByItsIdentity() throws {
        let scratch = try SixEScratch()
        defer { scratch.remove() }
        let common = try scratch.directory("Projects/r/.git")
        guard let identity = HostGitQuarantine.identity(ofCommonDirectory: common),
              HostGitQuarantine.volumeKey(identity, at: common) != nil
        else { return }   // not an APFS or HFS volume: no identity is recorded there
        let key = "q6e-" + UUID().uuidString
        HostGitQuarantine.add(repositoryHash: key, commonDirectory: common)
        try FileManager.default.moveItem(atPath: scratch.path("Projects"), toPath: scratch.path("Moved"))
        let renamed = scratch.path("Moved/r/.git")
        #expect(HostGitQuarantine.identity(ofCommonDirectory: renamed) == identity)
        #expect(HostGitQuarantine.contains(repositoryHash: "other-" + key, commonDirectory: renamed))
        #expect(HostGitQuarantine.contains(repositoryHash: "other-" + key, commonIdentity: identity))
        // Another repository on the same volume is not.
        let unrelated = try scratch.directory("Unrelated/r/.git")
        #expect(!HostGitQuarantine.contains(repositoryHash: "other-" + key, commonDirectory: unrelated))
    }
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
