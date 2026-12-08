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

    // MARK: Credential helpers (3.6.1 rows c1, c2, e; H3-D22)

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

    // MARK: gh (3.1 step 7)

    // MARK: Budget (3.1)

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

    // MARK: e7 (3.6.6)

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
