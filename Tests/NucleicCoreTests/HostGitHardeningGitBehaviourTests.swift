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

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.6, 3.6.6, 3.7 and 5.3 C): the rule's
// behaviour with real git, in throwaway repositories under a fresh temporary directory, with marker programs that only append
// a word to a file in it. Each command line is built here from `HostGitHardening.prepare`'s output and spawned directly (the
// app's runner is not used). For a profiled call the test's `S` is the repository's own git directory, so git reads the
// hostile repository config and only the pins and the verb flags stand between it and a program: these tests prove the first
// line, not the profile (parts R1 and R6 prove that). The suite reaches part A's types, `GitCredentialPolicy` and part C's
// own code only.

#if !os(Windows)
@Suite("Host git hardening: real git")
struct HostGitHardeningGitBehaviourTests {
    // MARK: Pins against repository programs (3.6.1)

    @Test func fsmonitorPinnedForStatusLsFilesDiff() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.setup(["config", "core.fsmonitor", sandbox.marker("fsmonitor")], in: repo)
        try sandbox.write(repo + "/a.txt", "changed\n")
        sandbox.clearMarkers()

        for call in [["status", "--porcelain=v2"], ["ls-files", "-m"], ["diff", "HEAD", "--"], ["diff", "--numstat", "HEAD", "--"]] {
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(sandbox.markers().isEmpty)

        // Control: the marker is live.
        try sandbox.plain(["status", "--porcelain"], in: repo)
        #expect(sandbox.markers().contains("fsmonitor"))
    }

    @Test func hooksPinnedForCommitWorktreeAddUpdateRef() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        for event in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-checkout",
                      "reference-transaction", "post-index-change", "pre-auto-gc"] {
            try sandbox.installHook(event, in: repo)
        }
        try sandbox.write(repo + "/b.txt", "b\n")
        sandbox.clearMarkers()

        let calls: [[String]] = [
            ["add", "b.txt"], ["commit", "-q", "-m", "b"], ["worktree", "add", "-q", sandbox.root + "/wt", "-b", "wt"],
            ["update-ref", "refs/heads/x", "HEAD"],
        ]
        for call in calls {
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(sandbox.markers().isEmpty)
        #expect(FileManager.default.fileExists(atPath: sandbox.root + "/wt/b.txt"))
        #expect(try sandbox.plain(["rev-parse", "refs/heads/x"], in: repo).stdout == sandbox.plain(["rev-parse", "HEAD"], in: repo).stdout)

        // Control: the hooks are live.
        try sandbox.plain(["update-ref", "refs/heads/y", "HEAD"], in: repo)
        #expect(sandbox.markers().contains("reference-transaction"))
    }

    @Test func eventPinIsSecondLineOnly() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        guard let version = sandbox.git.version, version >= HostGitVersion.eventSwitchIntroduced else {
            print("eventPinIsSecondLineOnly: skipped, git \(sandbox.git.version?.description ?? "unknown") is older than 2.55")
            return
        }
        let repo = try sandbox.repository()
        // The decoy: a hook named after the event makes `hook.pre-commit.enabled=false` switch off that one name only
        // (step 0, chain 12), so another hook for the event still runs in the plain location.
        try sandbox.setup(["config", "hook.pre-commit.command", sandbox.marker("friendly")], in: repo)
        try sandbox.setup(["config", "hook.decoy.event", "pre-commit"], in: repo)
        try sandbox.setup(["config", "hook.decoy.command", sandbox.marker("decoy")], in: repo)
        sandbox.clearMarkers()

        let result = try sandbox.hardened(["commit", "-q", "--allow-empty", "-m", "decoy"], in: repo)
        #expect(result.status == 0, "\(result.stderr)")
        let prepared = try sandbox.prepared(["commit", "-q", "--allow-empty", "-m", "decoy"], in: repo)
        #expect(prepared.arguments.contains("hook.pre-commit.enabled=false"))
        // Records chain 12 on this git: the event switch is a second line only. If a git release closes it, this fails
        // and the change is noticed.
        #expect(sandbox.markers().contains("decoy"), "the decoy hook no longer runs past the event pin on git \(version)")
    }

    @Test func inertQueriesRunNothingWithHostileConfig() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(repo + "/.gitattributes", "* filter=evil diff=evil merge=evil\n")
        try sandbox.setup(["add", ".gitattributes"], in: repo)
        try sandbox.setup(["commit", "-q", "-m", "attributes"], in: repo)
        for event in HostGitHardening.hookEvents {
            try sandbox.installHook(event, in: repo)
            try sandbox.setup(["config", "hook.\(event).command", sandbox.marker("configured-\(event)")], in: repo)
            try sandbox.setup(["config", "hook.decoy-\(event).event", event], in: repo)
            try sandbox.setup(["config", "hook.decoy-\(event).command", sandbox.marker("decoy-\(event)")], in: repo)
        }
        let hostile: [(String, String)] = try [
            ("core.fsmonitor", sandbox.marker("fsmonitor")),
            ("filter.evil.clean", sandbox.marker("clean", passStdin: true)),
            ("filter.evil.smudge", sandbox.marker("smudge", passStdin: true)),
            ("merge.evil.driver", sandbox.marker("merge-driver")),
            ("diff.evil.textconv", sandbox.marker("textconv")),
            ("diff.evil.command", sandbox.marker("diff-command")),
            ("diff.external", sandbox.marker("external-diff")),
            ("core.pager", sandbox.marker("pager")),
            ("remote.origin.url", "https://example.invalid/project.git"),
        ]
        for (key, value) in hostile {
            try sandbox.setup(["config", key, value], in: repo)
        }
        try sandbox.write(repo + "/a.txt", "touched\n")
        sandbox.clearMarkers()

        let calls: [[String]] = [
            ["rev-parse", "--git-dir"], ["rev-parse", "--git-common-dir"], ["rev-parse", "--show-toplevel"],
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["rev-parse", "--show-object-format"],
            ["rev-parse", "--is-inside-work-tree"], ["rev-parse", "--is-bare-repository"], ["rev-parse", "--show-cdup"],
            ["rev-parse", "--git-path", "hooks"], ["rev-parse", "--is-shallow-repository"],
            ["worktree", "list"], ["worktree", "list", "--porcelain"],
        ]
        for call in calls {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .inertQuery, "\(call)")
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        // Changed on purpose in round 6e (review A2, finding D; the wiring step): the `config` and `remote` reads run under
        // the profile now (as plain git they followed the repository's `include.path`). They still succeed and run nothing.
        let profiledReads: [[String]] = [
            ["config", "--list"], ["config", "--get", "remote.origin.url"], ["config", "--get-regexp", "^remote\\."],
            ["config", "core.bare"], ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"],
        ]
        for call in profiledReads {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(try sandbox.hardened(["rev-parse", "--show-toplevel"], in: repo).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines) == repo)
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")
    }

    @Test func externalDiffAndTextconvPinnedForDiffLogShow() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(repo + "/.gitattributes", "*.txt diff=evil\n")
        try sandbox.write(repo + "/a.txt", "two\n")
        try sandbox.setup(["add", "-A"], in: repo)
        try sandbox.setup(["commit", "-q", "-m", "two"], in: repo)
        try sandbox.setup(["config", "diff.external", sandbox.marker("external-diff")], in: repo)
        try sandbox.setup(["config", "diff.evil.textconv", sandbox.marker("textconv")], in: repo)
        try sandbox.setup(["config", "diff.evil.command", sandbox.marker("diff-command")], in: repo)
        try sandbox.write(repo + "/a.txt", "three\n")
        sandbox.clearMarkers()

        let calls: [[String]] = [
            ["diff", "HEAD~1", "--"], ["diff", "HEAD~1", "HEAD"], ["diff"], ["log", "-p", "-2"], ["show", "HEAD"],
            ["log", "--stat", "-1"],
        ]
        for call in calls {
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(try sandbox.hardened(["diff", "HEAD~1", "HEAD"], in: repo).stdout.contains("+two"))
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")

        // Control: the drivers are live.
        try sandbox.plain(["diff", "HEAD~1", "HEAD"], in: repo)
        #expect(!sandbox.markers().isEmpty)
    }

    @Test func askpassAndRepositoryHelpersPinnedForCredentialFill() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.setup(["config", "core.askPass", sandbox.marker("askpass")], in: repo)
        try sandbox.setup(["config", "credential.helper", sandbox.helper("repository-helper", username: "repository")], in: repo)
        try sandbox.setup(["config", "credential.https://example.invalid.helper",
                           sandbox.helper("repository-url-helper", username: "repository-url")], in: repo)
        let user = try sandbox.helper("user-helper", username: "user")
        var programs = HostGitUserPrograms.none
        programs.credentialHelpers = [HostGitKeyValue(key: "credential.helper", value: user)]
        sandbox.clearMarkers()

        let result = try sandbox.hardened(["credential", "fill"], in: repo, programs: programs,
                                          stdin: "protocol=https\nhost=example.invalid\n\n")
        #expect(result.status == 0, "\(result.stderr)")
        #expect(result.stdout.contains("username=user"))
        #expect(sandbox.markers() == ["user-helper"])
    }

    @Test func callerConfigCountHelperSurvivesReset() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let global = try sandbox.helper("global-helper", username: "global")
        let caller = try sandbox.helper("caller-helper", username: "caller")
        try sandbox.write(sandbox.home + "/.gitconfig", "[credential]\n\thelper = \(global)\n")
        // The user's programs as the cache reads them: the probe's `-z` output, parsed.
        let listing = try sandbox.plain(["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp",
                                         "^credential\\..*helper$"], in: repo)
        let programs = HostGitUserProgramCache.parse(zOutput: listing.stdout, location: sandbox.location(repo),
                                                     trust: sandbox.trust)
        #expect(programs.credentialHelpers == [HostGitKeyValue(key: "credential.helper", value: global)])
        let callerEnvironment = ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "credential.helper", "GIT_CONFIG_VALUE_0": caller]
        let input = "protocol=https\nhost=example.invalid\n\n"
        sandbox.clearMarkers()

        // Today's order (M4): the user's global helper is asked first.
        let first = try sandbox.hardened(["credential", "fill"], in: repo, programs: programs, caller: callerEnvironment,
                                         stdin: input)
        #expect(first.status == 0, "\(first.stderr)")
        #expect(first.stdout.contains("username=global"))
        #expect(sandbox.markers() == ["global-helper"])

        // Without a global helper, the caller's COUNT helper still answers after the reset of row c1.
        sandbox.clearMarkers()
        let second = try sandbox.hardened(["credential", "fill"], in: repo, caller: callerEnvironment, stdin: input)
        #expect(second.status == 0, "\(second.stderr)")
        #expect(second.stdout.contains("username=caller"))
        #expect(sandbox.markers() == ["caller-helper"])
    }

    @Test func showSignaturePinnedForLogOnSignedCommit() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let tree = try sandbox.plain(["rev-parse", "HEAD^{tree}"], in: repo).trimmed
        let parent = try sandbox.plain(["rev-parse", "HEAD"], in: repo).trimmed
        let commit = "tree \(tree)\nparent \(parent)\nauthor Nucleic Tests <tests@example.invalid> 1 +0000\n"
            + "committer Nucleic Tests <tests@example.invalid> 1 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n "
            + "VALUE-MARKER-1\n -----END PGP SIGNATURE-----\n\nsigned\n"
        try sandbox.write(sandbox.root + "/commit.txt", commit)
        let signed = try sandbox.setup(["hash-object", "-t", "commit", "-w", sandbox.root + "/commit.txt"], in: repo).trimmed
        try sandbox.setup(["update-ref", "refs/heads/main", signed], in: repo)
        try sandbox.setup(["config", "log.showSignature", "true"], in: repo)
        try sandbox.setup(["config", "gpg.program", sandbox.marker("gpg")], in: repo)
        sandbox.clearMarkers()

        let log = try sandbox.hardened(["log", "-1", "--format=%s"], in: repo)
        #expect(log.status == 0, "\(log.stderr)")
        #expect(log.trimmed == "signed")
        let show = try sandbox.hardened(["show", "-s", "HEAD"], in: repo)
        #expect(show.status == 0, "\(show.stderr)")
        #expect(sandbox.markers().isEmpty)

        // Control: the signing program is live.
        try sandbox.plain(["log", "-1", "--format=%s"], in: repo)
        #expect(sandbox.markers().contains("gpg"))
    }

    @Test func signingDataKeysDoNotSign() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(sandbox.root + "/signing-key.pub", "ssh-ed25519 VALUE-MARKER-1 tests\n")
        for (key, value) in [("commit.gpgsign", "true"), ("gpg.format", "ssh"),
                             ("user.signingkey", sandbox.root + "/signing-key.pub")] {
            try sandbox.setup(["config", key, value], in: repo)
        }
        try sandbox.setup(["config", "gpg.ssh.program", sandbox.marker("ssh-sign", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        let result = try sandbox.hardened(["commit", "-q", "--allow-empty", "-m", "unsigned"], in: repo)
        #expect(result.status == 0, "\(result.stderr)")
        let object = try sandbox.plain(["cat-file", "commit", "HEAD"], in: repo).stdout
        #expect(object.contains("unsigned"))
        #expect(!object.contains("gpgsig"))
        #expect(sandbox.markers().isEmpty)

        // Control: the repository's signing program is live.
        try sandbox.plain(["commit", "-q", "--allow-empty", "-m", "signed"], in: repo)
        #expect(sandbox.markers().contains("ssh-sign"))
    }

    // MARK: Transports (3.7, 3.6.2)

    // Review 1, SF5 (G) called this weak because the app's profile never carries `remote.origin.uploadpack`. In this
    // harness `S` is the repository's own git directory (see the file's header), so git does read the hostile key and only
    // the inserted `--upload-pack`/`--receive-pack` stand between it and the program: the test fails without them (round
    // 6a, mutation run). The submodule route the review asks for is `fetchDoesNotRecurseDespitePerSubmoduleKey`.
    @Test func uploadPackAndReceivePackPinnedForLocalRemote() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.setup(["config", "remote.origin.uploadpack", sandbox.marker("upload-pack", exitCode: 1)], in: repo)
        try sandbox.setup(["config", "remote.origin.receivepack", sandbox.marker("receive-pack", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        // The test override (`.localGitTransport`'s policy) allows `file`; the flags still name git's own programs.
        let push = try sandbox.hardened(["push", "origin", "HEAD:refs/heads/main"], in: repo, policy: .allowingLocalClone)
        #expect(push.status == 0, "\(push.stderr)")
        let fetch = try sandbox.hardened(["fetch", "origin"], in: repo, policy: .allowingLocalClone)
        #expect(fetch.status == 0, "\(fetch.stderr)")
        #expect(try sandbox.plain(["rev-parse", "refs/remotes/origin/main"], in: repo).trimmed
            == sandbox.plain(["rev-parse", "HEAD"], in: repo).trimmed)
        #expect(sandbox.markers().isEmpty)

        // Control: the repository's upload-pack is live.
        try sandbox.plain(["fetch", "origin"], in: repo)
        #expect(sandbox.markers().contains("upload-pack"))
    }

    // Round 4b, delta review 2 D6: with `fetch.writeCommitGraph=true` in the repository's config (the profile used to carry
    // it) a fetch writes `commit-graph-chain` and `graph-*.graph` into the target of a link planted at
    // `objects/info/commit-graphs`. The hardened fetch writes nothing there: a19's `-c` beats the config file. Protects a19
    // in `fixedPairs(fromRow:)`. (Control: plain git does write, 2.47.3.)
    @Test func fetchWritesNoCommitGraphThroughAPlantedLink() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        let other = sandbox.root + "/other"
        let outside = sandbox.root + "/outside"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.setup(["push", "-q", "origin", "HEAD:refs/heads/main"], in: repo)
        try sandbox.setup(["clone", "-q", "-b", "main", remote, other], in: sandbox.root)
        try sandbox.setup(["fetch", "-q", "origin"], in: repo)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repo + "/.git/objects/info", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: repo + "/.git/objects/info/commit-graphs",
                                                   withDestinationPath: outside)
        try sandbox.setup(["config", "fetch.writeCommitGraph", "true"], in: repo)
        func outsideFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: outside).sorted()
        }
        func publishCommit(_ name: String) throws {
            try sandbox.write(other + "/" + name, name + "\n")
            try sandbox.setup(["add", name], in: other)
            try sandbox.setup(["commit", "-q", "-m", name], in: other)
            try sandbox.setup(["push", "-q", "origin", "HEAD:refs/heads/main"], in: other)
        }

        // The hardened fetch (the test's policy allows `file`) takes the new commit and writes no graph.
        try publishCommit("b.txt")
        let hardened = try sandbox.hardened(["fetch", "origin"], in: repo, policy: .allowingLocalClone)
        #expect(hardened.status == 0, "\(hardened.stderr)")
        #expect(try sandbox.plain(["rev-parse", "refs/remotes/origin/main"], in: repo).trimmed
            == sandbox.plain(["rev-parse", "main"], in: other).trimmed)
        let hardenedWrote = try outsideFiles()
        #expect(hardenedWrote.isEmpty, "wrote \(hardenedWrote)")

        // Control: plain git with the same config writes the chain file and a graph file through the link.
        try publishCommit("c.txt")
        try sandbox.plain(["fetch", "origin"], in: repo)
        let written = try outsideFiles()
        #expect(written.contains("commit-graph-chain"), "git \(sandbox.versionText) wrote \(written)")
    }

    // Round 5a, plan 3.14 and H3-D66: with `core.splitIndex=true` in the repository's config, a call on the app's own copy
    // of the index (`GIT_INDEX_FILE`) still writes `sharedindex.<hash>` into the repository's git directory and turns the
    // copy into a split index, which the index guard refuses on the next call. The hardened call writes no `sharedindex.*`
    // file anywhere and leaves an ordinary index: a20's `-c` beats the config file. Protects a20 in `fixedPairs(fromRow:)`.
    // (Control: plain git does both, 2.47.3.)
    @Test func splitIndexSettingWritesNoSharedIndexAndKeepsTheCopyOrdinary() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        // Two copies of an ordinary index, taken before the repository's owner turns the setting on.
        let hardenedCopy = sandbox.root + "/index-hardened"
        let plainCopy = sandbox.root + "/index-plain"
        try FileManager.default.copyItem(atPath: repo + "/.git/index", toPath: hardenedCopy)
        try FileManager.default.copyItem(atPath: repo + "/.git/index", toPath: plainCopy)
        try sandbox.setup(["config", "core.splitIndex", "true"], in: repo)
        try sandbox.write(repo + "/b.txt", "two\n")
        func sharedIndexFiles() -> [String] {
            let names = FileManager.default.enumerator(atPath: sandbox.root)?.allObjects as? [String] ?? []
            return names.filter { ($0 as NSString).lastPathComponent.hasPrefix("sharedindex.") }.sorted()
        }
        // A split index carries the `link` extension.
        func isSplit(_ path: String) throws -> Bool {
            let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
            let signature = Array("link".utf8)
            return bytes.count > 16 && (12...(bytes.count - 4)).contains { Array(bytes[$0..<$0 + 4]) == signature }
        }

        let hardened = try sandbox.hardened(["add", "b.txt"], in: repo, caller: ["GIT_INDEX_FILE": hardenedCopy])
        #expect(hardened.status == 0, "\(hardened.stderr)")
        #expect(sharedIndexFiles().isEmpty, "wrote \(sharedIndexFiles())")
        #expect(try !isSplit(hardenedCopy), "the copy became a split index")
        let listed = try sandbox.plain(["ls-files"], in: repo, environment: ["GIT_INDEX_FILE": hardenedCopy])
        #expect(listed.stdout.split(separator: "\n") == ["a.txt", "b.txt"], "\(listed.stdout)")

        // Control: plain git with the same config writes the shared index into `.git` and splits the copy.
        let control = try sandbox.plain(["add", "b.txt"], in: repo, environment: ["GIT_INDEX_FILE": plainCopy])
        #expect(control.status == 0, "\(control.stderr)")
        #expect(!sharedIndexFiles().isEmpty, "git \(sandbox.versionText) wrote no shared index")
        #expect(try isSplit(plainCopy), "git \(sandbox.versionText) left the copy ordinary")
    }

    @Test func fileTransportBlockedByDefault() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.setup(["config", "remote.origin.uploadpack", sandbox.marker("upload-pack", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        let fetch = try sandbox.hardened(["fetch", "origin"], in: repo)
        #expect(fetch.status != 0)
        #expect(fetch.stderr.contains("transport 'file' not allowed"), "\(fetch.stderr)")
        let push = try sandbox.hardened(["push", "origin", "HEAD:refs/heads/main"], in: repo)
        #expect(push.status != 0)
        #expect(sandbox.markers().isEmpty)
    }

    @Test func bundleFetchAllowed() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let bundle = sandbox.root + "/lane.bundle"
        try sandbox.setup(["bundle", "create", bundle, "main"], in: repo)
        let target = try sandbox.repository("target")

        let fetch = try sandbox.hardened(["fetch", bundle, "refs/heads/main:refs/heads/from-bundle"], in: target)
        #expect(fetch.status == 0, "\(fetch.stderr)")
        #expect(try sandbox.plain(["rev-parse", "refs/heads/from-bundle"], in: target).trimmed
            == sandbox.plain(["rev-parse", "HEAD"], in: repo).trimmed)
    }

    // Review 1, MF1 (V): a regular file the agent plants in the call's working directory under the remote's name made
    // `fetch --prune origin` a "bundle" call: `file` was allowed and `--upload-pack` dropped, and git still fetched the
    // configured remote, here a repository outside every root. Through the rule the call keeps its flags and `file` stays
    // closed, so nothing is fetched. Control: the command the old rule built (no flags, `file` allowed) fetches the
    // outside repository. Protects `bundleSourceQualifies`.
    @Test func plantedFileNamedLikeTheRemoteOpensNoFileTransport() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let outside = try sandbox.repository("outside")
        try sandbox.setup(["commit", "-q", "--allow-empty", "-m", "OUTSIDE"], in: outside)
        try sandbox.setup(["remote", "add", "origin", outside], in: repo)
        try sandbox.write(repo + "/origin", "planted\n")
        try FileManager.default.createSymbolicLink(atPath: repo + "/upstream", withDestinationPath: repo + "/origin")
        try sandbox.setup(["remote", "add", "upstream", outside], in: repo)

        for remote in ["origin", "upstream"] {
            let command = try sandbox.prepared(["fetch", "--prune", remote], in: repo)
            #expect(command.arguments.contains("--upload-pack=git-upload-pack"), "\(remote)")
            #expect(command.arguments.contains("--no-recurse-submodules"), "\(remote)")
            #expect(command.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http", "\(remote)")
            let fetch = try sandbox.spawn(command, in: repo)
            #expect(fetch.status != 0, "\(remote)")
            #expect(fetch.stderr.contains("transport 'file' not allowed"), "\(remote): \(fetch.stderr)")
            #expect(try sandbox.plain(["rev-parse", "--verify", "-q", "refs/remotes/\(remote)/main"], in: repo).status != 0)
        }

        // Control: the old "bundle" command (no pack or recursion flag, `file` allowed) fetched the outside repository.
        let hardened = try sandbox.prepared(["fetch", "--prune", "origin"], in: repo)
        var opened = hardened.environment
        opened["GIT_ALLOW_PROTOCOL"] = "https:ssh:http:file"
        let old = HostGitPreparedCommand(
            executablePath: hardened.executablePath,
            arguments: hardened.arguments.filter { !["--upload-pack=git-upload-pack", "--no-recurse-submodules"].contains($0) },
            environment: opened)
        let fetched = try sandbox.spawn(old, in: repo)
        #expect(fetched.status == 0, "\(fetched.stderr)")
        #expect(try sandbox.plain(["log", "-1", "--format=%s", "refs/remotes/origin/main"], in: repo).trimmed == "OUTSIDE")
    }

    // Review 1, MF2 (V): git keeps the last `--upload-pack`, so a caller's own after the inserted one names the program
    // git runs (here through a local remote, `file` allowed by the test's policy). The rule refuses such a call, in full
    // and abbreviated (`--upl`); a value after `--end-of-options` is no option. Control: the command with the caller's
    // option appended after the inserted flag runs the program. Protects `refusedUndoingOption`.
    @Test func callersLaterUploadPackNeverReachesGit() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.script(sandbox.bin + "/upload-pack-marker",
                           "#!/bin/sh\necho caller-upload-pack >> '\(sandbox.markerLog)'\nexec git-upload-pack \"$@\"\n")
        let program = sandbox.bin + "/upload-pack-marker"
        sandbox.clearMarkers()

        for call in [["ls-remote", "--heads", "--upload-pack=" + program, "origin"],
                     ["ls-remote", "--upl=" + program, "origin"], ["fetch", "origin", "--upload-pack", program]] {
            #expect(throws: HostGitRefusal.self, "\(call)") {
                _ = try sandbox.prepared(call, in: repo, policy: .allowingLocalClone)
            }
        }
        let safe = try sandbox.prepared(["ls-remote", "--heads", "--end-of-options", "origin"], in: repo,
                                        policy: .allowingLocalClone)
        #expect(try sandbox.spawn(safe, in: repo).status == 0)
        #expect(sandbox.markers().isEmpty)

        // Control: the inserted flag, then the caller's: git runs the caller's program.
        let plain = try sandbox.prepared(["ls-remote", "--heads", "origin"], in: repo, policy: .allowingLocalClone)
        let verb = try #require(plain.arguments.firstIndex(of: "ls-remote"))
        var arguments = plain.arguments
        arguments.insert("--upload-pack=" + program, at: verb + 2)   // after `--upload-pack=git-upload-pack`
        _ = try sandbox.spawn(HostGitPreparedCommand(executablePath: plain.executablePath, arguments: arguments,
                                                     environment: plain.environment), in: repo)
        #expect(sandbox.markers().contains("caller-upload-pack"))
    }

    // Review 1, SF2 and test 8: git opens `<G>/FETCH_HEAD` by name and follows a link planted there. Every fetch the rule
    // starts gets `--no-write-fetch-head`, so the link's target outside the repository stays untouched. Control: plain
    // git writes through the link. Protects the `fetch` case of `verbFlags`.
    @Test func fetchWritesNoFetchHeadThroughAPlantedLink() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        let outside = sandbox.root + "/outside-file"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.setup(["push", "-q", "origin", "HEAD:refs/heads/main"], in: repo)
        try sandbox.write(outside, "untouched\n")
        try FileManager.default.createSymbolicLink(atPath: repo + "/.git/FETCH_HEAD", withDestinationPath: outside)

        let command = try sandbox.prepared(["fetch", "origin"], in: repo, policy: .allowingLocalClone)
        #expect(command.arguments.contains("--no-write-fetch-head"))
        let fetch = try sandbox.spawn(command, in: repo)
        #expect(fetch.status == 0, "\(fetch.stderr)")
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "untouched\n")
        let bundle = sandbox.root + "/lane.bundle"
        try sandbox.setup(["bundle", "create", bundle, "main"], in: repo)
        let fromBundle = try sandbox.hardened(["fetch", bundle, "refs/heads/main:refs/heads/b"], in: repo)
        #expect(fromBundle.status == 0, "\(fromBundle.stderr)")
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "untouched\n")

        // Control: plain git writes through the link.
        try sandbox.plain(["fetch", "origin"], in: repo)
        #expect(try String(contentsOfFile: outside, encoding: .utf8) != "untouched\n")
    }

    @Test func coreWorktreeRedirectIgnored() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let elsewhere = sandbox.root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try sandbox.write(elsewhere + "/elsewhere.txt", "x\n")
        try sandbox.write(repo + "/here.txt", "x\n")
        try sandbox.setup(["config", "core.worktree", elsewhere], in: repo)

        let status = try sandbox.hardened(["status", "--porcelain"], in: repo)
        #expect(status.status == 0, "\(status.stderr)")
        #expect(status.stdout.contains("here.txt"))
        #expect(!status.stdout.contains("elsewhere.txt"))
    }

    // MARK: LFS (row d3, 3.11)

    @Test func lfsFilterPinnedOverLocalOverride() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        // The repository's own commands, `process` included (git prefers it to clean and smudge).
        for name in ["clean", "smudge", "process"] {
            try sandbox.setup(["config", "filter.lfs.\(name)", sandbox.marker("repository-lfs", passStdin: true)], in: repo)
        }
        try sandbox.setup(["config", "filter.lfs.required", "true"], in: repo)
        // The user's filter in the shape `git lfs install` writes: clean, smudge, process and required. git runs clean and
        // smudge only while `process` is unset, so the user's process filter is the program that runs.
        let user = try sandbox.marker("user-lfs", passStdin: true)
        let userProcess = sandbox.bin + "/process-user-lfs"
        try sandbox.processFilter(userProcess, word: "user-lfs")
        var programs = HostGitUserPrograms.none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.clean", value: user),
                              HostGitKeyValue(key: "filter.lfs.smudge", value: user),
                              HostGitKeyValue(key: "filter.lfs.process", value: userProcess),
                              HostGitKeyValue(key: "filter.lfs.required", value: "true")]
        try sandbox.write(repo + "/data.bin", "content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs)
        #expect(add.status == 0, "\(add.stderr)")
        #expect(sandbox.markers().contains("user-lfs"))
        #expect(!sandbox.markers().contains("repository-lfs"))
    }

    @Test func noLfsDriverForUserWithoutLfs() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        for name in ["clean", "smudge", "process"] {
            try sandbox.setup(["config", "filter.lfs.\(name)", sandbox.marker("repository-lfs", passStdin: true)], in: repo)
        }
        try sandbox.setup(["config", "filter.lfs.required", "true"], in: repo)
        var programs = HostGitUserPrograms.none
        programs.repositoryDefinesLFS = true
        try sandbox.write(repo + "/data.bin", "raw content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs)
        #expect(add.status == 0, "\(add.stderr)")
        #expect(try sandbox.plain(["cat-file", "-p", ":data.bin"], in: repo).stdout == "raw content\n")
        #expect(sandbox.markers().isEmpty)
    }

    @Test func lfsBareCommandRewrittenToAbsolute() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        // A git-lfs in a folder that is not on PATH, as on a Finder launch (S4).
        let tools = sandbox.root + "/tools"
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        try sandbox.processFilter(tools + "/git-lfs", word: "fake-git-lfs")
        // What `git lfs install` writes; git runs the process filter (clean and smudge only while `process` is unset).
        var programs = HostGitUserPrograms.none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f"),
                              HostGitKeyValue(key: "filter.lfs.smudge", value: "git-lfs smudge -- %f"),
                              HostGitKeyValue(key: "filter.lfs.process", value: "git-lfs filter-process"),
                              HostGitKeyValue(key: "filter.lfs.required", value: "true")]
        try sandbox.write(repo + "/data.bin", "content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs, gitLFSPath: tools + "/git-lfs")
        #expect(add.status == 0, "\(add.stderr)")
        #expect(sandbox.markers().contains("fake-git-lfs"))
        #expect(sandbox.markers().contains("fake-git-lfs-args=filter-process"))
    }

    @Test func lfsCleanSmudgeOnlyUserGetsTheProcessFilter() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        for name in ["clean", "smudge", "process"] {
            try sandbox.setup(["config", "filter.lfs.\(name)", sandbox.marker("repository-lfs", passStdin: true)], in: repo)
        }
        let tools = sandbox.root + "/tools"
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        try sandbox.processFilter(tools + "/git-lfs", word: "fake-git-lfs")
        // A set-up from before git-lfs's process filter: clean, smudge and required, no `process`.
        var programs = HostGitUserPrograms.none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f"),
                              HostGitKeyValue(key: "filter.lfs.smudge", value: "git-lfs smudge -- %f"),
                              HostGitKeyValue(key: "filter.lfs.required", value: "true")]
        try sandbox.write(repo + "/data.bin", "content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs, gitLFSPath: tools + "/git-lfs")
        #expect(add.status == 0, "\(add.stderr)")
        #expect(sandbox.markers().contains("fake-git-lfs-args=filter-process"))
        #expect(!sandbox.markers().contains("repository-lfs"))
    }

    @Test func customLfsFilterWithoutProcessIsNotRunAndNeverTheRepositorys() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        for name in ["clean", "smudge", "process"] {
            try sandbox.setup(["config", "filter.lfs.\(name)", sandbox.marker("repository-lfs", passStdin: true)], in: repo)
        }
        try sandbox.setup(["config", "filter.lfs.required", "true"], in: repo)
        let tools = sandbox.root + "/tools"
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        try sandbox.processFilter(tools + "/git-lfs", word: "fake-git-lfs")
        // A filter named `lfs` that is not git-lfs and has no `process`: its `process` is pinned empty, so git runs
        // neither its clean command nor the repository's process, and a required filter stops the staging.
        let custom = try sandbox.marker("user-custom-lfs", passStdin: true)
        var programs = HostGitUserPrograms.none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.clean", value: custom),
                              HostGitKeyValue(key: "filter.lfs.smudge", value: custom),
                              HostGitKeyValue(key: "filter.lfs.required", value: "true")]
        try sandbox.write(repo + "/data.bin", "content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs, gitLFSPath: tools + "/git-lfs")
        #expect(add.status != 0)
        #expect(add.stderr.contains("clean filter 'lfs' failed"), "\(add.stderr)")
        #expect(sandbox.markers().isEmpty)
    }

    // MARK: Submodules (3.6.1's survey, H3-D31)

    // Review 1, SF5 (G): this test used `checkout -q -b other` and no `ignore = none`, so it passed with MF3 open and without
    // the status flag (pin a17 alone kept the submodule out). Now `.gitmodules` says `ignore = none` (which beats a17), the
    // checkout switches to an existing branch without `-q`, and a plain-git control shows the child starting. Protects
    // `--ignore-submodules=dirty` for `status`/`diff` and `--quiet` for `checkout` in `verbFlags`.
    @Test func submoduleChildGitNotSpawned() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.setup(["config", "submodule.recurse", "true"], in: superproject)
        try sandbox.setup(["config", "-f", ".gitmodules", "submodule.sub.ignore", "none"], in: superproject)
        try sandbox.setup(["commit", "-q", "-am", "ignore none"], in: superproject)
        try sandbox.setup(["branch", "other"], in: superproject)
        try sandbox.setup(["config", "core.fsmonitor", sandbox.marker("submodule-fsmonitor")], in: submodule)
        try sandbox.installHook("post-checkout", in: submodule, word: "submodule-post-checkout")
        try sandbox.write(submodule + "/s.txt", "dirty\n")
        sandbox.clearMarkers()

        let trace = sandbox.root + "/trace.txt"
        for call in [["status", "--porcelain"], ["diff", "HEAD", "--"], ["checkout", "other"], ["checkout", "main"]] {
            let result = try sandbox.hardened(call, in: superproject, caller: ["GIT_TRACE": trace])
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")
        #expect(!sandbox.traced(trace).contains("cd sub"), "a child git ran in the submodule")

        // Control: plain git starts a git in the submodule for a status and for a branch switch.
        for call in [["status", "--porcelain"], ["checkout", "other"]] {
            let plainTrace = sandbox.root + "/plain-\(call[0]).txt"
            try sandbox.plain(call, in: superproject, environment: ["GIT_TRACE": plainTrace])
            #expect(sandbox.traced(plainTrace).contains("cd sub"), "\(call) did not reproduce on git \(sandbox.versionText)")
        }
    }

    // Review 1, MF3 and test 4: after a branch switch or a detach, git lists the local changes, which with `ignore = none`
    // in `.gitmodules` starts `git status` inside the populated submodule under its own config (its clean filter ran, V on
    // 2.47.3). Every switching form the app issues (`checkout <branch>`, `checkout --detach`, `switch`) and the path form
    // start no git there and run no filter through the rule. Protects the `checkout`/`switch` case of `verbFlags`.
    @Test func branchSwitchStartsNoStatusInsideTheSubmodule() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let submodule = superproject + "/sub"

        // Control: plain `checkout other` runs the submodule's filter.
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        try sandbox.plain(["checkout", "other"], in: superproject)
        #expect(sandbox.markers().contains("submodule-clean"), "the fixture no longer reproduces MF3")
        try sandbox.setup(["checkout", "-q", "main"], in: superproject)

        let calls: [[String]] = [
            ["checkout", "other"], ["checkout", "main"], ["switch", "other"], ["switch", "main"],
            ["checkout", "--detach", "HEAD"], ["checkout", "main"], ["checkout", "other", "--", "b.txt"],
        ]
        for (number, call) in calls.enumerated() {
            try sandbox.touch(submodule + "/s.txt")
            sandbox.clearMarkers()
            let trace = sandbox.root + "/trace-\(number).txt"
            let result = try sandbox.hardened(call, in: superproject, caller: ["GIT_TRACE": trace])
            #expect(result.status == 0, "\(call): \(result.stderr)")
            #expect(sandbox.markers().isEmpty, "\(call): \(sandbox.markers())")
            #expect(!sandbox.traced(trace).contains("cd sub"), "\(call) started a git inside the submodule")
        }
        #expect(try sandbox.plain(["rev-parse", "--abbrev-ref", "HEAD"], in: superproject).trimmed == "main")
    }

    @Test func submoduleInlineDiffChildNeverRuns() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.setup(["config", "diff.submodule", "diff"], in: superproject)
        try sandbox.setup(["config", "diff.evil.command", sandbox.marker("submodule-diff")], in: submodule)
        try sandbox.write(submodule + "/.gitattributes", "* diff=evil\n")
        try sandbox.setup(["add", ".gitattributes"], in: submodule)
        try sandbox.setup(["commit", "-q", "-m", "attributes"], in: submodule)
        sandbox.clearMarkers()

        let result = try sandbox.hardened(["diff", "HEAD", "--"], in: superproject)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(result.stdout.contains("Subproject commit"))
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")

        // Control: the inline diff's child git runs the submodule's own diff program.
        try sandbox.plain(["diff", "HEAD", "--"], in: superproject)
        #expect(sandbox.markers().contains("submodule-diff"))
    }

    @Test func submoduleSummaryChildNotStarted() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithSubmodule()
        try sandbox.setup(["config", "status.submoduleSummary", "true"], in: superproject)
        let trace = sandbox.root + "/trace.txt"

        let result = try sandbox.hardened(["commit", "-m", "nothing"], in: superproject, caller: ["GIT_TRACE": trace])
        #expect(result.status == 1, "\(result.stdout) \(result.stderr)")   // nothing to commit
        let traced = (try? String(contentsOfFile: trace, encoding: .utf8)) ?? ""
        #expect(!traced.contains("submodule summary"))

        // Control: long-format status starts the summary child.
        let plainTrace = sandbox.root + "/plain-trace.txt"
        try sandbox.plain(["commit", "-m", "nothing"], in: superproject, environment: ["GIT_TRACE": plainTrace])
        let plainTraced = (try? String(contentsOfFile: plainTrace, encoding: .utf8)) ?? ""
        #expect(plainTraced.contains("submodule summary"))
    }

    @Test func nothingToCommitSubmoduleFilterPinned() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.write(submodule + "/.gitattributes", "*.txt filter=evil\n")
        try sandbox.setup(["add", ".gitattributes"], in: submodule)
        try sandbox.setup(["commit", "-q", "-m", "attributes"], in: submodule)
        try sandbox.setup(["add", "sub"], in: superproject)
        try sandbox.setup(["commit", "-q", "-m", "bump"], in: superproject)
        try sandbox.setup(["config", "filter.evil.clean", sandbox.marker("submodule-clean", passStdin: true)], in: submodule)

        // A touched file: same content, new stat data, so a status inside the submodule runs its clean filter.
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        let pinned = try sandbox.hardened(["commit", "-m", "nothing"], in: superproject)
        #expect(pinned.status == 1, "\(pinned.stdout) \(pinned.stderr)")
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")

        // Chain 23: a per-name `ignore=none` beats pin a17. Recorded, so a git change that closes it is noticed; the
        // runner's `--allow-empty` after its pre-check (part R2) is what closes it in the app.
        try sandbox.setup(["config", "submodule.sub.ignore", "none"], in: superproject)
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        _ = try sandbox.hardened(["commit", "-m", "nothing"], in: superproject)
        #expect(sandbox.markers().contains("submodule-clean"), "chain 23 no longer reproduces on git \(sandbox.versionText)")
    }

    // Review 1, SF5 (G): the per-name key used to sit in the repository's config, which the profile never carries, and the
    // fetch brought no submodule commit, so neither the flag nor a10 was exercised. Now the key is in the work tree's
    // `.gitmodules` (which git reads and the profile cannot remove), the remote has a new submodule commit, and the
    // submodule's own `remote.origin.uploadpack` is a marker (the submodule child reads only its own config: a fetch
    // through it would run that program). Each line is shown alone: the hardened command, then the same command without
    // `--no-recurse-submodules` (a10 alone, N6), then without a10's `-c` (the flag alone); with neither, and in plain git,
    // the fetch recurses and the program runs. Protects the flag in `verbFlags` and a10 in `fixedPairs`.
    @Test func fetchDoesNotRecurseDespitePerSubmoduleKey() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        let origin = sandbox.root + "/sub-origin"
        let remote = sandbox.root + "/superproject-remote.git"
        let pusher = sandbox.root + "/pusher"
        try sandbox.setup(["clone", "-q", "--bare", superproject, remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: superproject)
        try sandbox.setup(["config", "-f", ".gitmodules", "submodule.sub.fetchRecurseSubmodules", "true"], in: superproject)
        // A new submodule commit, recorded in a new superproject commit on the remote.
        try sandbox.write(origin + "/t.txt", "t\n")
        try sandbox.setup(["add", "t.txt"], in: origin)
        try sandbox.setup(["commit", "-q", "-m", "t"], in: origin)
        try sandbox.setup(["clone", "-q", remote, pusher], in: sandbox.root)
        try sandbox.setup(["-c", "protocol.file.allow=always", "submodule", "--quiet", "update", "--init"], in: pusher)
        try sandbox.setup(["fetch", "-q", "origin"], in: pusher + "/sub")
        try sandbox.setup(["checkout", "-q", "origin/main"], in: pusher + "/sub")
        try sandbox.setup(["commit", "-q", "-am", "bump"], in: pusher)
        try sandbox.setup(["push", "-q", "origin", "HEAD:refs/heads/main"], in: pusher)
        try sandbox.setup(["config", "remote.origin.uploadpack", sandbox.marker("submodule-upload-pack", exitCode: 1)],
                          in: submodule)

        let hardened = try sandbox.prepared(["fetch", "origin"], in: superproject, policy: .allowingLocalClone)
        #expect(hardened.arguments.contains("--no-recurse-submodules"))
        #expect(hardened.arguments.contains("fetch.recurseSubmodules=false"))
        let withoutFlag = HostGitPreparedCommand(
            executablePath: hardened.executablePath,
            arguments: hardened.arguments.filter { $0 != "--no-recurse-submodules" }, environment: hardened.environment)
        // a10's two fetch-relevant pins: `fetch.recurseSubmodules=false` and `submodule.recurse=false` (fetch reads the
        // latter as a fallback for the former).
        let a10 = ["fetch.recurseSubmodules=false", "submodule.recurse=false"]
        let withoutPin = HostGitPreparedCommand(
            executablePath: hardened.executablePath, arguments: removingPins(a10, from: hardened.arguments),
            environment: hardened.environment)
        let neither = HostGitPreparedCommand(
            executablePath: hardened.executablePath, arguments: removingPins(a10, from: withoutFlag.arguments),
            environment: hardened.environment)

        for (name, command) in [("hardened", hardened), ("a10 alone", withoutFlag), ("flag alone", withoutPin)] {
            try sandbox.setup(["update-ref", "-d", "refs/remotes/origin/main"], in: superproject)
            sandbox.clearMarkers()
            let trace = sandbox.root + "/trace-\(name).txt"
            var traced = command.environment
            traced["GIT_TRACE"] = trace
            let fetch = try sandbox.spawn(
                HostGitPreparedCommand(executablePath: command.executablePath, arguments: command.arguments,
                                       environment: traced), in: superproject)
            #expect(fetch.status == 0, "\(name): \(fetch.stderr)")
            #expect(sandbox.markers().isEmpty, "\(name): \(sandbox.markers())")
            #expect(!sandbox.traced(trace).contains("cd sub"), "\(name): the fetch recursed into the submodule")
        }

        // Control: with neither line the fetch recurses into the submodule and its own upload-pack runs.
        try sandbox.setup(["update-ref", "-d", "refs/remotes/origin/main"], in: superproject)
        sandbox.clearMarkers()
        _ = try sandbox.spawn(neither, in: superproject)
        #expect(sandbox.markers().contains("submodule-upload-pack"), "git \(sandbox.versionText) did not recurse")
    }

    // MARK: Submodules: the status children of review 5's M1 (h3-c-fix-2)

    // `stash apply` and `stash pop` end with a long-format status, which enters the submodule (`ignore = none` beats pin
    // a17) and runs its own filter; `--quiet` after the sub-command stops it. Protects `subcommandFlags` and its splice.
    @Test func stashApplyAndPopStartNoStatusInsideTheSubmodule() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.write(superproject + "/a.txt", "two\n")
        try sandbox.setup(["stash", "push", "-q", "-m", "set aside"], in: superproject)
        let stash = try sandbox.setup(["rev-parse", "stash@{0}"], in: superproject).trimmed

        // Control: plain `stash apply` runs the submodule's filter, so the fixture reproduces review 5's M1.
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        try sandbox.plain(["stash", "apply", stash], in: superproject)
        #expect(sandbox.markers().contains("submodule-clean"), "the fixture no longer reproduces M1")

        for call in [["stash", "apply", stash], ["stash", "pop"]] {
            try sandbox.setup(["reset", "-q", "--hard"], in: superproject)
            try sandbox.touch(submodule + "/s.txt")
            sandbox.clearMarkers()
            let trace = sandbox.root + "/trace-\(call[1]).txt"
            let result = try sandbox.hardened(call, in: superproject, caller: ["GIT_TRACE": trace])
            #expect(result.status == 0, "\(call): \(result.stderr)")
            #expect(sandbox.markers().isEmpty, "\(call): \(sandbox.markers())")
            #expect(!sandbox.traced(trace).contains("cd sub"), "\(call) started a git inside the submodule")
            #expect(try sandbox.plain(["diff", "--quiet", "--", "a.txt"], in: superproject).status == 1, "\(call) applied")
        }
    }

    // `rebase.autostash` (here from the repository's config and from `-c`, so the flag does not lean on the key being
    // left out of the profile) makes a rebase on a dirty tree run `stash create` and `stash apply`, which run the
    // submodule's filter. Protects the `rebase` case of `verbFlags`.
    @Test func rebaseNeverAutostashes() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.setup(["config", "rebase.autostash", "true"], in: superproject)
        try sandbox.write(superproject + "/a.txt", "dirty\n")
        let call = ["-c", "rebase.autostash=true", "rebase", "other"]

        let trace = sandbox.root + "/trace.txt"
        let result = try sandbox.hardened(call, in: superproject, caller: ["GIT_TRACE": trace])
        #expect(result.status != 0, "a dirty tree is refused without the autostash")
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")
        #expect(!sandbox.traced(trace).contains("stash create"))
        #expect(try String(contentsOfFile: superproject + "/a.txt", encoding: .utf8) == "dirty\n")

        // Control: plain git autostashes and the submodule's filter runs.
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        let plain = try sandbox.plain(call, in: superproject)
        #expect(plain.status == 0, "\(plain.stderr)")
        #expect(sandbox.markers().contains("submodule-clean"))
    }

    // Second line: `merge.autostash` adds a `stash create autostash` and a `stash apply`; `--no-autostash` removes both.
    // (The merge's own `stash create` stays: see `nonFastForwardMergeRunsAStatusInsideAPopulatedSubmodule`.) Protects
    // the `merge` case of `verbFlags`.
    @Test func mergeNeverAutostashes() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        try sandbox.setup(["config", "merge.autostash", "true"], in: superproject)
        try sandbox.write(superproject + "/a.txt", "dirty\n")

        let trace = sandbox.root + "/trace.txt"
        let result = try sandbox.hardened(["merge", "--no-edit", "other"], in: superproject, caller: ["GIT_TRACE": trace])
        #expect(result.status == 0, "\(result.stderr)")
        #expect(!sandbox.traced(trace).contains("stash create autostash"))
        #expect(!sandbox.traced(trace).contains("stash apply"))

        // Control: plain git creates and applies the autostash.
        try sandbox.setup(["reset", "-q", "--hard", "HEAD~1"], in: superproject)
        try sandbox.write(superproject + "/a.txt", "dirty\n")
        let plainTrace = sandbox.root + "/plain-trace.txt"
        try sandbox.plain(["merge", "--no-edit", "other"], in: superproject, environment: ["GIT_TRACE": plainTrace])
        #expect(sandbox.traced(plainTrace).contains("stash create autostash"))
    }

    // Statements of fact about git that the gates in other files (the runner's, the index guard's) rely on: no flag or pin
    // of this file stops them (h3-c-fix-2, section A). If one of these starts failing, git changed: re-check those gates.

    // F1: before any real merge git runs `stash create` (`save_state`, builtin/merge.c), which runs a status inside the
    // populated submodule; `--no-autostash` does not stop it.
    @Test func nonFastForwardMergeRunsAStatusInsideAPopulatedSubmodule() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let trace = sandbox.root + "/trace.txt"
        let result = try sandbox.hardened(["merge", "--no-edit", "other"], in: superproject, caller: ["GIT_TRACE": trace])
        #expect(result.status == 0, "\(result.stderr)")
        #expect(sandbox.traced(trace).contains("--no-autostash"))
        #expect(sandbox.markers().contains("submodule-clean"), "git \(sandbox.versionText) no longer enters the submodule")
    }

    // F2: a whole-tree `add` diffs every unchanged gitlink with `override_submodule_config`, so `ignore` settings and pins
    // do not apply, and starts a status inside the populated submodule.
    @Test func wholeTreeAddRunsAStatusInsideAPopulatedSubmodule() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let result = try sandbox.hardened(["-c", "submodule.sub.ignore=all", "add", "-A"], in: superproject)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(sandbox.markers().contains("submodule-clean"), "git \(sandbox.versionText) no longer enters the submodule")
    }

    // F3: `rm` of a gitlink path without `-f` checks the submodule is clean with a status inside it.
    @Test func removingAGitlinkRunsAStatusInsideThePopulatedSubmodule() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let result = try sandbox.hardened(["rm", "-q", "--cached", "--ignore-unmatch", "--", "sub"], in: superproject)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(sandbox.markers().contains("submodule-clean"), "git \(sandbox.versionText) no longer enters the submodule")
    }

    // MARK: The index's threads and the environment (h3-c-fix-2, items 2 and 3)

    // Review 4, SF1: above one thread git reads the index at the offsets of its own `IEOT` extension. A 30,000-entry index
    // whose first offset is moved past its first entry (trailer zeroed, so git checks no hash) reads differently when
    // threaded. With `index.threads=4` in the repository's config and `GIT_TEST_INDEX_THREADS=4` from the caller and the
    // inherited environment, the rule still reads it sequentially. Protects a18 and the removal of `GIT_TEST_*`.
    @Test func indexReadSequentiallyWhateverTheRepositoryOrEnvironmentSay() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let blob = try sandbox.setup(["hash-object", "-w", "--stdin"], in: repo).trimmed
        func padded(_ number: Int, _ width: Int) -> String {
            let digits = String(number)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        let lines = (0..<30_000).map { "100644 \(blob)\td\(padded($0 / 300, 3))/f\(padded($0, 5))" }
        try sandbox.setup(["rm", "-q", "--cached", "a.txt"], in: repo)
        let write = try sandbox.plain(
            ["-c", "index.threads=4", "-c", "index.recordOffsetTable=true", "-c", "index.recordEndOfIndexEntries=true",
             "update-index", "--index-info"], in: repo, stdin: lines.joined(separator: "\n") + "\n")
        #expect(write.status == 0, "\(write.stderr)")
        let indexPath = repo + "/.git/index"
        var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: indexPath)))
        let signature = Array("IEOT".utf8)
        let name = "indexReadSequentiallyWhateverTheRepositoryOrEnvironmentSay"
        guard let at = stride(from: bytes.count - 4, through: 12, by: -1)
            .first(where: { Array(bytes[$0..<$0 + 4]) == signature })
        else {
            print("\(name): skipped, git \(sandbox.versionText) wrote no IEOT")
            return
        }
        func word(_ offset: Int) -> UInt32 { bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func setWord(_ offset: Int, _ value: UInt32) {
            for index in 0..<4 { bytes[offset + index] = UInt8((value >> (24 - 8 * UInt32(index))) & 0xff) }
        }
        // `IEOT`, size, version, then (offset, count) per block: the first entry is 62 bytes + "d000/f00000", padded to 80.
        setWord(at + 12, word(at + 12) + 80)
        setWord(at + 16, word(at + 16) - 1)
        for index in (bytes.count - 20)..<bytes.count { bytes[index] = 0 }
        try Data(bytes).write(to: URL(fileURLWithPath: indexPath))
        try sandbox.setup(["config", "index.threads", "4"], in: repo)

        // Control: plain git reads it threaded and goes wrong (a skipped entry, or a crash).
        let control = try sandbox.plain(["ls-files"], in: repo)
        let controlLines = control.stdout.split(separator: "\n")
        guard control.status != 0 || controlLines.first != "d000/f00000" || controlLines.count != 30_000 else {
            print("\(name): skipped, git \(sandbox.versionText) read it sequentially")
            return
        }

        let threads = ["GIT_TEST_INDEX_THREADS": "4"]
        let result = try sandbox.hardened(["ls-files"], in: repo, caller: threads, inherited: threads)
        let listed = result.stdout.split(separator: "\n")
        #expect(result.status == 0, "\(result.stderr)")
        #expect(listed.count == 30_000)
        #expect(listed.first == "d000/f00000")
    }

    // h3-b-fix-2 item 2: a caller's `GIT_ALTERNATE_OBJECT_DIRECTORIES` would let git read another repository's objects.
    // Protects `GIT_ALTERNATE_OBJECT_DIRECTORIES` in `absentKeys`.
    @Test func callersAlternateObjectDirectoriesNeverReachGit() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let other = try sandbox.repository("other")
        try sandbox.write(other + "/secret.txt", "VALUE-MARKER-1\n")
        try sandbox.setup(["add", "secret.txt"], in: other)
        try sandbox.setup(["commit", "-q", "-m", "secret"], in: other)
        let commit = try sandbox.setup(["rev-parse", "HEAD"], in: other).trimmed
        let alternates = ["GIT_ALTERNATE_OBJECT_DIRECTORIES": other + "/.git/objects"]

        let result = try sandbox.hardened(["cat-file", "-e", commit], in: repo, caller: alternates)
        #expect(result.status != 0, "another repository's commit was readable")
        // Control: plain git with the variable reads it.
        #expect(try sandbox.plain(["cat-file", "-e", commit], in: repo, environment: alternates).status == 0)
    }

    // An inherited pathspec switch beside the landing's `GIT_LITERAL_PATHSPECS` makes git die; with the inherited one
    // removed, the literal pathspec names exactly the file called `a*`. Protects the pathspec names in
    // `deniedInheritedKeys`.
    @Test func inheritedPathspecSwitchesNeverChangeTheAppsPathspecs() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(repo + "/a*", "star\n")
        try sandbox.write(repo + "/ab", "ab\n")
        try sandbox.setup(["add", "-A"], in: repo)
        let literal = ["GIT_LITERAL_PATHSPECS": "1"]
        for name in ["GIT_GLOB_PATHSPECS", "GIT_ICASE_PATHSPECS"] {
            let result = try sandbox.hardened(["ls-files", "--", "a*"], in: repo, caller: literal, inherited: [name: "1"])
            #expect(result.status == 0, "\(name): \(result.stderr)")
            #expect(result.stdout == "a*\n", "\(name): \(result.stdout)")
            // Control: plain git with both dies.
            let both = literal.merging([name: "1"]) { _, new in new }
            #expect(try sandbox.plain(["ls-files", "--", "a*"], in: repo, environment: both).status != 0)
        }
    }

    @Test func aliasFallbackNeverRuns() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.setup(["config", "alias.credential-x", "!" + sandbox.marker("alias-credential")], in: repo)
        try sandbox.setup(["config", "alias.lfs", "!" + sandbox.marker("alias-lfs")], in: repo)
        var programs = HostGitUserPrograms.none
        programs.credentialHelpers = [HostGitKeyValue(key: "credential.helper", value: "x")]
        sandbox.clearMarkers()

        // `git credential-x` does not exist, so git would fall back to the repository's alias; the empty pin fails it.
        _ = try sandbox.hardened(["credential", "fill"], in: repo, programs: programs,
                                 stdin: "protocol=https\nhost=example.invalid\n\n")
        _ = try sandbox.hardened(["lfs", "version"], in: repo)
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")

        // Control: without the pins the alias runs.
        try sandbox.plain(["-c", "credential.helper=", "-c", "credential.helper=x", "credential", "fill"], in: repo,
                          stdin: "protocol=https\nhost=example.invalid\n\n")
        #expect(sandbox.markers().contains("alias-credential"))
    }

    // MARK: Classes (H3-D43)

    @Test func mergeTreeIsHookFiring() {
        #expect(HostGitHardening.verbClass(of: ["merge-tree", "--write-tree", "main", "topic"]) == .hookFiring)
        #expect(HostGitHardening.verbClass(of: ["merge-tree", "base", "a", "b"]) == .hookFiring)
        #expect(HostGitHardening.profileKind(of: ["merge-tree", "--write-tree", "a", "b"], hasLocation: true) == .appOwned)
    }

    @Test func readVerbWithTextconvIsHookFiring() {
        #expect(HostGitHardening.verbClass(of: ["cat-file", "--textconv", "HEAD:a.txt"]) == .hookFiring)
        #expect(HostGitHardening.verbClass(of: ["cat-file", "--filters", "HEAD:a.txt"]) == .hookFiring)
        #expect(HostGitHardening.verbClass(of: ["diff", "--ext-diff", "HEAD"]) == .hookFiring)
        #expect(HostGitHardening.verbClass(of: ["log", "-p", "--textconv"]) == .hookFiring)
        #expect(HostGitHardening.verbClass(of: ["cat-file", "-p", "HEAD:a.txt"]) == .read)
        // After `--` it is a path, not the flag.
        #expect(HostGitHardening.verbClass(of: ["diff", "HEAD", "--", "--textconv"]) == .read)
    }

    // MARK: The object store (3.6.4, H3-D80)

    @Test func objectStorageExtensionIgnored() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let elsewhere = sandbox.root + "/elsewhere-objects"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try sandbox.setup(["config", "core.repositoryformatversion", "1"], in: repo)
        try sandbox.setup(["config", "extensions.objectStorage", elsewhere], in: repo)
        let probe = try sandbox.plain(["status", "--porcelain"], in: repo)
        guard probe.status == 0 else {
            print("objectStorageExtensionIgnored: skipped, git \(sandbox.versionText) does not know extensions.objectStorage")
            return
        }
        try sandbox.write(repo + "/new.txt", "an object of its own\n")
        let hash = try sandbox.hardened(["hash-object", "-w", "new.txt"], in: repo)
        #expect(hash.status == 0, "\(hash.stderr)")
        let id = hash.trimmed
        #expect(id.count >= 40)
        let loose = "\(repo)/.git/objects/\(id.prefix(2))/\(id.dropFirst(2))"
        #expect(FileManager.default.fileExists(atPath: loose))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: elsewhere)) ?? []).isEmpty)
    }

    // MARK: e7 (3.6.6)

    @Test func exemptLocationKeepsLocalSshCommand() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.setup(["config", "core.sshCommand", sandbox.marker("local-ssh", exitCode: 1)], in: repo)
        try sandbox.setup(["remote", "add", "origin", "ssh://git@example.invalid/project.git"], in: repo)
        var programs = HostGitUserPrograms.none
        programs.sshCommand = try sandbox.marker("global-ssh", exitCode: 1)
        sandbox.clearMarkers()

        _ = try sandbox.hardened(["fetch", "origin"], in: repo, programs: programs, exempt: true)
        #expect(sandbox.markers().contains("local-ssh"))
        #expect(!sandbox.markers().contains("global-ssh"))

        sandbox.clearMarkers()
        _ = try sandbox.hardened(["fetch", "origin"], in: repo, programs: programs)
        #expect(sandbox.markers().contains("global-ssh"))
        #expect(!sandbox.markers().contains("local-ssh"))
    }

    @Test func exemptLocationKeepsLocalCredentialHelper() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.setup(["config", "credential.helper", sandbox.helper("local-helper", username: "local")], in: repo)
        let globalHelper = try sandbox.helper("global-helper", username: "global")
        var programs = HostGitUserPrograms.none
        programs.credentialHelpers = [HostGitKeyValue(key: "credential.helper", value: globalHelper)]
        let input = "protocol=https\nhost=example.invalid\n\n"
        sandbox.clearMarkers()

        let exempt = try sandbox.hardened(["credential", "fill"], in: repo, programs: programs, exempt: true, stdin: input)
        #expect(exempt.status == 0, "\(exempt.stderr)")
        #expect(exempt.stdout.contains("username=local"))
        #expect(sandbox.markers() == ["local-helper"])

        sandbox.clearMarkers()
        let normal = try sandbox.hardened(["credential", "fill"], in: repo, programs: programs, stdin: input)
        #expect(normal.status == 0, "\(normal.stderr)")
        #expect(normal.stdout.contains("username=global"))
        #expect(sandbox.markers() == ["global-helper"])
    }

    @Test func exemptLocationKeepsLocalSigning() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(sandbox.root + "/signing-key.pub", "ssh-ed25519 VALUE-MARKER-1 tests\n")
        for (key, value) in [("commit.gpgsign", "true"), ("gpg.format", "ssh"),
                             ("user.signingkey", sandbox.root + "/signing-key.pub")] {
            try sandbox.setup(["config", key, value], in: repo)
        }
        try sandbox.setup(["config", "gpg.ssh.program", sandbox.marker("local-ssh-sign", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        // Exempt: the repository's own signing program is used (it fails here, as the marker signs nothing).
        let exempt = try sandbox.hardened(["commit", "-q", "--allow-empty", "-m", "exempt"], in: repo, exempt: true)
        #expect(exempt.status != 0)
        #expect(sandbox.markers().contains("local-ssh-sign"))

        sandbox.clearMarkers()
        let normal = try sandbox.hardened(["commit", "-q", "--allow-empty", "-m", "normal"], in: repo)
        #expect(normal.status == 0, "\(normal.stderr)")
        #expect(sandbox.markers().isEmpty)
        #expect(!(try sandbox.plain(["cat-file", "commit", "HEAD"], in: repo).stdout.contains("gpgsig")))
    }
}

// MARK: - Helpers (private to this file)

/// `arguments` without the `-c <pin>` pairs whose value is one of `pins`.
private func removingPins(_ pins: [String], from arguments: [String]) -> [String] {
    var result: [String] = []
    var index = 0
    while index < arguments.count {
        if arguments[index] == "-c", index + 1 < arguments.count, pins.contains(arguments[index + 1]) {
            index += 2
            continue
        }
        result.append(arguments[index])
        index += 1
    }
    return result
}

private struct GitOutput {
    let status: Int32
    let stdout: String
    let stderr: String

    var trimmed: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum GitSandboxError: Error, CustomStringConvertible {
    case noGit
    case setupFailed([String], String)

    var description: String {
        switch self {
        case .noGit: return "no git found on PATH"
        case .setupFailed(let arguments, let stderr): return "git \(arguments.joined(separator: " ")) failed: \(stderr)"
        }
    }
}

/// A throwaway directory with a git, marker programs that append a word to `markers.log`, and a fake `HOME`.
private struct GitSandbox {
    let root: String
    let git: HostGitExecutable
    let processPath: String
    let trust: HostGitTrustSnapshot

    var home: String { root + "/home" }
    var bin: String { root + "/bin" }
    var markerLog: String { root + "/markers.log" }
    var emptyGlobal: String { root + "/empty-global" }
    var versionText: String { git.version?.description ?? "unknown" }

    static func make() async throws -> GitSandbox {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-behaviour-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = canonical(base.path)
        for folder in ["home", "bin", "io"] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: root + "/home/.gitconfig", contents: Data())
        FileManager.default.createFile(atPath: root + "/empty-global", contents: Data())
        let processPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let searchPath = HostGitExecutables.filteredSearchPath(processPath, trust: trust)
        guard let git = await HostGitExecutables.git(searchPath: searchPath, trust: trust) else {
            try? FileManager.default.removeItem(atPath: root)
            throw GitSandboxError.noGit
        }
        return GitSandbox(root: root, git: git, processPath: processPath, trust: trust)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Files and markers

    func write(_ path: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
    }

    func script(_ path: String, _ contents: String) throws {
        try write(path, contents)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// New stat data for an unchanged file, different at every call.
    func touch(_ path: String) throws {
        let date = Date().addingTimeInterval(-Double.random(in: 10_000...10_000_000))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    /// A program that appends `word` to the marker log, copies its input to its output when `passStdin` (a filter), and
    /// exits with `exitCode`.
    @discardableResult
    func marker(_ word: String, exitCode: Int = 0, passStdin: Bool = false) throws -> String {
        let path = bin + "/marker-" + word
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\n" + (passStdin ? "cat\n" : "") + "exit \(exitCode)\n")
        return path
    }

    /// A long-running filter program (`filter.<d>.process`) at `path` for ONE `clean` request: appends `word` and
    /// `<word>-args=<its arguments>` to the marker log, writes git's handshake, its capabilities and a successful empty
    /// result in advance (pkt-lines; git reads each answer after its own request), then reads its input to the end. It
    /// parses nothing, so it serves a single staged file.
    func processFilter(_ path: String, word: String) throws {
        let packets = ["0016git-filter-server\\n000eversion=2\\n0000",
                       "0015capability=clean\\n0016capability=smudge\\n0000",
                       "0013status=success\\n0000", "0000", "0000"]
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\necho \"\(word)-args=$*\" >> '\(markerLog)'\n"
            + "printf '%b' " + packets.map { "'\($0)'" }.joined(separator: " ") + "\nexec cat >/dev/null\n")
    }

    /// A credential helper that appends `word` to the marker log and answers `get` with `username`.
    func helper(_ word: String, username: String) throws -> String {
        let path = bin + "/helper-" + word
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\nif [ \"$1\" = get ]; then\n"
            + "  echo username=\(username)\n  echo password=VALUE-MARKER-1\nfi\nexit 0\n")
        return path
    }

    func markers() -> [String] {
        guard let text = try? String(contentsOfFile: markerLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func clearMarkers() {
        try? FileManager.default.removeItem(atPath: markerLog)
    }

    func installHook(_ event: String, in repo: String, word: String? = nil) throws {
        let hooks = try setup(["rev-parse", "--path-format=absolute", "--git-path", "hooks"], in: repo).trimmed
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        try script(hooks + "/" + event, "#!/bin/sh\necho \(word ?? event) >> '\(markerLog)'\nexit 0\n")
    }

    // MARK: Repositories

    /// `<root>/<name>` with one commit on `main`.
    func repository(_ name: String = "repo") throws -> String {
        let repo = root + "/" + name
        try setup(["init", "-q", "-b", "main", repo], in: root)
        try write(repo + "/a.txt", "one\n")
        try setup(["add", "a.txt"], in: repo)
        try setup(["commit", "-q", "-m", "one"], in: repo)
        return repo
    }

    /// A repository whose committed `.gitattributes` gives `*.bin` to the `lfs` filter.
    func lfsRepository() throws -> String {
        let repo = try repository()
        try write(repo + "/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        try setup(["add", ".gitattributes"], in: repo)
        try setup(["commit", "-q", "-m", "lfs"], in: repo)
        return repo
    }

    /// `<root>/superproject` with the submodule `sub` (a clone of `<root>/sub-origin`), committed.
    func superprojectWithSubmodule() throws -> String {
        let origin = try repository("sub-origin")
        try write(origin + "/s.txt", "s\n")
        try setup(["add", "s.txt"], in: origin)
        try setup(["commit", "-q", "-m", "s"], in: origin)
        let superproject = try repository("superproject")
        try setup(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", origin, "sub"], in: superproject)
        try setup(["commit", "-q", "-m", "submodule"], in: superproject)
        return superproject
    }

    /// Review 5's fixture (`exp12.sh`): `superprojectWithSubmodule()` whose submodule `sub` is populated, says
    /// `ignore = none` in the committed `.gitmodules`, assigns `*.txt` to the filter `evil` in its own committed
    /// `.gitattributes`, and defines `filter.evil.clean` (marker `submodule-clean`) in ITS OWN config; a branch `other` one
    /// commit apart from `main`, which has one more; `sub/s.txt` stat-dirty; no markers.
    func superprojectWithFilteredSubmodule() throws -> String {
        let superproject = try superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        try write(submodule + "/.gitattributes", "*.txt filter=evil\n")
        try setup(["add", ".gitattributes"], in: submodule)
        try setup(["commit", "-q", "-m", "attributes"], in: submodule)
        try setup(["config", "-f", ".gitmodules", "submodule.sub.ignore", "none"], in: superproject)
        try setup(["add", "sub", ".gitmodules"], in: superproject)
        try setup(["commit", "-q", "-m", "ignore none"], in: superproject)
        try setup(["branch", "other"], in: superproject)
        try setup(["checkout", "-q", "other"], in: superproject)
        try write(superproject + "/b.txt", "b\n")
        try setup(["add", "b.txt"], in: superproject)
        try setup(["commit", "-q", "-m", "other"], in: superproject)
        try setup(["checkout", "-q", "main"], in: superproject)
        try write(superproject + "/c.txt", "c\n")
        try setup(["add", "c.txt"], in: superproject)
        try setup(["commit", "-q", "-m", "c"], in: superproject)
        try setup(["config", "filter.evil.clean", marker("submodule-clean", passStdin: true)], in: submodule)
        try touch(submodule + "/s.txt")
        clearMarkers()
        return superproject
    }

    /// The text of a `GIT_TRACE` file, or "" when git wrote none.
    func traced(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    func location(_ repo: String) -> HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: repo + "/.git", commonDirectory: repo + "/.git", isLinkedWorktree: false)
    }

    // MARK: Running git

    /// The environment of plain (setup and control) runs: the fake `HOME`, no system config.
    private var plainEnvironment: [String: String] {
        [
            "PATH": processPath, "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": home + "/.gitconfig",
            "GIT_AUTHOR_NAME": "Nucleic Tests", "GIT_AUTHOR_EMAIL": "tests@example.invalid",
            "GIT_COMMITTER_NAME": "Nucleic Tests", "GIT_COMMITTER_EMAIL": "tests@example.invalid",
            "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
        ]
    }

    /// Plain git, unhardened; the status is the caller's to check.
    @discardableResult
    func plain(_ arguments: [String], in cwd: String, stdin: String? = nil,
               environment: [String: String] = [:]) throws -> GitOutput {
        try run(git.path, arguments, environment: plainEnvironment.merging(environment) { _, new in new }, cwd: cwd,
                stdin: stdin)
    }

    /// Plain git that must succeed.
    @discardableResult
    func setup(_ arguments: [String], in cwd: String) throws -> GitOutput {
        let result = try plain(arguments, in: cwd)
        guard result.status == 0 else { throw GitSandboxError.setupFailed(arguments, result.stderr) }
        return result
    }

    /// The command `HostGitHardening.prepare` gives for `arguments` in `repo`. A profiled call's `S` is the repository's
    /// own git directory, with an empty global file.
    func prepared(
        _ arguments: [String], in repo: String, programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
        policy: HostGitSpawnPolicy = .standard, gitLFSPath: String? = nil, exempt: Bool = false,
        inherited extra: [String: String] = [:]
    ) throws -> HostGitPreparedCommand {
        let place = location(repo)
        let kind = HostGitHardening.profileKind(of: arguments, hasLocation: true)
        let read = kind == .appOwned
            ? HostGitReadLocation(commonDirectory: place.commonDirectory, globalConfigPath: emptyGlobal,
                                  requiredFilters: [], isPartialClone: false, partialCloneFetchMatchesPlainGit: true,
                                  stagingUnavailable: nil)
            : nil
        var inherited = plainEnvironment.merging(extra) { _, new in new }
        inherited["GIT_CONFIG_NOSYSTEM"] = nil
        let request = HostGitSpawnRequest(
            executable: git, isGit: true, arguments: arguments, callerEnvironment: caller,
            inheritedEnvironment: inherited, cwd: repo, location: place, profileKind: kind, readLocation: read,
            noLocationGlobalConfigPath: emptyGlobal, userPrograms: programs, gitLFSPath: gitLFSPath, policy: policy,
            trust: trust, extraPins: [], keepsRepositoryPrograms: exempt)
        return try HostGitHardening.prepare(request).get()
    }

    /// A prepared command (possibly altered by the test), spawned as `hardened` spawns one.
    func spawn(_ command: HostGitPreparedCommand, in cwd: String) throws -> GitOutput {
        try run(command.executablePath, command.arguments, environment: command.environment, cwd: cwd, stdin: nil)
    }

    /// git as the rule starts it.
    func hardened(
        _ arguments: [String], in repo: String, programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
        policy: HostGitSpawnPolicy = .standard, gitLFSPath: String? = nil, exempt: Bool = false, stdin: String? = nil,
        inherited: [String: String] = [:]
    ) throws -> GitOutput {
        let command = try prepared(arguments, in: repo, programs: programs, caller: caller, policy: policy,
                                   gitLFSPath: gitLFSPath, exempt: exempt, inherited: inherited)
        return try run(command.executablePath, command.arguments, environment: command.environment, cwd: repo,
                       stdin: stdin)
    }

    private func run(_ executable: String, _ arguments: [String], environment: [String: String], cwd: String,
                     stdin: String?) throws -> GitOutput {
        let id = UUID().uuidString
        let outPath = root + "/io/out-" + id
        let errPath = root + "/io/err-" + id
        FileManager.default.createFile(atPath: outPath, contents: Data())
        FileManager.default.createFile(atPath: errPath, contents: Data())
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let err = try FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
        defer {
            try? out.close()
            try? err.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.standardOutput = out
        process.standardError = err
        if let stdin {
            let inPath = root + "/io/in-" + id
            try write(inPath, stdin)
            process.standardInput = try FileHandle(forReadingFrom: URL(fileURLWithPath: inPath))
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        try process.run()
        process.waitUntilExit()
        return GitOutput(
            status: process.terminationStatus,
            stdout: (try? String(contentsOfFile: outPath, encoding: .utf8)) ?? "",
            stderr: (try? String(contentsOfFile: errPath, encoding: .utf8)) ?? "")
    }

    private static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
#endif
