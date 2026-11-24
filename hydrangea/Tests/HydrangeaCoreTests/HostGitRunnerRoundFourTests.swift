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

// h3-sdk-fix-4-p2: the package's hardened git brought to the app's decisions of delta reviews 6, 7 and 8, the byte
// review (10) and integration round 4a. One test (or more) per decision; each fails on the code before this round (the
// report, `.orchestra-notes/h3-sdk-fix-4-p2.md`, says why for each). Real git runs only in throwaway folders, with no
// system or global config, and through the runner with the builder's DEBUG seams set to fixtures.

#if !os(Windows)
@Suite("Host git (SDK): round four of the package's fixes", .serialized)
struct HostGitRunnerRoundFourTests {
    // MARK: Decision 2: rerere off (a21), and the caps the prefix margin rests on (R6-2, R6-7)

    /// Protects a21 in `fixedPins` and the two caps in `prepare` (`maxCallerLeadingArguments`,
    /// `maxCallerConfigEntries`). Before this round: no a21, 49 leading `-c` pairs prepared, and a `GIT_CONFIG_COUNT`
    /// of 1025 whose entry 1024 names a fixed key was prepared (only the first 1024 entries were looked at).
    @Test func rerereIsPinnedOffAndTheCallersEntriesAreCapped() throws {
        let pins = HostGitHardening.fixedPins()
        #expect(Array(pins.suffix(4)) == ["-c", "core.splitIndex=false", "-c", "rerere.enabled=false"])
        #expect(pins.count == 60)

        let fortyEight = (0..<48).flatMap { ["-c", "x.k\($0)=v"] }
        let prepared = try #require(r4Prepare(fortyEight + ["status"]).successValue)
        #expect(prepared.arguments.contains("rerere.enabled=false"))
        #expect(prepared.arguments.count - 97 <= HostGitHardening.maxPrefixCount)
        let fortyNine = (0..<49).flatMap { ["-c", "x.k\($0)=v"] }
        #expect(r4Prepare(fortyNine + ["status"]).failureValue == .verbRefusedInProfile)
        #expect(r4Prepare(Array(repeating: "-C", count: 98) + ["status"]).failureValue == .verbRefusedInProfile)

        func count(_ value: String, keys: [Int: String] = [:]) -> [String: String] {
            var environment = ["GIT_CONFIG_COUNT": value]
            for (index, key) in keys {
                environment["GIT_CONFIG_KEY_\(index)"] = key
                environment["GIT_CONFIG_VALUE_\(index)"] = "v"
            }
            return environment
        }
        let allowed = Dictionary(uniqueKeysWithValues: (0..<48).map { ($0, "x.k\($0)") })
        #expect(r4Prepare(["status"], caller: count("48", keys: allowed)).successValue != nil)
        for value in ["49", "1025", "-1", "abc", ""] {
            #expect(r4Prepare(["status"], caller: count(value, keys: [1024: "core.hooksPath"])).failureValue
                == .verbRefusedInProfile, "GIT_CONFIG_COUNT=\(value)")
        }
    }

    /// Protects a21 end to end (E1): a recorded resolution in `rr-cache` whose `thisimage` is a link to an outside file;
    /// a conflicting `merge` through the runner leaves that file alone and replays nothing. The control at the end, plain
    /// git with rerere unset, overwrites the file, so the setup is the one that wrote outside. Before this round the
    /// profile did not pin rerere off and the merge through the runner wrote the conflict into the outside file.
    @Test func conflictingMergeThroughTheRunnerNeverWritesThroughRerere() async throws {
        #if DEBUG
        guard let git = r4Git() else { return }
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r4Repository(git, at: repo)
        try r4Write("a\nb\nc\n", to: repo + "/f")
        _ = try r4Run(git, ["add", "f"], in: repo)
        _ = try r4Run(git, ["commit", "-q", "-m", "base"], in: repo)
        _ = try r4Run(git, ["checkout", "-q", "-b", "side"], in: repo)
        try r4Write("a\nSIDE\nc\n", to: repo + "/f")
        _ = try r4Run(git, ["commit", "-q", "-am", "side"], in: repo)
        _ = try r4Run(git, ["checkout", "-q", "main"], in: repo)
        try r4Write("a\nMAIN\nc\n", to: repo + "/f")
        _ = try r4Run(git, ["commit", "-q", "-am", "main"], in: repo)
        try FileManager.default.createDirectory(atPath: repo + "/.git/rr-cache", withIntermediateDirectories: false)
        _ = try r4Run(git, ["merge", "side"], in: repo)
        try r4Write("a\nRESOLVED\nc\n", to: repo + "/f")
        _ = try r4Run(git, ["add", "f"], in: repo)
        _ = try r4Run(git, ["commit", "-q", "-m", "merged"], in: repo)
        let ids = try FileManager.default.contentsOfDirectory(atPath: repo + "/.git/rr-cache")
        let id = try #require(ids.first)
        guard FileManager.default.fileExists(atPath: repo + "/.git/rr-cache/\(id)/postimage") else { return }
        _ = try r4Run(git, ["reset", "-q", "--hard", "HEAD~1"], in: repo)
        let victim = root + "/victim"
        try r4Write("victim\n", to: victim)
        let thisimage = repo + "/.git/rr-cache/\(id)/thisimage"
        try? FileManager.default.removeItem(atPath: thisimage)
        #expect(symlink(victim, thisimage) == 0)

        try await r4WithFixtures(root) {
            let merge = try await GitRunner().run(["merge", "side"], in: repo, timeout: 120)
            #expect(!merge.ok, "the merge conflicts")
        }
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "victim\n", "nothing written through rr-cache")
        #expect(try String(contentsOfFile: repo + "/f", encoding: .utf8).contains("<<<<<<<"), "no resolution replayed")

        _ = try r4Run(git, ["merge", "--abort"], in: repo)
        _ = try r4Run(git, ["-c", "core.hooksPath=/dev/null", "merge", "side"], in: repo)
        #expect(try String(contentsOfFile: victim, encoding: .utf8) != "victim\n", "control: plain git writes outside")
        #endif
    }

    // MARK: Decision 3: a planted autostash (review 8 F1)

    /// Protects `appliesAutostash`, `autostashPresent` and their call in `prepare`, and the two name rules added to
    /// `WrittenNames` (`MERGE_AUTOSTASH` a regular file, `rebase-merge`/`rebase-apply` real directories). Before this
    /// round every form below was prepared and both plants passed step 5b.
    /// Changed on purpose in h3-sdk-fix-5-q2 (the app's round 6e verb rule, `appliesAutostash`): every form of
    /// `cherry-pick`, `revert` and `am` is now refused (`cherry-pick x`, `revert --no-edit x` and `am -- --abort` moved
    /// from `allowed` to `refused`), and the lone exact `--quit` of the five verbs passes (`revert --quit` moved to
    /// `allowed`, with the other four). A `rebase-merge` link is now a location refusal (`.linkBelowRoot`).
    @Test func everyVerbThatAppliesAnAutostashIsRefusedWhileOneExists() throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let common = try r4HandmadeRepository(at: repo)
        let refused: [[String]] = [
            ["merge", "--ff-only", "--quiet", "x"], ["merge", "--abort"], ["merge", "--continue"], ["pull"],
            ["commit", "--allow-empty", "-m", "x"], ["rebase", "--continue"], ["rebase", "--abort"], ["rebase", "main"],
            ["cherry-pick", "--abort"], ["cherry-pick", "--skip"], ["revert", "--cont"], ["cherry-pick", "x"],
            ["revert", "--no-edit", "x"], ["am", "--", "--abort"], ["am", "--abort"], ["am", "--continue"],
        ]
        let allowed: [[String]] = [
            ["status"], ["update-ref", "refs/x", "HEAD"], ["read-tree", "HEAD"], ["merge", "--quit"], ["rebase", "--quit"],
            ["cherry-pick", "--quit"], ["revert", "--quit"], ["am", "--quit"],
        ]
        func outcome(_ args: [String]) -> HostGitSDKRefusal? {
            r4Prepare(args, cwd: repo, commonDirectory: common).failureValue
        }
        for args in refused + allowed { #expect(outcome(args) == nil, "nothing planted: \(args)") }

        for plant in ["MERGE_AUTOSTASH", "rebase-merge/autostash", "rebase-apply/autostash"] {
            let parent = (common + "/" + plant as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try r4Write("0123456789012345678901234567890123456789\n", to: common + "/" + plant)
            for args in refused { #expect(outcome(args) == .autostashPresent, "\(plant): \(args)") }
            for args in allowed { #expect(outcome(args) == nil, "\(plant): \(args)") }
            try FileManager.default.removeItem(atPath: common + "/" + plant)
            if parent != common { try FileManager.default.removeItem(atPath: parent) }
        }
        // A `rebase-merge` that is a link (git follows it) refuses too: since h3-sdk-fix-5-q2 as the location
        // refusal the app gives it (`.linkBelowRoot`), not as an autostash.
        try FileManager.default.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: false)
        #expect(symlink(root + "/elsewhere", common + "/rebase-merge") == 0)
        #expect(outcome(["merge", "--ff-only", "x"]) == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/rebase-merge")

        // Step 5b knows the names.
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .successValue != nil)
        try FileManager.default.createDirectory(atPath: common + "/MERGE_AUTOSTASH", withIntermediateDirectories: false)
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/MERGE_AUTOSTASH")
        try r4Write("x\n", to: common + "/rebase-apply")
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot)
    }

    /// The package's only `merge`, the follower's `merge --ff-only --quiet <tip>`, through the runner (E2): a planted
    /// `MERGE_AUTOSTASH` refuses it (`.autostashPresent`, nothing spawned: the stashed file never appears, the branch does
    /// not move, the file stays for the user); without the plant the same call fast-forwards. Before this round git
    /// applied the planted stash ("Applied autostash.").
    @Test func plantedAutostashRefusesTheFollowersFastForward() async throws {
        #if DEBUG
        guard let git = r4Git() else { return }
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r4Repository(git, at: repo)
        try r4Write("one\n", to: repo + "/a")
        _ = try r4Run(git, ["add", "a"], in: repo)
        _ = try r4Run(git, ["commit", "-q", "-m", "one"], in: repo)
        _ = try r4Run(git, ["checkout", "-q", "-b", "ahead"], in: repo)
        try r4Write("two\n", to: repo + "/a")
        _ = try r4Run(git, ["commit", "-q", "-am", "two"], in: repo)
        _ = try r4Run(git, ["checkout", "-q", "main"], in: repo)
        let before = try r4Run(git, ["rev-parse", "HEAD"], in: repo).output
        try r4Write("stashed\n", to: repo + "/s")
        _ = try r4Run(git, ["add", "s"], in: repo)
        let stash = try r4Run(git, ["stash", "create"], in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!stash.isEmpty)
        _ = try r4Run(git, ["reset", "-q", "--hard"], in: repo)
        try? FileManager.default.removeItem(atPath: repo + "/s")
        try r4Write(stash + "\n", to: repo + "/.git/MERGE_AUTOSTASH")

        try await r4WithFixtures(root) {
            await #expect(throws: HostGitSDKRefusal.autostashPresent) {
                _ = try await GitRunner().run(["merge", "--ff-only", "--quiet", "ahead"], in: repo, timeout: 120)
            }
            #expect(!FileManager.default.fileExists(atPath: repo + "/s"), "the planted stash was not applied")
            #expect(FileManager.default.fileExists(atPath: repo + "/.git/MERGE_AUTOSTASH"))
            #expect(try r4Run(git, ["rev-parse", "HEAD"], in: repo).output == before)
            try FileManager.default.removeItem(atPath: repo + "/.git/MERGE_AUTOSTASH")
            #expect(try await GitRunner().run(["merge", "--ff-only", "--quiet", "ahead"], in: repo, timeout: 120).ok)
        }
        #endif
    }

    // MARK: Decision 4: a bare location (int-4a P1)

    /// Protects the `GIT_IMPLICIT_WORK_TREE=0` line in `prepare` (locked) and its effect through the runner (E3): in a
    /// bare repository git answers `--is-bare-repository` with `true` and refuses `status` (no work tree). Before this
    /// round git ignored `core.bare` with `GIT_COMMON_DIR` set: `false`, and `status` listed the git directory's files.
    @Test func bareLocationGetsNoImplicitWorkTree() async throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bare = root + "/bare.git"
        let manager = FileManager.default
        try manager.createDirectory(atPath: bare + "/objects", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: bare + "/refs/heads", withIntermediateDirectories: true)
        try r4Write("ref: refs/heads/main\n", to: bare + "/HEAD")
        let environment = try #require(r4Prepare(
            ["status"], cwd: bare, caller: ["GIT_IMPLICIT_WORK_TREE": "1"], profileCommonDirectory: root + "/S",
            commonDirectory: bare
        ).successValue).environment
        #expect(environment["GIT_IMPLICIT_WORK_TREE"] == "0", "locked: the caller's 1 does not survive")
        #expect(environment["GIT_WORK_TREE"] == nil)
        let repo = root + "/repo"
        let common = try r4HandmadeRepository(at: repo)
        let nonBare = try #require(r4Prepare(["status"], cwd: repo, commonDirectory: common).successValue)
        #expect(nonBare.environment["GIT_IMPLICIT_WORK_TREE"] == nil)

        #if DEBUG
        guard let git = r4Git() else { return }
        let real = root + "/real.git"
        _ = try r4Run(git, ["init", "-q", "--bare", "-b", "main", real], in: root)
        try await r4WithFixtures(root) {
            let inert = try await GitRunner().run(["rev-parse", "--is-bare-repository"], in: real, timeout: 60)
            #expect(inert.ok && inert.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true", "\(inert.stdout)")
            let status = try await GitRunner().run(["status", "--porcelain"], in: real, timeout: 60)
            #expect(!status.ok, "a bare repository has no work tree: \(status.stdout)")
        }
        #endif
    }

    // MARK: Decisions 2 and 5: keys never carried

    /// Protects the list moves in `HostGitProfile.swift` (`rerere.*`, `core.protecthfs`, `core.protectntfs` out of
    /// `carried`, into `neverCarried`): a repository that switches them reaches no `S/config` with them. Before this
    /// round all four were carried.
    @Test func rerereAndProtectKeysNeverReachTheProfile() async throws {
        #if DEBUG
        guard let git = r4Git() else { return }
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r4Repository(git, at: repo)
        let config = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        try r4Write(config + "[core]\n\tprotectNTFS = false\n\tprotectHFS = false\n[rerere]\n\tenabled = true\n"
            + "\tautoUpdate = true\n[user]\n\tname = Kept\n", to: repo + "/.git/config")
        try await r4WithFixtures(root) {
            let built = try await HostGitSDKProfile.builtProfile(
                commonDirectory: repo + "/.git", gitDirectory: repo + "/.git", isBare: false,
                root: try r4ProfileRoot(root), gitExecutable: "git", workTree: repo
            ).get()
            let text = try String(contentsOfFile: built.directory + "/config", encoding: .utf8).lowercased()
            #expect(!text.contains("protect") && !text.contains("rerere"), "\(text)")
            #expect(text.contains("kept"), "a carried key still reaches it")
        }
        #endif
    }

    // MARK: Decision 6: the user's default excludes and attributes files (review 7 F1)

    /// Protects `usersEffectiveFile`, `defaultConfigHome` and the explicit pair in `S/global`: git's default file (here
    /// the fixture's `$XDG_CONFIG_HOME/git/ignore`) is named explicitly and applies; one that lies inside the repository
    /// is not used and makes staging unavailable; with none, the profile's own empty files are named. Before this round
    /// `S/global` named nothing and git fell back to whatever default file it found, unchecked.
    @Test func usersDefaultFilesAreNamedExplicitly() async throws {
        #if DEBUG
        guard let git = r4Git() else { return }
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let profileRoot = try r4ProfileRoot(root)
        let empty = root + "/empty-global"
        try r4Write("", to: empty)
        typealias Built = (directory: String, stagingUnavailable: Bool, global: String)
        func build(_ repo: String, home: String) async throws -> Built {
            try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) { () async throws -> Built in
                try await HostGitSDKProfile.$testConfigHome.withValue(home) { () async throws -> Built in
                    let built = try await HostGitSDKProfile.builtProfile(
                        commonDirectory: repo + "/.git", gitDirectory: repo + "/.git", isBare: false, root: profileRoot,
                        gitExecutable: "git", workTree: repo
                    ).get()
                    let global = try String(contentsOfFile: built.directory + "/global", encoding: .utf8)
                    return (directory: built.directory, stagingUnavailable: built.stagingUnavailable, global: global)
                }
            }
        }

        // (1) Outside the repository: named as it is, and git applies it through the profile.
        let xdg = root + "/xdg"
        try FileManager.default.createDirectory(atPath: xdg + "/git", withIntermediateDirectories: true)
        try r4Write("secret.env\n", to: xdg + "/git/ignore")
        let first = root + "/first"
        try r4Repository(git, at: first)
        try r4Write("x\n", to: first + "/secret.env")
        try r4Write("x\n", to: first + "/kept.txt")
        let outside = try await build(first, home: xdg)
        #expect(outside.global.contains("excludesfile = \"\(xdg)/git/ignore\""), "\(outside.global)")
        #expect(outside.global.contains("attributesfile = \"\(outside.directory)/info/attributes-user-none\""))
        #expect(!outside.stagingUnavailable)
        try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
            try await HostGitSDKProfile.$testConfigHome.withValue(xdg) {
                let status = try await GitRunner().run(["status", "--porcelain", "--untracked-files=all"], in: first)
                #expect(status.ok && status.stdout.contains("kept.txt") && !status.stdout.contains("secret.env"),
                        "\(status.stdout)")
            }
        }

        // (2) Inside the repository (a dotfiles checkout): not used, the empty file named, staging unavailable.
        let second = root + "/second"
        try r4Repository(git, at: second)
        try FileManager.default.createDirectory(atPath: second + "/.config/git", withIntermediateDirectories: true)
        try r4Write("*\n", to: second + "/.config/git/ignore")
        let inside = try await build(second, home: second + "/.config")
        #expect(inside.stagingUnavailable)
        #expect(inside.global.contains("excludesfile = \"\(inside.directory)/info/excludes-user-none\""))
        #expect(!inside.global.contains(second + "/.config/git/ignore"))
        #expect(FileManager.default.contents(atPath: inside.directory + "/info/excludes-user-none") == Data())

        // (3) None at all: both empty files named, staging allowed.
        let third = root + "/third"
        try r4Repository(git, at: third)
        let none = try await build(third, home: root + "/no-such-home")
        #expect(!none.stagingUnavailable)
        #expect(none.global.contains("excludesfile = \"\(none.directory)/info/excludes-user-none\""))
        #expect(none.global.contains("attributesfile = \"\(none.directory)/info/attributes-user-none\""))
        #endif
    }

    // MARK: Decision 7: options that take a separate value (R6-6)

    /// Protects the four names added to `separateValueLong`: after each, a `--end-of-options` is that option's value,
    /// so the scan goes on and finds the `--upload-pack` git still reads as an option. Before this round the scan
    /// stopped there and every form was prepared.
    /// Changed on purpose in h3-sdk-fix-5-q2: `clone --ref-format v` (a value other than `files`, given separately) is
    /// now refused itself (the `refFormat` undoing option), so the honest control for it is `--ref-format=files`.
    @Test func valueTakingOptionsKeepTheScanGoing() {
        for option in ["--bundle-uri", "--revision", "--ref-format", "--object-format"] {
            #expect(r4Prepare(["clone", option, "--end-of-options", "--upload-pack=/x", "u", "d"]).failureValue
                == .verbRefusedInProfile, "\(option)")
            if option == "--ref-format" {
                #expect(r4Prepare(["clone", option, "v", "u", "d"]).failureValue == .verbRefusedInProfile)
                #expect(r4Prepare(["clone", "--ref-format=files", "u", "d"]).successValue != nil)
            } else {
                #expect(r4Prepare(["clone", option, "v", "u", "d"]).successValue != nil, "\(option) v")
            }
        }
    }

    // MARK: Decision 8: bytes (review 10)

    /// Protects `headTarget`'s byte cut and `standardized`'s: a ref component that starts with a combining mark is its
    /// own component, and a `..` after `\u{301}b` pops one kernel component. Before this round the `Character` cut gave
    /// `a/\u{301}b` as one component and `/r/c` for the second.
    @Test func refsAndLexicalPathsAreCutAtBytes() {
        #expect(WrittenNames.headTarget("ref: refs/heads/a/\u{301}b") == .ref(["refs", "heads", "a", "\u{301}b"]))
        #expect(WrittenNames.headTarget("ref: refs/heads/x\u{600}/y") == .ref(["refs", "heads", "x\u{600}", "y"]))
        #expect(HostGitHardening.standardized("/r/a/\u{301}b/../c") == "/r/a/c")
        #expect(HostGitHardening.standardized("/r/x\u{600}/../c") == "/r/c")
        #expect(HostGitHardening.standardized("/../a//./b/") == "/a/b")
        #expect(WrittenNames.adminKey("/c/worktrees/x/\u{301}y") == "worktrees/\u{301}y")
    }

    /// Protects the chain check through `headTarget`'s byte cut: `HEAD` names `refs/heads/a/\u{301}b` and
    /// `refs/heads/a` is a link to an outside folder; step 5b refuses. Before this round the chain skipped `refs/heads/a`
    /// and the call ran (git then writes the branch through the link).
    @Test func headNamingABranchBehindAMergedSlashIsRefusedWhenALinkIsOnTheWay() throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r4HandmadeRepository(at: root + "/repo")
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: false)
        #expect(symlink(root + "/outside", common + "/refs/heads/a") == 0)
        try r4Write("ref: refs/heads/a/\u{301}b\n", to: common + "/HEAD")
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/refs/heads/a")
        try FileManager.default.createDirectory(atPath: common + "/refs/heads/a", withIntermediateDirectories: false)
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .successValue != nil, "a real folder there is fine")
    }

    /// Protects `SDKPaths.isComponent` by bytes (review 10 S2-1): `x/\u{301}y` is two kernel components, so the lane
    /// registry write refuses it and nothing lands behind the link `x`. Before this round `contains("/")` answered false,
    /// the name passed, and `gitdir` was written into the outside folder.
    @Test func registryWritesRefuseANameWithAMergedSlash() throws {
        guard let git = r4Git() else { return }
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r4Repository(git, at: repo)
        let common = repo + "/.git"
        let outside = root + "/outside"
        try FileManager.default.createDirectory(atPath: outside + "/\u{301}y", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: common + "/worktrees", withIntermediateDirectories: true)
        #expect(symlink(outside, common + "/worktrees/x") == 0)
        #expect(!HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory: common, named: "x/\u{301}y", pointingAt: "/e/.git"))
        #expect(!HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "x/\u{301}y", contents: Data()))
        #expect(!FileManager.default.fileExists(atPath: outside + "/\u{301}y/gitdir"))
        #expect(!FileManager.default.fileExists(atPath: outside + "/\u{301}y/locked"))
    }

    /// Protects `filteredSearchPath`'s byte cut: a `:` after a Prepend code point is one cluster with it, so the
    /// `Character` split kept `<work tree>/bin` inside one "entry" that git's `execvp` cuts apart again. Before this
    /// round the result held that joined entry.
    @Test func searchPathIsCutAtTheSeparatorByte() throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let workTree = root + "/wt"
        try FileManager.default.createDirectory(atPath: workTree + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: workTree + "/bin", withIntermediateDirectories: true)
        let filtered = HostGitHardening.filteredSearchPath("/usr/bin\u{600}:" + workTree + "/bin:/bin", cwd: workTree)
        #expect(filtered == ["/usr/bin\u{600}", "/bin"], "\(filtered)")
    }

    /// Protects `canonicalPath`'s refusal of a resolved path that is not UTF-8 (Linux; APFS refuses such a name, and
    /// the test returns early there). Before this round it returned the path with U+FFFD, a name that does not exist.
    @Test func resolvedPathThatIsNotUTF8IsNoPath() throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bytes = Array((root + "/a").utf8) + [0xFF]
        let made = (bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { mkdir($0.baseAddress!, 0o700) }
        }
        guard made == 0 else { return }
        let link = root + "/link"
        let linked = (bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { symlink($0.baseAddress!, link) }
        }
        #expect(linked == 0)
        #expect(HostGitHardening.canonicalPath(link) == nil)
        #expect(HostGitHardening.canonicalPath(root) != nil)
    }

    // MARK: Decision 10: `init` (review 7 F2)

    /// Protects `initTarget`, `initTargetUnchanged`, `initResultIsClean` and the runner's use of them: the record holds
    /// the resolved target; a `.git` planted or a folder swapped for a link fails the comparison; an honest `init`
    /// through the runner runs in the resolved target and its result is clean; a link in the new `.git` makes it
    /// unclean; a target that does not exist is refused before any spawn. None of this existed before this round.
    @Test func initKeepsItsTargetsIdentityAndInspectsTheResult() async throws {
        let root = try r4Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = root + "/target"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        let record = try #require(HostGitHardening.initTarget(args: ["init", "-q", "-b", "main"], cwd: target).successValue)
        #expect(record.runsInTarget && record.resolved == target && !record.bare)
        #expect(record.chain.count == target.utf8.split(separator: 0x2F).count + 1)
        #expect(HostGitHardening.initTargetUnchanged(record, beforeSpawn: true))

        try FileManager.default.createDirectory(atPath: target + "/.git", withIntermediateDirectories: false)
        #expect(!HostGitHardening.initTargetUnchanged(record, beforeSpawn: true), "a repository appeared")
        #expect(HostGitHardening.initTargetUnchanged(record, beforeSpawn: false))
        try FileManager.default.removeItem(atPath: target + "/.git")

        #expect(rename(target, root + "/moved") == 0)
        try FileManager.default.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: false)
        #expect(symlink(root + "/elsewhere", target) == 0)
        #expect(!HostGitHardening.initTargetUnchanged(record, beforeSpawn: true), "swapped for a link")
        try FileManager.default.removeItem(atPath: target)
        #expect(rename(root + "/moved", target) == 0)
        #expect(HostGitHardening.initTargetUnchanged(record, beforeSpawn: true), "put back: the same folder")

        guard r4Git() != nil else { return }
        let result = try await GitRunner().run(["init", "-q", "-b", "main"], in: target, timeout: 60)
        #expect(result.ok, "\(result.stderr)")
        #expect(FileManager.default.fileExists(atPath: target + "/.git/HEAD"))
        #expect(!FileManager.default.fileExists(atPath: root + "/elsewhere/.git"))
        #expect(HostGitHardening.initResultIsClean(record))
        try? FileManager.default.removeItem(atPath: target + "/.git/hooks")
        #expect(symlink(root + "/elsewhere", target + "/.git/hooks") == 0)
        #expect(!HostGitHardening.initResultIsClean(record), "a link in the new .git")

        await #expect(throws: HostGitSDKRefusal.pointerMismatch) {
            _ = try await GitRunner().run(["init", "-q", root + "/absent"], in: root, timeout: 60)
        }
        #expect(!FileManager.default.fileExists(atPath: root + "/absent"))
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: false)
        #expect(try await GitRunner().run(["init", "-q", "sub"], in: root, timeout: 60).ok, "an existing operand runs")
    }
}

// MARK: - Helpers (this file only)

private func r4Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), caller: [String: String] = [:],
    profileCommonDirectory: String? = nil, commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: ["PATH": "/usr/bin:/bin"], cwd: cwd,
        gitVersion: "2.56.0", profileCommonDirectory: profileCommonDirectory, requiredFilters: [],
        commonDirectory: commonDirectory)
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r4Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r4-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r4Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r4HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r4Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// The machine's git for direct runs; nil when there is none.
private func r4Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config.
@discardableResult
private func r4Run(_ git: String, _ args: [String], in cwd: String) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        "GIT_TERMINAL_PROMPT": "0",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// A repository on `main` made with plain git, with a local identity (the profile carries `user.*`).
private func r4Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r4Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r4Run(git, ["config", "user.name", "t"], in: path)
    try r4Run(git, ["config", "user.email", "t@t"], in: path)
}

/// A profile root of this test's own, 0700.
private func r4ProfileRoot(_ root: String) throws -> String {
    let path = root + "/profile-root"
    try FileManager.default.createDirectory(
        atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return path
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's).
private func r4WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r4Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {
    fileprivate var successValue: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
