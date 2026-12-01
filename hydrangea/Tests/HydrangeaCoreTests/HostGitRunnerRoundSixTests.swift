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

// h3-sdk-fix-6-r2: review sdk-3 (F-1 to F-5, F-9, S4-1) and the Linux pass (V1, a node with no git identity). One test
// (or more) per item; the report (`.orchestra-notes/h3-sdk-fix-6-r2.md`) says for each why it fails on the code before
// this round. Real git runs only in throwaway folders with made-up values; through the runner with the builder's DEBUG
// seams set to fixtures (never the real user's files). The follower's own cases (symbolic branch, replace refs, the
// bookkeeping identity) are in `HydrangeaConvergenceTests/ProjectConvergenceFollowerTests.swift`.

#if !os(Windows)
@Suite("Host git (SDK): round six of the package's fixes", .serialized)
struct HostGitRunnerRoundSixTests {
    // MARK: Item 1: the normalised remote keeps host and path only (review sdk-3 F-1)

    /// Protects `TransferGitProbe.normalizedRemote`: every form the review lists, and the forms the function handles
    /// explicitly. No output holds a query, a fragment, a user, a password or a token; a URL it cannot take apart gives
    /// nil (the public `normalizeRemote` then gives ""). Honest URLs give exactly what they gave before. Fails before:
    /// the first five rows kept `?private_token=…`, `#tok=…` and `ss@` (E, the old function in a probe).
    @Test func theNormalisedRemoteKeepsHostAndPathOnly() {
        let table: [(String, String?)] = [
            // The review's leaking inputs.
            ("https://forge.test/o/r.git?private_token=MADEUP123", "forge.test/o/r"),
            ("https://forge.test/o/r.git#tok=MADEUP", "forge.test/o/r"),
            ("https://user:pa@ss@forge.test/o/r.git", "forge.test/o/r"),
            ("forge.test:o/r.git?access_token=MADEUP", "forge.test:o/r"),
            ("git@forge.test:o/r.git?access_token=MADEUP", "forge.test/o/r"),
            ("https://h/r.git?a=1#b", "h/r"),
            // The review's forms that were already stripped: unchanged.
            ("https://user:MADEUP@forge.test/o/r.git", "forge.test/o/r"),
            ("https://MADEUPTOKEN@forge.test/o/r.git", "forge.test/o/r"),
            ("https://x-access-token:MADEUP@github.com/o/r.git", "github.com/o/r"),
            ("https://us%40er:MADEUP@forge.test/o/r.git", "forge.test/o/r"),
            ("ssh://git@forge.test:22/o/r.git", "forge.test:22/o/r"),
            ("git@github.com:me/Proj.git", "github.com/me/proj"),
            // Honest forms, exactly as before.
            ("https://github.com/me/proj/", "github.com/me/proj"), ("https://GitHub.com/Me/Proj.git", "github.com/me/proj"),
            ("git://forge.test/o/r.git", "forge.test/o/r"), ("http://forge.test/o/r", "forge.test/o/r"),
            ("https://forge.test:8443/o/r.git", "forge.test:8443/o/r"), ("ssh://[::1]:22/o/r.git", "[::1]:22/o/r"),
            ("file:///srv/repos/r.git", "/srv/repos/r"), ("file://localhost/srv/r", "localhost/srv/r"),
            ("/srv/repos/r.git", "/srv/repos/r"), ("../other", "../other"), ("forge.test:o/r.git", "forge.test:o/r"),
            ("persistent-https://forge.test/o/r", "forge.test/o/r"), ("https://forge.test", "forge.test"),
            ("  https://forge.test/o/r.git\n", "forge.test/o/r"), ("https://forge.test/o/r.git/", "forge.test/o/r.git"),
            ("https://ex\u{C4}mple.test/\u{D6}/r.git", "ex\u{E4}mple.test/\u{F6}/r"), ("ssh://host:/r", "host:/r"),
            ("git@host:", "host"), ("C:\\repos\\r.git", "c:\\repos\\r"), ("git@forge.test:o/a@b.git", "forge.test/o/a@b"),
            // Deliberately different from before (no secret possible, or a better reading).
            // h3-sdk-fix-8 (S7-1, class T): an `@` anywhere after the authority (here in the query) now refuses a scheme
            // URL other than `file` (it can end a userinfo whose password holds `/`, `?` or `#`); it was cut away before.
            ("https://forge.test/o/r?u=a@b", nil), ("/Users/me/@work/r", "/users/me/@work/r"),
            ("a@b@host:path", "host/path"),
            // Nothing: cannot be taken apart without the risk of keeping a secret, or not a remote at all.
            ("user:MADEUP@forge.test/o/r.git", nil), ("user:MADEUP@forge.test:o/r.git", nil),
            ("https://user:12/34@forge.test/o/r", nil), ("https://user:pa?ss@forge.test/o/r", nil),
            ("https://user:pa#ss@forge.test/o/r", nil), ("https://user:pass/word@forge.test/o/r", nil),
            ("https://forge.test/a@b/r", nil), ("https://forge.test?x=1", nil), ("/repos/c#/r", nil),
            ("file:///srv/r?x", nil), ("ext::ssh -i key host %S 'repo'", nil), ("codecommit::us-east-1://r", nil),
            ("git@[::1]:o/r", nil), ("", nil), ("   ", nil), ("https://", nil), ("https://forge.test/o/r\u{7}", nil),
        ]
        for (input, wanted) in table {
            let got = TransferGitProbe.normalizedRemote(input)
            #expect(got == wanted, "\(input.debugDescription)")
            #expect(TransferGitProbe.normalizeRemote(input) == (wanted ?? ""), "\(input.debugDescription)")
            for secret in ["madeup", "ss@", "?", "#", "token"] where got?.contains(secret) == true {
                Issue.record("\(input.debugDescription) kept \(secret.debugDescription)")
            }
        }
    }

    // MARK: Item 6: an identity read is cached only when git answered (review sdk-3 F-9)

    /// Protects `TransferGitProbe.identityReads`, whose `answered` decides whether `HydrangeaService.projectRef` caches:
    /// an origin git prints is `.url` (answered); a repository without one is `.none` (git's exit 2: answered); a
    /// repository whose profile cannot be built (an extension the profile does not carry) is `.failed`, not answered,
    /// so the next probe asks again. Fails before: no `identityReads` (the service cached `localOnly` from the failure).
    @Test func anIdentityReadIsAnAnswerOnlyWhenGitGaveOne() async throws {
        #if DEBUG
        guard let git = r6Git() else { return }
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: true)
        try await r6WithFixtures(root) {
            let probe = TransferGitProbe(git: GitRunner(executable: git))
            let none = await probe.identityReads(rootPath: repo)
            #expect(none.origin == .absent && none.answered && none.rootCommitSHA != nil)

            try r6Run(git, ["remote", "add", "origin", "https://made-up-user:made-up-token@forge.test/o/r.git"], in: repo)
            let url = await probe.identityReads(rootPath: repo)
            #expect(url.answered)
            #expect(url.origin.rawURL.flatMap(TransferGitProbe.normalizedRemote) == "forge.test/o/r")

            try r6Run(git, ["config", "core.repositoryformatversion", "1"], in: repo)
            try r6Run(git, ["config", "extensions.madeUpExtension", "true"], in: repo)
            let failed = await probe.identityReads(rootPath: repo)
            #expect(failed.origin == .failed && !failed.answered)
        }
        #endif
    }

    // MARK: Item 2: an `update-ref` never follows a symbolic ref (review sdk-3 F-2)

    /// Protects `updateRefNames` and `inspect`'s `alsoRefs` (step 5b for the ref an `update-ref` NAMES), and the
    /// `--no-deref` `prepare` inserts for `--stdin`. `refs/heads/feature` = `ref: refs/heads/main`: plain git's
    /// `update-ref` moves `main` (the control); through the runner every form naming `feature` is refused and `main`
    /// stays; a link at the named ref's reflog refuses too; an honest ref is written; a name that is no `refs/…` name
    /// (`ORIG_HEAD`, `MERGE_AUTOSTASH`, `main`) is refused. Fails before: the runner's `update-ref` moved `main` (5b only
    /// looked at the ref `HEAD` names).
    @Test func anUpdateRefNeverFollowsASymbolicRef() async throws {
        #if DEBUG
        guard let git = r6Git() else { return }
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: true)
        let first = try r6Run(git, ["rev-parse", "HEAD"], in: repo).output
        try r6Run(git, ["commit", "-q", "--allow-empty", "-m", "two"], in: repo)
        let second = try r6Run(git, ["rev-parse", "HEAD"], in: repo).output
        try r6Run(git, ["update-ref", "refs/heads/main", first], in: repo)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        try r6Write("ref: refs/heads/main\n", to: common + "/refs/heads/feature")

        // Control: plain git follows it.
        try r6Run(git, ["update-ref", "refs/heads/feature", second, first], in: repo)
        #expect(try r6Run(git, ["rev-parse", "refs/heads/main"], in: repo).output == second, "control: main moved")
        try r6Run(git, ["update-ref", "refs/heads/main", first], in: repo)

        try await r6WithFixtures(root) {
            let runner = GitRunner(executable: git)
            for call in [["update-ref", "refs/heads/feature", second, first],
                         ["update-ref", "--no-deref", "refs/heads/feature", second, first],
                         ["update-ref", "-d", "refs/heads/feature"], ["update-ref", "--no-deref", "-d", "refs/heads/feature"],
                         ["update-ref", "-m", "x", "--", "refs/heads/feature", second]] {
                await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(call)") {
                    _ = try await runner.run(call, in: repo, timeout: 60)
                }
                #expect(try r6Run(git, ["rev-parse", "refs/heads/main"], in: repo).output == first, "\(call)")
            }
            for name in ["ORIG_HEAD", "MERGE_AUTOSTASH", "main", "refs/heads/a..b"] {
                await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(name)") {
                    _ = try await runner.run(["update-ref", name, second], in: repo, timeout: 60)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: common + "/MERGE_AUTOSTASH"))
            #expect(try await runner.run(["update-ref", "--no-deref", "refs/heads/honest", second], in: repo, timeout: 60).ok)
            #expect(try await runner.run(["update-ref", "--no-deref", "HEAD", first], in: repo, timeout: 60).ok)
            try r6Run(git, ["symbolic-ref", "HEAD", "refs/heads/main"], in: repo)
        }
        // A link at the named ref's reflog (no `HEAD` names that ref).
        try FileManager.default.removeItem(atPath: common + "/refs/heads/feature")
        try FileManager.default.createDirectory(atPath: common + "/logs/refs/heads", withIntermediateDirectories: true)
        // h3-sdk-int-4 (class F): the control's plain `update-ref` above wrote a reflog for the symbolic ref itself
        // (`logs/refs/heads/feature`, E: git 2.47.3 and the Mac's git), so the link is planted in its place.
        try? FileManager.default.removeItem(atPath: common + "/logs/refs/heads/feature")
        #expect(symlink(root + "/outside-log", common + "/logs/refs/heads/feature") == 0)
        let record = HostGitHardening.writtenNames(
            gitDirectory: common, commonDirectory: common, packageRoot: nil,
            forCall: ["update-ref", "--no-deref", "refs/heads/feature", second])
        #expect(record.r6Failure == .linkBelowRoot)
        #expect(!FileManager.default.fileExists(atPath: root + "/outside-log"))
        // `--stdin`: the names are not in the arguments; `--no-deref` covers every update of the transaction.
        let prepared = try #require(r6Prepare(["update-ref", "--stdin", "-z"], cwd: repo, commonDirectory: common).r6Success)
        let verb = try #require(prepared.arguments.lastIndex(of: "update-ref"))
        #expect(Array(prepared.arguments[(verb + 1)...]) == ["--no-deref", "--stdin", "-z"])
        #expect(HostGitHardening.updateRefNames(["update-ref", "--stdin"], linkedWorktree: false).r6Success?.isEmpty == true)
        #expect(HostGitHardening.updateRefNames(["update-ref", "refs/bisect/x", "y"], linkedWorktree: true).r6Failure
            == .linkBelowRoot)
        #expect(HostGitHardening.updateRefNames(["update-ref", "--frobnicate", "refs/x", "y"], linkedWorktree: false)
            .r6Failure == .linkBelowRoot)
        #endif
    }

    /// Protects the four ref updates of review sdk-3 F-2 (and every other one of the follower and of lane adoption):
    /// each argument list that starts `["update-ref"` carries `"--no-deref"` right after the verb. Fails before: none did.
    @Test func everyRefUpdateOfTheFollowerAndTheAdoptionIsNoDeref() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HydrangeaConvergence")
        for file in ["ProjectConvergenceFollower.swift", "HydrangeaLaneAdoption.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            let all = text.components(separatedBy: "[\"update-ref\"").count - 1
            let noDeref = text.components(separatedBy: "[\"update-ref\", \"--no-deref\"").count - 1
            #expect(all >= 3, "\(file)")
            #expect(noDeref == all, "\(file): \(all - noDeref) without --no-deref")
        }
    }

    // MARK: Item 3: replace refs are off for every call on a repository (review sdk-3 F-3)

    /// Protects the locked `GIT_NO_REPLACE_OBJECTS=1` in `prepare`: present for an inert and a profiled call, whatever
    /// the caller passes; absent for a call with no location. Through the runner a replaced blob reads as itself, where
    /// plain git (the control) reads the replacement. Fails before: the variable was never set.
    @Test func replaceRefsAreNeverRead() async throws {
        #if DEBUG
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r6HandmadeRepository(at: root + "/handmade")
        for profile in [nil, root + "/S"] as [String?] {
            for caller in [[:], ["GIT_NO_REPLACE_OBJECTS": "0"]] as [[String: String]] {
                let prepared = try #require(r6Prepare(
                    ["cat-file", "-p", "HEAD"], cwd: root + "/handmade", caller: caller, profileCommonDirectory: profile,
                    commonDirectory: common).r6Success)
                #expect(prepared.environment["GIT_NO_REPLACE_OBJECTS"] == "1")
            }
        }
        #expect(try #require(r6Prepare(["version"]).r6Success).environment["GIT_NO_REPLACE_OBJECTS"] == nil)

        guard let git = r6Git() else { return }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: false)
        try r6Write("real\n", to: repo + "/f")
        try r6Run(git, ["add", "f"], in: repo)
        try r6Run(git, ["commit", "-q", "-m", "one"], in: repo)
        let real = try r6Run(git, ["rev-parse", "HEAD:f"], in: repo).output
        try r6Write("fake\n", to: root + "/fake")
        let fake = try r6Run(git, ["hash-object", "-w", root + "/fake"], in: repo).output
        try r6Run(git, ["replace", real, fake], in: repo)
        #expect(try r6Run(git, ["cat-file", "-p", real], in: repo).output == "fake", "control: plain git replaces")
        try await r6WithFixtures(root) {
            let read = try await GitRunner(executable: git).run(["cat-file", "-p", real], in: repo, timeout: 60)
            #expect(read.ok && read.stdout == "real\n", "\(read.stdout)")
        }
        #endif
    }

    // MARK: Item 4 (a): the user's own listing runs outside the repository (review sdk-3 F-4)

    /// Protects `HostGitSDKVersionCache.userListing` and `userEntries`: with an `include.path` naming a FIFO in the
    /// repository's config the profile is built at once (the listing never opens `<C>/config`), the user's own
    /// `includeIf "gitdir:…"` for this repository is still followed, and a user `includeIf "hasconfig:remote.*.url:…"`
    /// no longer sees the repository's (agent-written) remotes. A remote whose name starts with `-` is not carried.
    /// Fails before: the listing ran in `C` with includes and waited 300 s on the FIFO (the profile unavailable).
    @Test(.timeLimit(.minutes(2))) func theUsersListingRunsOutsideTheRepository() async throws {
        #if DEBUG
        guard let git = r6Git() else { return }
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: true)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        try r6Run(git, ["remote", "add", "origin", "https://forge.test/o/r.git"], in: repo)
        try r6Run(git, ["config", "remote.--upload-pack=/made-up.url", "https://forge.test/x.git"], in: repo)
        #expect(mkfifo(root + "/fifo", 0o600) == 0)
        // Planted by writing the file, as an agent does (a plain `git config` here would itself open the FIFO).
        let own = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        try r6Write(own + "[include]\n\tpath = \(root)/fifo\n", to: repo + "/.git/config")
        try r6Write("[user]\n\tname = Work Name\n", to: root + "/work.inc")
        try r6Write("[url \"https://mirror.invalid/\"]\n\tinsteadOf = https://forge.test/\n", to: root + "/remote.inc")
        let global = root + "/fixture-global"
        // h3-sdk-int-4 (class F): `gitdir:<C>/` matches nothing (git adds `**` after the slash, which does not match `C`
        // itself; E, git 2.47.3: neither the listing's form nor plain git in the repository follows it), so the user's
        // section names the repository's folder, as a user's own `gitdir:~/work/` does.
        try r6Write("""
            [includeIf "gitdir:\((common as NSString).deletingLastPathComponent)/"]
            \tpath = \(root)/work.inc
            [includeIf "hasconfig:remote.*.url:https://forge.test/**"]
            \tpath = \(root)/remote.inc

            """, to: global)
        let profileRoot = root + "/root"
        try FileManager.default.createDirectory(
            atPath: profileRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let started = Date()
        let built = try await HostGitSDKProfile.$testUserGlobalConfig.withValue(global) {
            try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
                try await HostGitSDKProfile.profileDirectory(
                    commonDirectory: common, gitDirectory: common, isBare: false, root: profileRoot, gitExecutable: git
                ).get()
            }
        }
        #expect(Date().timeIntervalSince(started) < 30, "the FIFO the repository includes was never opened")
        let userFile = try String(contentsOfFile: built.directory + "/global", encoding: .utf8)
        #expect(userFile.contains("Work Name"), "the user's includeIf gitdir is followed")
        #expect(!userFile.contains("mirror.invalid"), "the user's includeIf hasconfig no longer sees the repository's remotes")
        let profileConfig = try String(contentsOfFile: built.directory + "/config", encoding: .utf8)
        #expect(profileConfig.contains("forge.test/o/r.git"))
        #expect(!profileConfig.contains("upload-pack"), "a remote named like an option is not carried")
        #expect(!FileManager.default.fileExists(atPath: profileRoot + "/user-listing/config"))
        #endif
    }

    /// h3-sdk-int-4 (P, F6): the user listing (`HostGitSDKVersionCache.userListing`, the version probe's spawner) returns
    /// as soon as git has exited: its median over seven calls is within 35 ms of the same git command's through the
    /// runner. Every profile build runs it once, on the path of a staged lane's first fence. Fails before the fix:
    /// the spawner waited with `Process.waitUntilExit()`, and a listing took 77-80 ms against 11 ms (measured on macOS).
    @Test func theUsersListingReturnsAsSoonAsGitExits() async throws {
        guard let found = r6Git() else { return }
        let git = await HostGitSDKVersionCache.shared.resolve(
            found, inheritedEnvironment: ProcessInfo.processInfo.environment)?.path ?? found
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r6Repository(git, at: repo, committed: false)
        for name in ["objects", "refs"] {
            try FileManager.default.createDirectory(atPath: root + "/listing/" + name, withIntermediateDirectories: true)
        }
        let fixture = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        let runner = GitRunner(executable: git)
        let clock = ContinuousClock()
        var listing: [Duration] = []
        var plain: [Duration] = []
        for _ in 0..<7 {
            let started = clock.now
            let output = await HostGitSDKVersionCache.userListing(
                git: git, gitDirectory: repo + "/.git", commonDirectory: repo + "/.git", listingCommon: root + "/listing",
                callerEnvironment: fixture)
            listing.append(clock.now - started)
            #expect(output != nil)
            let again = clock.now
            _ = try await runner.run(
                ["config", "--show-scope", "--show-origin", "--null", "--list"], in: repo, env: fixture, timeout: 30)
            plain.append(clock.now - again)
        }
        let median = { (values: [Duration]) in values.sorted()[values.count / 2] }
        #expect(median(listing) < median(plain) + .milliseconds(35),
                "listing \(median(listing)) against \(median(plain)) through the runner")
    }

    // MARK: Item 5: `symbolic-ref`'s reading forms are reads (review sdk-3 F-5)

    /// Protects `symbolicRefWrites` and its use in `updatesOtherRefs`: the reading forms (one operand; `-q`, `--quiet`,
    /// `--short`, `--no-short`, `--recurse`, `--no-recurse`) do not walk every ref and reflog, so a link below `refs` that
    /// no fixed check reaches no longer refuses them; the writing forms still walk. Fails before: `symbolic-ref` was in
    /// the `always` list (every form walked and was refused here).
    @Test func symbolicRefsReadingFormsAreReads() throws {
        let reads: [[String]] = [["HEAD"], ["-q", "HEAD"], ["--quiet", "--short", "HEAD"], ["--short", "HEAD"],
                                 ["--no-recurse", "HEAD"], ["--", "HEAD"]]
        let writes: [[String]] = [["HEAD", "refs/heads/x"], ["-m", "r", "HEAD", "refs/heads/x"], ["-d", "HEAD"],
                                  ["--delete", "HEAD"], ["-q"], [], ["--qu", "HEAD"], ["--frobnicate", "HEAD"]]
        for rest in reads { #expect(!HostGitHardening.symbolicRefWrites(rest), "\(rest)") }
        for rest in writes { #expect(HostGitHardening.symbolicRefWrites(rest), "\(rest)") }

        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r6HandmadeRepository(at: root + "/handmade")
        try FileManager.default.createDirectory(atPath: common + "/refs/tags", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: false)
        #expect(symlink(root + "/outside", common + "/refs/tags/deep") == 0)
        func record(_ call: [String]) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil, forCall: call)
        }
        #expect(record(["symbolic-ref", "-q", "HEAD"]).r6Success != nil)
        #expect(record(["symbolic-ref", "--quiet", "--short", "HEAD"]).r6Success != nil)
        #expect(record(["symbolic-ref", "HEAD", "refs/heads/x"]).r6Failure == .linkBelowRoot)
    }

    // MARK: Item 8: verbs that hand what follows the marker to a second command (h3-sdk-linux-1 V1)

    /// Protects `forwardsPastMarkers` and `forwardedBranchName` in `refusedUndoingOption`: for `pull`, `remote update`
    /// and `remote add` neither `--` nor `--end-of-options` ends the scan (and `fetch`'s table applies), and a `worktree
    /// add` that names its new branch after a path whose last component starts with `-` is refused; the forms git
    /// honours stay as they were. Control: plain git's `pull --end-of-options --upload-pack=<marker>` runs the marker,
    /// with the very argument list `prepare` produced before. Fails before: every refused form was prepared.
    @Test func optionsAfterAMarkerThatGitForwardsAreScanned() throws {
        let refused: [[String]] = [
            ["pull", "--end-of-options", "--upload-pack=/x", "s", "main"], ["pull", "--", "--upload-pack=/x", "s"],
            ["pull", "--rebase", "--end-of-options", "--recurse-submodules", "s"],
            ["pull", "--end-of-options", "--write-fetch-head", "s"],
            ["remote", "update", "--end-of-options", "--upload-pack=/x"], ["remote", "update", "--", "--upl=/x"],
            ["remote", "add", "-f", "--", "--upload-pack=/x", "u"],
            ["remote", "add", "--fetch", "--end-of-options", "--recurse-submodules", "u"],
            ["worktree", "add", "/w/--recurse-submodules"], ["worktree", "add", "--end-of-options", "/w/--edit-description"],
            ["worktree", "add", "/w/-f/"], ["worktree", "add", "--lock", "--reason", "r", "/w/--x"],
        ]
        for args in refused {
            #expect(r6Prepare(args).r6Failure == .verbRefusedInProfile, "\(args)")
        }
        let allowed: [[String]] = [
            ["fetch", "--end-of-options", "--upload-pack=/x"], ["fetch", "--", "--upload-pack=/x"],
            ["pull", "origin", "main"], ["remote", "add", "o", "u"], ["remote", "update", "origin"],
            ["worktree", "add", "--no-checkout", "--detach", "/w/--x", "HEAD"], ["worktree", "add", "-b", "nb", "/w/--x"],
            ["worktree", "add", "-B", "nb", "--end-of-options", "/w/--x"], ["worktree", "add", "/w/lane"],
            ["merge", "--end-of-options", "--upload-pack=/x"], ["log", "--", "--ext-diff"],
        ]
        for args in allowed {
            #expect(r6Prepare(args).r6Success != nil, "\(args)")
        }

        guard let git = r6Git() else { return }
        let root = try r6Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try r6Repository(git, at: root + "/source", committed: true)
        try r6Repository(git, at: root + "/target", committed: true)
        let marker = root + "/marker"
        let program = root + "/upload-pack.sh"
        try r6Write("#!/bin/sh\necho ran > '\(marker)'\nexec git-upload-pack \"$@\"\n", to: program)
        #expect(chmod(program, 0o755) == 0)
        // The list `prepare` produced before this round (its verb flags, then the caller's arguments).
        // The pull itself may fail afterwards (unrelated histories); the program runs during its fetch.
        _ = try? r6Run(git, ["pull", "--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-autostash",
                             "--end-of-options", "--upload-pack=\(program)", root + "/source", "main"],
                       in: root + "/target")
        #expect(FileManager.default.fileExists(atPath: marker), "control: git forwards the option to fetch")
        #expect(r6Prepare(["pull", "--end-of-options", "--upload-pack=\(program)", root + "/source", "main"]).r6Failure
            == .verbRefusedInProfile)
    }

    // MARK: Item 9 (a): the embedded copy of the app's option lists against the app's file (review sdk-3 S4-1)

    /// Protects the copy `HostGitRunnerRoundFiveTests.valueTakingOptionTablesEqualTheApps` compares the package's
    /// tables with: when the app's `Sources/NucleicCore/Git/HostGitHardening.swift` is beside the package, its two lists
    /// (`separateValueShort` lines 995-998, `separateValueLong` lines 999-1014 as of this round) must equal the copy, or
    /// this FAILS. Where the app's file is absent (a copy of the package alone) the test is reported as SKIPPED with the
    /// reason, never as passed. Before this round the comparison sat behind `if let … try?` and passed silently in
    /// every run without the app (int-3's Mac copy).
    @Test(.enabled(if: r6AppHardeningFile() != nil, "the app's HostGitHardening.swift is not beside the package"))
    func theEmbeddedAppListsEqualTheAppsFile() throws {
        let path = try #require(r6AppHardeningFile())
        let source = try String(contentsOfFile: path, encoding: .utf8)
        let short = r6Literals(in: source, after: "static let separateValueShort: Set<String> = [")
        let long = r6Literals(in: source, after: "static let separateValueLong: [String] = [")
        #expect(!short.isEmpty && !long.isEmpty, "the app's declarations were not found: update this test")
        #expect(short == HostGitRunnerRoundFiveTests.appSeparateValueShort.sorted(),
                "the app's short list changed: update the copy and the package's table")
        #expect(long == HostGitRunnerRoundFiveTests.appSeparateValueLong.sorted(),
                "the app's long list changed: update the copy and the package's table")
    }
}

// MARK: - Helpers (this file only)

/// The app's hardening file when the package sits in the app's repository (`hydrangea/` beside `Sources/NucleicCore`).
private func r6AppHardeningFile() -> String? {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/NucleicCore/Git/HostGitHardening.swift").path
    return FileManager.default.fileExists(atPath: path) ? path : nil
}

/// The string literals between `marker` and the next line holding only `]`, sorted.
private func r6Literals(in source: String, after marker: String) -> [String] {
    guard let start = source.range(of: marker) else { return [] }
    let rest = source[start.upperBound...]
    let end = rest.range(of: "\n    ]")?.lowerBound ?? rest.endIndex
    var literals: [String] = []
    var current: String?
    for character in rest[..<end] {
        if character == "\"" {
            if let finished = current { literals.append(finished) }
            current = current == nil ? "" : nil
        } else if current != nil {
            current?.append(character)
        }
    }
    return literals.sorted()
}

private func r6Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), caller: [String: String] = [:],
    profileCommonDirectory: String? = nil, commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: ["PATH": "/usr/bin:/bin"], cwd: cwd,
        gitVersion: "2.56.0", profileCommonDirectory: profileCommonDirectory, requiredFilters: [],
        commonDirectory: commonDirectory)
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r6Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r6-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r6Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r6HandmadeRepository(at repo: String) throws -> String {
    try FileManager.default.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r6Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return HostGitHardening.canonicalPath(repo + "/.git") ?? repo + "/.git"
}

/// The machine's git for direct runs; nil when there is none.
private func r6Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config and a made-up identity; throws on
/// a non-zero exit. The trimmed standard output.
@discardableResult
private func r6Run(_ git: String, _ args: [String], in cwd: String) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
        "GIT_ALLOW_PROTOCOL": "file",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw R6GitFailure(arguments: args, status: process.terminationStatus) }
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

private struct R6GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// A repository on `main` made with plain git, with a local made-up identity; `committed`: one empty commit.
private func r6Repository(_ git: String, at path: String, committed: Bool) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r6Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r6Run(git, ["config", "user.name", "t"], in: path)
    try r6Run(git, ["config", "user.email", "t@t.invalid"], in: path)
    if committed { try r6Run(git, ["commit", "-q", "--allow-empty", "-m", "one"], in: path) }
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's).
private func r6WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r6Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {
    fileprivate var r6Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r6Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
