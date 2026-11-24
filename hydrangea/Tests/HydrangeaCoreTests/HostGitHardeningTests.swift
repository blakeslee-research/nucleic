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

    @Test func hookSwitchesOnlyFrom255() throws {
        let switches = HostGitHardening.hookEvents.flatMap { ["-c", "hook.\($0).enabled=false"] }
        for version in ["2.39.5", "2.53.0", "2.54.3"] {
            let arguments = try prepared(["status"], version: version).arguments
            #expect(!arguments.contains { $0.hasPrefix("hook.") }, "no event switch on \(version)")
        }
        for version: String? in ["2.55.0", "2.56.1", "2.57.0", "3.0.0", nil, "git version 2.55.1 (Apple Git-160)"] {
            let arguments = try prepared(["status"], version: version).arguments
            // Row b right after the last fixed pin (a21 since h3-sdk-fix-4-p2).
            let fixed = try #require(arguments.firstIndex(of: "rerere.enabled=false")) + 1
            #expect(Array(arguments[fixed..<(fixed + switches.count)]) == switches, "row b on \(version ?? "nil")")
        }
        #expect(HostGitHardening.hookEvents.count == 24)
    }

    @Test func nothingRefusedByVersion() throws {
        let verbs: [[String]] = [
            ["status"], ["commit", "-m", "x"], ["merge", "other"], ["merge-tree", "a", "b"], ["worktree", "add", "p"],
            ["update-ref", "refs/heads/x", "HEAD"], ["frobnicate"],
        ]
        for version: String? in ["2.39.5", "2.54.1", "2.55.0", "2.56.1", nil, "not a version"] {
            for args in verbs {
                let outcome = try? prepared(args, version: version)
                #expect(outcome != nil, "\(args) on \(version ?? "nil")")
            }
        }
    }

    @Test func prefixNeverExceedsMaxPrefixCount() throws {
        for args in [["status"], ["fetch", "origin"], ["diff", "--numstat", "base", "--"], ["push", "o", "b"]] {
            let arguments = try prepared(args, version: nil).arguments
            #expect(arguments.count - args.count <= HostGitHardening.maxPrefixCount)
        }
    }

    // MARK: Verb classes and verb flags (3.3, 3.6.2)

    @Test func verbClassTable() {
        let table: [([String], HostGitSDKVerbClass)] = [
            (["status"], .read), (["diff", "--numstat"], .read), (["diff", "--textconv"], .hookFiring),
            (["log", "--ext-diff"], .hookFiring), (["rev-parse", "HEAD"], .read), (["version"], .read),
            (["config", "--get", "user.name"], .read), (["config", "user.name"], .read),
            // The app's read forms (review S5): `--blob` and `--file` read another source, so they are read forms of the
            // verb (never inert queries); an unknown option, `--edit` and the `get` subcommand are not.
            (["config", "user.name", "x"], .hookFiring), (["config", "--blob=HEAD:x", "--list"], .read),
            (["config", "--file", "f", "--list"], .read), (["config", "--unset", "x"], .hookFiring),
            (["config", "--edit"], .hookFiring), (["config", "--frobnicate", "--get", "x"], .hookFiring),
            (["config", "get", "user.name"], .hookFiring),
            (["remote"], .read), (["remote", "-v"], .read), (["remote", "get-url", "origin"], .read),
            (["remote", "--frobnicate"], .hookFiring),
            (["remote", "add", "o", "u"], .hookFiring), (["remote", "update"], .network),
            (["worktree", "list"], .read), (["worktree", "add", "p"], .hookFiring),
            (["branch", "--show-current"], .read), (["branch", "x"], .hookFiring), (["tag", "-l"], .read),
            (["tag", "v1"], .hookFiring), (["hash-object", "f"], .read), (["hash-object", "-w", "f"], .hookFiring),
            (["commit-tree", "t"], .read), (["symbolic-ref", "HEAD"], .read),
            (["symbolic-ref", "HEAD", "refs/heads/x"], .hookFiring), (["merge-tree", "a", "b"], .hookFiring),
            (["commit", "-m", "x"], .hookFiring), (["fetch", "origin"], .network), (["clone", "u", "d"], .network),
            (["ls-remote", "u"], .network), (["push"], .network), (["pull"], .network),
            (["submodule", "update"], .network), (["frobnicate"], .hookFiring),
            (["-c", "core.quotePath=false", "status"], .read), (["-C", "/tmp", "commit"], .hookFiring),
        ]
        for (args, expected) in table {
            #expect(HostGitHardening.verbClass(of: args) == expected, "\(args)")
        }
    }

    /// Review S5: the inert queries are decided as the app's `profileKind` decides them, on the app's own lists
    /// (`Tests/NucleicCoreTests/HostGitHardeningTests.swift`), except `[]` and `version`, which the SDK never locates.
    /// The intended differences (plan 4.3): the app profiles every `config` call and `remote`'s forms; the package keeps
    /// plain `config` read forms inert (`--no-includes`, `--no-pager`) and profiles `remote` and every `config` read that
    /// asks for `--includes` (h3-sdk-fix-7, C-1/C-2).
    @Test func inertFormsMatchTheApp() {
        func inert(_ call: [String]) -> Bool {
            guard let index = HostGitHardening.verbIndex(of: call) else { return true }
            return HostGitHardening.isInertQuery(verb: call[index], arguments: Array(call[(index + 1)...]))
        }
        let inertCalls: [[String]] = [
            ["config", "--get-urlmatch", "http", "https://example.invalid"],
            ["config", "--type=bool", "--get", "core.bare"], ["worktree", "list"], ["worktree", "list", "--porcelain"],
            ["-C", "/nucleic-tests", "rev-parse", "--show-toplevel"],
            ["config", "--get", "core.bare"], ["config", "--get-all", "remote.origin.url"], ["config", "--get-regexp", "x"],
            ["config", "--list"], ["config", "-l"], ["config", "user.name"], ["config", "--local", "--get", "user.name"],
            ["config", "--null", "--list"],
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["rev-parse", "--git-path", "x"],
            ["rev-parse", "--show-object-format=storage"],
        ]
        for call in inertCalls { #expect(inert(call), "\(call)") }
        let profiled: [[String]] = [
            ["status"], ["diff", "HEAD", "--"], ["ls-files"], ["log", "-1"], ["commit", "-m", "x"], ["merge", "topic"],
            ["merge-tree", "--write-tree", "a", "b"], ["stash", "push"], ["checkout", "main"], ["worktree", "add", "p"],
            ["worktree", "remove", "--force", "p"], ["update-ref", "refs/heads/x", "HEAD"], ["fetch", "origin"],
            ["push", "origin", "main"], ["remote", "add", "o", "u"], ["remote", "update"], ["remote", "show", "origin"],
            ["rev-parse", "HEAD"], ["config", "user.name", "x"], ["config", "--blob", "HEAD:.gitmodules", "--list"],
            ["config", "--edit"], ["frobnicate"],
            // `revParseWithRevisionIsProfiled`
            ["rev-parse", "HEAD^{commit}"], ["rev-parse", "refs/heads/main^{commit}"], ["rev-parse", "--abbrev-ref", "HEAD"],
            ["rev-parse", "--verify", "HEAD"], ["rev-parse", "-q", "--verify", "x"],
            ["rev-parse", "--verify", "--quiet", "refs/heads/x"], ["rev-parse", "--short", "HEAD"],
            ["rev-parse", "--symbolic-full-name", "@{u}"], ["rev-parse", "HEAD:path"], ["rev-parse", "--git-dir", "HEAD"],
            ["rev-parse", "--path-format=other", "--git-dir"], ["rev-parse", "--path-format", "--git-dir"],
            ["rev-parse", "--show-object-format=weird"], ["rev-parse", "--git-path"], ["rev-parse", "--", "HEAD"],
            // `configReadFormsOnlyAreInert`
            ["config", "--blob=HEAD:.gitmodules", "--get", "x"], ["config", "-e"],
            ["config", "--file", "/nucleic-tests/c", "--get", "x"], ["config", "-f", "/nucleic-tests/c", "--list"],
            ["config", "--file=/nucleic-tests/c", "--list"], ["config", "user.name", "VALUE-MARKER-1"],
            ["config", "--add", "x.y", "z"], ["config", "--unset", "x.y"], ["config", "--unset-all", "x.y"],
            ["config", "--replace-all", "x.y", "z"], ["config", "--rename-section", "a", "b"],
            ["config", "--remove-section", "a"], ["config", "--get", "--list"], ["config"], ["config", "--get"],
            ["config", "--list", "x"], ["config", "--frobnicate", "--get", "x"], ["config", "get", "user.name"],
            ["worktree", "prune"], ["remote", "-v", "show"],
            // h3-sdk-int-3 (the supervisor's decision; the app's round 6e item 1 (D)): `remote`'s read forms follow
            // the repository's includes as plain git and have no `--no-includes`, so they run under the profile now.
            ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"], ["remote", "get-url", "--push", "origin"],
            // h3-sdk-fix-7 (C-2): a read asking for --includes runs under the profile
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp", "x"],
            ["config", "--show-scope", "--show-origin", "--includes", "--null", "--list"],
        ]
        for call in profiled { #expect(!inert(call), "\(call)") }
        // The shared lists stay the app's, less `remote` (h3-sdk-int-3) and with `config` (inert here with
        // `--no-includes`, h3-sdk-fix-5-q2 item 5; the app made `config` profiled too).
        #expect(HostGitSDKProfile.inertQueryVerbs == ["rev-parse", "config", "worktree list"])
        #expect(HostGitSDKProfile.inertRevParseArguments.count == 15)
        #expect(HostGitSDKProfile.stagingVerbs.count == 18)
    }

    @Test func verbFlagsInsertedAfterVerbBeforeDoubleDash() throws {
        let args = ["-c", "core.quotePath=false", "diff", "--numstat", "base", "--", "x"]
        let arguments = try prepared(args, version: "2.56.0").arguments
        let tail = [
            "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty", "--numstat", "base", "--",
            "x",
        ]
        #expect(Array(arguments.suffix(tail.count)) == tail)
        // The caller's leading `-c` sits before the fixed pins (h3-sdk-fix-3, the app's review 1 SF1).
        let leading = try #require(arguments.firstIndex(of: "core.quotePath=false"))
        #expect(leading < (arguments.firstIndex(of: "core.fsmonitor=false") ?? 0))

        #expect(try suffixAfterVerb(["log", "-1"]) == ["--no-ext-diff", "--no-textconv", "--no-color", "-1"])
        #expect(try suffixAfterVerb(["blame", "f"]) == ["--no-textconv", "f"])
        #expect(try suffixAfterVerb(["status", "--porcelain=v2"]) == ["--ignore-submodules=dirty", "--porcelain=v2"])
        #expect(try suffixAfterVerb(["push", "o", "b"])
            == ["--receive-pack=git-receive-pack", "--no-recurse-submodules", "o", "b"])
        #expect(try suffixAfterVerb(["commit-tree", "t"]) == ["t"])
    }

    /// h3-sdk-fix-2: `--no-write-fetch-head` on every `fetch` (review MF3; protects `verbFlags`' fetch line) and
    /// `--no-autostash` on `merge` but its three no-argument actions (h3-c-fix-2 item 1; protects the merge line); review
    /// SF4: every `worktree add` is config-writing (protects `isConfigWriting`'s `worktree` case).
    @Test func fetchWritesNoFetchHeadMergeNoAutostashWorktreeAddConfigWriting() throws {
        #expect(try suffixAfterVerb(["fetch", "o", "main"])
            == ["--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-write-fetch-head", "o", "main"])
        #expect(try suffixAfterVerb(["merge", "--ff-only", "--quiet", "x"])
            == ["--no-autostash", "--ff-only", "--quiet", "x"])
        for action in ["--abort", "--continue", "--quit"] {
            #expect(try suffixAfterVerb(["merge", action]) == [action])
        }
        #expect(HostGitHardening.isConfigWriting(["worktree", "add", "/p", "HEAD"]))
        #expect(HostGitHardening.isConfigWriting(["worktree", "add", "--detach", "/p"]))
        #expect(!HostGitHardening.isConfigWriting(["worktree", "list"]))
    }

    /// h3-c-fix-2 item 3 and review MF4: absent whoever sets them (protects `absentKeys`, the `GIT_TEST_` prefix and
    /// the no-location `GIT_OBJECT_DIRECTORY` line in `prepare`); `GIT_ALTERNATE_OBJECT_DIRECTORIES` passes only as the
    /// call's own `<C>/objects` (protects `ownAlternate`); the pathspec switches are removed only when inherited.
    @Test func absentKeysRemovedFromTheCallersEnvironmentToo() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        let absent = [
            "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_CEILING_DIRECTORIES",
            "GIT_NAMESPACE", "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE", "GIT_QUARANTINE_PATH",
            "GIT_ATTR_SOURCE", "GIT_INDEX_VERSION", "GIT_REDIRECT_STDIN", "GIT_TEST_INDEX_THREADS", "GIT_TEST_ANYTHING",
        ]
        let loose = Dictionary(uniqueKeysWithValues: absent.map { ($0, "/elsewhere/objects") })
        for (cwd, commonDirectory) in [(NSTemporaryDirectory(), nil), (root + "/repo", common)] as [(String, String?)] {
            let environment = try prepared(
                ["cat-file", "-e", "x"], version: nil, cwd: cwd, caller: loose, inherited: loose,
                commonDirectory: commonDirectory
            ).environment
            for key in absent { #expect(environment[key] == nil, "\(key)") }
        }
        let own = try prepared(
            ["index-pack", "--stdin"], version: nil, cwd: root + "/repo",
            caller: ["GIT_ALTERNATE_OBJECT_DIRECTORIES": common + "/objects", "GIT_OBJECT_DIRECTORY": root + "/scratch"],
            profileCommonDirectory: root + "/S", commonDirectory: common
        ).environment
        #expect(own["GIT_ALTERNATE_OBJECT_DIRECTORIES"] == common + "/objects")
        let unlocated = try prepared(["version"], version: nil, caller: ["GIT_OBJECT_DIRECTORY": "/x"]).environment
        #expect(unlocated["GIT_OBJECT_DIRECTORY"] == nil)
        let switches = ["GIT_LITERAL_PATHSPECS": "1", "GIT_GLOB_PATHSPECS": "1", "GIT_ICASE_PATHSPECS": "1"]
        let inheritedOnly = try prepared(["status"], version: nil, inherited: switches).environment
        #expect(switches.keys.allSatisfy { inheritedOnly[$0] == nil })
        #expect(try prepared(["status"], version: nil, caller: ["GIT_LITERAL_PATHSPECS": "1"])
            .environment["GIT_LITERAL_PATHSPECS"] == "1")
    }

    @Test func noSubmoduleFlagOnNoIndex() throws {
        let arguments = try prepared(["diff", "--no-index", "a", "b"], version: nil).arguments
        #expect(!arguments.contains("--ignore-submodules=dirty"))
        #expect(arguments.contains("--no-ext-diff"))
    }

    #if !os(Windows)
    /// h3-sdk-fix-3 (the app's review 1 MF1): a relative source is never a bundle, and a bundle fetch keeps
    /// `--no-recurse-submodules` (only `--upload-pack` is left out). Protects `isBundleSource`'s absolute rule and the
    /// `fetch` case of `verbFlags`.
    @Test func noPackFlagsForBundleSource() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bundle = root + "/a.bundle"
        try Data("# v2 git bundle\n".utf8).write(to: URL(fileURLWithPath: bundle))
        #expect(HostGitHardening.isBundleSource(args: ["fetch", bundle, "main"], cwd: root))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", "a.bundle"], cwd: root))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", root], cwd: root))
        #expect(!HostGitHardening.isBundleSource(args: ["push", bundle], cwd: root))

        let fromBundle = try prepared(["fetch", bundle, "main"], version: nil, cwd: root).arguments
        #expect(!fromBundle.contains("--upload-pack=git-upload-pack"))
        #expect(fromBundle.contains("--no-recurse-submodules"))
        #expect(fromBundle.contains("--no-write-fetch-head"))
        let fromFolder = try prepared(["fetch", root, "main"], version: nil, cwd: root).arguments
        #expect(fromFolder.contains("--upload-pack=git-upload-pack"))
        #expect(fromFolder.contains("--no-recurse-submodules"))
    }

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
    @Test func debugTestTransportTaskLocalAndCallEnvironment() throws {
        let cwd = NSTemporaryDirectory()
        let args = ["clone", "/nonexistent/source-folder", "/nonexistent/destination"]
        #expect(try allowedProtocol(args, cwd: cwd) == "")
        #expect(
            try allowedProtocol(args, cwd: cwd, caller: ["HYDRANGEA_HOSTGIT_TEST_LOCAL_TRANSPORT": "1"]) == "file")
        // Never from the inherited (process) environment.
        #expect(
            try allowedProtocol(args, cwd: cwd, inherited: ["HYDRANGEA_HOSTGIT_TEST_LOCAL_TRANSPORT": "1"]) == "")
        let insideTaskLocal = try HostGitHardening.$testLocalTransport.withValue(true) {
            try allowedProtocol(args, cwd: cwd)
        }
        #expect(insideTaskLocal == "file")
        #expect(try allowedProtocol(args, cwd: cwd) == "")
    }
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

    @Test func inheritedDenyListRemoved() throws {
        let denied = [
            "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
            "GIT_CONFIG_VALUE_0", "GIT_PROXY_COMMAND", "GIT_SSH", "GIT_CEILING_DIRECTORIES", "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR",
        ]
        var inherited = Dictionary(uniqueKeysWithValues: denied.map { ($0, "VALUE-MARKER-1") })
        inherited["HOME"] = "/home/someone"
        let caller = ["GIT_INDEX_FILE": "/tmp/scratch-index", "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "a.b",
                      "GIT_CONFIG_VALUE_0": "c"]
        let environment = try prepared(["status"], version: nil, caller: caller, inherited: inherited).environment
        for key in denied where caller[key] == nil {
            #expect(environment[key] == nil, "\(key)")
        }
        #expect(environment["GIT_INDEX_FILE"] == "/tmp/scratch-index")
        #expect(environment["GIT_CONFIG_COUNT"] == "1")
        #expect(environment["HOME"] == "/home/someone")
        #expect(!environment.values.contains("VALUE-MARKER-1"))
    }

    #if !os(Windows)
    /// Supervisor's decision on 3.6.4: the compaction's own object directory wins; an inherited one never reaches git.
    @Test func callersObjectDirectoryKeptInheritedOneDropped() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        let inherited = ["GIT_OBJECT_DIRECTORY": "/elsewhere/objects"]

        let inert = try prepared(
            ["rev-parse", "--git-common-dir"], version: nil, cwd: root + "/repo", inherited: inherited,
            commonDirectory: common
        ).environment
        #expect(inert["GIT_OBJECT_DIRECTORY"] == common + "/objects")
        #expect(inert["GIT_NO_LAZY_FETCH"] == "1")
        #expect(inert["GIT_DIR"] == common)
        #expect(inert["GIT_COMMON_DIR"] == common)
        #expect(inert["GIT_WORK_TREE"] == root + "/repo")
        #expect(inert["GIT_CONFIG_GLOBAL"] == nil)

        let compaction = try prepared(
            ["index-pack", "--stdin"], version: nil, cwd: root + "/repo",
            caller: ["GIT_OBJECT_DIRECTORY": root + "/scratch"], inherited: inherited,
            profileCommonDirectory: root + "/S", commonDirectory: common
        ).environment
        #expect(compaction["GIT_OBJECT_DIRECTORY"] == root + "/scratch")
        #expect(compaction["GIT_COMMON_DIR"] == root + "/S")
        #expect(compaction["GIT_DIR"] == common)
        #expect(compaction["GIT_NO_LAZY_FETCH"] == nil)
        #expect(compaction["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(compaction["GIT_CONFIG_GLOBAL"] == root + "/S/global")

        // A location that moved since the runner's check refuses.
        let moved = HostGitHardening.prepare(
            args: ["status"], callerEnvironment: [:], inheritedEnvironment: [:], cwd: root + "/repo",
            gitVersion: nil, profileCommonDirectory: root + "/S", requiredFilters: [],
            commonDirectory: root + "/other/.git")
        #expect(moved.failureValue == .pointerMismatch)
    }

    /// Review S6: a caller cannot replace `S/global` or turn the system file back on in a profiled or a no-location
    /// call; an inert query keeps the caller's own values.
    @Test func configFileKeysLockedForProfiledAndNoLocationCalls() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        let loose = ["GIT_CONFIG_GLOBAL": "/tmp/agent-global", "GIT_CONFIG_NOSYSTEM": "0"]
        let profiled = try prepared(
            ["status"], version: nil, cwd: root + "/repo", caller: loose, inherited: loose,
            profileCommonDirectory: root + "/S", commonDirectory: common
        ).environment
        #expect(profiled["GIT_CONFIG_GLOBAL"] == root + "/S/global")
        #expect(profiled["GIT_CONFIG_NOSYSTEM"] == "1")
        let unlocated = try prepared(["version"], version: nil, caller: loose, inherited: loose).environment
        #expect(unlocated["GIT_CONFIG_GLOBAL"] == "/dev/null")
        #expect(unlocated["GIT_CONFIG_NOSYSTEM"] == "1")
        let inert = try prepared(
            ["rev-parse", "--git-dir"], version: nil, cwd: root + "/repo", caller: loose, commonDirectory: common
        ).environment
        #expect(inert["GIT_CONFIG_GLOBAL"] == "/tmp/agent-global")
        #expect(inert["GIT_CONFIG_NOSYSTEM"] == "0")
    }

    /// Review S8: a required filter whose name cannot be one `-c` key is not passed half-way: the call is refused.
    @Test func requiredFilterNamesGuarded() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        func outcome(_ args: [String], _ filters: [String]) -> Result<(arguments: [String], environment: [String: String]),
            HostGitSDKRefusal>
        {
            HostGitHardening.prepare(
                args: args, callerEnvironment: [:], inheritedEnvironment: ["PATH": "/usr/bin:/bin"],
                cwd: root + "/repo", gitVersion: nil, profileCommonDirectory: root + "/S", requiredFilters: filters,
                commonDirectory: common)
        }
        let good = outcome(["add", "-A"], ["crypt", "lfs-local"])
        #expect(good.successValue?.arguments.contains("filter.crypt.required=true") == true)
        for name in ["a=b", "x\ny", "c\r", "nul\u{0}", ""] {
            #expect(outcome(["add", "-A"], ["crypt", name]).failureValue == .profileUnavailable, "\(name.debugDescription)")
            // Only the staging verbs emit the markers, so a read is not refused for it.
            #expect(outcome(["status"], [name]).isSuccess, "\(name.debugDescription)")
        }
    }

    /// Review S10: `config --file|-f|--blob` needs no location, so the builder's own calls are never profiled, even in
    /// a repository.
    @Test func configFileFormsNeedNoLocation() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try makeMainRepository(at: root + "/repo")
        for args in [
            ["config", "--file", "/x/config", "--null", "--list"], ["config", "-f", "/x/config", "--list"],
            ["config", "--file=/x/config", "--get", "a.b"], ["config", "--blob", "HEAD:x", "--list"],
            ["config", "--blob=HEAD:x", "--list"], ["-C", "sub", "config", "--file", "/x/config", "--add", "a.b", "c"],
        ] {
            #expect(isNoLocation(HostGitHardening.location(cwd: root + "/repo", args: args)), "\(args)")
        }
        #expect(!isNoLocation(HostGitHardening.location(cwd: root + "/repo", args: ["config", "--get", "a.b"])))
        #expect(!isNoLocation(HostGitHardening.location(cwd: root + "/repo", args: ["config", "a.b", "c"])))
    }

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

    @Test func linkedWorkTreeRefused() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try makeMainRepository(at: root + "/real")
        _ = try makeMainRepository(at: root + "/other")
        // The work tree replaced by a link to another real repository (the SDK form of M2).
        try FileManager.default.createSymbolicLink(atPath: root + "/worktree", withDestinationPath: root + "/other")
        #expect(HostGitHardening.location(cwd: root + "/worktree", args: ["status"]).failureValue == .pointerMismatch)
        // A link between the work tree and `cwd` too.
        try FileManager.default.createDirectory(atPath: root + "/outside/x", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/real/sub", withDestinationPath: root + "/outside")
        #expect(
            HostGitHardening.location(cwd: root + "/real/sub/x", args: ["status"]).failureValue == .pointerMismatch)
        #expect(HostGitHardening.location(cwd: root + "/real", args: ["status"]).isSuccess)
    }

    /// The SDK follows links above the work tree: `/var` on macOS, or a test-made link on Linux.
    @Test func pathThroughLinkAboveWorkTreeAccepted() throws {
        let uncanonical = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: uncanonical, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: uncanonical) }
        let root = try #require(HostGitHardening.canonicalPath(uncanonical))
        let common = try makeMainRepository(at: root + "/parent/repo")
        try FileManager.default.createSymbolicLink(atPath: root + "/alias", withDestinationPath: root + "/parent")

        let throughLink = HostGitHardening.location(cwd: root + "/alias/repo", args: ["status"])
        #expect(throughLink.successValue??.workTree == root + "/parent/repo")
        #expect(throughLink.successValue??.commonDirectory == common)
        // The same through the temporary directory as Foundation names it (on macOS, through `/var`).
        let asNamed = HostGitHardening.location(cwd: uncanonical + "/parent/repo", args: ["status"])
        #expect(asNamed.successValue??.commonDirectory == common)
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

    @Test func relativePathEntriesNeverResolveAgainstCwd() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(HostGitHardening.filteredSearchPath("bin::./tools:/usr/bin:/usr/bin/:/bin", cwd: root)
            == ["/usr/bin", "/bin"])
        // Absolute entries inside the call's own work tree are dropped too.
        _ = try makeMainRepository(at: root + "/repo")
        #expect(HostGitHardening.filteredSearchPath(root + "/repo/tools:/usr/bin", cwd: root + "/repo")
            == ["/usr/bin"])
        #expect(HostGitHardening.filteredSearchPath(nil, cwd: root) == [])

        // A `git` in `<cwd>/bin` with `PATH=bin:…` is never run, whatever git the absolute entries give.
        let work = root + "/work"
        try FileManager.default.createDirectory(atPath: work + "/bin", withIntermediateDirectories: true)
        let marker = root + "/marker"
        try writeMarkerProgram(word: "planted-git", marker: marker, to: work + "/bin/git")
        _ = try? await GitRunner().run(["--version"], in: work, env: ["PATH": "bin:/usr/bin:/bin"], timeout: 30)
        _ = try? await GitRunner().run(["--version"], in: work, env: ["PATH": ":/usr/bin:/bin"], timeout: 30)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func passThroughExecutableUnchanged() async throws {
        #expect(HostGitHardening.isGit(resolvedPath: "/usr/bin/git"))
        #expect(HostGitHardening.isGit(resolvedPath: "C:\\Program Files\\Git\\cmd\\git.exe"))
        #expect(!HostGitHardening.isGit(resolvedPath: "/tmp/fake-git-1234"))
        #expect(!HostGitHardening.isGit(resolvedPath: "/tmp/git-shim-a.sh"))
        #expect(!HostGitHardening.isGit(resolvedPath: "/usr/bin/gh"))
        let result = try await GitRunner(executable: "/bin/sh").run(
            ["-c", "printf '%s|' \"$@\" \"$GIT_TERMINAL_PROMPT\"", "sh", "x", "y"], in: NSTemporaryDirectory(),
            timeout: 30)
        #expect(result.stdout == "x|y|0|")
    }

    @Test func unknownVersionLogsOnly() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let program = root + "/git"
        try writeText("not a program\n", to: program)
        let lines = Lines()
        let probes = Lines()
        let cache = HostGitSDKVersionCache(
            probe: { executable, arguments, _, _, _ in
                probes.append(([executable] + arguments).joined(separator: " "))
                return "this is not a version\n"
            },
            log: { lines.append($0) })
        let first = try #require(await cache.resolve(program, inheritedEnvironment: [:]))
        #expect(first.version == nil)
        #expect(first.path == program)
        let second = try #require(await cache.resolve(program, inheritedEnvironment: [:]))
        #expect(second.version == nil)
        #expect(probes.all.count == 1, "probed once per file identity")
        #expect(lines.all.count == 1)
        let line = try #require(lines.all.first)
        #expect(line.hasPrefix("hostgit.executable runner=sdk "))
        #expect(line.contains("version=unknown"))
        #expect(line.contains("hooks=pinned"))
        #expect(!line.contains(root), "no path in a log line")

        // Nothing is refused: row b is emitted and the call is prepared.
        let arguments = try prepared(["commit", "-m", "x"], version: first.version).arguments
        #expect(arguments.contains("hook.pre-commit.enabled=false"))

        // A known version is parsed and logged with its policy.
        let known = root + "/other/git"
        try FileManager.default.createDirectory(atPath: root + "/other", withIntermediateDirectories: true)
        try writeText("x\n", to: known)
        let versioned = HostGitSDKVersionCache(
            probe: { _, _, _, _, _ in "git version 2.54.1\n" }, log: { lines.append($0) })
        #expect(await versioned.resolve(known, inheritedEnvironment: [:])?.version == "2.54.1")
        #expect(lines.all.last?.contains("version=2.54.1 ceiling=within hooks=per-name") == true)
    }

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

    @Test func repositoryHashIsTheFirstEightOfSHA256() {
        #expect(HostGitHardening.repositoryHash("abc") == "ba7816bf")
        #expect(HostGitHardening.repositoryHash("/Users/x/p/.git").count == 8)
    }

    // MARK: h3-sdk-fix-3: the app's rounds 4b, 5a, 6a and d-fix-3, on the package's command line

    /// Protects a19 (`fetch.writeCommitGraph=false`, round 4b) and a20 (`core.splitIndex=false`, round 5a) in
    /// `fixedPins`: the last two fixed pins, once per call, right after a18, for every call kind.
    @Test func commitGraphAndSplitIndexPinnedOffOnEveryCall() throws {
        // h3-sdk-fix-4-p2 decision 2: a21 `rerere.enabled=false` now follows a20, so a19 and a20 are the last two but one.
        #expect(Array(HostGitHardening.fixedPins().suffix(8))
            == ["-c", "index.threads=1", "-c", "fetch.writeCommitGraph=false", "-c", "core.splitIndex=false",
                "-c", "rerere.enabled=false"])
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try makeMainRepository(at: root + "/repo")
        let calls: [(args: [String], profile: String?, common: String?)] = [
            (["fetch", "/elsewhere/r"], root + "/S", common), (["status"], root + "/S", common),
            (["rev-parse", "--git-dir"], nil, common), (["update-index", "--refresh"], root + "/S", common),
            (["init", "-q", root + "/fresh"], nil, nil), (["version"], nil, nil),
        ]
        for call in calls {
            let arguments = try prepared(
                call.args, version: nil, cwd: root + "/repo", profileCommonDirectory: call.profile,
                commonDirectory: call.common
            ).arguments
            for pin in ["fetch.writeCommitGraph=false", "core.splitIndex=false"] {
                #expect(arguments.filter { $0 == pin }.count == 1, "\(pin) in \(call.args)")
            }
            let threads = try #require(arguments.firstIndex(of: "index.threads=1"))
            #expect(arguments[threads + 2] == "fetch.writeCommitGraph=false", "\(call.args)")
            #expect(arguments[threads + 4] == "core.splitIndex=false", "\(call.args)")
        }
    }

    /// Protects `GIT_REFERENCE_BACKEND` in `absentKeys` (round 4b): absent whoever sets it. Changed on purpose in
    /// h3-sdk-fix-5-q2 (the app's round 6e, A2-6): `GIT_DEFAULT_REF_FORMAT` is absent too (it was kept).
    @Test func referenceBackendAbsentWhoeverSetsIt() throws {
        let value = ["GIT_REFERENCE_BACKEND": "files:///elsewhere/refs", "GIT_DEFAULT_REF_FORMAT": "files"]
        for (caller, inherited) in [(value, [:]), ([:], value), (value, value)] as [([String: String], [String: String])] {
            for args in [["status"], ["version"], ["fetch", "/x"], ["init", "-q"]] {
                let environment = try prepared(
                    args, version: nil, caller: caller, inherited: inherited
                ).environment
                #expect(environment["GIT_REFERENCE_BACKEND"] == nil, "\(args)")
            }
        }
        #expect(try prepared(["version"], version: nil, caller: value).environment["GIT_DEFAULT_REF_FORMAT"] == nil)
        #expect(try prepared(["version"], version: nil, inherited: value).environment["GIT_DEFAULT_REF_FORMAT"] == nil)
    }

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

    /// Protects `prepare`'s order (the app's review 1 SF1): variable rows, the caller's leading options, every fixed pin
    /// and row b, then the verb. Without it the caller's leading `-c` comes after the fixed pins.
    @Test func fixedPinsComeAfterTheCallersLeadingOptions() throws {
        let arguments = try prepared(["-c", "core.quotePath=false", "status"], version: "2.56.0").arguments
        let helper = try #require(arguments.firstIndex(of: "credential.helper="))
        let lfs = try #require(arguments.firstIndex(of: "filter.lfs.required=false"))
        let caller = try #require(arguments.firstIndex(of: "core.quotePath=false"))
        let firstFixed = try #require(arguments.firstIndex(of: "core.fsmonitor=false"))
        let lastHook = try #require(arguments.lastIndex { $0.hasPrefix("hook.") })
        let verb = try #require(arguments.firstIndex(of: "status"))
        #expect(helper < lfs && lfs < caller && caller < firstFixed && firstFixed < lastHook && lastHook < verb)
    }

    /// Protects `refusedUndoingOption`, `reading` and the `undoingOptions` table (the app's review 1 MF2): every
    /// spelling git reads as an option that undoes an inserted flag or overrides a pin is refused; the harmless forms and
    /// anything after `--` or `--end-of-options` are not. Without it every refused form below is prepared.
    @Test func callerOptionsThatUndoInsertedFlagsAreRefused() throws {
        let refused: [[String]] = [
            ["fetch", "--upload-pack=x", "o"], ["fetch", "--upl=x", "o"], ["fetch", "--no-upload-pack", "o"],
            ["fetch", "--recurse-submodules", "o"], ["fetch", "--recurse-submodules=yes", "o"],
            ["fetch", "--write-fetch-head", "o"], ["fetch", "--write-commit-graph", "o"],
            ["fetch", "--recurse-submodules-default=on", "o"], ["pull", "--autostash"], ["pull", "--verify-signatures"],
            ["ls-remote", "--exec=x", "o"], ["ls-remote", "--upload-pack", "x", "o"], ["clone", "-u", "x", "s", "d"],
            ["clone", "-qu", "x", "s", "d"], ["clone", "--recursive", "s", "d"], ["push", "--receive-pack=x", "o"],
            ["push", "--exec=x", "o"], ["diff", "--ext-diff"], ["diff", "--textconv"], ["diff", "--color"],
            ["diff", "--color=always"], ["diff", "--color-words"], ["diff", "--word-diff=color"],
            ["diff", "--submodule=log"], ["diff", "--ignore-submodules=none"], ["diff", "--no-ignore-submodules"],
            ["log", "--show-signature"], ["show", "--ext-diff"], ["status", "--ignore-submodules=untracked"],
            ["blame", "--textconv", "f"], ["rebase", "--autostash", "x"], ["merge", "--autostash", "x"],
            ["merge", "--verify-signatures", "x"], ["checkout", "--no-quiet", "x"], ["switch", "--no-quiet", "x"],
            ["stash", "apply", "--no-quiet"], ["update-index", "--split-index"], ["update-index", "--split"],
            ["status", "--recurse-submodules"],
        ]
        for args in refused {
            #expect(throws: PrepareRefused.self, "\(args)") { _ = try prepared(args, version: nil) }
        }
        let allowed: [[String]] = [
            ["fetch", "--prune", "o"], ["fetch", "--recurse-submodules=no", "o"], ["fetch", "--no-recurse-submodules", "o"],
            ["diff", "--text"], ["diff", "--color=never"], ["diff", "--no-color"], ["diff", "--ignore-submodules=all"],
            ["diff", "--ignore-submodules"], ["status", "--ignore-submodules=dirty"], ["merge", "--verify", "x"],
            ["merge", "-m", "--autostash", "x"], ["merge", "--ff-only", "--quiet", "x"], ["pull", "--verify"],
            ["ls-remote", "--heads", "--end-of-options", "--upload-pack=x"], ["checkout", "--quiet", "x"],
            ["push", "-u", "o", "b"], ["log", "-1"], ["diff", "--", "--ext-diff"], ["stash", "apply", "--quiet"],
            ["update-index", "-q", "--refresh"], ["status", "--porcelain", "--no-renames"],
        ]
        for args in allowed {
            #expect((try? prepared(args, version: nil)) != nil, "\(args)")
        }
    }

    /// Protects `verbFlags`' `checkout`/`switch` (`--quiet`, the app's review 1 MF3), `pull`, `rebase` and `merge`
    /// (`--no-autostash`) lines and `subcommandFlags` (`stash apply|pop --quiet`): the package's flags equal the app's.
    @Test func verbFlagsEqualTheApps() throws {
        #expect(try suffixAfterVerb(["checkout", "main"]) == ["--quiet", "main"])
        #expect(try suffixAfterVerb(["switch", "main"]) == ["--quiet", "main"])
        #expect(try suffixAfterVerb(["pull", "o", "b"])
            == ["--upload-pack=git-upload-pack", "--no-recurse-submodules", "--no-autostash", "o", "b"])
        #expect(try suffixAfterVerb(["rebase", "main"]) == ["--no-autostash", "main"])
        #expect(try suffixAfterVerb(["rebase", "--abort"]) == ["--abort"])
        #expect(try suffixAfterVerb(["stash", "apply", "stash@{0}"]) == ["apply", "--quiet", "stash@{0}"])
        #expect(try suffixAfterVerb(["stash", "pop"]) == ["pop", "--quiet"])
        #expect(try suffixAfterVerb(["stash", "list"]) == ["list"])
        #expect(try suffixAfterVerb(["ls-remote", "o"]) == ["--upload-pack=git-upload-pack", "o"])
        #expect(try suffixAfterVerb(["diff", "a", "--", "--no-index"])
            == ["--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty", "a", "--", "--no-index"])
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

/// The tests that run through part R8's profile; they run only once R8's bodies exist (5.9 rule 8).
@Suite("Host git hardening (SDK): through the profile", .serialized)
struct HostGitHardeningProfileTests {
    #if !os(Windows)
    /// The after-steps (here the config replay) run only after the child exited 0.
    @Test func sdkAfterStepsRunOnlyAfterSuccess() async throws {
        guard plainGit() != nil else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let runner = GitRunner()
        // h3-sdk-fix-4-p2 decision 10: the runner's `init` needs an existing target folder.
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: false)
        let created = try await runner.run(["init", "-q", "-b", "main", repo], in: root, timeout: 60)
        #expect(created.ok)

        // `remote add -f` writes the remote into `S/config`, then its fetch fails (no transport is allowed): no replay.
        let failed = try? await runner.run(["remote", "add", "-f", "refused", root + "/nowhere"], in: repo, timeout: 60)
        #expect(failed?.ok != true)
        let afterFailure = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        #expect(!afterFailure.contains("[remote \"refused\"]"))

        // The same write that succeeds is replayed into the repository's own config.
        let added = try await runner.run(["remote", "add", "kept", root + "/nowhere"], in: repo, timeout: 60)
        #expect(added.ok)
        let afterSuccess = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        #expect(afterSuccess.contains("[remote \"kept\"]"))
    }

    /// The prelude runs before the spawn slot is taken and the after-steps after it is given back, so a profiled call
    /// completes while every slot but one is held (supervisor's decision on 3.1; the gate is `GitRunner.spawnGate`).
    @Test func profiledCallCompletesWithOtherSlotsBusy() async throws {
        guard plainGit() != nil else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let runner = GitRunner()
        // h3-sdk-fix-4-p2 decision 10: the runner's `init` needs an existing target folder.
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: false)
        #expect(try await runner.run(["init", "-q", "-b", "main", repo], in: root, timeout: 60).ok)

        let held = GitRunner.maxConcurrentSpawns - 1
        try await SpawnGatePinLock.lock.acquire()
        defer { SpawnGatePinLock.lock.release() }
        for _ in 0..<held { try await GitRunner.spawnGate.acquire() }
        defer { for _ in 0..<held { GitRunner.spawnGate.release() } }
        let status = try await withThrowingTaskGroup(of: GitCommandResult?.self) { group in
            group.addTask {
                try await runner.run(["remote", "add", "origin", root + "/nowhere"], in: repo, timeout: 60)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 90_000_000_000)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let completed = try #require(status, "the call did not complete within the deadline")
        #expect(completed.ok)
    }
    #endif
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

    /// Protects `WrittenNames.alternates` and `holdsNoEntry` (MF4): an alternates file with an entry refuses every
    /// located call; one with only comments and empty lines does not. Without it the other repository's object is read.
    @Test func alternatesWithAnEntryRefused() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let other = root + "/other"
        try makeCommittedRepository(git, at: other, home: root)
        try writeText("private\n", to: other + "/private.txt")
        _ = try runGit(git, ["add", "private.txt"], in: other, home: root)
        _ = try runGit(git, ["commit", "-q", "-m", "private"], in: other, home: root)
        let blob = try runGit(git, ["rev-parse", "HEAD:private.txt"], in: other, home: root).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let alternates = repo + "/.git/objects/info/alternates"
        try FileManager.default.createDirectory(atPath: repo + "/.git/objects/info", withIntermediateDirectories: true)
        for content in ["\(other)/.git/objects\n", "# comment\n\(other)/.git/objects\n", " \n", "\"\(other)/.git/objects\"\n"] {
            try writeText(content, to: alternates)
            await #expect(throws: HostGitSDKRefusal.linkBelowRoot, "\(content)") {
                _ = try await GitRunner().run(["cat-file", "-e", blob], in: repo, timeout: 60)
            }
        }
        try writeText("# only a comment\n\n#another\n", to: alternates)
        let allowed = try await GitRunner().run(["cat-file", "-e", blob], in: repo, timeout: 60)
        #expect(!allowed.ok, "a comment names no other object store")
        // A caller's `GIT_ALTERNATE_OBJECT_DIRECTORIES` naming another store never reaches git.
        try FileManager.default.removeItem(atPath: alternates)
        let viaEnvironment = try await GitRunner().run(
            ["cat-file", "-e", blob], in: repo, env: ["GIT_ALTERNATE_OBJECT_DIRECTORIES": other + "/.git/objects"],
            timeout: 60)
        #expect(!viaEnvironment.ok)
    }

    /// Protects `writtenNamesChanged` (the after-call comparison): a link left at a written name, a fixed directory gone,
    /// or the alternates file appearing is a change; an honest commit and branch switch are not. And the exemption of a
    /// repository inside the package's own root covers the names only, never the alternates.
    @Test func afterCallComparisonAndPackageRootExemption() throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        func record() throws -> HostGitSDKWrittenNames {
            try HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil).get()
        }
        var before = try record()
        try writeText("more\n", to: repo + "/README")
        _ = try runGit(git, ["commit", "-q", "-am", "more"], in: repo, home: root)
        _ = try runGit(git, ["checkout", "-q", "-b", "feature/nested"], in: repo, home: root)
        #expect(!HostGitHardening.writtenNamesChanged(before), "honest writes are no change")
        before = try record()
        try FileManager.default.removeItem(atPath: common + "/logs/HEAD")
        try link(common + "/logs/HEAD", to: root + "/outside")
        #expect(HostGitHardening.writtenNamesChanged(before))
        try FileManager.default.removeItem(atPath: common + "/logs/HEAD")
        #expect(!HostGitHardening.writtenNamesChanged(before))
        try FileManager.default.createDirectory(atPath: common + "/objects/info", withIntermediateDirectories: true)
        before = try record()
        try writeText("# nothing\n", to: common + "/objects/info/alternates")
        #expect(HostGitHardening.writtenNamesChanged(before), "the alternates file appeared")
        try FileManager.default.removeItem(atPath: common + "/objects/info/alternates")

        // Inside the package's root: a link directly inside `.git` passes, an alternates entry does not.
        try link(common + "/description", to: root + "/outside")
        #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil).get()
        }
        #expect((try? HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: root).get())
            != nil)
        #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: common).get()
        }
        try writeText(root + "/elsewhere/objects\n", to: common + "/objects/info/alternates")
        #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: root).get()
        }
    }

    /// Protects `--no-write-fetch-head` end to end: a bundle fetch through the runner leaves no `FETCH_HEAD`.
    @Test func bundleFetchWritesNoFetchHead() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let source = root + "/source"
        try makeCommittedRepository(git, at: source, home: root)
        #expect(try runGit(git, ["bundle", "create", root + "/b.bundle", "main"], in: source, home: root).status == 0)
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let fetched = try await GitRunner().run(
            ["fetch", root + "/b.bundle", "refs/heads/main:refs/heads/from-bundle"], in: repo, timeout: 60)
        #expect(fetched.ok, "\(fetched.stderr)")
        #expect(!FileManager.default.fileExists(atPath: repo + "/.git/FETCH_HEAD"))
    }

    // MARK: h3-sdk-fix-3: the app's b-fix-4 and round 5b, ported

    /// Protects `WrittenNames.listing`'s folded keys and `Listing.kind` (b-fix-4 D1): `logs` stored as `LOGS` with a link
    /// at `LOGS/HEAD`. On a volume that ignores letter case git appends to `logs/HEAD` through that link, so the check
    /// must find `logs` by its folded name and refuse; on one that keeps case git uses neither, and the check passes.
    /// Without the fix the listing has no `logs` key, `logs/HEAD` is never looked at, and the call runs.
    @Test func nameStoredInAnotherCaseIsLookedUpFolded() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        let caseInsensitive = FileManager.default.fileExists(atPath: common + "/LOGS")
        #expect(rename(common + "/logs", common + "/LOGS.tmp") == 0)
        #expect(rename(common + "/LOGS.tmp", common + "/LOGS") == 0)
        try FileManager.default.removeItem(atPath: common + "/LOGS/HEAD")
        try writeText("SENTINEL\n", to: root + "/outside")
        try link(common + "/LOGS/HEAD", to: root + "/outside")
        let outcome = HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
        if caseInsensitive {
            #expect(outcome.failureValue == .linkBelowRoot)
            await #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
                _ = try await GitRunner().run(["update-ref", "--no-deref", "HEAD", "HEAD"], in: repo, timeout: 60)
            }
            #expect(try String(contentsOfFile: root + "/outside", encoding: .utf8) == "SENTINEL\n")
        } else {
            #expect(outcome.isSuccess)
        }
    }

    /// Protects the listing's refusal of a name outside ASCII and of two names that fold alike (b-fix-4 D1, in G, C,
    /// `objects`, `objects/pack` and `objects/info` only), and its absence for branch names (round 5b). The fold-alike
    /// pair can only exist on a volume that keeps case.
    @Test func namesOutsideASCIIOrFoldingAlikeRefusedButNotBranchNames() throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        func repository(_ name: String) throws -> String {
            try makeCommittedRepository(git, at: root + "/" + name, home: root)
            return try #require(HostGitHardening.canonicalPath(root + "/" + name + "/.git"))
        }
        func check(_ common: String) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
        }
        let accented = try repository("accented")
        try writeText("x\n", to: accented + "/ind\u{E9}x")
        #expect(check(accented).failureValue == .linkBelowRoot)
        let pack = try repository("pack")
        try writeText("x\n", to: pack + "/objects/pack/p\u{E4}ck")
        #expect(check(pack).failureValue == .linkBelowRoot)
        let branch = try repository("branch")
        _ = try runGit(git, ["checkout", "-q", "-b", "caf\u{E9}/\u{0432}\u{0435}\u{0442}\u{043A}\u{0430}"], in: root + "/branch", home: root)
        #expect(check(branch).isSuccess, "a branch name outside ASCII is git's own")
        let folding = try repository("folding")
        try writeText("x\n", to: folding + "/Packed-Refs")
        if FileManager.default.fileExists(atPath: folding + "/packed-refs") {
            // A volume that ignores letter case: one entry, found by its folded name, a regular file.
            #expect(check(folding).isSuccess)
        } else {
            try writeText("y\n", to: folding + "/packed-refs")
            #expect(check(folding).failureValue == .linkBelowRoot)
        }
    }

    /// Protects `inspect`'s `HEAD` read by path (missing refuses) and `headTarget`/`refnameIsWellFormed` (b-fix-4 D3,
    /// D4): `HEAD` must name a well-formed local branch, trimmed exactly as git trims it. Without the fix `\f`, `\v` and
    /// another namespace pass, and a linked worktree with no `HEAD` passes.
    @Test func headParsedAsGitParsesItAndNamesALocalBranch() async throws {
        for content in [
            "ref: refs/remotes/origin/main", "ref: refs/worktree/x", "ref: refs/tags/v1", "ref: refs/heads/main\u{0C}",
            "ref: refs/heads/main\u{0B}", "ref: refs/heads/a..b", "ref: refs/heads/x.lock", "ref: refs/heads/a@{1}",
            "ref: refs/heads/ma in", "ref: refs/heads/", "ref: @", "ref: refs/heads/.hidden",
            "ref: refs/heads/a//b", "ref: refs/heads/a/", "ref: refs/heads/x.", "ref: refs/heads/a:b", "ref: ../x",
        ] {
            #expect(WrittenNames.headTarget(content) == .invalid, "\(content.debugDescription)")
        }
        for (content, parts) in [
            ("ref: refs/heads/main", ["refs", "heads", "main"]), ("ref: \t refs/heads/main \t\r\n", ["refs", "heads", "main"]),
            ("ref:refs/heads/a/b", ["refs", "heads", "a", "b"]), ("ref: refs/heads/caf\u{E9}", ["refs", "heads", "caf\u{E9}"]),
            ("ref: refs/heads/@", ["refs", "heads", "@"]),
        ] {
            #expect(WrittenNames.headTarget(content) == .ref(parts), "\(content.debugDescription)")
        }
        #expect(WrittenNames.headTarget("0123456789abcdef0123456789abcdef01234567\n") == .noRef)

        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = root + "/main"
        try makeCommittedRepository(git, at: main, home: root)
        #expect(try runGit(git, ["worktree", "add", "-q", "--detach", root + "/linked", "HEAD"], in: main, home: root)
            .status == 0)
        let common = try #require(HostGitHardening.canonicalPath(main + "/.git"))
        let admin = common + "/worktrees/linked"
        try writeText("ref: refs/heads/main\u{0C}\n", to: common + "/HEAD")
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot)
        try writeText("ref: refs/heads/main\n", to: common + "/HEAD")
        try FileManager.default.removeItem(atPath: admin + "/HEAD")
        #expect(HostGitHardening.writtenNames(gitDirectory: admin, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot, "a linked worktree without HEAD")
    }

    /// Protects `inspect`'s read of the branch's own loose ref (b-fix-4 D2): a symbolic branch refuses. Without it git
    /// follows `ref: <other>` and appends to the other branch's reflog, which nothing checks.
    @Test func symbolicBranchRefused() throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil).isSuccess)
        try writeText("ref: refs/heads/other\n", to: common + "/refs/heads/main")
        #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
            .failureValue == .linkBelowRoot)
    }

    /// Protects the walk of every ref and reflog (b-fix-4 D5) as the runner tells it the call (round 5b:
    /// `writtenNames(…forCall:)` and the runner's `forCall: args`), and its repetition in `writtenNamesChanged`: a link
    /// below `refs` that no fixed check reaches refuses `update-ref`, `fetch` and `push` but not `status`; planted after
    /// the record, a change exactly when the record walked. Without the fix the runner's `update-ref` writes the new ref
    /// file through the link into the outside folder.
    @Test func refsAndReflogsWalkedForVerbsThatUpdateOtherRefs() async throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        let outside = root + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: common + "/refs/remotes", withIntermediateDirectories: true)
        try link(common + "/refs/remotes/origin", to: outside)
        func record(_ call: [String]) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil, forCall: call)
        }
        // h3-sdk-fix-6-r2 (review sdk-3 F-5): `symbolic-ref -q HEAD` reads, so it no longer walks (moved to the passing
        // list); a writing `symbolic-ref` still does.
        for call in [["update-ref", "refs/remotes/origin/x", "HEAD"], ["fetch", "o"], ["push", "o", "b"],
                     ["-c", "a.b=c", "symbolic-ref", "HEAD", "refs/heads/x"], ["worktree", "add", "p"], ["branch", "x"],
                     ["remote", "add", "-f", "o", "u"]] {
            #expect(record(call).failureValue == .linkBelowRoot, "\(call)")
        }
        for call in [["status"], ["rev-parse", "HEAD"], ["remote", "add", "o", "u"], ["remote", "get-url", "o"], [],
                     ["-c", "a.b=c", "symbolic-ref", "-q", "HEAD"]] {
            #expect(record(call).isSuccess, "\(call)")
        }
        #expect(record(["update-ref", "x", "HEAD"]).successValue == nil)
        await #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try await GitRunner().run(["update-ref", "refs/remotes/origin/x", "HEAD"], in: repo, timeout: 60)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)
        #expect(try await GitRunner().run(["status"], in: repo, timeout: 60).ok)

        // After the record: a change exactly when the record walked.
        try FileManager.default.removeItem(atPath: common + "/refs/remotes/origin")
        let walked = try record(["fetch", "o"]).get()
        let unwalked = try record(["status"]).get()
        #expect(walked.keys[WrittenNames.walkedKey] != nil && unwalked.keys[WrittenNames.walkedKey] == nil)
        try FileManager.default.createDirectory(atPath: common + "/refs/tags/deep", withIntermediateDirectories: true)
        try link(common + "/refs/tags/deep/z", to: outside)
        #expect(HostGitHardening.writtenNamesChanged(walked))
        #expect(!HostGitHardening.writtenNamesChanged(unwalked))
    }

    /// Protects the walk's bounds (`maxRefDepth`, `maxRefEntries`, b-fix-4 D5): 32 levels pass, 33 refuse; more than
    /// 50,000 entries refuse.
    @Test func refsWalkIsBounded() throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try makeCommittedRepository(git, at: repo, home: root)
        let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
        func push() -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(
                gitDirectory: common, commonDirectory: common, packageRoot: nil, forCall: ["push", "o", "b"])
        }
        // `refs` is level 1: 31 more directories below it make 32 levels.
        let deep = common + "/refs/d" + String(repeating: "/d", count: 30)
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        #expect(push().isSuccess)
        try FileManager.default.createDirectory(atPath: deep + "/d", withIntermediateDirectories: false)
        #expect(push().failureValue == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/refs/d")
        let many = common + "/refs/tags/many"
        try FileManager.default.createDirectory(atPath: many, withIntermediateDirectories: true)
        let created = (0..<50_001).filter { FileManager.default.createFile(atPath: many + "/t\($0)", contents: nil) }
        #expect(created.count == 50_001)
        #expect(push().failureValue == .linkBelowRoot)
    }

    /// Protects the listings of `objects/pack` and `objects/info` (b-fix-4 D6): no link directly inside either,
    /// `commit-graphs` a real directory, the `objects/info` files regular; `objects/pack` at most 10,000 entries. Without
    /// the fix only `objects` itself was listed, and every plant below passes.
    @Test func objectInfoAndPackChildrenChecked() throws {
        guard let git = plainGit() else { return }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try writeText("x\n", to: root + "/outside")
        try FileManager.default.createDirectory(atPath: root + "/outside-dir", withIntermediateDirectories: false)
        let plants: [(String, (String) throws -> Void)] = [
            ("pack link", { try link($0 + "/objects/pack/pack-x.idx", to: root + "/outside") }),
            ("commit-graphs link", { try link($0 + "/objects/info/commit-graphs", to: root + "/outside-dir") }),
            ("commit-graph link", { try link($0 + "/objects/info/commit-graph", to: root + "/outside") }),
            ("packs directory", {
                try FileManager.default.createDirectory(atPath: $0 + "/objects/info/packs", withIntermediateDirectories: false)
            }),
            ("commit-graph FIFO", { #expect(mkfifo($0 + "/objects/info/commit-graph", 0o600) == 0) }),
            ("commit-graphs file", { try writeText("x\n", to: $0 + "/objects/info/commit-graphs") }),
        ]
        for (number, plant) in plants.enumerated() {
            let repo = root + "/repo\(number)"
            try makeCommittedRepository(git, at: repo, home: root)
            let common = try #require(HostGitHardening.canonicalPath(repo + "/.git"))
            try FileManager.default.createDirectory(atPath: common + "/objects/info", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: common + "/objects/pack", withIntermediateDirectories: true)
            #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil).isSuccess)
            try plant.1(common)
            #expect(HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil)
                .failureValue == .linkBelowRoot, "\(plant.0)")
        }
        // An honest split commit-graph and a repack are no refusal.
        let honest = root + "/honest"
        try makeCommittedRepository(git, at: honest, home: root)
        _ = try runGit(git, ["commit-graph", "write", "--split", "--reachable"], in: honest, home: root)
        _ = try runGit(git, ["repack", "-a", "-d", "-q"], in: honest, home: root)
        let honestCommon = try #require(HostGitHardening.canonicalPath(honest + "/.git"))
        #expect(HostGitHardening.writtenNames(gitDirectory: honestCommon, commonDirectory: honestCommon, packageRoot: nil)
            .isSuccess)
        // The pack directory's bound.
        let pack = honestCommon + "/objects/pack"
        let existing = try FileManager.default.contentsOfDirectory(atPath: pack).count
        let filled = (0..<(WrittenNames.maxPackEntries - existing))
            .filter { FileManager.default.createFile(atPath: pack + "/f\($0)", contents: nil) }
        #expect(filled.count == WrittenNames.maxPackEntries - existing)
        #expect(HostGitHardening.writtenNames(gitDirectory: honestCommon, commonDirectory: honestCommon, packageRoot: nil)
            .isSuccess)
        #expect(FileManager.default.createFile(atPath: pack + "/one-more", contents: nil))
        #expect(HostGitHardening.writtenNames(gitDirectory: honestCommon, commonDirectory: honestCommon, packageRoot: nil)
            .failureValue == .linkBelowRoot)
    }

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

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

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

/// What `prepare` puts after the verb (the inserted flags and the caller's arguments).
private func suffixAfterVerb(_ args: [String]) throws -> [String] {
    let arguments = try prepared(args, version: "2.56.0").arguments
    let verb = try #require(args.first)
    let index = try #require(arguments.lastIndex(of: verb))
    return Array(arguments[(index + 1)...])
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
