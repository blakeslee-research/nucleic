import Foundation
import Testing

@testable import HydrangeaCore

/// Part E of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.1 to 3.7, 3.12.7, 4.2, 5.3 E): the SDK's
/// copy of the rule. Almost nothing in this suite reaches part R8's profile: `prepare` is called without a location or
/// with no required filters, and the runner calls here have no location, except the follower's `commit-tree` in
/// `followerCommitTreeNeverSigns`. The other tests that need R8 are in `HostGitHardeningProfileTests` below.
@Suite("Host git hardening (SDK): the rule")
struct HostGitHardeningTests {
    // MARK: Pins and hook switches (3.6.1, 3.4)

    @Test func prefixPinsEveryFixedKeyOnceInOrder() throws {
        let expected: [String] = [
            "core.fsmonitor=false", "core.hooksPath=\(hooksPathPin)", "core.unsetEnvVars=PERL5LIB", "diff.external=",
            "core.pager=cat", "core.editor=true", "sequence.editor=true", "core.askPass=",
            "core.alternateRefsCommand=", "core.gitProxy=", "log.showSignature=false", "merge.verifySignatures=false",
            "submodule.recurse=false", "fetch.recurseSubmodules=false", "push.recurseSubmodules=no", "gc.auto=0",
            "maintenance.auto=false", "http.saveCookies=false", "http.cookieFile=", "color.ui=false", "alias.lfs=",
            "alias.remote-https=", "alias.remote-http=", "diff.submodule=short", "status.submoduleSummary=false",
            "diff.ignoreSubmodules=dirty", "index.threads=1", "fetch.writeCommitGraph=false", "core.splitIndex=false",
            "rerere.enabled=false",
        ].flatMap { ["-c", $0] }
        #expect(HostGitHardening.fixedPins() == expected)
        #expect(HostGitHardening.fixedPins().count == 60)   // h3-sdk-fix-4-p2: a21, the app's a21 (review 6 R6-2)
        let keys = pinnedKeys(HostGitHardening.fixedPins())
        #expect(Set(keys).count == keys.count)

        // h3-sdk-fix-3 (the app's review 1 SF1): `prepare` emits the variable rows first (c1, d1, d2, d3), then the
        // caller's leading options, then every fixed pin and row b, then the verb.
        let arguments = try prepared(["status"], version: "2.56.0").arguments
        let fixedAt = try #require(arguments.firstIndex(of: "core.fsmonitor=false")) - 1
        #expect(Array(arguments[fixedAt..<(fixedAt + expected.count)]) == expected)
        let rows = pinnedKeys(arguments)
        let order = [
            "credential.helper", "gpg.program", "commit.gpgSign", "filter.lfs.clean", "core.fsmonitor",
            "core.splitIndex", "hook.applypatch-msg.enabled",
        ].map { rows.firstIndex(of: $0) }
        #expect(order.allSatisfy { $0 != nil })
        #expect(order.compactMap { $0 } == order.compactMap { $0 }.sorted())
        #expect(rows.contains("gpg.ssh.defaultKeyCommand"))
        #expect(arguments.contains("filter.lfs.required=false"))
        #expect(arguments.contains("commit.gpgSign=false"))
        #expect(arguments.contains("credential.helper="))
    }

    // MARK: Verb classes and verb flags (3.3, 3.6.2)

    #if !os(Windows)

    // MARK: Transports (3.7, H3-D40)

    /// Run concurrently with tasks inside the task-local, so a process-wide leak would show (S3).
    @Test func bundleFetchAllowedOtherTransportsBlocked() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bundle = root + "/a.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: bundle))
        #expect(try allowedProtocol(["fetch", bundle], cwd: root) == "file")
        #expect(try allowedProtocol(["clone", bundle, root + "/c"], cwd: root) == "file")
        #expect(try allowedProtocol(["ls-remote", bundle], cwd: root) == "file")
        #expect(try allowedProtocol(["fetch", root], cwd: root) == "")
        #expect(try allowedProtocol(["clone", "https://example.invalid/r", root + "/c"], cwd: root) == "")
        #expect(try allowedProtocol(["push", bundle], cwd: root) == "")

        #if DEBUG
        let outcomes = await withTaskGroup(of: (inside: Bool, value: String?).self) { group in
            for index in 0..<40 {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        let value = await HostGitHardening.$testLocalTransport.withValue(true) {
                            try? allowedProtocol(["fetch", root], cwd: root)
                        }
                        return (true, value)
                    }
                    return (false, try? allowedProtocol(["fetch", root], cwd: root))
                }
            }
            var all: [(inside: Bool, value: String?)] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.count == 40)
        for outcome in outcomes {
            #expect(outcome.value == (outcome.inside ? "file" : ""))
        }
        #endif
    }
    #endif

    #if DEBUG
    #endif

    // MARK: The environment (3.6.4)

    @Test func lockedEnvironmentBeatsCallerAndInherited() throws {
        let loose: [String: String] = [
            "PATH": "relative:/usr/bin", "GIT_PAGER": "less", "GIT_EDITOR": "vi", "GIT_SEQUENCE_EDITOR": "vi",
            "GIT_ASKPASS": "/tmp/askpass", "GIT_TERMINAL_PROMPT": "1", "GIT_OPTIONAL_LOCKS": "1",
            "GIT_ALLOW_PROTOCOL": "ext:file", "GIT_EXTERNAL_DIFF": "/tmp/d", "GIT_CONFIG_PARAMETERS": "'a.b'='c'",
            "GIT_CONFIG": "/tmp/c", "GIT_PROXY_COMMAND": "/tmp/p", "GIT_DIR": "/tmp/elsewhere",
        ]
        let environment = try prepared(["status"], version: nil, caller: loose, inherited: loose).environment
        #expect(environment["PATH"] == "/usr/bin")
        #expect(environment["GIT_PAGER"] == "cat")
        #expect(environment["GIT_EDITOR"] == "true")
        #expect(environment["GIT_SEQUENCE_EDITOR"] == "true")
        #expect(environment["GIT_ASKPASS"] == "")
        #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(environment["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(environment["GIT_ALLOW_PROTOCOL"] == "")
        for key in ["GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_PROXY_COMMAND", "GIT_DIR"] {
            #expect(environment[key] == nil, "\(key)")
        }
        // No location: no system or global file (supervisor's decision for the SDK).
        #expect(environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
    }

    #if !os(Windows)

    // MARK: The location (3.5.3, H3-D13, H3-D33)

    @Test func structuralLocationRule() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/main")
        try addLinkedWorktree(common: common, name: "wt", at: root + "/wt")

        let main = HostGitHardening.location(cwd: root + "/main", args: ["status"])
        #expect(main.successValue??.gitDirectory == common)
        #expect(main.successValue??.workTree == root + "/main")
        let linked = HostGitHardening.location(cwd: root + "/wt", args: ["status"])
        #expect(linked.successValue??.gitDirectory == common + "/worktrees/wt")
        #expect(linked.successValue??.commonDirectory == common)
        #expect(linked.successValue??.workTree == root + "/wt")
        // `-C` moves the start; no location for clone, init, version and ls-remote <url>.
        #expect(HostGitHardening.location(cwd: root, args: ["-C", "wt", "status"]).successValue??.workTree
            == root + "/wt")
        for args in [["clone", "u", "d"], ["init"], ["version"], ["ls-remote", "https://example.invalid/r"]] {
            #expect(isNoLocation(HostGitHardening.location(cwd: root + "/main", args: args)), "\(args)")
        }
        // A caller's own --git-dir must name the location the walk finds.
        #expect(HostGitHardening.location(cwd: root + "/main", args: ["--git-dir=" + common, "status"]).isSuccess)
        #expect(HostGitHardening.location(
            cwd: root + "/main", args: ["--git-dir", root + "/other", "status"]).failureValue == .pointerMismatch)

        // A foreign pointer: not `<C>/worktrees/<name>`.
        try FileManager.default.createDirectory(atPath: root + "/foreign", withIntermediateDirectories: true)
        try writeText("gitdir: \(root)/main/.git\n", to: root + "/foreign/.git")
        #expect(HostGitHardening.location(cwd: root + "/foreign", args: ["status"]).failureValue == .pointerMismatch)

        // The back-link names another worktree.
        try writeText(root + "/somewhere-else/.git\n", to: common + "/worktrees/wt/gitdir")
        #expect(HostGitHardening.location(cwd: root + "/wt", args: ["status"]).failureValue == .pointerMismatch)
        try writeText(root + "/wt/.git\n", to: common + "/worktrees/wt/gitdir")
        #expect(HostGitHardening.location(cwd: root + "/wt", args: ["status"]).isSuccess)

        // A `commondir` in a main `.git` refuses both the main checkout and its worktree.
        try writeText("../elsewhere\n", to: common + "/commondir")
        #expect(HostGitHardening.location(cwd: root + "/main", args: ["status"]).failureValue == .pointerMismatch)
        #expect(HostGitHardening.location(cwd: root + "/wt", args: ["status"]).failureValue == .pointerMismatch)
        try FileManager.default.removeItem(atPath: common + "/commondir")

        // `.git` itself a link.
        try FileManager.default.createDirectory(atPath: root + "/linkgit", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/linkgit/.git", withDestinationPath: common)
        #expect(HostGitHardening.location(cwd: root + "/linkgit", args: ["status"]).failureValue == .gitEntryNotRegular)

        // No repository at all: no location.
        try FileManager.default.createDirectory(atPath: root + "/plain", withIntermediateDirectories: true)
        if isNoLocation(HostGitHardening.location(cwd: root, args: ["status"])) {
            #expect(isNoLocation(HostGitHardening.location(cwd: root + "/plain", args: ["status"])))
        }
    }

    @Test func sdkChildLinkOfCommonDirRefused() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // All twelve children of step 5a (the review added `rr-cache`, `lfs`, `reftable` and `shallow`), through E's
        // location and through R8's `openCheckedCommon` (here by `HostGitSDKWorktreeAdmin`).
        for child in [
            "objects", "refs", "logs", "worktrees", "rr-cache", "lfs", "reftable", "info", "HEAD", "config", "packed-refs",
            "shallow",
        ] {
            let common = try makeMainRepository(at: root + "/\(child)-repo")
            try FileManager.default.createDirectory(atPath: root + "/target-\(child)", withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: common + "/" + child)
            try FileManager.default.createSymbolicLink(
                atPath: common + "/" + child, withDestinationPath: root + "/target-\(child)")
            #expect(
                HostGitHardening.location(cwd: root + "/\(child)-repo", args: ["status"]).failureValue
                    == .linkBelowRoot, "\(child)")
            #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(child)") {
                try HostGitSDKWorktreeAdmin.removeAdminDirectory(commonDirectory: common, named: "x", profileRoot: nil)
            }
            #expect(
                !HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory: common, named: "x", contents: Data()),
                "\(child)")
        }
        // A directory where a file belongs, and a missing HEAD.
        let wrongKind = try makeMainRepository(at: root + "/kind-repo")
        try FileManager.default.createDirectory(atPath: wrongKind + "/packed-refs", withIntermediateDirectories: true)
        #expect(HostGitHardening.location(cwd: root + "/kind-repo", args: ["status"]).failureValue == .linkBelowRoot)
        let headless = try makeMainRepository(at: root + "/headless-repo")
        try FileManager.default.removeItem(atPath: headless + "/HEAD")
        #expect(
            HostGitHardening.location(cwd: root + "/headless-repo", args: ["status"]).failureValue == .linkBelowRoot)
    }

    // MARK: The executable (3.4, 3.1 step 2)

    // MARK: The follower (H3-D15)

    @Test func followerCommitTreeNeverSigns() async throws {
        // Every `commit-tree` argv of the follower carries `--no-gpg-sign`.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HydrangeaConvergence")
            .appendingPathComponent("ProjectConvergenceFollower.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let all = text.components(separatedBy: "[\"commit-tree\"").count - 1
        let unsigned = text.components(separatedBy: "[\"commit-tree\", \"--no-gpg-sign\"").count - 1
        #expect(all >= 3)
        #expect(unsigned == all)

        // Real git, in a throwaway repository whose signing program is a marker and which asks for signing.
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let marker = root + "/marker"
        try writeMarkerProgram(word: "gpg", marker: marker, to: root + "/gpg-marker", exitStatus: 1)
        _ = try runGit(git, ["init", "-q", repo], in: root, home: root)
        for pair in [("commit.gpgsign", "true"), ("gpg.program", root + "/gpg-marker"), ("user.name", "t"),
                     ("user.email", "t@t")] {
            _ = try runGit(git, ["config", pair.0, pair.1], in: repo, home: root)
        }
        let tree = try runGit(git, ["write-tree"], in: repo, home: root)
        #expect(tree.status == 0)
        let treeID = tree.output.trimmingCharacters(in: .whitespacesAndNewlines)

        // The control really signs: `-S` is `commit-tree`'s switch, and git runs the configured program for it.
        let signed = try runGit(git, ["commit-tree", "-S", treeID, "-m", "signed"], in: repo, home: root)
        #expect(signed.status != 0, "the marker refuses to sign")
        #expect(FileManager.default.fileExists(atPath: marker), "the control ran the signing program")
        try FileManager.default.removeItem(atPath: marker)
        // `commit.gpgSign` alone makes `commit-tree` sign nothing (git reads it for `commit` only): the premise of the
        // first version's control, which did not hold (integration finding I3).
        #expect(try runGit(git, ["commit-tree", treeID, "-m", "x"], in: repo, home: root).status == 0)
        #expect(!FileManager.default.fileExists(atPath: marker))

        // The follower's argument lists (`--no-gpg-sign` right after the verb): plain git, and the SDK runner through the
        // profile, run no signing program.
        let first = try runGit(git, ["commit-tree", "--no-gpg-sign", treeID, "-m", "first"], in: repo, home: root)
        #expect(first.status == 0)
        let head = first.output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try runGit(git, ["commit-tree", "--no-gpg-sign", treeID, "-p", head, "-m", "plain"], in: repo, home: root)
            .status == 0)
        let throughRunner = try await GitRunner().run(
            ["commit-tree", "--no-gpg-sign", treeID, "-p", head, "-m", "through the profile"], in: repo, timeout: 60)
        #expect(throughRunner.ok, "\(throughRunner.stderr)")
        #expect(!FileManager.default.fileExists(atPath: marker), "the follower's commits run no signing program")
    }
    #endif

    // MARK: The log identifier (3.13, H3-D118)

    // MARK: h3-sdk-fix-3: the app's rounds 4b, 5a, 6a and d-fix-3, on the package's command line

    /// Protects `refusedConfigKey` over the caller's `GIT_CONFIG_COUNT` entries and its leading `-c`, and
    /// `refusedLeadingOption` and `leadingLocationMismatch` (the app's review 1 SF1; round 4b's caller entries, now
    /// refused as the app refuses them). Without them every form below is prepared, and a caller's leading `-c` for a
    /// fixed key would beat the pin under the old order.
    @Test func callersConfigEntriesAndGlobalOptionsForFixedKeysAreRefused() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        func outcome(_ args: [String], caller: [String: String] = [:], common located: String? = nil)
            -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal>
        {
            HostGitHardening.prepare(
                args: args, callerEnvironment: caller, inheritedEnvironment: ["PATH": "/usr/bin:/bin"],
                cwd: root + "/repo", gitVersion: "2.56.0", profileCommonDirectory: located == nil ? nil : root + "/S",
                requiredFilters: [], commonDirectory: located)
        }
        let refusedKeys = [
            "Fetch.WriteCommitGraph", "core.splitIndex", "INDEX.threads", "core.hooksPath", "alias.x", "Include.path",
            "includeIf.gitdir:/x.path", "hook.x.command", "Hook.pre-commit.enabled", "diff.ignoreSubmodules",
        ]
        for key in refusedKeys {
            let count = ["GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "user.name", "GIT_CONFIG_VALUE_0": "x",
                         "GIT_CONFIG_KEY_1": key, "GIT_CONFIG_VALUE_1": "true"]
            #expect(outcome(["status"], caller: count).failureValue == .verbRefusedInProfile, "count \(key)")
            #expect(outcome(["-c", key + "=true", "status"]).failureValue == .verbRefusedInProfile, "-c \(key)")
        }
        for key in ["user.name", "core.quotePath", "credential.helper", "remote.origin.url"] {
            #expect(outcome(["-c", key + "=x", "status"]).isSuccess, "-c \(key)")
            #expect(outcome(["status"], caller: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": key,
                                                 "GIT_CONFIG_VALUE_0": "x"]).isSuccess, "count \(key)")
        }
        for leading in [
            ["--exec-path=/tmp/x"], ["--namespace=n"], ["--bare"], ["-p"], ["--no-pager"], ["--literal-pathspecs"],
            ["--config-env=a.b=V"], ["--attr-source", "HEAD"],
        ] {
            #expect(outcome(leading + ["status"]).failureValue == .verbRefusedInProfile, "\(leading)")
        }
        #expect(outcome(["-C", root + "/repo", "status"]).isSuccess)
        #expect(outcome(["--git-dir=" + common, "status"], common: common).isSuccess)
        #expect(outcome(["--git-dir", root + "/other", "status"], common: common).failureValue != nil)
        #expect(outcome(["--work-tree=" + root, "status"], common: common).failureValue != nil)
        #expect(outcome(["--git-dir=" + common, "version"]).failureValue == .verbRefusedInProfile, "no location")
    }

    #if !os(Windows)
    /// Protects `isBundleSource` (the app's review 1 MF1, in the package's form): only an absolute, regular, unlinked
    /// file outside the repository the call runs in (its work tree, its git and common directories, and the main work
    /// tree above a `.git` common directory) is a bundle. Without the fix a relative name, a link and a file the agent
    /// planted inside the repository open the `file` transport and drop `--upload-pack`.
    @Test func bundleSourceIsAbsoluteRegularUnlinkedAndOutsideTheRepository() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        try addLinkedWorktree(common: common, name: "wt", at: root + "/wt")
        let outside = root + "/outside.bundle"
        try writeText("# v2 git bundle\n", to: outside)
        for path in [root + "/repo/in.bundle", common + "/b.bundle", root + "/wt/w.bundle"] {
            try writeText("# v2 git bundle\n", to: path)
        }
        try FileManager.default.createSymbolicLink(atPath: root + "/link.bundle", withDestinationPath: outside)

        #expect(HostGitHardening.isBundleSource(args: ["fetch", outside, "main"], cwd: root + "/repo"))
        #expect(HostGitHardening.isBundleSource(args: ["fetch", outside], cwd: root + "/wt"))
        #expect(HostGitHardening.isBundleSource(args: ["pull", outside], cwd: root + "/repo"))
        for (source, cwd) in [
            ("in.bundle", root + "/repo"), (root + "/repo/in.bundle", root + "/repo"), (common + "/b.bundle", root + "/repo"),
            (root + "/link.bundle", root + "/repo"), (root + "/wt/w.bundle", root + "/wt"),
            (root + "/repo/in.bundle", root + "/wt"), ("file://" + outside, root + "/repo"), (root, root + "/repo"),
        ] {
            #expect(!HostGitHardening.isBundleSource(args: ["fetch", source], cwd: cwd), "\(source) from \(cwd)")
        }
        let planted = try prepared(
            ["fetch", root + "/repo/in.bundle"], version: nil, cwd: root + "/repo", commonDirectory: common)
        #expect(planted.arguments.contains("--upload-pack=git-upload-pack"))
        #expect(planted.environment["GIT_ALLOW_PROTOCOL"] == "")
        let honest = try prepared(["fetch", outside], version: nil, cwd: root + "/repo", commonDirectory: common)
        #expect(!honest.arguments.contains("--upload-pack=git-upload-pack"))
        #expect(honest.arguments.contains("--no-recurse-submodules"))
        #expect(honest.environment["GIT_ALLOW_PROTOCOL"] == "file")
    }

    /// Protects `initRefusal` (h3-d-fix-3 item 1, the package's form): `init` never runs where its repository already
    /// exists (a `.git` of any kind, or a bare repository's files), and never with a separate git directory or a
    /// template. Without it every refused form below is prepared, and git follows the planted `.git`.
    @Test func initNeverRunsOverAnExistingRepository() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let manager = FileManager.default
        for name in ["fresh", "with-dir", "with-link", "with-file", "bare", "sub/inner"] {
            try manager.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        }
        try manager.createDirectory(atPath: root + "/with-dir/.git", withIntermediateDirectories: false)
        try writeText("../elsewhere\n", to: root + "/with-dir/.git/commondir")
        try manager.createSymbolicLink(atPath: root + "/with-link/.git", withDestinationPath: root + "/elsewhere")
        try writeText("gitdir: /elsewhere\n", to: root + "/with-file/.git")
        try writeText("ref: refs/heads/main\n", to: root + "/bare/HEAD")

        #expect(try prepared(["init", "-q", "-b", "main"], version: nil, cwd: root + "/fresh").arguments.contains("init"))
        #expect((try? prepared(["init", "-q", "--initial-branch", "main", root + "/fresh"], version: nil, cwd: root)) != nil)
        #expect((try? prepared(["init", "--bare", "-b", "main", "."], version: nil, cwd: root + "/fresh")) != nil)
        for (args, cwd) in [
            (["init", "-b", "main"], root + "/with-dir"), (["init"], root + "/with-link"), (["init"], root + "/with-file"),
            (["init", "-q", root + "/with-dir"], root), (["-C", "with-link", "init"], root),
            (["init", "--bare", "."], root + "/bare"), (["init", "--bare", root + "/bare"], root),
        ] {
            #expect(throws: PrepareRefused(refusal: .pointerMismatch), "\(args) in \(cwd)") {
                _ = try prepared(args, version: nil, cwd: cwd)
            }
        }
        for args in [
            ["init", "--separate-git-dir=" + root + "/g"], ["init", "--separate-git-dir", root + "/g"], ["init", "--sep=x"],
            ["init", "--template=" + root + "/t"], ["init", "--templ", root + "/t"],
        ] {
            #expect(throws: PrepareRefused(refusal: .verbRefusedInProfile), "\(args)") {
                _ = try prepared(args, version: nil, cwd: root + "/fresh")
            }
        }
    }
    #endif
}

/// h3-sdk-linux-1 (H1): the one lock of the tests that hold slots of the REAL `GitRunner.spawnGate`
/// (`HostGitHardeningProfileTests.profiledCallCompletesWithOtherSlotsBusy`, and `GitSpawnGateTests`'
/// `aPinnedGateStopsShortCallsButNotLongOnes` and `aCancelledGatedCallThrowsCancellationAndFreesItsPlace`). The gate is
/// first-in-first-out and process-wide, and those tests live in different suites, which Swift Testing runs at the same
/// time: two of them that each hold part of the gate wait on each other for good, and every other git call of the test
/// process queues behind them (the Core target hung on Linux). Each takes this lock before its first slot and gives it
/// back (`defer`, so on a throw, a timeout or a cancellation too) after its last. A gate of its own with one slot: it
/// serialises these three tests and nothing else.
enum SpawnGatePinLock {
    static let lock = GitSpawnGate(limit: 1)
}

/// h3-sdk-fix-2, reviews MF3 and MF4: step 5b (the names git writes by name in G and C) and the alternates rule, applied
/// by the SDK runner to every located call before the spawn and compared again after it.
@Suite("Host git hardening (SDK): written names and alternates", .serialized)
struct HostGitWrittenNamesTests {
    #if !os(Windows)
    /// Protects the runner's `writtenNames` call in `pointAtExecutable` and `WrittenNames.inspect` (a), (b), (c), (d).
    /// Without them each call runs, and the first ones write through the link: `read-tree` replaces the outside file
    /// with index bytes, a reflog line is appended to it.
    @Test func linkOrWrongKindAtAWrittenNameRefusesTheCall() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let outside = root + "/outside"
        let cases: [(name: String, args: [String], plant: (String) throws -> Void)] = [
            ("index", ["read-tree", "HEAD"], { try link($0 + "/index", to: outside) }),
            ("logs/HEAD", ["update-ref", "--no-deref", "HEAD", "HEAD"], { try link($0 + "/logs/HEAD", to: outside) }),
            ("logs/refs/heads/main", ["update-ref", "refs/heads/main", "HEAD"],
             { try link($0 + "/logs/refs/heads/main", to: outside) }),
            ("FETCH_HEAD", ["status"], { try link($0 + "/FETCH_HEAD", to: outside) }),
            ("ORIG_HEAD", ["status"], { try link($0 + "/ORIG_HEAD", to: outside) }),
            ("COMMIT_EDITMSG", ["status"], { try link($0 + "/COMMIT_EDITMSG", to: outside) }),
            ("description", ["rev-parse", "--show-toplevel"], { try link($0 + "/description", to: outside) }),
            ("objects/pack", ["cat-file", "-e", "HEAD"], {
                try FileManager.default.removeItem(atPath: $0 + "/objects/pack")
                try link($0 + "/objects/pack", to: root)
            }),
            ("MERGE_MSG FIFO", ["status"], { #expect(mkfifo($0 + "/MERGE_MSG", 0o600) == 0) }),
            ("index directory", ["status"], {
                try FileManager.default.removeItem(atPath: $0 + "/index")
                try FileManager.default.createDirectory(atPath: $0 + "/index", withIntermediateDirectories: false)
            }),
            ("logs/refs/heads link", ["status"], {
                try FileManager.default.removeItem(atPath: $0 + "/logs/refs/heads")
                try link($0 + "/logs/refs/heads", to: root)
            }),
            ("HEAD naming ..", ["status"], { try writeText("ref: refs/heads/../x\n", to: $0 + "/HEAD") }),
        ]
        for (number, item) in cases.enumerated() {
            let repo = root + "/repo\(number)"
            try makeCommittedRepository(git, at: repo, home: root)
            try writeText("SENTINEL\n", to: outside)
            try item.plant(repo + "/.git")
            await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(item.name)") {
                _ = try await GitRunner().run(item.args, in: repo, timeout: 60)
            }
            #expect(try String(contentsOfFile: outside, encoding: .utf8) == "SENTINEL\n", "\(item.name)")
        }
        // A linked worktree's own `index` (G = T), and the one link allowed: a shared `hooks` folder.
        let main = root + "/main"
        try makeCommittedRepository(git, at: main, home: root)
        #expect(try runGit(git, ["worktree", "add", "-q", "--detach", root + "/linked", "HEAD"], in: main, home: root)
            .status == 0)
        let admin = HostGitHardening.canonicalPath(main + "/.git/worktrees/linked") ?? ""
        try link(admin + "/index", to: outside)
        await #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try await GitRunner().run(["read-tree", "HEAD"], in: root + "/linked", timeout: 60)
        }
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "SENTINEL\n")
        try FileManager.default.removeItem(atPath: main + "/.git/hooks")
        try FileManager.default.createDirectory(atPath: root + "/shared-hooks", withIntermediateDirectories: false)
        try link(main + "/.git/hooks", to: root + "/shared-hooks")
        #expect(try await GitRunner().run(["status"], in: main, timeout: 60).ok)
    }

    // MARK: h3-sdk-fix-3: the app's b-fix-4 and round 5b, ported

    /// h3-sdk-fix-4-p2 (review 6 R6-1, the app's M15): protects `inspect`'s reftable refusal, which replaced round 6c-1's
    /// acceptance of the reftable shape (`holdsReftable`, removed). An honest reftable repository (main and linked
    /// worktree) is refused with `.reftable`, for a read and for a ref-updating call, and the runner spawns nothing in it;
    /// a files repository whose `HEAD` holds the stub, or that holds a `reftable` folder, is refused the same way; an
    /// honest files repository passes. Before this round the honest reftable repository passed (`isSuccess`) and
    /// `.reftable` did not exist. Returns early when the machine's git cannot make one (older than 2.45).
    @Test func reftableRepositoryRefused() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        guard try runGit(git, ["init", "-q", "--ref-format=reftable", "-b", "main", repo], in: repo, home: root).status == 0
        else { return }
        try writeText("first\n", to: repo + "/README")
        _ = try runGit(git, ["add", "README"], in: repo, home: root)
        #expect(try runGit(git, ["commit", "-q", "-m", "first"], in: repo, home: root).status == 0)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        func check(_ git: String, forCall call: [String] = ["status"]) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(gitDirectory: git, commonDirectory: common, packageRoot: nil, forCall: call)
        }
        #expect(check(common).failureValue == .reftable)
        #expect(check(common, forCall: ["fetch", "o"]).failureValue == .reftable)
        await #expect(throws: HostGitSDKRefusal.reftable) {
            _ = try await GitRunner().run(["status", "--porcelain"], in: repo, timeout: 60)
        }
        #expect(try runGit(git, ["worktree", "add", "-q", "--detach", root + "/linked", "HEAD"], in: repo, home: root)
            .status == 0)
        let admin = common + "/worktrees/linked"
        #expect(check(admin, forCall: ["update-ref", "refs/x", "HEAD"]).failureValue == .reftable)

        // A files repository whose `HEAD` holds the stub, and one with a planted `reftable` folder beside a files
        // `HEAD` (the config's `extensions.refStorage = reftable` is the builder's to refuse): both refused.
        let files = root + "/files"
        try makeCommittedRepository(git, at: files, home: root)
        let filesCommon = try #require(HostGitHardening.canonicalPath(files + "/.git"))
        #expect(HostGitHardening.writtenNames(gitDirectory: filesCommon, commonDirectory: filesCommon, packageRoot: nil)
            .isSuccess)
        let head = try Data(contentsOf: URL(fileURLWithPath: filesCommon + "/HEAD"))
        try writeText("ref: refs/heads/.invalid\n", to: filesCommon + "/HEAD")
        #expect(HostGitHardening.writtenNames(gitDirectory: filesCommon, commonDirectory: filesCommon, packageRoot: nil)
            .failureValue == .reftable)
        try head.write(to: URL(fileURLWithPath: filesCommon + "/HEAD"))
        try FileManager.default.createDirectory(atPath: filesCommon + "/reftable", withIntermediateDirectories: false)
        try writeText("", to: filesCommon + "/reftable/tables.list")
        #expect(HostGitHardening.writtenNames(gitDirectory: filesCommon, commonDirectory: filesCommon, packageRoot: nil)
            .failureValue == .reftable)
    }
    #endif
}

// MARK: - Helpers (private to this file)

#if !os(Windows)
private func link(_ path: String, to target: String) throws {
    try? FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
}

/// A real repository on `main` with one commit and a reflog, made with plain git.
private func makeCommittedRepository(_ git: String, at path: String, home: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    _ = try runGit(git, ["init", "-q", "-b", "main", path], in: path, home: home)
    try writeText("first\n", to: path + "/README")
    _ = try runGit(git, ["add", "README"], in: path, home: home)
    let commit = try runGit(git, ["commit", "-q", "-m", "first"], in: path, home: home)
    guard commit.status == 0 else { throw PrepareRefused(refusal: .pointerMismatch) }
}
#endif

#if os(Windows)
private let hooksPathPin = HostGitSDKVersionCache.emptyDirectoryPath
#else
private let hooksPathPin = "/dev/null"
#endif

private struct PrepareRefused: Error, Equatable {
    let refusal: HostGitSDKRefusal
}

private func prepared(
    _ args: [String], version: String?, cwd: String = NSTemporaryDirectory(), caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profileCommonDirectory: String? = nil,
    commonDirectory: String? = nil
) throws -> (arguments: [String], environment: [String: String]) {
    switch HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: version,
        profileCommonDirectory: profileCommonDirectory, requiredFilters: [], commonDirectory: commonDirectory)
    {
    case .success(let value): return value
    case .failure(let refusal): throw PrepareRefused(refusal: refusal)
    }
}

private func allowedProtocol(
    _ args: [String], cwd: String, caller: [String: String] = [:], inherited: [String: String] = [:]
) throws -> String? {
    try prepared(args, version: nil, cwd: cwd, caller: caller, inherited: inherited).environment["GIT_ALLOW_PROTOCOL"]
}

/// The keys of a `-c key=value` argv.
private func pinnedKeys(_ arguments: [String]) -> [String] {
    var keys: [String] = []
    var index = 0
    while index + 1 < arguments.count {
        if arguments[index] == "-c" {
            let pair = arguments[index + 1]
            keys.append(pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? pair)
            index += 2
        } else {
            index += 1
        }
    }
    return keys
}

private func temporaryDirectory() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-e-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func writeText(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` with `HEAD`, `objects` and `refs`, made by hand (no git); returns its canonical path.
private func makeMainRepository(at workTree: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: workTree + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: workTree + "/.git/refs/heads", withIntermediateDirectories: true)
    try writeText("ref: refs/heads/main\n", to: workTree + "/.git/HEAD")
    let common = workTree + "/.git"
    return HostGitHardening.canonicalPath(common) ?? common
}

/// A linked worktree's admin directory and `.git` file, as `git worktree add` writes them.
private func addLinkedWorktree(common: String, name: String, at workTree: String) throws {
    let manager = FileManager.default
    let admin = common + "/worktrees/" + name
    try manager.createDirectory(atPath: admin, withIntermediateDirectories: true)
    try manager.createDirectory(atPath: workTree, withIntermediateDirectories: true)
    try writeText("../..\n", to: admin + "/commondir")
    try writeText(workTree + "/.git\n", to: admin + "/gitdir")
    try writeText("ref: refs/heads/wt\n", to: admin + "/HEAD")
    try writeText("gitdir: \(admin)\n", to: workTree + "/.git")
}

#if !os(Windows)
/// A program that appends `word` to `marker` and exits with `exitStatus`.
private func writeMarkerProgram(word: String, marker: String, to path: String, exitStatus: Int = 0) throws {
    try writeText("#!/bin/sh\necho \(word) >> '\(marker)'\nexit \(exitStatus)\n", to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

/// The machine's git for direct runs in a throwaway repository; nil when there is none.
private func plainGit() -> String? {
    for candidate in ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"]
    where FileManager.default.isExecutableFile(atPath: candidate) {
        return candidate
    }
    return nil
}

/// git started directly (not through the runner), with no system or global config and a throwaway `HOME`.
private func runGit(_ git: String, _ args: [String], in cwd: String, home: String) throws
    -> (status: Int32, output: String)
{
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin", "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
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
#endif

private func isNoLocation(
    _ result: Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?, HostGitSDKRefusal>
) -> Bool {
    if case .success(.none) = result { return true }
    return false
}

extension Result {
    fileprivate var successValue: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }

    fileprivate var isSuccess: Bool { successValue != nil }
}
