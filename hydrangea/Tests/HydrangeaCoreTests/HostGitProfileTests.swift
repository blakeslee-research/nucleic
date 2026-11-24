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
struct HostGitProfileOwnCodeTests {
    // MARK: Lists and matcher (3.12.2, H3-D91)

    @Test func sdkKeyMatcherFollowsTheFiveForms() {
        typealias P = HostGitSDKProfile
        #expect(P.matches("url.*.insteadof", key: "url.https://h.example/.insteadof", caseInsensitiveSubsection: false))
        #expect(P.matches("http.**", key: "http.https://h.example/.proxy", caseInsensitiveSubsection: false))
        #expect(P.matches("http.**", key: "http.proxy", caseInsensitiveSubsection: false))
        #expect(P.matches("pager.*", key: "pager.log", caseInsensitiveSubsection: false))
        #expect(!P.matches("pager.*", key: "pager.x.log", caseInsensitiveSubsection: false))
        #expect(P.matches("lfs.extension.**", key: "lfs.extension.foo.clean", caseInsensitiveSubsection: false))
        #expect(P.matches("lfs.extension.**", key: "lfs.extension.clean", caseInsensitiveSubsection: false))
        #expect(!P.matches("lfs.extension.**", key: "lfs.extensionx.foo.clean", caseInsensitiveSubsection: false))
        #expect(P.matches("fetch.fsck.*", key: "fetch.fsck.skiplist", caseInsensitiveSubsection: false))
        #expect(P.matches("remote.*.url", key: "REMOTE.origin.URL", caseInsensitiveSubsection: false))
        #expect(P.matches("s.*.n", key: "s..n", caseInsensitiveSubsection: false))
        #expect(!P.matches("s.n", key: "s..n", caseInsensitiveSubsection: false))
        #expect(!P.matches("lfs.extension.**", key: "lfs.Extension.x.clean", caseInsensitiveSubsection: false))
        #expect(P.matches("lfs.extension.**", key: "lfs.Extension.x.clean", caseInsensitiveSubsection: true))
        #expect(!P.matches("user.name", key: "user", caseInsensitiveSubsection: false))

        // `neverCarried` wins: the one named overlap, and the program keys.
        func classified(_ key: String) -> (carried: Bool, never: Bool) {
            (P.carried.contains { P.matches($0, key: key, caseInsensitiveSubsection: false) },
             P.neverCarried.contains { P.matches($0, key: key, caseInsensitiveSubsection: true) })
        }
        #expect(classified("fetch.fsck.skiplist").carried && classified("fetch.fsck.skiplist").never)
        for key in ["core.fsmonitor", "core.hookspath", "hook.x.command", "filter.y.clean", "alias.z",
                    "include.path", "includeif.gitdir:/x.path", "credential.helper", "gpg.ssh.program"] {
            #expect(classified(key).never, "\(key) is never carried")
            #expect(!classified(key).carried, "\(key) is in no carried pattern")
        }
        for key in ["user.name", "remote.origin.url", "branch.main.merge", "core.autocrlf", "merge.renormalize"] {
            #expect(classified(key).carried && !classified(key).never, "\(key) is carried")
        }
        // h3-sdk-fix-4-p2: `rerere.*` (review 6 R6-2, pinned off by a21) and `core.protectHFS`/`core.protectNTFS`
        // (decision 5) are never carried, in any letter case.
        for key in ["rerere.enabled", "rerere.autoupdate", "Rerere.Enabled", "core.protecthfs", "core.protectntfs",
                    "CORE.protectNTFS"] {
            #expect(classified(key).never && !classified(key).carried, "\(key) is never carried")
        }
        // Every `userFilesOnly` key is one `carried` matches.
        for pattern in P.userFilesOnly {
            #expect(P.carried.contains(pattern))
        }
        #expect(!P.inertQueryVerbs.contains("version"))

        // The app's final lists (review S12), copied in order: the sizes, and the entries the review found missing.
        // h3-sdk-fix-2, review SF3: r1r6's moves (`rebase.autostash` out of `carried`; the three index keys into
        // `neverCarried`), so the lists equal the app's again.
        // h3-sdk-fix-3: rounds 4b and 5a move `fetch.writecommitgraph`, `core.splitindex` and the two `splitindex.*`
        // keys from `carried` to the end of `neverCarried` (146 - 4, 103 + 4).
        // h3-sdk-fix-4-p2: `rerere.enabled`, `rerere.autoupdate`, `core.protecthfs` and `core.protectntfs` move from
        // `carried` to the end of `neverCarried` (142 - 4, 107 + 4).
        #expect(P.carried.count == 138)
        #expect(P.neverCarried.count == 111)
        #expect(P.userFilesOnly.count == 5)
        #expect(!classified("rebase.autostash").carried)
        for key in ["index.threads", "index.recordoffsettable", "index.recordendofindexentries", "Index.Threads"] {
            #expect(classified(key).never, "\(key) is never carried")
        }
        #expect(classified("index.maxpathlen").carried && !classified("index.maxpathlen").never)
        for key in ["commit.gpgsign", "tag.gpgsign", "user.signingkey", "format.outputdirectory",
                    "format.signaturefile", "gitcvs.dbdriver", "gitcvs.dbname", "gitcvs.logfile", "help.browser",
                    "help.htmlpath", "instaweb.browser", "sendemail.work.smtpserver"] {
            #expect(classified(key).never, "\(key) is never carried")
        }
    }

    // MARK: Refused arguments (3.12.4, H3-D89)

    @Test func sdkRefusesEveryCommitFormButAllowEmpty() {
        let refused = HostGitSDKProfile.refusedArgument(in:)
        #expect(refused(["commit", "-m", "x"]) == "commit")
        #expect(refused(["-c", "user.name=x", "commit", "-a", "-m", "x"]) == "commit")
        #expect(refused(["commit", "--amend", "--no-edit"]) == "commit")
        #expect(refused(["commit", "-m", "x", "--", "a.txt"]) == "commit")
        #expect(refused(["commit", "-m", "x", "--pathspec-from-file=f", "--pathspec-file-nul"]) == "commit")
        #expect(refused(["commit", "--allow-empty", "-m", "x"]) == nil)
        #expect(refused(["-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "x", "--", "a"]) == nil)
        // `--allow-empty` after `--` is a path, not the flag.
        #expect(refused(["commit", "-m", "x", "--", "--allow-empty"]) == "commit")

        // h3-sdk-fix-3: the app's fixed texts (`RefusedForms`).
        #expect(refused(["branch", "-m", "a", "b"]) == "branch -m")
        #expect(refused(["branch", "-M", "a", "b"]) == "branch -M")
        #expect(refused(["branch", "--move", "a", "b"]) == "branch --move")
        #expect(refused(["branch", "-D", "a"]) == nil)
        #expect(refused(["worktree", "prune"]) == "worktree prune")
        #expect(refused(["worktree", "repair"]) == "worktree repair")
        #expect(refused(["worktree", "remove", "p"]) == "worktree remove without --force")
        #expect(refused(["worktree", "remove", "--force", "p"]) == nil)
        #expect(refused(["worktree", "add", "--no-checkout", "--detach", "p", "HEAD"]) == nil)
        #expect(refused(["fetch", "--depth=1", "origin"]) == "--depth")
        #expect(refused(["fetch", "--unshallow"]) == "--unshallow")
        #expect(refused(["push", "--update-shallow", "o", "b"]) == "--update-shallow")
        #expect(refused(["status", "--porcelain=v2"]) == nil)
        #expect(refused(["read-tree", "-u", "-m", "HEAD"]) == nil)
    }

    // MARK: Pure replay and pointer (3.12.4)

    @Test func sdkReplayArgumentsRenameRemoveAndValueless() {
        let file = "/profile/config"
        let base = ["config", "--file", file]
        func replay(_ before: [(key: String, value: String?)], _ after: [(key: String, value: String?)],
                    _ verb: String, _ arguments: [String]) -> [[String]] {
            HostGitSDKProfile.replayArguments(
                before: before, after: after, verb: verb, arguments: arguments, configFile: file)
        }
        // `remote add`: two carried keys appended.
        let fetch = "+refs/heads/*:refs/remotes/origin/*"
        #expect(replay([], [("remote.origin.url", "https://h.example/r.git"), ("remote.origin.fetch", fetch)],
                       "remote", ["add", "origin", "https://h.example/r.git"])
            == [base + ["--add", "remote.origin.url", "https://h.example/r.git"],
                base + ["--add", "remote.origin.fetch", fetch]])
        // `arguments` are the arguments after the verb (what the SDK runner passes; review S3).
        #expect(replay([], [("branch.main.remote", "origin")], "push", ["-u", "origin", "main"])
            == [base + ["--add", "branch.main.remote", "origin"]])
        // The review's counter-example: a branch named like the verb. The old guess took `branch` for the verb and
        // lost the removal of the whole section.
        #expect(replay([("branch.branch.remote", "origin"), ("branch.branch.merge", "refs/heads/branch")], [],
                       "branch", ["-d", "branch"])
            == [base + ["--remove-section", "branch.branch"]])
        #expect(replay([("branch.branch.remote", "origin")], [], "branch", ["-D", "branch"])
            == [base + ["--remove-section", "branch.branch"]])
        // A changed value: unset, then add.
        #expect(replay([("user.name", "a")], [("user.name", "b")], "config", ["user.name", "b"])
            == [base + ["--unset-all", "user.name"], base + ["--add", "user.name", "b"]])
        // `remote rename`: the subsection is renamed, the user's uncarried keys go with it, nothing else changes.
        #expect(replay([("remote.old.url", "u")], [("remote.new.url", "u")], "remote", ["rename", "old", "new"])
            == [base + ["--rename-section", "remote.old", "remote.new"]])
        // `remote remove`: the only removal.
        #expect(replay([("remote.o.url", "u")], [], "remote", ["remove", "o"]) == [base + ["--remove-section", "remote.o"]])
        // A key that vanished otherwise is unset, never its section.
        #expect(replay([("remote.o.url", "u")], [], "config", ["--unset", "remote.o.url"])
            == [base + ["--unset-all", "remote.o.url"]])
        // Program keys and the user-files-only keys are never replayed.
        #expect(replay([], [("core.fsmonitor", "/x"), ("http.proxy", "p"), ("include.path", "f"), ("core.bare", "false")],
                       "config", []).isEmpty)
        // Valueless: an append of valued entries replays; anything that would need a valueless entry gives up, and the
        // give-up is the sentinel, never `[]` (review S3), whatever else was already computed.
        // (h3-sdk-fix-4-p2: `merge.renormalize`, a carried boolean, in place of `rerere.enabled`, no longer carried.)
        #expect(replay([("merge.renormalize", nil)], [("merge.renormalize", nil), ("merge.renormalize", "true")],
                       "config", [])
            == [base + ["--add", "merge.renormalize", "true"]])
        let gaveUp = HostGitSDKProfile.replayGaveUp
        #expect(gaveUp == [["--hydrangea-replay-gave-up"]])
        #expect(!gaveUp.contains { $0.starts(with: ["config", "--file"]) }, "no real argument list")
        #expect(replay([], [("branch.main.remote", "origin"), ("merge.renormalize", nil)], "config", []) == gaveUp)
        #expect(replay([("merge.renormalize", "true")], [("merge.renormalize", nil)], "config", []) == gaveUp)
        #expect(replay([("remote.o.url", "u"), ("merge.renormalize", "true")], [("merge.renormalize", nil)], "remote",
                       ["remove", "o"]) == gaveUp)
        // Nothing changed: nothing to replay.
        #expect(replay([("merge.renormalize", nil)], [("merge.renormalize", nil)], "config", []).isEmpty)
        // `rerere.*` is never replayed into the repository (h3-sdk-fix-4-p2).
        #expect(replay([], [("rerere.enabled", "true")], "config", ["rerere.enabled", "true"]).isEmpty)
    }

    @Test func sdkFixedPointerRewritesOnlyProfilePointers() {
        let fixed = HostGitSDKProfile.fixedPointer(
            Array("gitdir: /data/p/main/worktrees/lane-a\n".utf8), profileCommonDirectory: "/data/p/main",
            commonDirectory: "/repo/.git")
        #expect(fixed == Array("gitdir: /repo/.git/worktrees/lane-a\n".utf8))
        for content in ["gitdir: /repo/.git/worktrees/lane-a\n", "gitdir: /data/p/main/worktrees/a/b\n",
                        "gitdir: /data/p/main/worktrees/..\n", "gitdir: /data/p/main/worktrees\n",
                        "gitdir: data/p/main/worktrees/x\n", "/data/p/main/worktrees/x\n", ""] {
            #expect(HostGitSDKProfile.fixedPointer(
                Array(content.utf8), profileCommonDirectory: "/data/p/main", commonDirectory: "/repo/.git") == nil,
                "\(content) is left alone")
        }
    }

    // MARK: Path arithmetic (H3-D87, H3-D104)

    @Test func sdkProfilePathIsPerGitDirectory() {
        let main = HostGitSDKProfile.profilePath(commonDirectory: "/r/.git", adminDirectoryName: nil, root: "/root")
        let lane = HostGitSDKProfile.profilePath(commonDirectory: "/r/.git", adminDirectoryName: "lane-a", root: "/root")
        let other = HostGitSDKProfile.profilePath(commonDirectory: "/r/.git", adminDirectoryName: "main", root: "/root")
        let parts = main.split(separator: "/").map(String.init)
        #expect(parts.count == 3 && parts[0] == "root" && parts[2] == "main")
        #expect(parts[1].count == 16 && parts[1].allSatisfy { "0123456789abcdef".contains($0) })
        #expect((lane as NSString).deletingLastPathComponent == (main as NSString).deletingLastPathComponent)
        #expect((lane as NSString).lastPathComponent.hasPrefix("wt-"))
        #expect((lane as NSString).lastPathComponent.count == 19)
        // An admin directory named `main` cannot collide with the main checkout's profile.
        #expect(other != main && other != lane)
        #expect(HostGitSDKProfile.profilePath(commonDirectory: "/s/.git", adminDirectoryName: nil, root: "/root") != main)
    }

    // MARK: The root (3.12.7, H3-D64)

    @Test func emptyRootRefuses() {
        let key = HostGitSDKProfile.rootEnvironmentKey
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: ""]) == nil)
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: "relative/root"]) == nil)
    }
}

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

    @Test func sdkPruneNeverFollowsALinkedWorktreesDirectory() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let common = try makeFakeCommon(scratch.path("repo"))
        let missing = scratch.path("gone-lane")
        // A folder of the user's holding `docs/` and `photos/`, and an entry whose `gitdir` names a missing path.
        let user = scratch.path("user")
        for folder in ["docs", "photos"] {
            try FileManager.default.createDirectory(atPath: user + "/" + folder, withIntermediateDirectories: true)
            try writeText("keep\n", to: user + "/" + folder + "/file")
        }
        try makeAdminEntry(in: user, name: "stale", gitdir: missing + "/.git")

        // `<C>/worktrees` replaced by a link to it: refused before anything is removed.
        try FileManager.default.removeItem(atPath: common + "/worktrees")
        try FileManager.default.createSymbolicLink(atPath: common + "/worktrees", withDestinationPath: user)
        #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try HostGitSDKWorktreeAdmin.prune(commonDirectory: common, path: missing, profileRoot: nil)
        }
        for entry in ["docs/file", "photos/file", "stale/gitdir"] {
            #expect(FileManager.default.fileExists(atPath: user + "/" + entry))
        }

        // A real `worktrees` whose entry is itself a link to that folder: the link is never followed.
        try FileManager.default.removeItem(atPath: common + "/worktrees")
        try FileManager.default.createDirectory(atPath: common + "/worktrees", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: common + "/worktrees/linked", withDestinationPath: user + "/stale")
        #expect(try HostGitSDKWorktreeAdmin.prune(commonDirectory: common, path: missing, profileRoot: nil) == false)
        #expect(FileManager.default.fileExists(atPath: user + "/stale/gitdir"))

        // The stale entry goes; a locked one stays (git's prune skips it too); nothing while the path exists.
        try makeAdminEntry(in: common + "/worktrees", name: "gone", gitdir: missing + "/.git")
        try makeAdminEntry(in: common + "/worktrees", name: "held", gitdir: missing + "/.git")
        try writeText("reason\n", to: common + "/worktrees/held/locked")
        let present = scratch.path("present-lane")
        try FileManager.default.createDirectory(atPath: present, withIntermediateDirectories: false)
        try makeAdminEntry(in: common + "/worktrees", name: "live", gitdir: present + "/.git")
        #expect(try HostGitSDKWorktreeAdmin.prune(commonDirectory: common, path: present, profileRoot: nil) == false)
        #expect(try HostGitSDKWorktreeAdmin.prune(commonDirectory: common, path: missing, profileRoot: nil))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/gone"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/held/locked"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/live/gitdir"))
        #expect(kindOf(common + "/worktrees/linked") == S_IFLNK)
        #expect(FileManager.default.fileExists(atPath: user + "/docs/file"))
    }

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

    @Test func laneStaleEntriesRemovedOnlyUnderWorktrees() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = scratch.path("repo")
        let common = try makeFakeCommon(repo)
        let lane = scratch.path("lane")
        try makeAdminEntry(in: common + "/worktrees", name: "lane-a", gitdir: lane + "/.git")
        try makeAdminEntry(in: common + "/worktrees", name: "lane-b", gitdir: scratch.path("other") + "/.git")
        // Decoys of the same name outside `<C>/worktrees`, one naming the same lane.
        try makeAdminEntry(in: common, name: "lane-a", gitdir: lane + "/.git")
        try makeAdminEntry(in: repo, name: "lane-a", gitdir: lane + "/.git")

        try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "lane-a", profileRoot: nil)
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/lane-a"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/lane-b/gitdir"))
        #expect(FileManager.default.fileExists(atPath: common + "/lane-a/gitdir"))
        #expect(FileManager.default.fileExists(atPath: repo + "/lane-a/gitdir"))

        // The prune by path: only the entry under `worktrees` that names the gone lane.
        try makeAdminEntry(in: common + "/worktrees", name: "lane-a2", gitdir: lane + "/.git")
        #expect(try HostGitSDKWorktreeAdmin.prune(commonDirectory: common, path: lane, profileRoot: nil))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/lane-a2"))
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/lane-b/gitdir"))
        #expect(FileManager.default.fileExists(atPath: common + "/lane-a/gitdir"))
    }

    @Test func lanePointAdminNeverWritesOutsideWorktrees() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let common = try makeFakeCommon(scratch.path("repo"))
        let dotGit = scratch.path("lane/.git")
        // A lane `.git` naming a folder outside any `worktrees` folder: not a common directory, nothing written.
        let user = scratch.path("user")
        try FileManager.default.createDirectory(atPath: user + "/worktrees/x", withIntermediateDirectories: true)
        #expect(!HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: user, named: "x", pointingAt: dotGit))
        #expect(!FileManager.default.fileExists(atPath: user + "/worktrees/x/gitdir"))
        for name in ["..", ".", "", "x/y"] {
            #expect(!HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: common, named: name, pointingAt: dotGit))
        }
        #expect(!FileManager.default.fileExists(atPath: common + "/gitdir"))
        // An entry that is a link to a folder of the user's.
        try FileManager.default.createSymbolicLink(atPath: common + "/worktrees/evil", withDestinationPath: user)
        #expect(!HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: common, named: "evil", pointingAt: dotGit))
        #expect(!FileManager.default.fileExists(atPath: user + "/gitdir"))
        // A missing entry is not created.
        #expect(!HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: common, named: "absent", pointingAt: dotGit))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/absent"))
        // The real entry: the path and a newline, as `pointAdmin` wrote it.
        try makeAdminEntry(in: common + "/worktrees", name: "lane-a", gitdir: "/old/.git")
        #expect(HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: common, named: "lane-a", pointingAt: dotGit))
        #expect(try String(contentsOfFile: common + "/worktrees/lane-a/gitdir", encoding: .utf8) == dotGit + "\n")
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

    @Test func sdkFixUpRewritesOnlyThePathItWasGiven() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let common = try makeFakeCommon(scratch.path("repo"))
        let profile = scratch.path("root/abc/main")
        let worktree = scratch.path("wt")
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: false)
        try writeText("gitdir: \(profile)/worktrees/wt\n", to: worktree + "/.git")
        // The same pointer behind a linked path: not followed.
        let linked = scratch.path("linked-wt")
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: worktree)
        #expect(!HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: linked))
        #expect(try String(contentsOfFile: worktree + "/.git", encoding: .utf8) == "gitdir: \(profile)/worktrees/wt\n")
        #expect(HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: worktree))
        #expect(try String(contentsOfFile: worktree + "/.git", encoding: .utf8) == "gitdir: \(common)/worktrees/wt\n")
        // Nothing left to fix.
        #expect(!HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: worktree))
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

    @Test func sdkProfileMatchesPlainGitForSnapshotTrees() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        // Kinds: plain with ignores (`.gitignore`, `info/exclude`); `core.autocrlf` with `* text=auto` and CRLF content.
        let plain = try makeRepository(scratch.path("plain"))
        try writeText("ignored.txt\n", to: plain + "/.gitignore")
        try writeText("local.txt\n", to: plain + "/.git/info/exclude")
        let crlf = try makeRepository(scratch.path("crlf"))
        try appendText("[core]\n\tautocrlf = true\n", to: crlf + "/.git/config")
        try writeText("* text=auto\n", to: crlf + "/.gitattributes")
        try writeText("one\r\ntwo\r\n", to: crlf + "/windows.txt")
        for repo in [plain, crlf] {
            for name in ["a.txt", "ignored.txt", "local.txt", "dir/b.txt"] {
                try FileManager.default.createDirectory(
                    atPath: ((repo + "/" + name) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try writeText("content of \(name)\n", to: repo + "/" + name)
            }
            let profiled = scratch.path("profiled-\(UUID().uuidString)")
            let added = try await GitRunner().run(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": profiled])
            #expect(added.ok, "\(added.stderr)")
            let tree = try await GitRunner().run(["write-tree"], in: repo, env: ["GIT_INDEX_FILE": profiled])
            let plainIndex = scratch.path("plain-\(UUID().uuidString)")
            try plainGit(["add", "-A"], in: repo, environment: ["GIT_INDEX_FILE": plainIndex])
            let plainTree = try plainGit(["write-tree"], in: repo, environment: ["GIT_INDEX_FILE": plainIndex])
            #expect(tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == plainTree)
            #expect(!plainTree.isEmpty)
        }
    }

    @Test func rootFromAugmenterOnly() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let key = HostGitSDKProfile.rootEnvironmentKey
        let fallback = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [:]) == fallback)
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: ["PATH": "/usr/bin"]) == fallback)
        let handed = scratch.path("handed")
        #expect(HostGitSDKProfile.root(augmentedSearchEnvironment: [key: handed]) == handed)

        // A value in the call's own environment is never the root: the profile lands under the fallback.
        let decoy = scratch.path("decoy")
        try FileManager.default.createDirectory(atPath: decoy, withIntermediateDirectories: false)
        let repo = try makeRepository(scratch.path("repo"))
        let status = try await GitRunner().run(["status", "--porcelain=v2"], in: repo, env: [key: decoy])
        #expect(status.ok, "\(status.stderr)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: decoy).isEmpty)
        let profile = HostGitSDKProfile.profilePath(
            commonDirectory: repo + "/.git", adminDirectoryName: nil, root: fallback)
        #expect(FileManager.default.fileExists(atPath: profile + "/config"))

        // Review M2: the key is removed from the augmenter's input, so a pass-through augmenter (a login-shell PATH
        // widener, or the app's before it sets the key) cannot return the call's or the process's value as the root.
        let passThrough: @Sendable ([String: String]) -> [String: String] = { $0 }
        #expect(GitRunner.augmentedSearchEnvironment([key: decoy, "PATH": "/usr/bin"], passThrough) == ["PATH": "/usr/bin"])
        #expect(GitRunner.augmentedSearchEnvironment([key: decoy], { var e = $0; e[key] = handed; return e })[key]
            == handed, "only the augmenter's own value counts")

        // End to end, with the pass-through installed process-wide for this call only (restored afterwards, and only
        // while it is still ours, so a concurrent test's own augmenter is never undone), and the key in both the call's
        // and the process's environment.
        let processDecoy = scratch.path("process-decoy")
        try FileManager.default.createDirectory(atPath: processDecoy, withIntermediateDirectories: false)
        let token = UUID().uuidString
        let probeKey = "HYDRANGEA_TEST_AUGMENTER_PROBE"
        let previous = GitRunner.searchEnvironmentAugmenter
        GitRunner.searchEnvironmentAugmenter = { environment in
            guard environment[probeKey] == token else { return environment }
            return [probeKey: token, "owner": token]
        }
        setenv(key, processDecoy, 1)
        defer {
            unsetenv(key)
            if GitRunner.searchEnvironmentAugmenter?([probeKey: token])["owner"] == token {
                GitRunner.searchEnvironmentAugmenter = previous
            }
        }
        let other = try makeRepository(scratch.path("other"))
        let viaAugmenter = try await GitRunner().run(["status", "--porcelain=v2"], in: other, env: [key: decoy])
        #expect(viaAugmenter.ok, "\(viaAugmenter.stderr)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: decoy).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: processDecoy).isEmpty)
        let otherProfile = HostGitSDKProfile.profilePath(
            commonDirectory: other + "/.git", adminDirectoryName: nil, root: fallback)
        #expect(FileManager.default.fileExists(atPath: otherProfile + "/config"))
    }

    @Test func materializationRemoteAddReplayed() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let added = try await GitRunner().run(["remote", "add", "origin", "https://h.example/r.git"], in: repo)
        #expect(added.ok, "\(added.stderr)")
        #expect(try plainGit(["config", "--get", "remote.origin.url"], in: repo) == "https://h.example/r.git")
        #expect(try plainGit(["config", "--get", "remote.origin.fetch"], in: repo) == "+refs/heads/*:refs/remotes/origin/*")
        // Renamed through the profile: the subsection moves with the user's uncarried keys.
        try plainGit(["config", "remote.origin.skipFetchAll", "true"], in: repo)
        let renamed = try await GitRunner().run(["remote", "rename", "origin", "upstream"], in: repo)
        #expect(renamed.ok, "\(renamed.stderr)")
        #expect(try plainGit(["config", "--get", "remote.upstream.url"], in: repo) == "https://h.example/r.git")
        #expect(try plainGit(["config", "--get", "remote.upstream.skipfetchall"], in: repo) == "true")
    }

    @Test func laneWorktreePointerFixedUp() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let lane = scratch.path("lane-x")
        let added = try await GitRunner().run(
            ["worktree", "add", "--no-checkout", "--detach", lane, "HEAD"], in: repo, timeout: 120)
        #expect(added.ok, "\(added.stderr)")
        let pointer = try String(contentsOfFile: lane + "/.git", encoding: .utf8)
        #expect(pointer == "gitdir: \(repo)/.git/worktrees/lane-x\n")
        let gitdir = try String(contentsOfFile: repo + "/.git/worktrees/lane-x/gitdir", encoding: .utf8)
        #expect(gitdir.trimmingCharacters(in: .whitespacesAndNewlines) == lane + "/.git")
        #expect(try plainGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: lane) == repo + "/.git")
    }

    @Test func testCarriesRepositoryFiltersOnlyInDebug() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        try appendText("[filter \"strip\"]\n\tclean = cat\n\tsmudge = cat\n", to: repo + "/.git/config")
        let root = try makeRoot(scratch)
        let common = repo + "/.git"
        let plain = await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git")
        let built = try plain.get()
        #expect(built.requiredFilters == ["strip"])
        #expect(try !listing(built.directory + "/config").contains { $0.key.hasPrefix("filter.") })
        #if DEBUG
        let carried = await HostGitHardening.$testCarriesRepositoryFilters.withValue(true) {
            await HostGitSDKProfile.profileDirectory(
                commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git")
        }
        let withFilters = try carried.get()
        #expect(withFilters.requiredFilters.isEmpty)
        let keys = try listing(withFilters.directory + "/config").map { $0.key }
        #expect(keys.contains("filter.strip.clean") && keys.contains("filter.strip.smudge"))
        #endif
    }

    @Test func sdkReplayGivesUpWhenCommonIdentityDiffers() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        let before = try Data(contentsOf: URL(fileURLWithPath: common + "/config"))
        let arguments = [["config", "--file", "/unused/config", "--add", "remote.origin.url", "https://h.example/r.git"]]
        let elsewhere = try #require(identityOf(scratch.base))
        let refused = await HostGitSDKProfile.applyReplay(
            arguments: arguments, commonDirectory: common, commonIdentity: elsewhere, gitExecutable: "git",
            scratchRoot: scratch.base)
        #expect(!refused)
        #expect(try Data(contentsOf: URL(fileURLWithPath: common + "/config")) == before)
        #expect(kindOf(common + "/config.lock") == nil)

        let identity = try #require(identityOf(common))
        let installed = await HostGitSDKProfile.applyReplay(
            arguments: arguments, commonDirectory: common, commonIdentity: identity, gitExecutable: "git",
            scratchRoot: scratch.base)
        #expect(installed)
        #expect(try plainGit(["config", "--get", "remote.origin.url"], in: repo) == "https://h.example/r.git")
        #expect(kindOf(common + "/config.lock") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.base).allSatisfy { !$0.hasPrefix("replay-") })
    }

    @Test func sdkBuiltConfigRoundTripsExactly() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let values = [
            "line\n[core]\n\tfsmonitor = /injected", "quote\"back\\slash", "tab\tback\u{8}space", "semi;hash#",
            "  spaced  ", "cr\rlf\r\nend", "utf8 é ✓", "",
        ]
        for value in values { try plainGit(["config", "--add", "remote.origin.fetch", value], in: repo) }
        try plainGit(["config", "remote.we\"ird\\ ] é/.url", "https://h.example/x"], in: repo)
        let root = try makeRoot(scratch)
        let common = repo + "/.git"
        let built = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        let profile = try listing(built.directory + "/config")
        let source = try listing(common + "/config")
        #expect(profile.first?.key == "core.bare" && profile.first?.value == "false")
        // Every entry of `S/config` after `core.bare` is an entry of `<C>/config`, in order, byte for byte.
        #expect(isSubsequence(Array(profile.dropFirst()), of: source))
        let fetched = profile.filter { $0.key == "remote.origin.fetch" }.compactMap { $0.value }
        // h3-sdk-linux-1: git 2.39.5 itself does not round-trip a value holding CR (it writes it unquoted and reads the
        // CRs back as spaces); 2.43.7 and later do. Where git stored the values faithfully the profile must carry them
        // exactly; on such an older git it must carry exactly what git stored.
        let stored = source.filter { $0.key == "remote.origin.fetch" }.compactMap { $0.value }
        if stored == ["+refs/heads/*:refs/remotes/origin/*"] + values || stored == values {
            #expect(fetched == ["+refs/heads/*:refs/remotes/origin/*"] + values || fetched == values)
        } else {
            #expect(fetched == stored)
            let gitVersion = HostGitHardening.parsedVersion(try plainGit(["version"], in: repo))
            #expect(gitVersion.map { $0.major == 2 && $0.minor < 43 } == true,
                    "only git before 2.43 was seen to store these values differently: \(stored)")
        }
        #expect(profile.contains { $0.key == "remote.we\"ird\\ ] é/.url" && $0.value == "https://h.example/x" })
        #expect(!profile.contains { $0.key.lowercased().hasPrefix("core.fsmonitor") })
    }

    @Test func sdkBuiltConfigNeverCarriesFsmonitor() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        try appendText(
            """
            [core]
            \tfsmonitor = /marker
            \thooksPath = /marker
            \teditor = /marker
            \tsshCommand = /marker
            [hook "x"]
            \tcommand = /marker
            [filter "y"]
            \tclean = /marker
            [diff "y"]
            \ttextconv = /marker
            [alias]
            \tz = !/marker
            [include]
            \tpath = /marker
            [includeIf "gitdir:/"]
            \tpath = /marker
            [credential]
            \thelper = /marker
            [gpg]
            \tprogram = /marker
            [sequence]
            \teditor = /marker
            [uploadpack]
            \tpackObjectsHook = /marker
            [http]
            \tproxy = http://repository.example
            [branch "main"]
            \tmergeOptions = -s ours

            """, to: repo + "/.git/config")
        let root = try makeRoot(scratch)
        let common = repo + "/.git"
        let built = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        #expect(built.requiredFilters == ["y"])
        for file in ["config", "global"] {
            let entries = try listing(built.directory + "/" + file)
            #expect(!entries.contains { $0.value == "/marker" || $0.value == "!/marker" }, "\(file)")
            #expect(!entries.contains { $0.key == "core.fsmonitor" }, "\(file)")
        }
        #expect(try !listing(built.directory + "/config").contains { $0.key.hasPrefix("http.") })
        #expect(try !listing(built.directory + "/config").contains { $0.key.hasSuffix(".mergeoptions") })
    }

    @Test func sdkProfilePerGitDirectory() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        try plainGit(["worktree", "add", "-q", "--detach", scratch.path("wt"), "HEAD"], in: repo)
        let admin = common + "/worktrees/wt"
        #expect(HostGitSDKProfile.listedAdminDirectoryName(commonDirectory: common, gitDirectory: common) == .success(nil))
        #expect(HostGitSDKProfile.listedAdminDirectoryName(commonDirectory: common, gitDirectory: admin) == .success("wt"))
        #expect(HostGitSDKProfile.listedAdminDirectoryName(commonDirectory: common, gitDirectory: scratch.base)
            == .failure(.profileUnavailable))

        try plainGit(["config", "core.repositoryformatversion", "1"], in: repo)
        try plainGit(["config", "extensions.worktreeConfig", "true"], in: repo)
        try writeText("[user]\n\tname = linked-only\n[core]\n\tfsmonitor = /marker\n", to: admin + "/config.worktree")
        let root = try makeRoot(scratch)
        let main = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        let linked = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: admin, isBare: false, root: root, gitExecutable: "git").get()
        #expect(main.directory == HostGitSDKProfile.profilePath(commonDirectory: common, adminDirectoryName: nil, root: root))
        #expect(linked.directory
            == HostGitSDKProfile.profilePath(commonDirectory: common, adminDirectoryName: "wt", root: root))
        for profile in [main.directory, linked.directory] {
            for child in ["HEAD", "objects", "refs", "worktrees"] {
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: profile + "/" + child)
                    == common + "/" + child)
            }
        }
        // The linked worktree's own carried keys, included last; never the main checkout's, never a program key.
        let linkedConfig = try listing(linked.directory + "/config")
        #expect(linkedConfig.last?.key == "include.path" && linkedConfig.last?.value == "config.worktree-carried")
        let carried = try listing(linked.directory + "/config.worktree-carried")
        #expect(carried.count == 1 && carried.first?.key == "user.name" && carried.first?.value == "linked-only")
        #expect(try !listing(main.directory + "/config").contains { $0.key == "include.path" })
        #expect(!FileManager.default.fileExists(atPath: main.directory + "/config.worktree-carried"))

        // The admin directory removed by the user's own git: the next refresh's sweep removes its profile.
        try plainGit(["worktree", "remove", "--force", scratch.path("wt")], in: repo)
        try plainGit(["config", "user.email", "changed@example.invalid"], in: repo)
        _ = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        #expect(kindOf(linked.directory) == nil)
        #expect(FileManager.default.fileExists(atPath: main.directory + "/config"))
    }

    @Test func sdkValuelessAndBareRoundTrip() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        // (h3-sdk-fix-4-p2: `[merge] renormalize` in place of `[rerere] enabled`, which is no longer carried.)
        try appendText("[merge]\n\trenormalize\n[core]\n\tautocrlf\n", to: repo + "/.git/config")
        let root = try makeRoot(scratch)
        let common = repo + "/.git"
        let built = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        let entries = try listing(built.directory + "/config")
        #expect(entries.contains { $0.key == "merge.renormalize" && $0.value == nil })
        #expect(entries.contains { $0.key == "core.autocrlf" && $0.value == nil })
        #expect(try plainGit(["config", "--file", built.directory + "/config", "--bool", "merge.renormalize"], in: repo)
            == "true")

        let bare = scratch.path("bare.git")
        try plainGit(["init", "-q", "--bare", bare], in: scratch.base)
        let bareBuilt = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: bare, gitDirectory: bare, isBare: true, root: root, gitExecutable: "git").get()
        let bareEntries = try listing(bareBuilt.directory + "/config")
        #expect(bareEntries.first?.key == "core.bare" && bareEntries.first?.value == "true")
        #expect(bareEntries.filter { $0.key == "core.bare" }.count == 1)
    }

    // MARK: Integration finding I1: `<C>/worktrees` exists whenever a profiled call runs

    /// A repository that never had a linked worktree has no `<C>/worktrees`, and plain `git worktree prune` removes an
    /// emptied one while `S` is still fresh: either way `S/worktrees` would dangle and `worktree add` fail. The builder
    /// makes it on every call, through the descriptor of `C` that passed step 5a, never through a link.
    @Test func sdkWorktreesFolderEnsuredOnEveryCall() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        let git = GitRunner()
        #expect(kindOf(common + "/worktrees") == nil, "git init makes none")
        #expect(try await git.run(["status"], in: repo).ok)
        #expect(kindOf(common + "/worktrees") == S_IFDIR)
        // Removed again (as plain `git worktree prune` removes an empty one): the next call, on a fresh `S`, makes it.
        try FileManager.default.removeItem(atPath: common + "/worktrees")
        let added = try await git.run(["worktree", "add", "--detach", scratch.path("lane"), "HEAD"], in: repo, timeout: 120)
        #expect(added.ok, "\(added.stderr)")
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/lane/gitdir"))

        // A link at `<C>/worktrees` is refused by step 5a before anything is made, and its target gets nothing.
        let other = try makeRepository(scratch.path("other"))
        let user = scratch.path("user")
        try FileManager.default.createDirectory(atPath: user, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: other + "/.git/worktrees", withDestinationPath: user)
        await #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try await git.run(["worktree", "add", "--detach", scratch.path("lane2"), "HEAD"], in: other)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: user).isEmpty)
        #expect(kindOf(other + "/.git/worktrees") == S_IFLNK)
    }

    // MARK: Review M1: the user's own data keys reach `S/global`

    /// No repository-local identity: the follower's `commit-tree` form gets the user's identity through the profile.
    /// The user's global file is a fixture, through the listing's own `GIT_CONFIG_GLOBAL` (DEBUG task-local), never the
    /// real user's. An include of that file which lies in the work tree is the agent's, and is not kept.
    @Test func sdkGlobalCarriesUsersDataKeys() async throws {
        #if DEBUG
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"), localIdentity: false)
        try FileManager.default.createDirectory(atPath: scratch.path("home"), withIntermediateDirectories: false)
        let excludes = scratch.path("home/ignore-global")
        try writeText("*.log\n", to: excludes)
        let agentInclude = repo + "/agent.gitconfig"
        try writeText("[user]\n\temail = agent@example.invalid\n[core]\n\tautocrlf = input\n", to: agentInclude)
        let global = scratch.path("home/gitconfig")
        try writeText(
            """
            [user]
            \tname = Fixture User
            \temail = fixture@example.invalid
            [core]
            \tautocrlf = false
            \texcludesFile = \(excludes)
            \tfsmonitor = /marker
            [init]
            \tdefaultObjectFormat = sha1
            [include]
            \tpath = \(agentInclude)

            """, to: global)
        try await HostGitSDKProfile.$testUserGlobalConfig.withValue(global) {
            let root = try makeRoot(scratch)
            let common = repo + "/.git"
            let built = try await HostGitSDKProfile.profileDirectory(
                commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
            let entries = try listing(built.directory + "/global")
            func value(_ key: String) -> [String?] { entries.filter { $0.key == key }.map { $0.value } }
            #expect(value("user.name") == ["Fixture User"])
            #expect(value("user.email") == ["fixture@example.invalid"], "the work tree's include is not kept")
            #expect(value("core.autocrlf") == ["false"])
            #expect(value("core.excludesfile") == [excludes], "the user's own file, by path, as the app passes it")
            #expect(value("core.fsmonitor").isEmpty)
            #expect(value("init.defaultobjectformat").isEmpty, "no-location calls only")

            // The follower's `commit-tree` argument list, through the runner: the user's identity, from `S/global`.
            let git = GitRunner()
            let tree = try await git.run(["write-tree"], in: repo)
            #expect(tree.ok, "\(tree.stderr)")
            let head = try plainGit(["rev-parse", "HEAD"], in: repo)
            let commit = try await git.run(
                ["commit-tree", "--no-gpg-sign", tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "-p", head,
                 "-m", "follower"], in: repo)
            #expect(commit.ok, "\(commit.stderr)")
            let sha = commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(try plainGit(["log", "-1", "--format=%an <%ae>|%cn <%ce>", sha], in: repo)
                == "Fixture User <fixture@example.invalid>|Fixture User <fixture@example.invalid>")

            // The user's excludes file applies through the profile.
            try writeText("x\n", to: repo + "/build.log")
            try writeText("x\n", to: repo + "/kept.txt")
            let status = try await git.run(["status", "--porcelain", "--untracked-files=all"], in: repo)
            #expect(status.ok, "\(status.stderr)")
            #expect(status.stdout.contains("kept.txt") && !status.stdout.contains("build.log"), "\(status.stdout)")
        }
        #endif
    }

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

    /// Protects `builtProfile`'s `workTree` parameter and `repositoryRoots` (the location's work tree, never the
    /// agent-written `gitdir` of the admin directory). Without it the admin directory's `gitdir` naming an outside folder
    /// makes a file there "inside the work tree", and it is copied into `S/info`.
    @Test func sdkCopySourceIsTheLocationsWorkTreeNotTheAdminGitdir() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let linked = scratch.path("linked")
        try plainGit(["worktree", "add", "-q", "--detach", linked, "HEAD"], in: repo)
        let outside = scratch.path("outside")
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try writeText("TOKEN-SF1a\n", to: outside + "/config")
        let admin = repo + "/.git/worktrees/linked"
        try enableWorktreeConfig(repo + "/.git", "")
        try writeText("[core]\n\texcludesFile = \(outside)/config\n", to: admin + "/config.worktree")
        // The race of review SF1(a): the back-link checked by the location, then rewritten before the build.
        try writeText(outside + "/.git\n", to: admin + "/gitdir")
        let built = try await HostGitSDKProfile.builtProfile(
            commonDirectory: repo + "/.git", gitDirectory: admin, isBare: false, root: try makeRoot(scratch),
            gitExecutable: "git", workTree: linked
        ).get()
        #expect(built.stagingUnavailable)
        #expect(kindOf(built.directory + "/info/excludes-repository") == nil)
    }

    /// Protects `readBelow` (a descriptor walk, no link in any component) and the lexical classification: a value
    /// reached through a link of the work tree is refused even when the link points into the repository (the old
    /// `realpath` placed both inside `C` and copied them); `<C>/info/attributes` is a source.
    @Test func sdkCopySourcesAreLexicalAndLinkFree() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let git = GitRunner()
        let index = scratch.path("index")
        func stage() async throws -> GitCommandResult {
            try await git.run(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": index])
        }
        #expect(symlink(repo + "/.git", repo + "/lnk") == 0)
        try writeText("lnk\n", to: repo + "/.git/info/exclude")
        try writeText("*.tmp\n", to: repo + "/.git/description")
        for value in ["lnk/description", repo + "/lnk/info/exclude"] {
            try plainGit(["config", "core.attributesFile", value], in: repo)
            await #expect(throws: HostGitSDKRefusal.profileUnavailable, "\(value)") { _ = try await stage() }
        }
        try writeText("*.bin binary\n", to: repo + "/.git/info/attributes")
        try plainGit(["config", "core.attributesFile", repo + "/.git/info/attributes"], in: repo)
        #expect(try await stage().ok)
        let profile = HostGitSDKProfile.profilePath(
            commonDirectory: repo + "/.git", adminDirectoryName: nil,
            root: try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil)))
        #expect(FileManager.default.contents(atPath: profile + "/info/attributes-repository") == Data("*.bin binary\n".utf8))
    }

    /// Protects `usersOwnNamedFile` (source c): the repository naming the very file the user's own global config names
    /// for the same key is copied; another file outside the repository is not. Without it the first is refused too.
    @Test func sdkRepositoryNamingTheUsersOwnFileIsCopied() async throws {
        #if DEBUG
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        try FileManager.default.createDirectory(atPath: scratch.path("home"), withIntermediateDirectories: false)
        let usersFile = scratch.path("home/ignore")
        try writeText("*.tmp\n", to: usersFile)
        let global = scratch.path("home/gitconfig")
        try writeText("[core]\n\texcludesFile = \(usersFile)\n", to: global)
        let index = scratch.path("index")
        try await HostGitSDKProfile.$testUserGlobalConfig.withValue(global) {
            let git = GitRunner()
            try plainGit(["config", "core.excludesFile", usersFile], in: repo)
            #expect(try await git.run(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": index]).ok)
            let profile = HostGitSDKProfile.profilePath(
                commonDirectory: repo + "/.git", adminDirectoryName: nil,
                root: try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil)))
            #expect(FileManager.default.contents(atPath: profile + "/info/excludes-repository") == Data("*.tmp\n".utf8))
            try writeText("*.log\n", to: scratch.path("home/other"))
            try plainGit(["config", "core.excludesFile", scratch.path("home/other")], in: repo)
            await #expect(throws: HostGitSDKRefusal.profileUnavailable) {
                _ = try await git.run(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": index])
            }
        }
        #endif
    }

    // MARK: Review S4: the `config.worktree` copy of the fix-up, ported from the app with its tests

    @Test func sdkFixUpCopiesFilteredWorktreeConfigIntoNewAdminDirectoryOnly() throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        let profile = HostGitSDKProfile.profilePath(commonDirectory: common, adminDirectoryName: nil, root: scratch.path("root"))
        // The worktrees are added before the extension is on, so git itself copies nothing.
        let w1 = scratch.path("w1")
        let w2 = scratch.path("w2")
        for path in [w1, w2] { try plainGit(["worktree", "add", "-q", "--detach", path, "HEAD"], in: repo) }
        try makeAdminEntry(in: common + "/worktrees", name: "other", gitdir: scratch.path("other") + "/.git")
        try enableWorktreeConfig(
            common, "[core]\n\tsparseCheckout = true\n\tworktree = /elsewhere\n[user]\n\tname = Sparse\n")
        // `w2`'s admin directory names another folder: its pointer is fixed, but nothing is copied into it.
        try writeText(scratch.path("elsewhere") + "/.git\n", to: common + "/worktrees/w2/gitdir")
        for (path, name) in [(w1, "w1"), (w2, "w2")] {
            try writeText("gitdir: \(profile)/worktrees/\(name)\n", to: path + "/.git")
            #expect(HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: path))
            #expect(try String(contentsOfFile: path + "/.git", encoding: .utf8) == "gitdir: \(common)/worktrees/\(name)\n")
        }
        let expected: [(key: String, value: String?)] = [("core.sparsecheckout", "true"), ("user.name", "Sparse")]
        #expect(sameListing(try listing(common + "/worktrees/w1/config.worktree"), expected))
        #expect(kindOf(common + "/worktrees/w2/config.worktree") == nil)
        #expect(kindOf(common + "/worktrees/other/config.worktree") == nil)

        // The pointer already names `<C>/worktrees/<n>` (git 2.56 writes that form): nothing to rewrite, the copy is
        // made all the same.
        try FileManager.default.removeItem(atPath: common + "/worktrees/w1/config.worktree")
        #expect(!HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: w1))
        #expect(sameListing(try listing(common + "/worktrees/w1/config.worktree"), expected))

        // Without the extension git makes no copy, and neither does the fix-up.
        try FileManager.default.removeItem(atPath: common + "/worktrees/w1/config.worktree")
        try plainGit(["--git-dir=" + common, "config", "extensions.worktreeConfig", "false"], in: scratch.base)
        try writeText("gitdir: \(profile)/worktrees/w1\n", to: w1 + "/.git")
        #expect(HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: w1))
        #expect(kindOf(common + "/worktrees/w1/config.worktree") == nil)
    }

    @Test func sdkFixUpDropsOnlyTrueCoreBare() throws {
        // Each source against plain git's own copy (`copy_filtered_worktree_config`), compared by git's listing; the
        // pointer in the `S` form for even variants and already in the `<C>` form for odd ones.
        let variants = [
            "\tbare = true\n", "\tbare = false\n", "\tbare\n", "\tbare = yes\n", "\tbare = true\n\tbare = false\n",
            "\tworktree = /elsewhere\n", "\tbare = true\n\tworktree = /elsewhere\n\tfilemode = false\n",
        ]
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        for (index, variant) in variants.enumerated() {
            let source = "[core]\n" + variant + "[user]\n\tname = Copied\n"
            let plain = try makeRepository(scratch.path("plain\(index)"))
            try enableWorktreeConfig(plain + "/.git", source)
            let plainPath = scratch.path("plain-wt\(index)")
            try plainGit(["--git-dir=" + plain + "/.git", "worktree", "add", "-q", "--detach", plainPath, "HEAD"],
                         in: scratch.base)
            let gitsCopy = try listing(plain + "/.git/worktrees/plain-wt\(index)/config.worktree")

            let ours = try makeRepository(scratch.path("ours\(index)"))
            let common = ours + "/.git"
            let path = scratch.path("ours-wt\(index)")
            try plainGit(["worktree", "add", "-q", "--detach", path, "HEAD"], in: ours)
            try enableWorktreeConfig(common, source)
            let profile = HostGitSDKProfile.profilePath(
                commonDirectory: common, adminDirectoryName: nil, root: scratch.path("root"))
            if index.isMultiple(of: 2) {
                try writeText("gitdir: \(profile)/worktrees/ours-wt\(index)\n", to: path + "/.git")
            }
            _ = HostGitSDKProfile.fixUpWorktree(commonDirectory: common, profileDirectory: profile, path: path)
            let ourCopy = try listing(common + "/worktrees/ours-wt\(index)/config.worktree")
            #expect(sameListing(ourCopy, gitsCopy), "variant \(index)")
            #expect(!ourCopy.contains(where: { $0.key == "core.worktree" }), "variant \(index)")
        }
        // Two `core.worktree` entries: git's unset refuses a multi-valued key and keeps both; the fix-up drops every
        // one (3.12.4: "every `core.worktree`"), the safe side, as the app's.
        let repo = try makeRepository(scratch.path("two"))
        let path = scratch.path("two-wt")
        try plainGit(["worktree", "add", "-q", "--detach", path, "HEAD"], in: repo)
        try enableWorktreeConfig(repo + "/.git", "[core]\n\tworktree = /a\n\tworktree = /b\n[user]\n\tname = Copied\n")
        let profile = HostGitSDKProfile.profilePath(
            commonDirectory: repo + "/.git", adminDirectoryName: nil, root: scratch.path("root"))
        try writeText("gitdir: \(profile)/worktrees/two-wt\n", to: path + "/.git")
        _ = HostGitSDKProfile.fixUpWorktree(commonDirectory: repo + "/.git", profileDirectory: profile, path: path)
        #expect(sameListing(try listing(repo + "/.git/worktrees/two-wt/config.worktree"), [("user.name", "Copied")]))
    }

    // MARK: Review S9: config writes and refreshes are serial per repository

    @Test func sdkRefreshWaitsForAHeldConfigWrite() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        let git = GitRunner()
        #expect(try await git.run(["status"], in: repo).ok)
        #expect(HostGitHardening.isConfigWriting(["remote", "add", "o", "u"]))
        #expect(HostGitHardening.isConfigWriting(["push", "-u", "origin", "main"]))
        #expect(HostGitHardening.isConfigWriting(["branch", "-d", "x"]))
        #expect(HostGitHardening.isConfigWriting(["config", "user.name", "x"]))
        #expect(!HostGitHardening.isConfigWriting(["config", "--get", "user.name"]))
        #expect(!HostGitHardening.isConfigWriting(["status"]))

        // While a config-writing call holds `C`, a call whose profile needs a refresh waits; it runs once released.
        let hold = await HostGitSDKProfile.holdRepository(commonDirectory: common)
        try plainGit(["config", "user.email", "changed@example.invalid"], in: repo)
        let finished = Flag()
        let waiting = Task { () -> Bool in
            let result = try? await git.run(["status", "--porcelain=v2"], in: repo)
            finished.set()
            return result?.ok == true
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(!finished.value, "the refresh waited for the held config write")
        hold.release()
        #expect(await waiting.value)

        // Concurrent config-writing calls: each holds `C` from its before-listing to its replay, so none is lost.
        let names = (0..<6).map { "r\($0)" }
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            for name in names {
                group.addTask {
                    (try? await git.run(["remote", "add", name, "https://h.example/\(name).git"], in: repo))?.ok == true
                }
            }
            var all: [Bool] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.count == names.count && outcomes.allSatisfy { $0 })
        for name in names {
            #expect(try plainGit(["config", "--get", "remote.\(name).url"], in: repo) == "https://h.example/\(name).git")
        }

        // Review SF6, the deterministic case: a refresh-triggering call is started exactly between the config-writing
        // call's git write of `S/config` and its replay (the DEBUG seam `testBeforeReplay`), not by sleeps. Without the
        // hold that refresh re-renders `S/config` from `<C>/config` first, the replay then sees no change and the remote
        // is lost; with it the refresh waits for the release. The bounded wait only tells "blocked" from "finished".
        #if DEBUG
        let fired = Flag()
        let refreshed = Flag()
        let finishedInsideTheWindow = Flag()
        let added = try await HostGitHardening.$testBeforeReplay.withValue({
            guard !fired.value else { return }
            fired.set()
            Task.detached {
                _ = try? await git.run(["status", "--porcelain"], in: repo)
                refreshed.set()
            }
            for _ in 0..<60 where !refreshed.value { try? await Task.sleep(nanoseconds: 50_000_000) }
            if refreshed.value { finishedInsideTheWindow.set() }
        }) {
            try await git.run(["remote", "add", "seam", "https://h.example/seam.git"], in: repo)
        }
        #expect(fired.value)
        #expect(added.ok, "\(added.stderr)")
        #expect(!finishedInsideTheWindow.value, "the refresh did not wait for the held config write")
        #expect(try plainGit(["config", "--get", "remote.seam.url"], in: repo) == "https://h.example/seam.git")
        for _ in 0..<200 where !refreshed.value { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(refreshed.value, "the refresh ran once released")
        #endif
    }
}

/// h3-sdk-fix-3: the app's rounds 4b, 5a (the lists), r1r6 fix 2 (values, leftovers) and d-fix-3 / 6a (the refusal table).
@Suite("Host git profile (SDK): h3-sdk-fix-3", .serialized)
struct HostGitProfileFix3Tests {
    /// Protects the moves of `fetch.writecommitgraph` (round 4b) and `core.splitindex`, `splitindex.maxpercentchange`,
    /// `splitindex.sharedindexexpire` (round 5a) out of `carried` into `neverCarried`, in any spelling; the neighbours stay
    /// carried. Without them each key is carried and never matched by `neverCarried`.
    @Test func commitGraphAndSplitIndexKeysAreNeverCarried() {
        typealias P = HostGitSDKProfile
        func carried(_ key: String) -> Bool { P.carried.contains { P.matches($0, key: key, caseInsensitiveSubsection: false) } }
        func never(_ key: String) -> Bool { P.neverCarried.contains { P.matches($0, key: key, caseInsensitiveSubsection: true) } }
        for key in ["fetch.writecommitgraph", "Fetch.WriteCommitGraph", "core.splitindex", "core.splitIndex",
                    "splitindex.maxpercentchange", "splitIndex.sharedIndexExpire"] {
            #expect(!carried(key) && never(key), "\(key)")
        }
        for key in ["fetch.prune", "fetch.prunetags", "core.untrackedcache", "index.version", "index.sparse",
                    "core.sparsecheckout"] {
            #expect(carried(key) && !never(key), "\(key)")
        }
        // h3-sdk-fix-4-p2 decisions 2 and 5: `rerere.enabled`, `rerere.autoupdate`, `core.protecthfs`,
        // `core.protectntfs` are now appended after these four.
        #expect(Array(P.neverCarried.suffix(8).prefix(4))
            == ["fetch.writecommitgraph", "core.splitindex", "splitindex.maxpercentchange", "splitindex.sharedindexexpire"])
    }

    /// Protects `refusedArgument`'s port of the app's table (d-fix-3 item 7, round 6a SF4): `rm` without force, the
    /// sequencer actions by any prefix (`--edit` exempt for cherry-pick and revert), strategies, `submodule`,
    /// `sparse-checkout`, `bisect run`, and the prefix forms of `--move`, `--force` and the shallow flags. Without it
    /// every refused form below returns nil.
    @Test func refusalTableIsTheApps() {
        let refused = HostGitSDKProfile.refusedArgument(in:)
        let table: [([String], String)] = [
            (["rm", "a.txt"], "rm without --force"), (["rm", "--cached", "--", "sm"], "rm without --force"),
            (["rebase", "--continue"], "rebase --continue"), (["rebase", "--cont"], "rebase --continue"),
            (["rebase", "--sk"], "rebase --skip"), (["rebase", "--edit-t"], "rebase --edit-todo"),
            (["am", "--con"], "am --continue"), (["cherry-pick", "--continue"], "cherry-pick --continue"),
            (["revert", "--skip"], "revert --skip"), (["merge", "-s", "ours", "x"], "merge --strategy"),
            (["merge", "--strategy=ours", "x"], "merge --strategy"), (["merge", "--strat", "ours", "x"], "merge --strategy"),
            (["rebase", "-sours", "x"], "rebase --strategy"), (["submodule", "update"], "submodule"),
            (["sparse-checkout", "set", "a"], "sparse-checkout"), (["bisect", "run", "sh"], "bisect run"),
            (["branch", "--mov", "a", "b"], "branch --move"), (["fetch", "--dept=1", "o"], "--depth"),
            (["fetch", "--unsh"], "--unshallow"), (["worktree", "remove", "--f", "p"], "worktree remove without --force"),
        ]
        for (args, expected) in table {
            #expect(refused(args) == expected, "\(args)")
        }
        for args: [String] in [
            ["rm", "-f", "a"], ["rm", "-rf", "a"], ["rm", "--force", "a"], ["rm", "--for", "a"], ["rm", "-q", "-f", "--", "a"],
            ["cherry-pick", "--edit", "x"], ["revert", "--edit", "x"], ["rebase", "--abort"], ["merge", "--abort"],
            ["merge", "--ff-only", "--quiet", "x"], ["merge", "-m", "-s", "x"], ["bisect", "start"],
            ["worktree", "remove", "--forc", "p"], ["worktree", "remove", "-ff", "p"], ["rebase", "--", "--continue"],
            ["branch", "-u", "-m", "x"],
        ] {
            #expect(refused(args) == nil, "\(args)")
        }
    }

    #if DEBUG
    /// Protects the value rule in `compose`'s extension loop and the hard guard by value in `configText`
    /// (`refusedValue`, the app's r1r6 fix 2): a `-`-leading or valueless `extensions.partialClone`, a promisor or
    /// partial-clone-filter remote named `-…`, and an `extensions.refStorage` that is not exactly `files` (`reftable`
    /// too since h3-sdk-fix-4-p2) (here from the user's global file, which git itself ignores for extensions, so only the guard can keep it out of
    /// `S/global`) make the profile unavailable; `S` is not built and no marker runs. Honest `files`, `origin` and
    /// `remote.-x.url` still build. Without the fix every refused case builds and carries the value.
    @Test func valuesGitTakesAsMoreThanANameMakeTheProfileUnavailable() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let marker = scratch.path("MARKER")
        let program = try makeMarkerProgram(scratch.path("upload-pack.sh"), marker: marker)
        try FileManager.default.createDirectory(atPath: scratch.path("home"), withIntermediateDirectories: false)
        let emptyGlobal = scratch.path("home/empty")
        try writeText("", to: emptyGlobal)
        let root = try makeRoot(scratch)
        func build(_ repositoryConfig: String, global: String? = nil) async throws -> Bool {
            let repo = try makeRepository(scratch.path("repo-\(UUID().uuidString)"))
            try appendText(repositoryConfig, to: repo + "/.git/config")
            var globalPath = emptyGlobal
            if let global {
                globalPath = scratch.path("home/global-\(UUID().uuidString)")
                try writeText(global, to: globalPath)
            }
            return await HostGitSDKProfile.$testUserGlobalConfig.withValue(globalPath) {
                let common = repo + "/.git"
                let built = await HostGitSDKProfile.profileDirectory(
                    commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git")
                if case .success(let profile) = built {
                    let text = (try? String(contentsOfFile: profile.directory + "/config", encoding: .utf8)) ?? ""
                    #expect(!text.contains("upload-pack"), "a refused value was carried")
                    return true
                }
                return false
            }
        }
        let refused: [(String, String?)] = [
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tpartialClone = --upload-pack=\(program)\n", nil),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tpartialClone\n", nil),
            ("[remote \"--upload-pack=\(program)\"]\n\tpromisor = true\n", nil),
            ("[remote \"-x\"]\n\tpartialCloneFilter = blob:none\n", nil),
            ("", "[extensions]\n\trefStorage = files://\(scratch.path("outside"))\n"),
            ("", "[extensions]\n\trefStorage = FILES\n"),
            ("", "[extensions]\n\tpartialClone = -x\n"),
            // h3-sdk-fix-4-p2 (review 6 R6-1): `reftable` is no longer a value the guard lets through.
            ("", "[extensions]\n\trefStorage = reftable\n"),
        ]
        for (number, item) in refused.enumerated() {
            #expect(try await build(item.0, global: item.1) == false, "case \(number)")
        }
        #expect(!FileManager.default.fileExists(atPath: marker))
        for (config, global) in [
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\trefStorage = files\n", nil),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tpartialClone = origin\n", nil),
            ("[remote \"-x\"]\n\turl = https://h.example/x.git\n", nil),
        ] as [(String, String?)] {
            #expect(try await build(config, global: global), "\(config)\(global ?? "")")
        }
    }
    #endif

    /// Protects `sweepLeftovers` and its two call sites (after a build, before a refresh; the app's r1r6 fix 2 item 3):
    /// the builder's own scratch entries older than ten minutes are removed (`P/.read-*`, `P/.build-*`, `P/.stale-*`,
    /// the root's `replay-*` and `listing-*`), younger ones are kept. Without it every planted entry stays.
    @Test func builderLeftoversSweptWhenOld() async throws {
        let scratch = try ProfileScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let common = repo + "/.git"
        let root = try makeRoot(scratch)
        let first = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        let folder = (first.directory as NSString).deletingLastPathComponent
        let old = Date(timeIntervalSinceNow: -700)
        let manager = FileManager.default
        func plant(_ path: String, directory: Bool, at date: Date) throws {
            if directory {
                try manager.createDirectory(atPath: path, withIntermediateDirectories: false)
                try writeText("x\n", to: path + "/inside")
            } else {
                try writeText("x\n", to: path)
            }
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
        let oldEntries = [
            (folder + "/.read-old", false), (folder + "/.build-old", true), (folder + "/.stale-old", true),
            (root + "/replay-old", true), (root + "/listing-old", true),
        ]
        let newEntries = [(folder + "/.read-new", false), (root + "/replay-new", true), (root + "/listing-new", true)]
        for (path, directory) in oldEntries { try plant(path, directory: directory, at: old) }
        for (path, directory) in newEntries { try plant(path, directory: directory, at: Date()) }
        // A changed repository config makes the next call a refresh.
        try plainGit(["config", "user.email", "changed@example.invalid"], in: repo)
        _ = try await HostGitSDKProfile.profileDirectory(
            commonDirectory: common, gitDirectory: common, isBare: false, root: root, gitExecutable: "git").get()
        for (path, _) in oldEntries { #expect(!manager.fileExists(atPath: path), "\(path) stayed") }
        for (path, _) in newEntries { #expect(manager.fileExists(atPath: path), "\(path) was removed") }
    }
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

/// A profile root: a 0700 directory of the test's.
private func makeRoot(_ scratch: ProfileScratch) throws -> String {
    let root = scratch.path("root")
    try FileManager.default.createDirectory(
        atPath: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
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

/// `extensions.worktreeConfig` on (format version 1), and the main checkout's `config.worktree` holding `text`.
private func enableWorktreeConfig(_ common: String, _ text: String) throws {
    try plainGit(["--git-dir=" + common, "config", "core.repositoryformatversion", "1"], in: "/")
    try plainGit(["--git-dir=" + common, "config", "extensions.worktreeConfig", "true"], in: "/")
    try writeText(text, to: common + "/config.worktree")
}

/// Two listings equal, keys and values byte for byte, nil matching only nil.
private func sameListing(_ left: [(key: String, value: String?)], _ right: [(key: String, value: String?)]) -> Bool {
    left.count == right.count && isSubsequence(left, of: right)
}

/// A flag set once from another task.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.withLock { isSet = true } }
    var value: Bool { lock.withLock { isSet } }
}

/// `git config --file <path> --null --list`, valueless entries kept as nil.
private func listing(_ path: String) throws -> [(key: String, value: String?)] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "config", "--file", path, "--null", "--list"]
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw PlainGitFailure(arguments: ["config", "--file", path], status: process.terminationStatus)
    }
    return [UInt8](data).split(separator: 0, omittingEmptySubsequences: true).map {
        token -> (key: String, value: String?) in
        guard let newline = token.firstIndex(of: 0x0A) else { return (String(decoding: token, as: UTF8.self), nil) }
        return (String(decoding: token[token.startIndex..<newline], as: UTF8.self),
                String(decoding: token[(newline + 1)...], as: UTF8.self))
    }
}

/// Whether `part` appears in `whole` in order, keys and values byte for byte, nil matching only nil.
private func isSubsequence(_ part: [(key: String, value: String?)], of whole: [(key: String, value: String?)]) -> Bool {
    func same(_ a: (key: String, value: String?), _ b: (key: String, value: String?)) -> Bool {
        guard Array(a.key.utf8) == Array(b.key.utf8) else { return false }
        switch (a.value, b.value) {
        case (nil, nil): return true
        case (let x?, let y?): return Array(x.utf8) == Array(y.utf8)
        default: return false
        }
    }
    var index = 0
    entries: for entry in part {
        while index < whole.count {
            let candidate = whole[index]
            index += 1
            if same(candidate, entry) { continue entries }
        }
        return false
    }
    return true
}

#endif
