import Foundation
import Testing

@testable import NucleicCore

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.3, 3.6, 3.7, 3.12.3 and 5.3 C): the
// pure tests of `HostGitHardening`. `prepare` starts no process and writes nothing; it reads the file system only for a
// bundle source and the child's PATH, so these tests use paths that do not exist, and temporary directories where a test
// needs a file. They reach part A's types (`HostGitExecutable.hookPolicy`, `HostGitTrustSnapshot.isInsideAgentWritableRoot`,
// `HostGitExecutableKind`), `GitCredentialPolicy.subcommand(of:)` and part C's own code only.

@Suite("Host git hardening: the rule")
struct HostGitHardeningTests {
    // MARK: Pins (3.6.1)

    // Review 1, SF1: the variable rows (c1, c2, d1 to d3) first, then every fixed pin (a1 to a21, b) last. Round 6d changes
    // this test on purpose: no empty `user.signingKey=` when the user has no key (honest-use review H1-3), and a21
    // `rerere.enabled=false` (delta review 6, R6-2), so `fixedPins()` is 60 arguments.
    @Test func prefixPinsEveryFixedKeyOnceInOrder() throws {
        let command = try prepared(makeRequest(["status"]))
        let pins = leadingPins(command.arguments)
        var expected = [
            "credential.helper=",
            "gpg.program=", "gpg.openpgp.program=", "gpg.x509.program=", "gpg.ssh.program=", "gpg.ssh.defaultKeyCommand=",
            "commit.gpgSign=false", "tag.gpgSign=false", "gpg.format=openpgp",
            "filter.lfs.clean=", "filter.lfs.smudge=", "filter.lfs.process=", "filter.lfs.required=false",
        ]
        expected += expectedFixedPins.map { "\($0.0)=\($0.1)" }
        expected += HostGitHardening.hookEvents.map { "hook.\($0).enabled=false" }
        #expect(pins.map(rendered) == expected)
        #expect(Set(pins.map { $0.key }).count == pins.count, "a key is pinned twice")
        #expect(afterPins(command.arguments) == ["status", "--ignore-submodules=dirty"])
        // `fixedPins()` is rows a1 to a13, a14's fixed part and a15 to a21, as argv.
        #expect(HostGitHardening.fixedPins() == expectedFixedPins.flatMap { ["-c", "\($0.0)=\($0.1)"] })
        #expect(HostGitHardening.fixedPins().count == 60)
    }

    @Test func hookSwitchesOnlyFrom255() throws {
        func hookPins(_ version: HostGitVersion?) throws -> [String] {
            try leadingPins(prepared(makeRequest(["commit", "-m", "x"], version: version)).arguments)
                .filter { $0.key.hasPrefix("hook.") }.map(rendered)
        }
        let all = HostGitHardening.hookEvents.map { "hook.\($0).enabled=false" }
        #expect(HostGitHardening.hookEvents.count == 24)
        #expect(try hookPins(version(2, 39, 5)).isEmpty)
        #expect(try hookPins(version(2, 53, 0)).isEmpty)
        #expect(try hookPins(version(2, 54, 3)).isEmpty)
        #expect(try hookPins(version(2, 55, 0)) == all)
        #expect(try hookPins(version(2, 57, 0)) == all)
        #expect(try hookPins(nil) == all)
    }

    @Test func nothingRefusedByVersion() throws {
        let versions: [HostGitVersion?] = [version(2, 39, 5), version(2, 54, 1), version(2, 55, 0), version(2, 57, 0), nil]
        let calls: [[String]] = [
            ["commit", "-m", "x"], ["status", "--porcelain=v2"], ["merge", "--no-edit", "topic"], ["stash", "push"],
            ["worktree", "add", "/nucleic-tests/wt", "-b", "wt"], ["update-ref", "refs/heads/x", "HEAD"],
            ["merge-tree", "--write-tree", "a", "b"], ["diff", "--numstat", "HEAD", "--"], ["push", "origin", "main"],
        ]
        for version in versions {
            for call in calls {
                let command = try prepared(makeRequest(call, version: version))
                let hookPinCount = leadingPins(command.arguments).filter { $0.key.hasPrefix("hook.") }.count
                let expected = HostGitHookPolicy.forVersion(version) == .pinEventSwitches ? 24 : 0
                #expect(hookPinCount == expected, "\(call) on \(version?.description ?? "unknown")")
            }
        }
    }

    @Test func unsetEnvVarsPinnedOnEveryPlatform() throws {
        #expect(HostGitHardening.fixedPins().contains("core.unsetEnvVars=PERL5LIB"))
        for call in [["status"], ["clone", "https://example.invalid/x.git"], ["rev-parse", "--git-dir"]] {
            let located = call.first != "clone"
            let pins = try leadingPins(prepared(makeRequest(call, located: located)).arguments)
            #expect(pins.filter { $0.key == "core.unsetEnvVars" }.map(rendered) == ["core.unsetEnvVars=PERL5LIB"])
        }
    }

    @Test func emptyAliasPinsForHelpersAndLfs() throws {
        let user = programs(helpers: [
            HostGitKeyValue(key: "credential.helper", value: "osxkeychain"),
            HostGitKeyValue(key: "credential.https://example.invalid.helper", value: "store --file=/nucleic-tests/creds"),
            HostGitKeyValue(key: "credential.helper", value: "!f() { echo VALUE-MARKER-1; }; f"),
            HostGitKeyValue(key: "credential.helper", value: "/usr/local/bin/helper"),
            HostGitKeyValue(key: "credential.helper", value: "manager-core"),
            HostGitKeyValue(key: "credential.helper", value: "osxkeychain"),
            HostGitKeyValue(key: "credential.helper", value: nil),
            HostGitKeyValue(key: "credential.helper", value: ""),
        ])
        let pins = try leadingPins(prepared(makeRequest(["push", "origin", "main"], programs: user)).arguments)
        let aliases = pins.filter { $0.key.hasPrefix("alias.") }.map(rendered)
        #expect(aliases == [
            "alias.lfs=", "alias.remote-https=", "alias.remote-http=",
            "alias.credential-osxkeychain=", "alias.credential-store=", "alias.credential-manager-core=",
        ])
        // Row a14's aliases come before a15.
        let keys = pins.map { $0.key }
        let lastAlias = try #require(keys.lastIndex { $0.hasPrefix("alias.") })
        let a15 = try #require(keys.firstIndex(of: "diff.submodule"))
        #expect(lastAlias < a15)
    }

    // MARK: Credential helpers (3.6.1 rows c1, c2, e; H3-D22)

    @Test func helperOrderIsResetUserThenCaller() throws {
        let user = programs(helpers: [
            HostGitKeyValue(key: "credential.helper", value: "osxkeychain"),
            HostGitKeyValue(key: "credential.https://example.invalid.helper", value: "!gh auth git-credential"),
        ])
        let caller = countEnvironment([("credential.helper", "store --file=/nucleic-tests/managed")])
        let pins = try leadingPins(prepared(makeRequest(["push", "origin", "main"], caller: caller, programs: user)).arguments)
        let helpers = pins.filter { $0.key.hasPrefix("credential.") }.map(rendered)
        #expect(helpers == [
            "credential.helper=",
            "credential.helper=osxkeychain",
            "credential.https://example.invalid.helper=!gh auth git-credential",
            "credential.helper=store --file=/nucleic-tests/managed",
        ])
        // The caller's entry is re-emitted after rows c and d (row e), and before the fixed pins (review 1, SF1).
        let keys = pins.map { $0.key }
        let callers = try #require(keys.lastIndex(of: "credential.helper"))
        let lfs = try #require(keys.firstIndex(of: "filter.lfs.required"))
        let fixed = try #require(keys.firstIndex(of: "core.fsmonitor"))
        #expect(lfs < callers && callers < fixed)
    }

    @Test func callerConfigCountKeysReemittedInOrder() throws {
        let entries = [
            ("gpg.format", "ssh"), ("core.quotePath", "false"), ("gpg.ssh.program", "/usr/bin/ssh-keygen"),
            ("user.signingkey", "/nucleic-tests/key"), ("commit.gpgsign", "true"), ("tag.gpgsign", "true"),
        ]
        let caller = countEnvironment(entries)
        let command = try prepared(makeRequest(["commit", "-m", "x"], caller: caller))
        let pins = leadingPins(command.arguments)
        let lfsRequired = try #require(pins.firstIndex { $0.key == "filter.lfs.required" })
        let firstFixed = try #require(pins.firstIndex { $0.key == "core.fsmonitor" })
        try #require(lfsRequired < firstFixed, "the fixed pins come before the variable rows")
        let reemitted = pins[(lfsRequired + 1)..<firstFixed].map(rendered)
        #expect(reemitted == [
            "gpg.format=ssh", "gpg.ssh.program=/usr/bin/ssh-keygen", "user.signingkey=/nucleic-tests/key",
            "commit.gpgsign=true", "tag.gpgsign=true",
        ])
        // The caller's own environment keeps its COUNT entries (git reads them, and the command line after them).
        #expect(command.environment["GIT_CONFIG_COUNT"] == "6")
        #expect(command.environment["GIT_CONFIG_KEY_1"] == "core.quotePath")
    }

    // Review 1, SF1 (this test used to codify the old order, the caller's `-c` after every pin): the splice's `-c` comes
    // after the variable rows it is meant to beat (d2) and before every fixed pin, so a caller's leading option can never
    // beat a fixed one. Protects the order of `prefix` in `prepare`. Round 6d (H1-3): d2 pins no empty `user.signingKey=`
    // any more, so d2's `commit.gpgSign` marks the variable rows here.
    @Test func spliceFlagsSitBetweenTheVariableRowsAndTheFixedPins() throws {
        let arguments = ["-c", "user.signingKey=/nucleic-tests/key", "-c", "commit.gpgsign=true", "commit", "-m", "x"]
        let command = try prepared(makeRequest(arguments))
        let all = command.arguments
        let caller = try #require(all.firstIndex(of: "user.signingKey=/nucleic-tests/key"))
        #expect(!all.contains("user.signingKey="))
        let variable = try #require(all.firstIndex(of: "commit.gpgSign=false"))
        let firstFixed = try #require(all.firstIndex(of: "core.fsmonitor=false"))
        let lastFixed = try #require(all.firstIndex(of: "core.splitIndex=false"))
        #expect(variable < caller && caller < firstFixed && firstFixed < lastFixed)
        #expect(all[caller + 1...caller + 2] == ["-c", "commit.gpgsign=true"])
        #expect(afterPins(all) == ["commit", "-m", "x"])
    }

    // Review 1, SF1 and test 7: a caller's leading `-c` for a fixed key, `alias.*`, `include.*`, `includeIf.*` or `hook.*`,
    // and every global option but `-c`, `-C`, `--git-dir` and `--work-tree`, is refused; so is a `GIT_CONFIG_COUNT` entry
    // for such a key (the same rule). The refusal names a fixed text, never the caller's spelling. Protects
    // `refusedLeadingOption`, `refusedConfigKey` and the `GIT_CONFIG_COUNT` loop in `prepare`.
    @Test func fixedPinsBeatACallersLeadingConfig() throws {
        let refusedLeading: [([String], String)] = [
            (["-c", "core.hooksPath=/nucleic-tests/hooks", "commit", "-m", "x"], "-c core.hooksPath"),
            (["-c", "CORE.HOOKSPATH=/x", "status"], "-c core.hooksPath"),
            (["-c", "diff.ignoreSubmodules=none", "status"], "-c diff.ignoreSubmodules"),
            (["-c", "submodule.recurse=true", "checkout", "main"], "-c submodule.recurse"),
            (["-c", "core.splitIndex", "add", "-A"], "-c core.splitIndex"),
            (["-c", "alias.x=merge", "x", "topic"], "-c alias"),
            (["-c", "include.path=/nucleic-tests/evil", "status"], "-c include"),
            (["-c", "includeIf.gitdir:/x/.path=/nucleic-tests/evil", "status"], "-c includeIf"),
            (["-c", "hook.pre-commit.command=/x", "commit", "-m", "x"], "-c hook"),
            (["--exec-path=/nucleic-tests/exec", "status"], "--exec-path"),
            (["--exec-path", "status"], "--exec-path"),
            (["--attr-source", "HEAD", "status"], "--attr-source"),
            (["--namespace=x", "fetch", "origin"], "--namespace"),
            (["--config-env=core.pager=X", "log"], "--config-env"),
            (["--bare", "status"], "--bare"),
            (["-p", "log"], "-p"),
            (["--frobnicate", "status"], "global option"),
        ]
        for (arguments, refused) in refusedLeading {
            guard case .failure(.verbRefusedInProfile(let argument)) = HostGitHardening.prepare(makeRequest(arguments))
            else {
                Issue.record("\(arguments) was prepared")
                continue
            }
            #expect(argument == refused, "\(arguments)")
        }
        // Allowed: `-c` for any other key, and the location options the resolver reads.
        let allowed: [[String]] = [
            ["-c", "core.quotePath=false", "diff", "--name-only", "HEAD", "--"],
            ["-c", "user.name=Nucleic", "-c", "user.email=n@example.invalid", "commit", "-m", "x"],
            ["-c", "gpg.format=ssh", "-c", "gpg.ssh.program=/usr/bin/ssh-keygen", "-c", "commit.gpgsign=true", "commit",
             "-m", "x"],
            ["-c", "credential.helper=store", "push", "origin", "main"],
            // WorktreeManager's reclaim passes `--git-dir=<admin directory>`, which the resolver turns into the location.
            ["--git-dir=/nucleic-tests/project/.git", "rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
            ["-C", "/nucleic-tests/project", "status"], ["-C", "/nucleic-tests", "--git-dir=project/.git", "status"],
            ["--git-dir", "/nucleic-tests/project/.git", "--work-tree", "/nucleic-tests/project", "status"],
            ["--work-tree=/nucleic-tests/project/sub/..", "status"],
        ]
        for arguments in allowed {
            if case .failure(let refusal) = HostGitHardening.prepare(makeRequest(arguments)) {
                Issue.record("\(arguments) was refused: \(refusal)")
            }
        }
        // A `--git-dir` or `--work-tree` that names another place than the location the resolver checked is refused: git
        // would put it above the locked `GIT_DIR`/`GIT_WORK_TREE` (the supervisor's condition on SF1's location options).
        let elsewhere: [([String], String)] = [
            (["--git-dir=/nucleic-tests/control/other/.git", "status"], "--git-dir"),
            (["--git-dir", "/nucleic-tests/control/other/.git", "status"], "--git-dir"),
            (["-C", "/nucleic-tests/control", "--git-dir=project/.git", "status"], "--git-dir"),
            (["--work-tree=/nucleic-tests/control/other", "status"], "--work-tree"),
            (["--work-tree", "/", "status"], "--work-tree"),
        ]
        for (arguments, text) in elsewhere {
            #expect(refusal(makeRequest(arguments)) == text, "\(arguments)")
        }
        // With no location at all a `--git-dir` is refused too.
        #expect(refusal(makeRequest(["--git-dir=/nucleic-tests/project/.git", "init"], located: false)) == "--git-dir")
        // `GIT_CONFIG_COUNT` entries follow the same rule, for git and for gh.
        for (key, refused) in [("core.fsmonitor", "-c core.fsmonitor"), ("Alias.X", "-c alias"),
                               ("include.path", "-c include"), ("hook.x.command", "-c hook")] {
            let caller = countEnvironment([(key, "/nucleic-tests/x")])
            for isGit in [true, false] {
                let call = isGit ? ["status"] : ["pr", "create"]
                guard case .failure(.verbRefusedInProfile(let argument)) = HostGitHardening.prepare(
                    makeRequest(call, isGit: isGit, caller: caller))
                else {
                    Issue.record("\(key) as a counted entry was prepared (isGit \(isGit))")
                    continue
                }
                #expect(argument == refused, "\(key)")
            }
        }
    }

    // MARK: Verb flags (3.6.2)

    @Test func verbFlagsInsertedAfterVerbBeforeDoubleDash() throws {
        let cases: [([String], [String])] = [
            (["-C", "/nucleic-tests/project", "diff", "base", "--", "path"],
             ["-C", "/nucleic-tests/project", "diff", "--no-ext-diff", "--no-textconv", "--no-color",
              "--ignore-submodules=dirty", "base", "--", "path"]),
            (["log", "-p", "--", "file"], ["log", "--no-ext-diff", "--no-textconv", "--no-color", "-p", "--", "file"]),
            (["show", "HEAD"], ["show", "--no-ext-diff", "--no-textconv", "--no-color", "HEAD"]),
            (["blame", "file"], ["blame", "--no-textconv", "file"]),
            (["status", "--porcelain=v2"], ["status", "--ignore-submodules=dirty", "--porcelain=v2"]),
            (["diff-index", "HEAD", "--"], ["diff-index", "--ignore-submodules=dirty", "HEAD", "--"]),
            (["diff-files"], ["diff-files", "--ignore-submodules=dirty"]),
            (["fetch", "origin"],
             ["fetch", "--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-write-fetch-head", "origin"]),
            (["pull", "--ff-only"],
             ["pull", "--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-autostash", "--ff-only"]),
            (["push", "origin", "HEAD"],
             ["push", "--receive-pack=git-receive-pack", "--no-recurse-submodules", "origin", "HEAD"]),
            (["commit", "-m", "x"], ["commit", "-m", "x"]),
            (["merge", "topic"], ["merge", "--no-autostash", "topic"]),
            // Review 1, MF3: every checkout and switch the app issues (and the path form, which `--quiet` leaves as is).
            (["checkout", "main"], ["checkout", "--quiet", "main"]),
            (["checkout", "--detach", "HEAD"], ["checkout", "--quiet", "--detach", "HEAD"]),
            (["checkout", "-b", "x"], ["checkout", "--quiet", "-b", "x"]),
            (["checkout", "trunk", "--", "a.txt"], ["checkout", "--quiet", "trunk", "--", "a.txt"]),
            (["switch", "main"], ["switch", "--quiet", "main"]),
        ]
        for (arguments, expected) in cases {
            let command = try prepared(makeRequest(arguments))
            #expect(afterPins(command.arguments) == expected, "\(arguments)")
        }
        let unlocated: [([String], [String])] = [
            (["ls-remote", "https://example.invalid/x.git"],
             ["ls-remote", "--upload-pack=git-upload-pack", "https://example.invalid/x.git"]),
            (["clone", "https://example.invalid/x.git", "dir"],
             ["clone", "--upload-pack=git-upload-pack", "https://example.invalid/x.git", "dir"]),
        ]
        for (arguments, expected) in unlocated {
            let command = try prepared(makeRequest(arguments, located: false))
            #expect(afterPins(command.arguments) == expected, "\(arguments)")
        }
    }

    @Test func noSubmoduleFlagOnNoIndex() throws {
        let command = try prepared(makeRequest(["diff", "--no-index", "/nucleic-tests/a", "/nucleic-tests/b"], located: false))
        #expect(afterPins(command.arguments) == [
            "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-index", "/nucleic-tests/a", "/nucleic-tests/b",
        ])
        // `--no-index` after `--` is a path, not the flag.
        let withPath = try prepared(makeRequest(["diff", "HEAD", "--", "--no-index"]))
        #expect(afterPins(withPath.arguments).contains("--ignore-submodules=dirty"))
    }

    // Section 3.7 and review 1, MF1: a bundle is an ABSOLUTE regular file (not a link) outside every agent-writable root;
    // only then is `file` allowed and the upload-pack flag left out, and the recursion flag stays even then. Protects
    // `bundleSourceQualifies` and the `fetch` case of `verbFlags`.
    @Test func noPackFlagsForBundleSource() throws {
        let directory = try TemporaryFolder()
        defer { directory.remove() }
        let bundle = directory.path + "/lane.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: bundle))

        #expect(HostGitHardening.isBundleSource(args: ["fetch", bundle, "refs/heads/a:refs/heads/a"], cwd: "/"))
        #expect(HostGitHardening.isBundleSource(args: ["ls-remote", bundle], cwd: "/"))
        #expect(HostGitHardening.isBundleSource(args: ["clone", "--bare", bundle, "dir"], cwd: "/"))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", "lane.bundle"], cwd: directory.path))   // relative
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", "origin"], cwd: directory.path))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", directory.path], cwd: "/"))   // a folder
        #expect(!HostGitHardening.isBundleSource(args: ["push", bundle], cwd: "/"))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", "file://" + bundle], cwd: "/"))

        let fetch = try prepared(makeRequest(["fetch", bundle, "refs/heads/a:refs/heads/a"], cwd: directory.path))
        #expect(afterPins(fetch.arguments)
            == ["fetch", "--no-recurse-submodules", "--no-write-fetch-head", bundle, "refs/heads/a:refs/heads/a"])
        #expect(fetch.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
        let fetchRemote = try prepared(makeRequest(["fetch", "origin"], cwd: directory.path))
        #expect(afterPins(fetchRemote.arguments).contains("--upload-pack=git-upload-pack"))
        #expect(fetchRemote.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
    }

    // Review 1, MF1 and test 1: a file the agent plants in the call's working directory under a remote's name (or at the
    // relative path `refs/heads/<x>` that `ls-remote` is given), a link to a real bundle, and a bundle inside an
    // agent-writable root are never bundles: the call keeps `--upload-pack`, `--no-recurse-submodules` and no `file`.
    // Protects `bundleSourceQualifies` (absolute, `lstat`, outside the roots). Fails on the old `isBundleSource`.
    @Test func bundleSourceIgnoresPlantedFileNamedLikeTheRemote() throws {
        let agent = try TemporaryFolder()   // the agent-writable root of this test's snapshot
        defer { agent.remove() }
        let app = try TemporaryFolder()     // an app folder outside every root
        defer { app.remove() }
        let honest = app.path + "/session.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: honest))
        try Data("planted\n".utf8).write(to: URL(fileURLWithPath: agent.path + "/origin"))
        try FileManager.default.createDirectory(atPath: agent.path + "/refs/heads", withIntermediateDirectories: true)
        try Data("planted\n".utf8).write(to: URL(fileURLWithPath: agent.path + "/refs/heads/x"))
        try FileManager.default.createSymbolicLink(atPath: agent.path + "/up", withDestinationPath: honest)
        try FileManager.default.createSymbolicLink(atPath: app.path + "/link.bundle", withDestinationPath: honest)
        let inside = agent.path + "/inside.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: inside))
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [commonDirectory],
                                         agentWritableRoots: [canonicalPath(agent.path)], exemptCommonDirectories: [])

        func check(_ arguments: [String], expectedFlags: [String]) throws {
            let command = try prepared(makeRequest(arguments, cwd: agent.path, trust: trust))
            let after = afterPins(command.arguments)
            for flag in expectedFlags { #expect(after.contains(flag), "\(arguments): \(after)") }
            #expect(command.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http", "\(arguments)")
        }
        let fetchFlags = ["--upload-pack=git-upload-pack", "--no-recurse-submodules"]
        try check(["fetch", "--prune", "origin"], expectedFlags: fetchFlags)
        try check(["fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"], expectedFlags: fetchFlags)
        try check(["ls-remote", "--heads", "origin", "refs/heads/x"], expectedFlags: ["--upload-pack=git-upload-pack"])
        try check(["ls-remote", "--heads", "refs/heads/x"], expectedFlags: ["--upload-pack=git-upload-pack"])
        try check(["fetch", "up"], expectedFlags: fetchFlags)                   // a relative link to a real bundle
        try check(["fetch", agent.path + "/up"], expectedFlags: fetchFlags)     // an absolute link inside the root
        try check(["fetch", app.path + "/link.bundle"], expectedFlags: fetchFlags)   // a link outside every root
        try check(["fetch", inside], expectedFlags: fetchFlags)                 // a regular file inside the root
        try check(["fetch", agent.path + "/../" + (agent.path as NSString).lastPathComponent + "/inside.bundle"],
                  expectedFlags: fetchFlags)

        // The app's honest form: an absolute bundle in an app folder is still a bundle.
        let honestFetch = try prepared(makeRequest(["fetch", honest, "refs/heads/b:refs/heads/b"], cwd: agent.path,
                                                   trust: trust))
        #expect(afterPins(honestFetch.arguments)
            == ["fetch", "--no-recurse-submodules", "--no-write-fetch-head", honest, "refs/heads/b:refs/heads/b"])
        #expect(honestFetch.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
    }

    // Review 1, MF2 and test 2: git keeps the last occurrence of an option (and takes a unique prefix of a long one), so a
    // caller's option after the verb that undoes an inserted flag or overrides a pin is refused, in every spelling git
    // reads; after `--` or `--end-of-options` it is not an option. Protects `refusedUndoingOption`, `reading` and the
    // `undoingOptions` table.
    @Test func callerOptionsThatUndoInsertedFlagsAreRefused() throws {
        let refused: [([String], String)] = [
            (["fetch", "--upload-pack=/x", "origin"], "fetch --upload-pack"),
            (["fetch", "--upload-pack", "/x", "origin"], "fetch --upload-pack"),
            (["fetch", "--upl=/x", "origin"], "fetch --upload-pack"),
            (["fetch", "--upload-p=/x", "origin"], "fetch --upload-pack"),
            (["fetch", "--no-upload-pack", "origin"], "fetch --no-upload-pack"),
            (["fetch", "--no-upl", "origin"], "fetch --no-upload-pack"),
            (["fetch", "origin", "--upload-pack=/x"], "fetch --upload-pack"),   // after a positional
            (["fetch", "--recurse-submodules", "origin"], "fetch --recurse-submodules"),
            (["fetch", "--recurse-submodules=yes", "origin"], "fetch --recurse-submodules"),
            (["fetch", "--recurse-submodules-default=yes", "origin"], "fetch --recurse-submodules-default"),
            (["fetch", "--write-fetch-head", "origin"], "fetch --write-fetch-head"),
            (["fetch", "--write-f", "origin"], "fetch --write-fetch-head"),
            (["fetch", "--write-commit-graph", "origin"], "fetch --write-commit-graph"),
            (["pull", "--upload-pack=/x", "origin"], "pull --upload-pack"),
            (["pull", "--rec=yes", "origin"], "pull --recurse-submodules"),
            (["pull", "--autostash", "origin"], "pull --autostash"),
            (["pull", "--auto", "origin"], "pull --autostash"),
            (["pull", "--verify-signatures", "origin"], "pull --verify-signatures"),
            (["ls-remote", "--upload-pack=/x", "origin"], "ls-remote --upload-pack"),
            (["ls-remote", "--heads", "--up=/x", "origin"], "ls-remote --upload-pack"),
            (["ls-remote", "--u=/x", "origin"], "ls-remote --upload-pack"),
            (["ls-remote", "--exec=/x", "origin"], "ls-remote --exec"),
            (["ls-remote", "--exe=/x", "origin"], "ls-remote --exec"),
            (["push", "--receive-pack=/x", "origin", "main"], "push --receive-pack"),
            (["push", "--rece=/x", "origin", "main"], "push --receive-pack"),
            (["push", "--exec=/x", "origin", "main"], "push --exec"),
            (["push", "--ex=/x", "origin", "main"], "push --exec"),
            (["push", "--no-receive-pack", "origin", "main"], "push --no-receive-pack"),
            (["push", "--recurse-submodules=on-demand", "origin", "main"], "push --recurse-submodules"),
            (["push", "--recur", "origin", "main"], "push --recurse-submodules"),
            (["diff", "--ext-diff", "HEAD"], "diff --ext-diff"),
            (["diff", "--textconv", "HEAD"], "diff --textconv"),
            (["diff", "--color=always", "HEAD"], "diff --color"),
            (["diff", "--color", "HEAD"], "diff --color"),
            (["diff", "--color-words", "HEAD"], "diff --color-words"),
            (["diff", "--word-diff=color", "HEAD"], "diff --word-diff"),
            (["diff", "--submodule=diff", "HEAD"], "diff --submodule"),
            (["diff", "--ignore-submodules=none", "HEAD"], "diff --ignore-submodules"),
            (["diff", "--no-ignore-submodules", "HEAD"], "diff --no-ignore-submodules"),
            (["log", "--ext-diff", "-p"], "log --ext-diff"),
            (["log", "--show-signature", "-1"], "log --show-signature"),
            (["show", "--textconv", "HEAD"], "show --textconv"),
            (["blame", "--textconv", "f"], "blame --textconv"),
            (["blame", "--textc", "f"], "blame --textconv"),
            (["status", "--ignore-submodules=none"], "status --ignore-submodules"),
            (["status", "--ignore-submodules=untracked"], "status --ignore-submodules"),
            (["status", "--no-ignore-submodules"], "status --no-ignore-submodules"),
            (["diff-index", "--ignore-submodules=none", "HEAD"], "diff-index --ignore-submodules"),
            (["diff-files", "--no-ignore-submodules"], "diff-files --no-ignore-submodules"),
            (["rebase", "--autostash", "main"], "rebase --autostash"),
            (["rebase", "--autos", "main"], "rebase --autostash"),
            (["merge", "--autostash", "topic"], "merge --autostash"),
            (["merge", "--verify-signatures", "topic"], "merge --verify-signatures"),
            (["checkout", "--no-quiet", "main"], "checkout --no-quiet"),
            (["checkout", "--no-q", "main"], "checkout --no-quiet"),
            (["checkout", "--recurse-submodules", "main"], "checkout --recurse-submodules"),
            (["switch", "--no-quiet", "main"], "switch --no-quiet"),
            (["stash", "apply", "--no-quiet", "x"], "stash --no-quiet"),
            (["clone", "-u", "/x", "https://example.invalid/x.git"], "clone -u"),
            (["clone", "-qu/x", "https://example.invalid/x.git"], "clone -u"),
            (["clone", "--up=/x", "https://example.invalid/x.git"], "clone --upload-pack"),
            (["clone", "--recurse-submodules", "https://example.invalid/x.git"], "clone --recurse-submodules"),
            (["clone", "--recursive", "https://example.invalid/x.git"], "clone --recursive"),
            (["reset", "--recurse-submodules", "HEAD"], "--recurse-submodules"),
            (["update-index", "--split-index"], "update-index --split-index"),
            // An option's value is not the end of the options: `-m --` then `--autostash`.
            (["merge", "-m", "--", "--autostash", "topic"], "merge --autostash"),
        ]
        for (arguments, text) in refused {
            let located = arguments.first != "clone"
            #expect(refusal(makeRequest(arguments, located: located)) == text, "\(arguments)")
        }
        let allowed: [[String]] = [
            // The app's own forms.
            ["push", "-u", "origin", "HEAD:refs/heads/x"], ["push", "origin", "HEAD:refs/heads/x"],
            ["fetch", "--prune", "origin"], ["fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"],
            ["ls-remote", "--heads", "origin", "refs/heads/x"], ["status", "--porcelain=v2", "--untracked-files=all"],
            ["status", "--ignore-submodules=dirty"], ["status", "--ignore-submodules=all"], ["status", "--ignore-submodules"],
            ["diff", "--name-status", "--find-renames", "base", "--"], ["diff", "--no-renames", "--cached", "--name-only"],
            ["diff", "--numstat", "--no-color", "--text", "HEAD", "--"], ["diff", "--color=never", "HEAD"],
            ["diff", "--submodule=short", "HEAD"], ["diff", "--no-ext-diff", "--no-textconv", "HEAD"],
            ["log", "-1", "--format=%H"], ["merge", "--no-ff", "--no-edit", "topic"], ["merge", "--ff-only", "topic"],
            ["merge", "--squash", "topic"], ["merge", "--verify", "topic"], ["merge", "--no-verify-signatures", "topic"],
            // A merge message (a session title) that reads like an option is `-m`'s value, as git reads it.
            ["merge", "--no-ff", "-m", "--autostash", "topic"], ["merge", "-F", "--recurse-submodules", "topic"],
            ["rebase", "--no-autostash", "main"], ["rebase", "--abort"], ["checkout", "main"], ["checkout", "-q", "main"],
            ["checkout", "--quiet", "--detach", "HEAD"], ["checkout", "trunk", "--", "a.txt"],
            ["fetch", "--no-recurse-submodules", "origin"], ["fetch", "--recurse-submodules=no", "origin"],
            ["fetch", "--no-write-fetch-head", "origin"], ["pull", "--no-autostash", "--ff-only"],
            ["clone", "--branch", "unstable", "https://example.invalid/x.git", "dir"],
            ["clone", "--bare", "-q", "https://example.invalid/x.git", "dir"],
            // After `--` or `--end-of-options` nothing is an option.
            ["diff", "HEAD", "--", "--ext-diff"], ["checkout", "trunk", "--", "--no-quiet"],
            ["ls-remote", "--heads", "--end-of-options", "--upload-pack=/x"],
            ["status", "--porcelain", "--", "--no-ignore-submodules"],
        ]
        for arguments in allowed {
            let located = arguments.first != "clone"
            #expect(refusal(makeRequest(arguments, located: located)) == nil, "\(arguments)")
        }
    }

    // Review 5, M1: `stash apply|pop` end with a long-format status unless quiet; `--quiet` goes after the sub-command
    // (before it, `stash --quiet apply` is a `stash push` with the message "apply"). Protects `subcommandFlags` and its
    // placement in `prepare`.
    @Test func stashApplyAndPopGetQuietAfterTheSubcommand() throws {
        let quieted: [([String], [String])] = [
            (["stash", "apply", "0123abcd"], ["stash", "apply", "--quiet", "0123abcd"]),
            (["stash", "apply"], ["stash", "apply", "--quiet"]),
            (["stash", "pop"], ["stash", "pop", "--quiet"]),
            (["stash", "pop", "--index", "stash@{1}"], ["stash", "pop", "--quiet", "--index", "stash@{1}"]),
            (["stash", "apply", "-q", "x"], ["stash", "apply", "--quiet", "-q", "x"]),
            // The caller's `-c` is among the leading pins now (review 1, SF1), so only `-C` shows here.
            (["-C", "/nucleic-tests/project", "-c", "core.quotePath=false", "stash", "apply", "x"],
             ["-C", "/nucleic-tests/project", "stash", "apply", "--quiet", "x"]),
        ]
        for (arguments, expected) in quieted {
            #expect(afterPins(try prepared(makeRequest(arguments)).arguments) == expected, "\(arguments)")
        }
        // Every other form is left as it is: git rejects `--quiet` on `branch` and `clear`, takes it as a message on
        // `create`, as a silent diff on `show`; the rest start no status.
        let untouched: [[String]] = [
            ["stash"], ["stash", "-q"], ["stash", "-u"], ["stash", "push", "-m", "apply"], ["stash", "save", "apply"],
            ["stash", "list"], ["stash", "show", "x"], ["stash", "drop", "x"], ["stash", "branch", "b", "x"],
            ["stash", "create"], ["stash", "store", "-m", "m", "x"], ["stash", "clear"], ["stash", "--", "apply"],
        ]
        for arguments in untouched {
            #expect(afterPins(try prepared(makeRequest(arguments)).arguments) == arguments, "\(arguments)")
        }
    }

    // Review 5, M1: `--no-autostash` after a `rebase` that starts one, and (second line) after a `merge` that starts one
    // and every `pull`. An action given alone is the only form git accepts it in, so only that form is left alone (git
    // answers usage, 129, when `--no-autostash` sits beside it; V on 2.47.3). Protects the `rebase`, `merge` and `pull`
    // cases of `verbFlags` and `startsOperation`.
    @Test func noAutostashOnlyWhereARebaseOrMergeStarts() throws {
        let starting: [([String], [String])] = [
            (["rebase", "main"], ["rebase", "--no-autostash", "main"]),
            (["rebase"], ["rebase", "--no-autostash"]),
            (["rebase", "-i", "main"], ["rebase", "--no-autostash", "-i", "main"]),
            (["rebase", "--onto", "main", "topic~1"], ["rebase", "--no-autostash", "--onto", "main", "topic~1"]),
            // (`rebase --autostash` is refused now: review 1, MF2, `callerOptionsThatUndoInsertedFlagsAreRefused`.)
            // An action word as an option's value, or beside other arguments, is not an action given alone.
            (["rebase", "-x", "--continue", "main"], ["rebase", "--no-autostash", "-x", "--continue", "main"]),
            (["rebase", "--abort", "-q"], ["rebase", "--no-autostash", "--abort", "-q"]),
            (["rebase", "--abo"], ["rebase", "--no-autostash", "--abo"]),
            (["-c", "rebase.autostash=true", "rebase", "main"], ["rebase", "--no-autostash", "main"]),
            (["merge", "--no-ff", "-m", "m", "topic"], ["merge", "--no-autostash", "--no-ff", "-m", "m", "topic"]),
            (["merge", "--squash", "topic"], ["merge", "--no-autostash", "--squash", "topic"]),
            (["merge", "--ff-only", "topic"], ["merge", "--no-autostash", "--ff-only", "topic"]),
            (["merge", "--no-edit", "topic"], ["merge", "--no-autostash", "--no-edit", "topic"]),
            (["merge", "-m", "--abort", "topic"], ["merge", "--no-autostash", "-m", "--abort", "topic"]),
            (["pull", "--rebase", "origin", "main"],
             ["pull", "--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-autostash", "--rebase", "origin",
              "main"]),
        ]
        for (arguments, expected) in starting {
            #expect(afterPins(try prepared(makeRequest(arguments)).arguments) == expected, "\(arguments)")
        }
        let alone: [[String]] = [
            ["rebase", "--continue"], ["rebase", "--abort"], ["rebase", "--skip"], ["rebase", "--quit"],
            ["rebase", "--edit-todo"], ["rebase", "--show-current-patch"],
            ["merge", "--abort"], ["merge", "--continue"], ["merge", "--quit"],
            // Other verbs that only share a prefix.
            ["merge-tree", "--write-tree", "a", "b"], ["merge-base", "a", "b"], ["merge-file", "a", "b", "c"],
        ]
        for arguments in alone {
            #expect(afterPins(try prepared(makeRequest(arguments)).arguments) == arguments, "\(arguments)")
        }
        // A pull from a bundle gets no pack flags but still `--no-autostash`.
        let directory = try TemporaryFolder()
        defer { directory.remove() }
        let bundle = directory.path + "/lane.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: bundle))
        let pull = try prepared(makeRequest(["pull", bundle, "main"], cwd: directory.path))
        #expect(afterPins(pull.arguments) == ["pull", "--no-recurse-submodules", "--no-autostash", bundle, "main"])
    }

    // Review 4, SF1: a18 on every call git runs, whatever its kind, exactly once; for gh as a `GIT_CONFIG_COUNT` entry.
    // Protects a18 in `fixedPairs(fromRow:)`.
    @Test func indexThreadsPinnedToOneOnEveryCall() throws {
        let calls: [([String], Bool)] = [
            (["status"], true), (["add", "-A"], true), (["read-tree", "HEAD"], true), (["ls-files", "-s"], true),
            (["rev-parse", "--shared-index-path"], true), (["config", "--get", "index.threads"], true),
            (["clone", "https://example.invalid/x.git"], false), (["init", "-b", "main"], false),
        ]
        for (call, located) in calls {
            for exempt in [false, true] {
                let pins = leadingPins(try prepared(makeRequest(call, located: located, exempt: exempt)).arguments)
                #expect(pins.filter { $0.key == "index.threads" }.map(rendered) == ["index.threads=1"], "\(call)")
            }
        }
        let gh = try prepared(makeRequest(["pr", "view"], isGit: false)).environment
        let count = try #require(Int(gh["GIT_CONFIG_COUNT"] ?? ""))
        let entries = (0..<count).compactMap { index -> String? in
            gh["GIT_CONFIG_KEY_\(index)"] == "index.threads" ? gh["GIT_CONFIG_VALUE_\(index)"] : nil
        }
        #expect(entries == ["1"])
        // a18, then a19, a20 and (round 6d) a21.
        #expect(HostGitHardening.fixedPins().suffix(8).prefix(2) == ["-c", "index.threads=1"])
    }

    // Round 4b, delta review 2 D6: a19, `fetch.writeCommitGraph=false`, on every call git runs, whatever its kind, exactly
    // once, right after a18, and for gh as one `GIT_CONFIG_COUNT` entry (gh starts git). `pull` and `remote update` start a
    // child `fetch` that reads the same pin from the environment. Protects a19 in `fixedPairs(fromRow:)`.
    @Test func commitGraphWritingPinnedOffOnEveryCall() throws {
        let calls: [([String], Bool)] = [
            (["fetch", "origin"], true), (["pull", "--ff-only"], true), (["remote", "update"], true),
            (["push", "origin", "main"], true), (["status"], true), (["rev-parse", "--git-dir"], true),
            (["clone", "https://example.invalid/x.git"], false), (["init", "-b", "main"], false),
        ]
        for (call, located) in calls {
            for exempt in [false, true] {
                let pins = leadingPins(try prepared(makeRequest(call, located: located, exempt: exempt)).arguments)
                #expect(pins.filter { $0.key == "fetch.writeCommitGraph" }.map(rendered) == ["fetch.writeCommitGraph=false"],
                        "\(call)")
                let threads = try #require(pins.firstIndex { $0.key == "index.threads" })
                #expect(pins[threads + 1].key == "fetch.writeCommitGraph", "\(call)")
            }
        }
        let gh = try prepared(makeRequest(["pr", "view"], isGit: false)).environment
        let count = try #require(Int(gh["GIT_CONFIG_COUNT"] ?? ""))
        let entries = (0..<count).compactMap { index -> String? in
            gh["GIT_CONFIG_KEY_\(index)"] == "fetch.writeCommitGraph" ? gh["GIT_CONFIG_VALUE_\(index)"] : nil
        }
        #expect(entries == ["false"])
        // Then a20 and (round 6d) a21.
        #expect(HostGitHardening.fixedPins().suffix(6).prefix(2) == ["-c", "fetch.writeCommitGraph=false"])
    }

    // Round 5a, plan 3.14 and H3-D66: a20, `core.splitIndex=false`, on every call git runs, whatever its kind, exactly once,
    // right after a19 and as the last of the fixed pins, and for gh as one `GIT_CONFIG_COUNT` entry (gh starts git). With the
    // switch on, git writes `sharedindex.<hash>` into the repository's git directory and makes the app's own copy of the
    // index a split index, which the index guard refuses on the next call. A caller's entry for the key is not re-emitted
    // after the pin (row e's `fixedKeys` filter takes it in with the other fixed pins). Protects a20 in
    // `fixedPairs(fromRow:)`.
    @Test func splitIndexPinnedOffOnEveryCall() throws {
        let calls: [([String], Bool)] = [
            (["status"], true), (["add", "-A"], true), (["commit", "-m", "x"], true), (["read-tree", "HEAD"], true),
            (["merge", "--ff-only", "topic"], true), (["rev-parse", "--git-dir"], true), (["fetch", "origin"], true),
            (["clone", "https://example.invalid/x.git"], false), (["init", "-b", "main"], false),
        ]
        for (call, located) in calls {
            for exempt in [false, true] {
                let pins = leadingPins(try prepared(makeRequest(call, located: located, exempt: exempt)).arguments)
                #expect(pins.filter { $0.key.lowercased() == "core.splitindex" }.map(rendered) == ["core.splitIndex=false"],
                        "\(call)")
                let graph = try #require(pins.firstIndex { $0.key == "fetch.writeCommitGraph" })
                #expect(pins[graph + 1].key == "core.splitIndex", "\(call)")
            }
        }
        let gh = try prepared(makeRequest(["pr", "view"], isGit: false)).environment
        let count = try #require(Int(gh["GIT_CONFIG_COUNT"] ?? ""))
        let entries = (0..<count).compactMap { index -> String? in
            gh["GIT_CONFIG_KEY_\(index)"] == "core.splitIndex" ? gh["GIT_CONFIG_VALUE_\(index)"] : nil
        }
        #expect(entries == ["false"])
        // Round 6d (R6-2): a21 now follows a20 as the last fixed pin.
        #expect(HostGitHardening.fixedPins().suffix(4) == ["-c", "core.splitIndex=false", "-c", "rerere.enabled=false"])
        // A caller's own counted entry, in any spelling, is refused (review 1, SF1).
        let caller = countEnvironment([("Core.SplitIndex", "true")])
        #expect(refusal(makeRequest(["status"], caller: caller)) == "-c core.splitIndex")
    }

    // Round 4b, item 3, made consistent with review 1, SF1: git reads the last of two entries for one key, so a caller's own
    // `GIT_CONFIG_COUNT` entry for a fixed pin's key is refused (in any spelling, for git and for gh), as its `-c` is; the
    // entries callers do set (credential helper, signing) are re-emitted after rows c and d, in the caller's order, and
    // before every fixed pin. Protects `refusedConfigKey` on counted entries and the row-e filter in `prepare`.
    @Test func callersCountEntriesNeverOverrideAFixedPin() throws {
        let hostile: [(String, String, String)] = [
            ("index.threads", "4", "-c index.threads"), ("Core.FsMonitor", "/nucleic-tests/fsmonitor", "-c core.fsmonitor"),
            ("CORE.hookspath", "/nucleic-tests/hooks", "-c core.hooksPath"),
            ("fetch.writecommitgraph", "true", "-c fetch.writeCommitGraph"), ("alias.lfs", "!/nucleic-tests/alias", "-c alias"),
            ("hook.pre-commit.enabled", "true", "-c hook"), ("gc.auto", "1", "-c gc.auto"),
            ("DIFF.external", "/nucleic-tests/ext", "-c diff.external"),
        ]
        let legitimate = [
            ("credential.helper", "store --file=/nucleic-tests/managed"), ("gpg.format", "ssh"), ("commit.gpgsign", "true"),
        ]
        for (key, value, text) in hostile {
            let caller = countEnvironment([(key, value)] + legitimate)
            #expect(refusal(makeRequest(["commit", "-m", "x"], caller: caller)) == text, "\(key)")
            #expect(refusal(makeRequest(["pr", "create", "--fill"], isGit: false, caller: caller)) == text, "gh: \(key)")
        }

        let caller = countEnvironment(legitimate)
        let wanted = legitimate.map { "\($0.0)=\($0.1)" }
        let command = try prepared(makeRequest(["commit", "-m", "x"], caller: caller))
        let pins = leadingPins(command.arguments)
        let firstFixed = try #require(pins.firstIndex { $0.key == "core.fsmonitor" })
        #expect(pins[..<firstFixed].suffix(3).map(rendered) == wanted)
        // The caller's own environment still carries its entries: git reads them before every `-c`.
        #expect(command.environment["GIT_CONFIG_COUNT"] == "\(legitimate.count)")

        let environment = try prepared(makeRequest(["pr", "create", "--fill"], isGit: false, caller: caller)).environment
        let count = try #require(Int(environment["GIT_CONFIG_COUNT"] ?? ""))
        let pairs = (0..<count).map { "\(environment["GIT_CONFIG_KEY_\($0)"] ?? "?")=\(environment["GIT_CONFIG_VALUE_\($0)"] ?? "?")" }
        #expect(Array(pairs.suffix(3)) == wanted)
    }

    // MARK: Environment (3.6.4, 3.12.3)

    @Test func lockedEnvironmentBeatsCallerAndInherited() throws {
        let hostile = [
            "PATH": "/nucleic-tests/evil", "GIT_ALLOW_PROTOCOL": "ext:file", "GIT_PAGER": "less", "GIT_EDITOR": "vi",
            "GIT_SEQUENCE_EDITOR": "vi", "GIT_ASKPASS": "/nucleic-tests/askpass", "GIT_TERMINAL_PROMPT": "1",
            "GIT_OPTIONAL_LOCKS": "1", "GIT_DIR": "/nucleic-tests/other/.git", "GIT_COMMON_DIR": "/nucleic-tests/other/.git",
            "GIT_WORK_TREE": "/nucleic-tests/other", "GIT_OBJECT_DIRECTORY": "/nucleic-tests/other/objects",
            "GIT_EXTERNAL_DIFF": "/nucleic-tests/ext", "GIT_CONFIG_PARAMETERS": "'core.pager'='less'",
            "GIT_CONFIG": "/nucleic-tests/config", "GIT_PROXY_COMMAND": "/nucleic-tests/proxy",
        ]
        let command = try prepared(makeRequest(["status"], caller: hostile, inherited: hostile))
        let environment = command.environment
        #expect(environment["PATH"] == "")   // the inherited entry does not exist, so the filter keeps none
        #expect(environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        #expect(environment["GIT_PAGER"] == "cat")
        #expect(environment["GIT_EDITOR"] == "true")
        #expect(environment["GIT_SEQUENCE_EDITOR"] == "true")
        #expect(environment["GIT_ASKPASS"] == "")
        #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(environment["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(environment["GIT_DIR"] == commonDirectory)
        #expect(environment["GIT_COMMON_DIR"] == profileDirectory)
        #expect(environment["GIT_WORK_TREE"] == workTree)
        #expect(environment["GIT_OBJECT_DIRECTORY"] == commonDirectory + "/objects")
        for absent in ["GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_PROXY_COMMAND"] {
            #expect(environment[absent] == nil, "\(absent)")
        }
    }

    @Test func inheritedDenyListRemoved() throws {
        let inherited = [
            "HOME": "/nucleic-tests/home", "GIT_EXTERNAL_DIFF": "x", "GIT_CONFIG_PARAMETERS": "x", "GIT_CONFIG": "x",
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.pager", "GIT_CONFIG_VALUE_0": "less",
            "GIT_PROXY_COMMAND": "x", "GIT_SSH": "/nucleic-tests/ssh", "GIT_CEILING_DIRECTORIES": "/nucleic-tests",
            "GIT_INDEX_FILE": "/nucleic-tests/index", "GIT_OBJECT_DIRECTORY": "/nucleic-tests/objects",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": "/nucleic-tests/alt", "GIT_EXEC_PATH": "/nucleic-tests/exec",
            "GIT_TEMPLATE_DIR": "/nucleic-tests/templates",
        ]
        let command = try prepared(makeRequest(["status"], inherited: inherited))
        let environment = command.environment
        #expect(environment["HOME"] == "/nucleic-tests/home")
        for key in ["GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
                    "GIT_CONFIG_VALUE_0", "GIT_PROXY_COMMAND", "GIT_SSH", "GIT_CEILING_DIRECTORIES", "GIT_INDEX_FILE",
                    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR"] {
            #expect(environment[key] == nil, "\(key)")
        }
        // Set again by the rule for a located call.
        #expect(environment["GIT_OBJECT_DIRECTORY"] == commonDirectory + "/objects")
        // The caller's own values of these are kept.
        let caller = ["GIT_INDEX_FILE": "/nucleic-tests/checked-index", "SSH_ASKPASS": "/nucleic-tests/askpass-ui"]
        let withCaller = try prepared(makeRequest(["status"], caller: caller, inherited: inherited))
        #expect(withCaller.environment["GIT_INDEX_FILE"] == "/nucleic-tests/checked-index")
        #expect(withCaller.environment["SSH_ASKPASS"] == "/nucleic-tests/askpass-ui")
    }

    @Test func locationEnvironmentSetOrRemoved() throws {
        let inherited = ["GIT_DIR": "/x", "GIT_COMMON_DIR": "/x", "GIT_WORK_TREE": "/x", "GIT_NO_LAZY_FETCH": "1"]
        let profiled = try prepared(makeRequest(["status"], inherited: inherited)).environment
        #expect(profiled["GIT_DIR"] == commonDirectory)
        #expect(profiled["GIT_COMMON_DIR"] == profileDirectory)
        #expect(profiled["GIT_WORK_TREE"] == workTree)

        let inert = try prepared(makeRequest(["rev-parse", "--git-common-dir"], inherited: inherited)).environment
        #expect(inert["GIT_DIR"] == commonDirectory)
        #expect(inert["GIT_COMMON_DIR"] == commonDirectory)
        #expect(inert["GIT_WORK_TREE"] == workTree)

        let bare = try prepared(makeRequest(["status"], inherited: inherited, workTree: nil)).environment
        #expect(bare["GIT_DIR"] == commonDirectory)
        #expect(bare["GIT_WORK_TREE"] == nil)
        // A bare location gets no implicit work tree (git ignores `core.bare` once `GIT_COMMON_DIR` is set), and a caller
        // cannot switch it back on (integration round 4a, E4/E24).
        #expect(bare["GIT_IMPLICIT_WORK_TREE"] == "0")
        let bareCaller = try prepared(makeRequest(
            ["status"], caller: ["GIT_IMPLICIT_WORK_TREE": "1"], inherited: inherited, workTree: nil)).environment
        #expect(bareCaller["GIT_IMPLICIT_WORK_TREE"] == "0")
        #expect(profiled["GIT_IMPLICIT_WORK_TREE"] == nil)

        let none = try prepared(makeRequest(["clone", "https://example.invalid/x.git"], inherited: inherited, located: false))
            .environment
        for key in ["GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_NO_LAZY_FETCH"] {
            #expect(none[key] == nil, "\(key)")
        }
    }

    @Test func profileEnvironmentSetForAppOwned() throws {
        let inherited = ["GIT_CONFIG_GLOBAL": "/nucleic-tests/home/.gitconfig"]
        let profiled = try prepared(makeRequest(["diff", "HEAD", "--"], inherited: inherited))
        #expect(profiled.environment["GIT_COMMON_DIR"] == profileDirectory)
        #expect(profiled.environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(profiled.environment["GIT_CONFIG_GLOBAL"] == profileDirectory + "/global")
        // A caller cannot point the profile at another global file.
        let caller = ["GIT_CONFIG_GLOBAL": "/nucleic-tests/other", "GIT_CONFIG_NOSYSTEM": "0"]
        let callerTried = try prepared(makeRequest(["diff", "HEAD", "--"], caller: caller))
        #expect(callerTried.environment["GIT_CONFIG_GLOBAL"] == profileDirectory + "/global")
        #expect(callerTried.environment["GIT_CONFIG_NOSYSTEM"] == "1")

        let noLocation = try prepared(makeRequest(["init", "/nucleic-tests/new"], located: false))
        #expect(noLocation.environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(noLocation.environment["GIT_CONFIG_GLOBAL"] == noLocationGlobal)

        // An inert query reads the plain location with the user's own system and global files (H3-D3).
        let inert = try prepared(makeRequest(["rev-parse", "--show-toplevel"], inherited: inherited))
        #expect(inert.environment["GIT_CONFIG_NOSYSTEM"] == nil)
        #expect(inert.environment["GIT_CONFIG_GLOBAL"] == "/nucleic-tests/home/.gitconfig")

        // The app-owned kind without its `S` is refused, never run in the plain location (H3-D56).
        let missing = HostGitSpawnRequest(
            executable: HostGitExecutable(path: "/usr/bin/git", version: version(2, 56, 1)), isGit: true,
            arguments: ["status"], callerEnvironment: [:], inheritedEnvironment: [:], cwd: workTree,
            location: location(), profileKind: .appOwned, readLocation: nil, noLocationGlobalConfigPath: noLocationGlobal,
            userPrograms: .none, gitLFSPath: nil, policy: .standard, trust: snapshot(), extraPins: [],
            keepsRepositoryPrograms: false)
        guard case .failure(.profileUnavailable(.buildFailed, let hash)) = HostGitHardening.prepare(missing) else {
            Issue.record("an app-owned call without its profile was prepared")
            return
        }
        #expect(hash == HostGitNotices.repositoryHash(commonDirectory: commonDirectory))
    }

    @Test func objectDirectoryLockedForLocatedCalls() throws {
        let caller = ["GIT_OBJECT_DIRECTORY": "/nucleic-tests/elsewhere"]
        for call in [["status"], ["rev-parse", "--git-dir"], ["commit", "-m", "x"], ["fetch", "origin"]] {
            let environment = try prepared(makeRequest(call, caller: caller)).environment
            #expect(environment["GIT_OBJECT_DIRECTORY"] == commonDirectory + "/objects", "\(call)")
        }
        // With no location the rule sets none, and a caller's never stands in for it (h3-b-fix-2, item 2).
        let none = try prepared(makeRequest(["clone", "https://example.invalid/x.git"], caller: caller, located: false))
        #expect(none.environment["GIT_OBJECT_DIRECTORY"] == nil)
    }

    @Test func noLazyFetchSetForInertQueriesOnly() throws {
        // Integration round 5a (class T): since round 6e (finding D; wiring item 5) `config` and `remote` reads with a location
        // run under the profile, not as inert queries, so they get no `GIT_NO_LAZY_FETCH` (they moved to the second list).
        let inertCalls = [["rev-parse", "--git-common-dir"], ["worktree", "list"]]
        for call in inertCalls {
            let environment = try prepared(makeRequest(call)).environment
            #expect(environment["GIT_NO_LAZY_FETCH"] == "1", "\(call)")
        }
        let caller = ["GIT_NO_LAZY_FETCH": "1"]
        for call in [["rev-parse", "HEAD"], ["status"], ["log", "-1"], ["config", "--blob", "HEAD:x", "--list"],
                     ["config", "--get", "user.name"], ["remote", "-v"], ["remote", "get-url", "origin"]] {
            let environment = try prepared(makeRequest(call, caller: caller)).environment
            #expect(environment["GIT_NO_LAZY_FETCH"] == nil, "\(call)")
        }
    }

    @Test func sshCommandPrecedence() throws {
        func ssh(caller: [String: String] = [:], inherited: [String: String] = [:], global: String? = nil) throws -> String? {
            var user = HostGitUserPrograms.none
            user.sshCommand = global
            return try prepared(makeRequest(["push", "origin", "main"], caller: caller, inherited: inherited,
                                            programs: user)).environment["GIT_SSH_COMMAND"]
        }
        let managed = ["GIT_SSH_COMMAND": "ssh -i /nucleic-tests/managed-key"]
        let shell = ["GIT_SSH_COMMAND": "ssh -i /nucleic-tests/shell-key", "GIT_SSH": "/nucleic-tests/plink"]
        let global = "ssh -i /nucleic-tests/global-key"
        #expect(try ssh(caller: managed, inherited: shell, global: global) == "ssh -i /nucleic-tests/managed-key")
        #expect(try ssh(inherited: shell, global: global) == "ssh -i /nucleic-tests/shell-key")
        #expect(try ssh(inherited: ["GIT_SSH": "/nucleic-tests/plink"], global: global) == global)
        #expect(try ssh(inherited: ["GIT_SSH": "/nucleic-tests/it's plink"]) == "'/nucleic-tests/it'\\''s plink'")
        // No `ssh` on the (empty) filtered PATH: a bare `ssh`, which still beats a repository `core.sshCommand`.
        #expect(try ssh() == "ssh")

        #if !os(Windows)
        let directory = try TemporaryFolder()
        defer { directory.remove() }
        try directory.executable("ssh", "#!/bin/sh\nexit 0\n")
        let located = try prepared(makeRequest(["push", "origin", "main"], inherited: ["PATH": directory.path]))
        let value = try #require(located.environment["GIT_SSH_COMMAND"])
        #expect(value.hasPrefix("'/") && value.hasSuffix("/ssh'"))
        #endif
    }

    @Test func fileTransportOnlyForBundleOrPolicy() throws {
        #expect(try prepared(makeRequest(["fetch", "origin"])).environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        #expect(try prepared(makeRequest(["push", "origin", "main"])).environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        let convert = try prepared(makeRequest(["clone", "/nucleic-tests/source", "/nucleic-tests/dest"], located: false,
                                               policy: .allowingLocalClone))
        #expect(convert.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
        let plainClone = try prepared(makeRequest(["clone", "/nucleic-tests/source", "/nucleic-tests/dest"], located: false))
        #expect(plainClone.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        // A caller cannot add `file` either.
        let caller = ["GIT_ALLOW_PROTOCOL": "file"]
        #expect(try prepared(makeRequest(["fetch", "origin"], caller: caller)).environment["GIT_ALLOW_PROTOCOL"]
            == "https:ssh:http")
    }

    // h3-b-fix-2 item 2 and the environment table of `.orchestra-notes/h3-c-fix-2.md`: the variables that move where git
    // reads objects, refs, attributes, templates or programs from never reach git, from the inherited environment or from
    // a caller, whatever the call's kind. Protects `absentKeys` (the additions), `absentPrefix` and both places it is
    // applied.
    @Test func redirectingVariablesAbsentWhoeverSetsThem() throws {
        let redirecting = [
            "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_CEILING_DIRECTORIES",
            "GIT_NAMESPACE", "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE", "GIT_QUARANTINE_PATH",
            "GIT_ATTR_SOURCE", "GIT_INDEX_VERSION", "GIT_REDIRECT_STDIN", "GIT_REDIRECT_STDOUT", "GIT_REDIRECT_STDERR",
            "GIT_TEST_INDEX_THREADS", "GIT_TEST_SPLIT_INDEX", "GIT_TEST_ANYTHING",
            "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_PROXY_COMMAND",
        ]
        let hostile = Dictionary(uniqueKeysWithValues: redirecting.map { ($0, "/nucleic-tests/elsewhere") })
        let calls: [([String], Bool, Bool)] = [
            (["status"], true, true), (["read-tree", "HEAD"], true, true), (["rev-parse", "--git-dir"], true, true),
            (["clone", "https://example.invalid/x.git"], false, true), (["pr", "view"], true, false),
        ]
        let sources: [([String: String], [String: String])] = [(hostile, [:]), ([:], hostile), (hostile, hostile)]
        for (call, located, isGit) in calls {
            for (caller, inherited) in sources {
                let environment = try prepared(makeRequest(call, isGit: isGit, caller: caller, inherited: inherited,
                                                           located: located)).environment
                for key in redirecting {
                    #expect(environment[key] == nil, "\(key) reached \(call)")
                }
            }
        }
        // The one the review named, on its own: a caller's alternates never reach git.
        let alternates = try prepared(makeRequest(
            ["cat-file", "-e", "0123456789012345678901234567890123456789"],
            caller: ["GIT_ALTERNATE_OBJECT_DIRECTORIES": "/nucleic-tests/other/objects"]))
        #expect(alternates.environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] == nil)
    }

    // Round 4b, item 2: git 2.56's `GIT_REFERENCE_BACKEND` overrides the repository's `extensions.refStorage`, a location
    // (`<format>://<path>`) included, so it never reaches git from the inherited environment or from a caller, whatever the
    // call's kind. Protects `GIT_REFERENCE_BACKEND` in `absentKeys`.
    @Test func referenceBackendOverrideAbsentWhoeverSetsIt() throws {
        let hostile = ["GIT_REFERENCE_BACKEND": "reftable:///nucleic-tests/elsewhere"]
        let calls: [([String], Bool, Bool)] = [
            (["status"], true, true), (["fetch", "origin"], true, true), (["rev-parse", "--git-dir"], true, true),
            (["clone", "https://example.invalid/x.git"], false, true), (["init", "-b", "main"], false, true),
            (["pr", "view"], true, false),
        ]
        let sources: [([String: String], [String: String])] = [(hostile, [:]), ([:], hostile), (hostile, hostile)]
        for (call, located, isGit) in calls {
            for (caller, inherited) in sources {
                let environment = try prepared(makeRequest(call, isGit: isGit, caller: caller, inherited: inherited,
                                                           located: located)).environment
                #expect(environment["GIT_REFERENCE_BACKEND"] == nil, "reached \(call)")
            }
        }
        // `GIT_DEFAULT_REF_FORMAT` (2.45+) names a format only for `init` and `clone`. Integration round 5a (class T): since
        // round 6e (E1 item 8) it is on `absentKeys` (new repositories are files repositories; `--ref-format=files` inside
        // roots from 2.44): a user's own value no longer reaches git.
        let kept = try prepared(makeRequest(["init", "-b", "main"], inherited: ["GIT_DEFAULT_REF_FORMAT": "reftable"]))
        #expect(kept.environment["GIT_DEFAULT_REF_FORMAT"] == nil)
    }

    // An inherited pathspec switch never changes what the app's pathspecs mean (beside the landing's literal switch git
    // dies, V on 2.47.3); the caller's are the app's own and kept. Protects the four pathspec names in
    // `deniedInheritedKeys`.
    @Test func inheritedPathspecSwitchesRemovedCallersKept() throws {
        let switches = ["GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS"]
        let inherited = Dictionary(uniqueKeysWithValues: switches.map { ($0, "1") })
        let environment = try prepared(makeRequest(["add", "-A", "--", "a*"], inherited: inherited)).environment
        for key in switches {
            #expect(environment[key] == nil, "\(key)")
        }
        let withCaller = try prepared(makeRequest(["add", "-A", "--", "a*"], caller: ["GIT_LITERAL_PATHSPECS": "1"],
                                                  inherited: inherited)).environment
        #expect(withCaller["GIT_LITERAL_PATHSPECS"] == "1")
        #expect(withCaller["GIT_GLOB_PATHSPECS"] == nil)
        #expect(withCaller["GIT_ICASE_PATHSPECS"] == nil)
    }

    // Item 5: the calls the app now makes on a checked copy of the index keep the caller's `GIT_INDEX_FILE` and
    // `GIT_LITERAL_PATHSPECS` (an inherited index never stands in), get no inserted flag, and get row g only where they
    // stage. Guards `deniedInheritedKeys`/`absentKeys` against swallowing the two, and `stagingVerbs` for these forms.
    @Test func checkedIndexCallsKeepTheirIndexAndLiteralPathspecs() throws {
        let caller = ["GIT_INDEX_FILE": "/nucleic-tests/data/host-git/index/copy", "GIT_LITERAL_PATHSPECS": "1"]
        let inherited = ["GIT_INDEX_FILE": "/nucleic-tests/project/.git/other-index", "GIT_GLOB_PATHSPECS": "1"]
        let filters = ["crypt"]
        let calls: [([String], Bool)] = [
            (["read-tree", "HEAD"], false), (["write-tree"], false), (["commit-tree", "-m", "m", "0123abcd"], false),
            (["update-ref", "-m", "m", "refs/heads/x", "0123abcd", "4567cdef"], false),
            (["add", "-A", "--", "a*"], true), (["reset", "-q", "0123abcd", "--", "a*"], true),
            (["stash", "create"], true), (["stash", "push", "--include-untracked", "-m", "m"], true),
            (["commit", "-m", "m"], true), (["diff", "--cached", "--quiet"], false),
        ]
        for (call, stages) in calls {
            let command = try prepared(makeRequest(call, caller: caller, inherited: inherited, filters: filters))
            #expect(command.environment["GIT_INDEX_FILE"] == caller["GIT_INDEX_FILE"], "\(call)")
            #expect(command.environment["GIT_LITERAL_PATHSPECS"] == "1", "\(call)")
            #expect(command.environment["GIT_GLOB_PATHSPECS"] == nil, "\(call)")
            #expect(command.arguments.contains("filter.crypt.required=true") == stages, "\(call)")
            if call.first != "diff" {
                #expect(afterPins(command.arguments) == call, "\(call)")   // row g's markers are leading pins too
            }
        }
    }

    // MARK: Signing and LFS (rows d1 to d3)

    @Test func signingDataPinnedToUserOrOff() throws {
        let dataKeys = ["commit.gpgSign", "tag.gpgSign", "gpg.format", "user.signingKey"]
        let off = try leadingPins(prepared(makeRequest(["commit", "-m", "x"])).arguments)
        // Round 6d (honest-use review H1-3), changed on purpose: no `user.signingKey` pin when the user names none (it
        // was an empty one, which made git call the signing program with an empty user id).
        #expect(values(off, dataKeys) == ["false", "false", "openpgp", nil])
        #expect(!off.contains { $0.key == "user.signingKey" })

        let user = programs(signing: [
            HostGitKeyValue(key: "commit.gpgsign", value: "true"), HostGitKeyValue(key: "gpg.format", value: "ssh"),
            HostGitKeyValue(key: "user.signingkey", value: "/nucleic-tests/home/.ssh/id_ed25519.pub"),
            HostGitKeyValue(key: "gpg.ssh.program", value: "/Applications/1Password.app/Contents/MacOS/op-ssh-sign"),
            HostGitKeyValue(key: "gpg.program", value: "/opt/homebrew/bin/gpg"),
        ])
        let pins = try leadingPins(prepared(makeRequest(["commit", "-m", "x"], programs: user)).arguments)
        #expect(values(pins, dataKeys) == ["true", "false", "ssh", "/nucleic-tests/home/.ssh/id_ed25519.pub"])
        #expect(values(pins, ["gpg.program", "gpg.openpgp.program", "gpg.ssh.program", "gpg.ssh.defaultKeyCommand"]) ==
            ["/opt/homebrew/bin/gpg", "/opt/homebrew/bin/gpg", "/Applications/1Password.app/Contents/MacOS/op-ssh-sign", ""])

        #if !os(Windows)
        // git's default programs, resolved to absolute paths on the filtered PATH.
        let directory = try TemporaryFolder()
        defer { directory.remove() }
        for name in ["gpg", "gpgsm", "ssh-keygen"] { try directory.executable(name, "#!/bin/sh\nexit 1\n") }
        let defaults = try leadingPins(prepared(makeRequest(["commit", "-m", "x"], inherited: ["PATH": directory.path]))
            .arguments)
        let resolved = values(defaults, ["gpg.program", "gpg.openpgp.program", "gpg.x509.program", "gpg.ssh.program"])
        #expect(resolved.allSatisfy { $0?.hasPrefix("/") == true })
        let names = resolved.map { path in path.map { ($0 as NSString).lastPathComponent } }
        #expect(names == ["gpg", "gpg", "gpgsm", "ssh-keygen"])
        #endif
    }

    @Test func lfsPinsUserLocalOrEmpty() throws {
        let keys = ["filter.lfs.clean", "filter.lfs.smudge", "filter.lfs.process", "filter.lfs.required"]
        let none = try leadingPins(prepared(makeRequest(["add", "-A"])).arguments)
        #expect(values(none, keys) == ["", "", "", "false"])

        var local = HostGitUserPrograms.none
        local.repositoryDefinesLFS = true
        let localMissing = try leadingPins(prepared(makeRequest(["add", "-A"], programs: local)).arguments)
        #expect(values(localMissing, keys) == ["", "", "", "false"])
        let localFound = try leadingPins(prepared(makeRequest(["add", "-A"], programs: local,
                                                             gitLFSPath: "/opt/homebrew/bin/git-lfs")).arguments)
        #expect(values(localFound, keys) == [
            "'/opt/homebrew/bin/git-lfs' clean -- %f", "'/opt/homebrew/bin/git-lfs' smudge -- %f",
            "'/opt/homebrew/bin/git-lfs' filter-process", "true",
        ])

        let user = programs(lfs: [
            HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f"),
            HostGitKeyValue(key: "filter.lfs.smudge", value: "/usr/local/bin/git-lfs smudge -- %f"),
            HostGitKeyValue(key: "filter.lfs.process", value: "git-lfsx filter-process"),
            HostGitKeyValue(key: "filter.lfs.required", value: "true"),
        ])
        let userPins = try leadingPins(prepared(makeRequest(["add", "-A"], programs: user,
                                                           gitLFSPath: "/opt/homebrew/bin/git-lfs")).arguments)
        #expect(values(userPins, keys) == [
            "'/opt/homebrew/bin/git-lfs' clean -- %f", "/usr/local/bin/git-lfs smudge -- %f", "git-lfsx filter-process",
            "true",
        ])
        // Without a git-lfs found, the user's values are passed as written.
        let userUnresolved = try leadingPins(prepared(makeRequest(["add", "-A"], programs: user)).arguments)
        #expect(values(userUnresolved, keys).first == "git-lfs clean -- %f")
    }

    @Test func lfsProcessIsPinnedOnEveryPath() throws {
        // git runs clean and smudge only while `filter.lfs.process` is unset, so the row always sets it (exactly once):
        // the user's own, git-lfs's process filter for a git-lfs set-up without one, else empty.
        let found = "/opt/homebrew/bin/git-lfs"
        let lfsProcess = "'/opt/homebrew/bin/git-lfs' filter-process"
        func entries(_ pairs: [(String, String?)]) -> HostGitUserPrograms {
            programs(lfs: pairs.map { HostGitKeyValue(key: "filter.lfs.\($0.0)", value: $0.1) })
        }
        var local = HostGitUserPrograms.none
        local.repositoryDefinesLFS = true
        let cases: [(name: String, programs: HostGitUserPrograms, gitLFSPath: String?, process: String)] = [
            // 1: the user's own process.
            ("user process", entries([("clean", "git-lfs clean -- %f"), ("process", "git-lfs filter-process"),
                                      ("required", "true")]), found, lfsProcess),
            ("user custom process", entries([("process", "/nucleic-tests/filter --serve")]), found,
             "/nucleic-tests/filter --serve"),
            // 2: git-lfs's clean or smudge, bare or absolute, and no process.
            ("bare git-lfs, no process", entries([("clean", "git-lfs clean -- %f"), ("smudge", "git-lfs smudge -- %f"),
                                                  ("required", "true")]), found, lfsProcess),
            ("absolute git-lfs, no process", entries([("smudge", "/usr/local/bin/git-lfs smudge -- %f")]), found,
             lfsProcess),
            // 3: not git-lfs, partly not git-lfs, or no git-lfs found.
            ("custom, no process", entries([("clean", "/nucleic-tests/filter clean"), ("required", "true")]), found, ""),
            ("mixed, no process", entries([("clean", "git-lfs clean -- %f"), ("smudge", "/nucleic-tests/filter")]), found,
             ""),
            ("git-lfsx, no process", entries([("clean", "git-lfsx clean -- %f")]), found, ""),
            ("git-lfs not found", entries([("clean", "git-lfs clean -- %f"), ("smudge", "git-lfs smudge -- %f")]), nil, ""),
            ("required only", entries([("required", "true")]), found, ""),
            // 4: no user filter: the repository's (git-lfs found) or none.
            ("repository, found", local, found, lfsProcess),
            ("repository, not found", local, nil, ""),
            ("none", .none, found, ""),
        ]
        for item in cases {
            let pins = try leadingPins(prepared(makeRequest(["add", "-A"], programs: item.programs,
                                                            gitLFSPath: item.gitLFSPath)).arguments)
            let process = pins.filter { $0.key == "filter.lfs.process" }
            #expect(process.count == 1, "\(item.name)")
            #expect(process.first?.value == item.process, "\(item.name)")
        }
    }

    @Test func valuelessUserValuePassedAsBareKey() throws {
        let user = HostGitUserPrograms(
            credentialHelpers: [HostGitKeyValue(key: "credential.https://example.invalid.helper", value: nil)],
            sshCommand: nil,
            // Round 6e (review A1, S1-1), changed on purpose: the user also names the signing program. This request's PATH
            // is empty, so git's default `gpg` is found nowhere and a user who names none would now get the unsigned
            // fallback (`commit.gpgSign=false`: the commit would fail otherwise); the test is about the bare key.
            signing: [HostGitKeyValue(key: "commit.gpgsign", value: nil),
                      HostGitKeyValue(key: "gpg.program", value: "/nucleic-tests/gpg")],
            lfsFilter: [HostGitKeyValue(key: "filter.lfs.required", value: nil)],
            repositoryDefinesLFS: false, droppedEntries: 0, truncated: false)
        let command = try prepared(makeRequest(["commit", "-m", "x"], programs: user))
        let arguments = command.arguments
        for bare in ["credential.https://example.invalid.helper", "commit.gpgSign", "filter.lfs.required"] {
            let index = try #require(arguments.firstIndex(of: bare), "\(bare) not passed as a bare key")
            #expect(arguments[index - 1] == "-c")
        }
        #expect(!arguments.contains("commit.gpgSign="))
        #expect(!arguments.contains("commit.gpgSign=false"))
        // gh gets COUNT entries, which always carry a value: a valueless entry reads `true`, as git reads it.
        let gh = try prepared(makeRequest(["pr", "create"], isGit: false, programs: user)).environment
        let count = try #require(Int(gh["GIT_CONFIG_COUNT"] ?? ""))
        let pairs = (0..<count).map { "\(gh["GIT_CONFIG_KEY_\($0)"] ?? "?")=\(gh["GIT_CONFIG_VALUE_\($0)"] ?? "?")" }
        #expect(pairs.contains("commit.gpgSign=true"))
    }

    // MARK: gh (3.1 step 7)

    @Test func ghGetsCountPinsAfterCallerEntries() throws {
        let caller = countEnvironment([("credential.helper", "store --file=/nucleic-tests/managed"),
                                       ("core.quotePath", "false")])
        let command = try prepared(makeRequest(["pr", "create", "--fill"], version: nil, isGit: false, caller: caller))
        #expect(command.arguments == ["pr", "create", "--fill"])
        let environment = command.environment
        let count = try #require(Int(environment["GIT_CONFIG_COUNT"] ?? ""))
        let pairs = (0..<count).map {
            "\(environment["GIT_CONFIG_KEY_\($0)"] ?? "?")=\(environment["GIT_CONFIG_VALUE_\($0)"] ?? "?")"
        }
        #expect(Array(pairs.prefix(3)) == [
            "credential.helper=store --file=/nucleic-tests/managed", "core.quotePath=false", "core.fsmonitor=false",
        ])
        #expect(pairs.contains("core.hooksPath=\(expectedHooksPath)"))
        #expect(pairs.contains("hook.pre-commit.enabled=false"))
        // Row e: the caller's helper again after the reset and the pins.
        #expect(pairs.last == "credential.helper=store --file=/nucleic-tests/managed")
        let reset = try #require(pairs.firstIndex(of: "credential.helper="))
        #expect(reset > 1 && reset < pairs.count - 1)
        #expect(environment["GIT_PAGER"] == "cat")
    }

    // Review 1, MF5 and test 6 (pure half): gh's work tree is the app's empty directory, so the `git status` gh runs by
    // itself has nothing to walk; its git directory and common directory stay the location's, so it still reads the
    // remotes and the branches. A call with no location (`gh auth token`) gets no work tree at all. git's own calls keep
    // the real work tree. Protects the `GIT_WORK_TREE` line of the gh branch of `prepare`.
    @Test func ghGetsNoWorkTreeToScan() throws {
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        let gh = try prepared(makeRequest(["pr", "create", "--head", "b", "--base", "main"], isGit: false)).environment
        #expect(gh["GIT_WORK_TREE"] == empty)
        #expect(gh["GIT_DIR"] == commonDirectory)
        #expect(gh["GIT_COMMON_DIR"] == profileDirectory)
        // A caller cannot hand gh the real work tree back.
        let callerTried = try prepared(makeRequest(["pr", "create"], isGit: false, caller: ["GIT_WORK_TREE": workTree]))
        #expect(callerTried.environment["GIT_WORK_TREE"] == empty)
        let token = try prepared(makeRequest(["auth", "token", "--hostname", "github.com"], isGit: false, located: false))
        #expect(token.environment["GIT_WORK_TREE"] == nil)
        let git = try prepared(makeRequest(["status"])).environment
        #expect(git["GIT_WORK_TREE"] == workTree)
    }

    // MARK: Budget (3.1)

    @Test func prefixNeverExceedsMaxPrefixCount() throws {
        let helpers = (0..<HostGitUserProgramCache.maxHelpers).map {
            HostGitKeyValue(key: "credential.https://host\($0).invalid.helper", value: "helper-\($0)")
        }
        let signing = ["gpg.program", "gpg.openpgp.program", "gpg.x509.program", "gpg.ssh.program",
                       "gpg.ssh.defaultkeycommand", "gpg.format", "user.signingkey", "commit.gpgsign", "tag.gpgsign"]
            .map { HostGitKeyValue(key: $0, value: "/nucleic-tests/\($0)") }
        let lfsKeys = ["filter.lfs.clean", "filter.lfs.smudge", "filter.lfs.process", "filter.lfs.required"]
        let lfs = (0..<HostGitUserProgramCache.maxFilterEntries).map {
            HostGitKeyValue(key: lfsKeys[$0 % 4], value: "/nucleic-tests/lfs-\($0)")
        }
        let user = HostGitUserPrograms(credentialHelpers: helpers, sshCommand: "ssh", signing: signing, lfsFilter: lfs,
                                       repositoryDefinesLFS: true, droppedEntries: 0, truncated: true)
        let callerKeys = ["credential.helper", "gpg.format", "gpg.ssh.program", "user.signingkey", "commit.gpgsign",
                          "tag.gpgsign", "credential.https://example.invalid.helper", "gpg.program"]
        let caller = countEnvironment(callerKeys.map { ($0, "/nucleic-tests/caller") })
        let filters = (0..<16).map { "filter\($0)" }
        let landing2 = Array(repeating: ["-c", "filter.x.clean="], count: 64).flatMap { $0 }   // row f's 128
        for call in [["add", "-A"], ["diff", "HEAD", "--"], ["push", "origin", "main"]] {
            let request = makeRequest(call, version: nil, caller: caller, filters: filters, programs: user,
                                      gitLFSPath: "/opt/homebrew/bin/git-lfs", extraPins: landing2)
            let command = try prepared(request)
            let inserted = command.arguments.count - request.arguments.count
            #expect(inserted <= HostGitHardening.maxPrefixCount, "\(call): \(inserted) inserted")
        }
    }

    // MARK: Classes and profiles (3.3)

    @Test func verbClassTable() {
        let read: [[String]] = [
            ["status"], ["diff", "HEAD"], ["diff-files"], ["diff-index", "HEAD"], ["diff-tree", "-r", "a", "b"], ["ls-files"],
            ["ls-tree", "HEAD"], ["rev-parse", "HEAD"], ["rev-list", "--count", "HEAD"], ["log", "-1"], ["show", "HEAD"],
            ["cat-file", "-p", "HEAD"], ["merge-base", "a", "b"], ["for-each-ref"], ["show-ref"], ["symbolic-ref", "HEAD"],
            ["name-rev", "HEAD"], ["describe"], ["blame", "f"], ["grep", "x"], ["check-ignore", "f"], ["check-attr", "a", "f"],
            ["count-objects"], ["var", "GIT_AUTHOR_IDENT"], ["version"], ["config", "--get", "user.name"],
            ["config", "--list", "--show-origin"], ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"],
            ["worktree", "list", "--porcelain"], ["branch", "--list"], ["branch", "--show-current"],
            ["branch", "--contains", "HEAD"], ["branch", "--merged"], ["branch", "--no-merged", "main"], ["tag", "-l"],
            ["tag", "--list", "v*"], ["interpret-trailers", "--parse"], ["commit-tree", "HEAD^{tree}", "-m", "x"],
            ["hash-object", "f"], ["-C", "/nucleic-tests", "-c", "core.quotePath=false", "status"],
        ]
        for call in read {
            #expect(HostGitHardening.verbClass(of: call) == .read, "\(call)")
        }
        let network: [[String]] = [
            ["clone", "https://example.invalid/x"], ["fetch", "origin"], ["pull", "--ff-only"], ["push", "origin", "main"],
            ["ls-remote", "origin"], ["remote", "update"], ["submodule", "update"],
        ]
        for call in network {
            #expect(HostGitHardening.verbClass(of: call) == .network, "\(call)")
        }
        let hookFiring: [[String]] = [
            ["commit", "-m", "x"], ["merge", "topic"], ["merge-tree", "--write-tree", "a", "b"], ["stash", "push"],
            ["checkout", "main"], ["switch", "main"], ["worktree", "add", "p"], ["worktree", "remove", "p"],
            ["update-ref", "refs/heads/x", "HEAD"], ["add", "-A"], ["rebase", "main"], ["reset", "--hard"],
            ["symbolic-ref", "HEAD", "refs/heads/x"], ["symbolic-ref", "--delete", "HEAD"], ["config", "user.name", "x"],
            ["config", "--edit"], ["config", "--unset", "x.y"], ["remote", "add", "o", "https://example.invalid"],
            ["remote", "set-url", "o", "u"], ["branch", "x"], ["branch", "-m", "x", "y"], ["tag", "v1"],
            ["hash-object", "-w", "f"], ["gc"], ["frobnicate"], [], ["-c", "x=y"],
            ["cat-file", "--textconv", "HEAD:f"], ["cat-file", "--filters", "HEAD:f"], ["log", "--ext-diff", "-p"],
            ["diff", "--textconv", "HEAD"],
        ]
        for call in hookFiring {
            #expect(HostGitHardening.verbClass(of: call) == .hookFiring, "\(call)")
        }
    }

    @Test func profileKindTable() {
        let inert: [[String]] = [
            ["rev-parse", "--git-dir"], ["rev-parse", "--git-common-dir"], ["rev-parse", "--absolute-git-dir"],
            ["rev-parse", "--show-toplevel"], ["rev-parse", "--show-prefix"], ["rev-parse", "--show-cdup"],
            ["rev-parse", "--show-object-format"], ["rev-parse", "--show-object-format=storage"],
            ["rev-parse", "--git-path", "hooks"], ["rev-parse", "--is-inside-work-tree"], ["rev-parse", "--is-inside-git-dir"],
            ["rev-parse", "--is-bare-repository"], ["rev-parse", "--is-shallow-repository"],
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["rev-parse", "--path-format=relative", "--git-dir"],
            ["rev-parse", "--local-env-vars"], ["rev-parse", "--shared-index-path"],
            ["worktree", "list"], ["worktree", "list", "--porcelain"],
            ["-C", "/nucleic-tests", "rev-parse", "--show-toplevel"],
        ]
        for call in inert {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .inertQuery, "\(call)")
        }
        // Changed on purpose in round 6e (review A2, finding D; the wiring step): `config` and `remote` reads no longer run
        // without the profile. As plain git they followed `include.path` in the repository's config (agent-written), and
        // `remote get-url origin` answered another repository's credentialed URL. With a location they are profiled now.
        let formerlyInert: [[String]] = [
            ["config", "--get", "user.name"], ["config", "user.email"], ["config", "--list"], ["config", "-l"],
            ["config", "--get-all", "remote.origin.fetch"], ["config", "--get-regexp", "^remote\\."],
            ["config", "--get-urlmatch", "http", "https://example.invalid"],
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp", "x"],
            ["config", "--type=bool", "--get", "core.bare"],
            ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"], ["remote", "get-url", "--push", "origin"],
        ]
        for call in formerlyInert {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
        }
        let profiled: [[String]] = [
            ["status"], ["diff", "HEAD", "--"], ["ls-files"], ["log", "-1"], ["commit", "-m", "x"], ["merge", "topic"],
            ["merge-tree", "--write-tree", "a", "b"], ["stash", "push"], ["checkout", "main"], ["worktree", "add", "p"],
            ["worktree", "remove", "--force", "p"], ["update-ref", "refs/heads/x", "HEAD"], ["fetch", "origin"],
            ["push", "origin", "main"], ["remote", "add", "o", "u"], ["remote", "update"], ["remote", "show", "origin"],
            ["rev-parse", "HEAD"], ["config", "user.name", "x"], ["config", "--blob", "HEAD:.gitmodules", "--list"],
            ["config", "--edit"], ["frobnicate"], [], ["version"],
        ]
        for call in profiled {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
        }
        // No location: `clone`, `init`, `version`, `ls-remote <url>` and every call outside any repository (H3-D111).
        let unlocated: [[String]] = [
            ["clone", "https://example.invalid/x"], ["init", "p"], ["version"], ["ls-remote", "https://example.invalid/x"],
            ["rev-parse", "--show-toplevel"], ["status"],
        ]
        for call in unlocated {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: false) == .noLocation, "\(call)")
        }
        #expect(!HostGitHardening.inertQueryVerbs.contains("version"))
        // Round 6e (finding D): the two forms left.
        #expect(HostGitHardening.inertQueryVerbs == ["rev-parse", "worktree list"])
    }

    @Test func revParseWithRevisionIsProfiled() {
        let forms: [[String]] = [
            ["rev-parse", "HEAD"], ["rev-parse", "HEAD^{commit}"], ["rev-parse", "refs/heads/main^{commit}"],
            ["rev-parse", "--abbrev-ref", "HEAD"], ["rev-parse", "--verify", "HEAD"], ["rev-parse", "-q", "--verify", "x"],
            ["rev-parse", "--verify", "--quiet", "refs/heads/x"], ["rev-parse", "--short", "HEAD"],
            ["rev-parse", "--symbolic-full-name", "@{u}"], ["rev-parse", "HEAD:path"], ["rev-parse", "--git-dir", "HEAD"],
            ["rev-parse", "--path-format=other", "--git-dir"], ["rev-parse", "--path-format", "--git-dir"],
            ["rev-parse", "--show-object-format=weird"], ["rev-parse", "--git-path"], ["rev-parse", "--", "HEAD"],
        ]
        for call in forms {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
        }
        #expect(HostGitHardening.inertRevParseArguments.count == 15)
    }

    /// Changed on purpose in round 6e (review A2, finding D; the wiring step): the read forms are no longer inert (they
    /// run under the profile, which holds no repository include); what still tells them apart is
    /// `HostGitHardening.isConfigReadOfUsualSources`, which keeps them out of the config-writing path (no lock, no
    /// replay). Every form below, read or not, is profiled with a location.
    @Test func configReadFormsOnlyAreInert() {
        let reads: [[String]] = [
            ["config", "--get", "core.bare"], ["config", "--get-all", "remote.origin.url"], ["config", "--get-regexp", "x"],
            ["config", "--get-urlmatch", "http", "https://example.invalid"], ["config", "--list"], ["config", "-l"],
            ["config", "user.name"], ["config", "--local", "--get", "user.name"], ["config", "--null", "--list"],
        ]
        for call in reads {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
            #expect(HostGitHardening.isConfigReadOfUsualSources(call), "\(call)")
        }
        let notReads: [[String]] = [
            ["config", "--blob", "HEAD:.gitmodules", "--list"], ["config", "--blob=HEAD:.gitmodules", "--get", "x"],
            ["config", "--edit"], ["config", "-e"], ["config", "--file", "/nucleic-tests/c", "--get", "x"],
            ["config", "-f", "/nucleic-tests/c", "--list"], ["config", "--file=/nucleic-tests/c", "--list"],
            ["config", "user.name", "VALUE-MARKER-1"], ["config", "--add", "x.y", "z"], ["config", "--unset", "x.y"],
            ["config", "--unset-all", "x.y"], ["config", "--replace-all", "x.y", "z"],
            ["config", "--rename-section", "a", "b"], ["config", "--remove-section", "a"], ["config", "--get", "--list"],
            ["config"], ["config", "--get"], ["config", "--list", "x"], ["config", "--frobnicate", "--get", "x"],
            ["config", "get", "user.name"],
        ]
        for call in notReads {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
            #expect(!HostGitHardening.isConfigReadOfUsualSources(call), "\(call)")
        }
    }

    /// Round 6e (finding D, the wiring step): no flag of a `config` or `remote` read takes it off the profile when a
    /// repository location applies (`--global`, `--system`, `--file`, `--show-origin`, `--includes`, `--no-includes`);
    /// with no location the same read is `.noLocation` (the app's own global file, never a repository's config), as
    /// before this round. No other un-profiled rule exists for these verbs.
    @Test func configReadsWithALocationAreNeverUnprofiled() {
        let calls: [[String]] = [
            ["config", "--global", "--get", "user.name"], ["config", "--system", "--get", "user.name"],
            ["config", "--file", "/nucleic-tests/c", "--get", "x"], ["config", "--show-origin", "--list"],
            ["config", "--includes", "--get", "remote.origin.url"], ["config", "--no-includes", "--get", "user.email"],
            ["remote", "get-url", "origin"], ["remote", "-v"],
        ]
        for call in calls {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
            #expect(HostGitHardening.profileKind(of: call, hasLocation: false) == .noLocation, "\(call)")
        }
    }

    @Test func requiredMarkerOnlyOnStagingVerbs() throws {
        let filters = ["crypt", "lfs-local"]
        let markers = ["filter.crypt.required=true", "filter.lfs-local.required=true"]
        let staging: [[String]] = [
            ["add", "-A"], ["commit", "-m", "x"], ["stash", "push"], ["checkout", "main"], ["switch", "main"],
            ["restore", "f"], ["reset", "--hard"], ["merge", "topic"], ["rebase", "main"], ["cherry-pick", "a"],
            ["revert", "a"], ["am", "p"], ["apply", "--index", "p"], ["read-tree", "-u", "-m", "HEAD"],
            ["worktree", "add", "p"], ["rm", "--cached", "f"], ["mv", "a", "b"], ["update-index", "--add", "f"],
        ]
        #expect(HostGitHardening.stagingVerbs.count == 18)
        for call in staging {
            let command = try prepared(makeRequest(call, filters: filters))
            let pins = leadingPins(command.arguments).map(rendered)
            #expect(Array(pins.suffix(2)) == markers, "\(call)")
        }
        let others: [[String]] = [
            ["status"], ["diff", "HEAD", "--"], ["apply", "p"], ["read-tree", "HEAD"], ["update-index", "--refresh"],
            ["worktree", "list"], ["log"], ["fetch", "origin"], ["push", "origin", "main"], ["ls-files"],
        ]
        for call in others {
            let command = try prepared(makeRequest(call, filters: filters))
            #expect(!command.arguments.contains("filter.crypt.required=true"), "\(call)")
        }
        // Inert calls never get them.
        let inert = try prepared(makeRequest(["rev-parse", "--git-dir"], filters: filters))
        #expect(!inert.arguments.contains("filter.crypt.required=true"))
        // More than 16 names make the profile unavailable (M11).
        let many = makeRequest(["add", "-A"], filters: (0..<17).map { "f\($0)" })
        guard case .failure(.profileUnavailable(.tooManyFilters, _)) = HostGitHardening.prepare(many) else {
            Issue.record("17 required filters were passed")
            return
        }
    }

    @Test func passThroughExecutableKind() {
        #expect(HostGitExecutableKind.of(resolvedPath: "/usr/bin/git") == .git)
        #expect(HostGitExecutableKind.of(resolvedPath: "/opt/homebrew/bin/gh") == .gh)
        #expect(HostGitExecutableKind.of(resolvedPath: "C:\\Program Files\\Git\\cmd\\git.exe") == .git)
        for path in ["/bin/sleep", "/bin/sh", "/tmp/fake-git-1234", "/tmp/git-shim-a.sh", "/usr/bin/ssh-keygen", "gitx"] {
            #expect(HostGitExecutableKind.of(resolvedPath: path) == .passThrough, "\(path)")
        }
    }

    // MARK: e7 (3.6.6)

    @Test func prepareOmitsC1C2D1D2OnlyWhenExempt() throws {
        let user = programs(
            helpers: [HostGitKeyValue(key: "credential.helper", value: "osxkeychain")],
            signing: [HostGitKeyValue(key: "commit.gpgsign", value: "true")],
            ssh: "ssh -i /nucleic-tests/global-key")
        let caller = countEnvironment([("credential.helper", "store --file=/nucleic-tests/managed"),
                                       ("gpg.format", "ssh"), ("filter.lfs.required", "true")])
        let inherited = ["GIT_SSH": "/nucleic-tests/plink"]
        let rowCD: Set<String> = ["credential.helper", "gpg.program", "gpg.openpgp.program", "gpg.x509.program",
                                  "gpg.ssh.program", "gpg.ssh.defaultKeyCommand", "commit.gpgSign", "tag.gpgSign",
                                  "gpg.format", "user.signingKey"]

        let normal = try prepared(makeRequest(["push", "origin", "main"], caller: caller, inherited: inherited,
                                              programs: user))
        let normalPins = leadingPins(normal.arguments)
        // Round 6d (H1-3): `user.signingKey` is pinned only when the user names a key (this user names none).
        #expect(rowCD.subtracting(["user.signingKey"]).isSubset(of: Set(normalPins.map { $0.key })))
        #expect(normal.environment["GIT_SSH_COMMAND"] == "ssh -i /nucleic-tests/global-key")
        #expect(normal.environment["GIT_SSH"] == nil)

        let exempt = try prepared(makeRequest(["push", "origin", "main"], caller: caller, inherited: inherited,
                                              programs: user, exempt: true))
        let exemptPins = leadingPins(exempt.arguments)
        #expect(Set(exemptPins.map { $0.key }).isDisjoint(with: rowCD))
        // Row e re-emits only keys still pinned: d3's `filter.lfs.required`, not the helper or the signing format (a
        // fixed key's counted entry is refused now: review 1, SF1).
        #expect(exemptPins.filter { $0.key == "filter.lfs.required" }.map(rendered)
            == ["filter.lfs.required=false", "filter.lfs.required=true"])
        // The aliases of a14, the hook switches, d3 and every fixed pin stay.
        for key in ["alias.credential-osxkeychain", "hook.pre-commit.enabled", "filter.lfs.clean", "core.hooksPath"] {
            #expect(exemptPins.contains { $0.key == key }, "\(key)")
        }
        // No snapshot `GIT_SSH_COMMAND`; the inherited `GIT_SSH` is kept; the caller's and the inherited command still win.
        #expect(exempt.environment["GIT_SSH_COMMAND"] == nil)
        #expect(exempt.environment["GIT_SSH"] == "/nucleic-tests/plink")
        let withShell = try prepared(makeRequest(["push", "origin", "main"], inherited: ["GIT_SSH_COMMAND": "ssh -v"],
                                                 programs: user, exempt: true))
        #expect(withShell.environment["GIT_SSH_COMMAND"] == "ssh -v")
        let withManaged = try prepared(makeRequest(["push", "origin", "main"], caller: ["GIT_SSH_COMMAND": "ssh -i k"],
                                                   programs: user, exempt: true))
        #expect(withManaged.environment["GIT_SSH_COMMAND"] == "ssh -i k")
    }
}

// MARK: - Helpers (private to this file)

private let workTree = "/nucleic-tests/project"
private let commonDirectory = "/nucleic-tests/project/.git"
private let profileDirectory = "/nucleic-tests/data/host-git/0123456789abcdef/main"
private let noLocationGlobal = "/nucleic-tests/data/host-git/global"

#if os(Windows)
private let expectedHooksPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-hostgit-empty")
#else
private let expectedHooksPath = "/dev/null"
#endif

/// Rows a1 to a13, a14's fixed part, a15 to a21 (3.6.1; a21 is round 6d's).
private let expectedFixedPins: [(String, String)] = [
    ("core.fsmonitor", "false"), ("core.hooksPath", expectedHooksPath), ("core.unsetEnvVars", "PERL5LIB"),
    ("diff.external", ""), ("core.pager", "cat"), ("core.editor", "true"), ("sequence.editor", "true"),
    ("core.askPass", ""), ("core.alternateRefsCommand", ""), ("core.gitProxy", ""), ("log.showSignature", "false"),
    ("merge.verifySignatures", "false"), ("submodule.recurse", "false"), ("fetch.recurseSubmodules", "false"),
    ("push.recurseSubmodules", "no"), ("gc.auto", "0"), ("maintenance.auto", "false"), ("http.saveCookies", "false"),
    ("http.cookieFile", ""), ("color.ui", "false"), ("alias.lfs", ""), ("alias.remote-https", ""),
    ("alias.remote-http", ""), ("diff.submodule", "short"), ("status.submoduleSummary", "false"),
    ("diff.ignoreSubmodules", "dirty"), ("index.threads", "1"), ("fetch.writeCommitGraph", "false"),
    ("core.splitIndex", "false"), ("rerere.enabled", "false"),
]

private func version(_ major: Int, _ minor: Int, _ patch: Int) -> HostGitVersion {
    HostGitVersion(major: major, minor: minor, patch: patch)
}

private func location(workTree tree: String? = workTree) -> HostGitLocation {
    HostGitLocation(workTree: tree, gitDirectory: commonDirectory, commonDirectory: commonDirectory, isLinkedWorktree: false)
}

private func snapshot() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [commonDirectory], agentWritableRoots: ["/nucleic-tests/control"],
                         exemptCommonDirectories: [])
}

private func makeRequest(
    _ arguments: [String], version: HostGitVersion? = HostGitVersion(major: 2, minor: 56, patch: 1), isGit: Bool = true,
    caller: [String: String] = [:], inherited: [String: String] = [:], cwd: String = workTree, located: Bool = true,
    filters: [String] = [], programs: HostGitUserPrograms = .none, gitLFSPath: String? = nil,
    policy: HostGitSpawnPolicy = .standard, extraPins: [String] = [], exempt: Bool = false,
    workTree tree: String? = workTree, trust: HostGitTrustSnapshot = snapshot()
) -> HostGitSpawnRequest {
    let place = located ? location(workTree: tree) : nil
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: place != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: profileDirectory, globalConfigPath: profileDirectory + "/global",
                              requiredFilters: filters, isPartialClone: false, partialCloneFetchMatchesPlainGit: true,
                              stagingUnavailable: nil)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: isGit ? "/usr/bin/git" : "/opt/homebrew/bin/gh", version: version),
        isGit: isGit, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd,
        location: place, profileKind: kind, readLocation: read, noLocationGlobalConfigPath: noLocationGlobal,
        userPrograms: programs, gitLFSPath: gitLFSPath, policy: policy, trust: trust, extraPins: extraPins,
        keepsRepositoryPrograms: exempt)
}

/// `realpath` of `path`, or `path` when it does not resolve.
private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func prepared(_ request: HostGitSpawnRequest) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(request).get()
}

private func programs(
    helpers: [HostGitKeyValue] = [], signing: [HostGitKeyValue] = [], lfs: [HostGitKeyValue] = [], ssh: String? = nil
) -> HostGitUserPrograms {
    HostGitUserPrograms(credentialHelpers: helpers, sshCommand: ssh, signing: signing, lfsFilter: lfs,
                        repositoryDefinesLFS: false, droppedEntries: 0, truncated: false)
}

private func countEnvironment(_ entries: [(String, String)]) -> [String: String] {
    var environment = ["GIT_CONFIG_COUNT": String(entries.count)]
    for (index, entry) in entries.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = entry.0
        environment["GIT_CONFIG_VALUE_\(index)"] = entry.1
    }
    return environment
}

/// The leading `-c` pairs of an argv, the caller's own among them (review 1, SF1 puts them between the variable rows and
/// the fixed pins); the location options `-C`, `--git-dir` and `--work-tree` are skipped. A pair with no `=` has no value.
private func leadingPins(_ arguments: [String]) -> [(key: String, value: String?)] {
    splitLeading(arguments).pins
}

/// The caller's location options (in order), then the argv from the verb on.
private func afterPins(_ arguments: [String]) -> [String] {
    let split = splitLeading(arguments)
    return split.location + Array(arguments[split.verbIndex...])
}

private func splitLeading(_ arguments: [String]) -> (pins: [(key: String, value: String?)], location: [String], verbIndex: Int) {
    var pins: [(key: String, value: String?)] = []
    var location: [String] = []
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "-c", index + 1 < arguments.count {
            let entry = arguments[index + 1]
            if let equals = entry.firstIndex(of: "=") {
                pins.append((key: String(entry[..<equals]), value: String(entry[entry.index(after: equals)...])))
            } else {
                pins.append((key: entry, value: nil))
            }
            index += 2
        } else if ["-C", "--git-dir", "--work-tree"].contains(argument), index + 1 < arguments.count {
            location += [argument, arguments[index + 1]]
            index += 2
        } else if argument.hasPrefix("--git-dir=") || argument.hasPrefix("--work-tree=") {
            location.append(argument)
            index += 1
        } else {
            break
        }
    }
    return (pins, location, index)
}

/// The refusal text `prepare` gives for `request`, or nil when it prepares the call.
private func refusal(_ request: HostGitSpawnRequest) -> String? {
    switch HostGitHardening.prepare(request) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other): return "other: \(other)"
    }
}

private func rendered(_ pin: (key: String, value: String?)) -> String {
    pin.value.map { "\(pin.key)=\($0)" } ?? pin.key
}

/// The last pinned value of each key (nil for a key not pinned or pinned with no value).
private func values(_ pins: [(key: String, value: String?)], _ keys: [String]) -> [String?] {
    keys.map { key in pins.last { $0.key == key }?.value ?? nil }
}

/// A temporary directory, removed by `remove()`.
private struct TemporaryFolder {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }

    func executable(_ name: String, _ script: String) throws {
        let file = path + "/" + name
        try Data(script.utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}
