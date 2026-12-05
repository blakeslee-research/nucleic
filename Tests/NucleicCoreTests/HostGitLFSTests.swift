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

// Parts I and R5 of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.11, 5.3 I and 5.4 R5; H3-D9,
// H3-D41, H3-D51, H3-D77, H3-D119, H3-D123): the app's own Git LFS push and the check of the LFS endpoints before it.
//
// Three suites, by the parts each reaches:
//   `HostGitLFSTests`                 parts A and C only (types, `HostGitHardening.prepare`, `HostGitNotices`, the executable
//                                     search); the `S/config` it reads is written by hand in R1's format.
//   `HostGitLFSAppOwnedDirectoryTests` also part R1 (its builder writes the `S` the push and the endpoint check read).
//   `HostGitLFSRunnerTests`           also part D (the app runner's LFS step); named after `.localGitTransport` and
//                                     `.hostGitTestTrust`, so it runs after D0.
// No real git-lfs: a program that appends a word stands in for it. Real git runs only in throwaway repositories.

// MARK: - Parts A and C

@Suite("Git LFS push, parts A and C")
struct HostGitLFSTests {
    // MARK: Part I: the push forms

    @Test func parsesAppPushForms() {
        let sha = String(repeating: "a1", count: 20)
        let sha256 = String(repeating: "0f", count: 32)

        // The app's four push sites.
        #expect(parsed(["push", "-u", "origin", "main"]) == ["origin", "main"])
        #expect(parsed(["push", "origin", "feature/x-1"]) == ["origin", "feature/x-1"])
        #expect(parsed(["push", "origin", "HEAD:refs/heads/feature/x"]) == ["origin", "HEAD"])
        #expect(parsed(["push", "-u", "origin", "\(sha):refs/heads/feature/x"]) == ["origin", sha])
        #expect(parsed(["push", "origin", "\(sha256):refs/heads/b"]) == ["origin", sha256])
        // Options the app or an honest call may add; global options before the verb; `--`; a source named twice once.
        #expect(parsed(["push", "--set-upstream", "--force-with-lease", "origin", "HEAD:refs/heads/b"]) == ["origin", "HEAD"])
        #expect(parsed(["-c", "user.name=x", "-C", "/somewhere", "push", "origin", "main"]) == ["origin", "main"])
        #expect(parsed(["push", "-u", "--", "origin", "main"]) == ["origin", "main"])
        #expect(parsed(["push", "origin", "main", "main", "HEAD:refs/heads/main"]) == ["origin", "main", "HEAD"])

        // Not the app's forms: no push, no source, a remote that is not a name, an option with a value or an effect of
        // its own, a refspec the forms do not include.
        let refused: [[String]] = [
            [], ["status"], ["push"], ["push", "origin"], ["push", "-u"], ["push", "--all", "origin"],
            ["push", "--mirror", "origin"], ["push", "--dry-run", "origin", "main"], ["push", "--delete", "origin", "main"],
            ["push", "-o", "ci.skip", "origin", "main"], ["push", "--receive-pack=/tmp/x", "origin", "main"],
            ["push", "--repo=origin", "main"], ["push", "https://example.com/x.git", "main"], ["push", "../x", "main"],
            ["push", "--origin", "main"], ["push", "origin", "+main"], ["push", "origin", "-main"],
            ["push", "origin", "main:refs/heads/other"], ["push", "origin", "HEAD:main"],
            ["push", "origin", "HEAD:refs/tags/v1"], ["push", "origin", "head:refs/heads/b"],
            ["push", "origin", "abc123:refs/heads/b"], ["push", "origin", "\(sha):refs/heads/-x"],
            ["push", "origin", "a..b"], ["push", "origin", "a b"], ["push", "origin", "a:b:c"], ["push", "origin", "../x"],
            ["push", "origin", "x.lock"], ["push", "origin", "main", "--all"], ["push", "origin", ".hidden"],
            ["push", "origin", "refs/heads/a/"], ["push", "origin", "a\u{7F}b"], ["push", "", "main"],
            ["fetch", "origin", "main"], ["push", "origin", "HEAD:refs/heads/"],
        ]
        for arguments in refused {
            #expect(parsed(arguments) == nil, "\(arguments)")
        }
    }

    /// Round 6d (item 8a, delta review 8 F4 and F9): the push forms the product builds since round 6b, each with
    /// `--end-of-options` (`WorktreeManager.push` with and without `-u`, `WorktreeManager.openPullRequest` and
    /// `AppStore` :4302, `AppStore` :34249), and the runner's pins before the verb. Each returned nil before this round
    /// (`--end-of-options` was an unknown option), so every push in an LFS repository was refused. After the marker every
    /// argument is an operand, still checked: an option-looking remote or source is refused, as git-lfs gets no marker.
    @Test func parsesTheProductsEndOfOptionsPushForms() {
        let sha = String(repeating: "a1", count: 20)
        #expect(parsed(["push", "-u", "--end-of-options", "origin", "HEAD:refs/heads/feature/x"]) == ["origin", "HEAD"])
        #expect(parsed(["push", "--end-of-options", "upstream", "HEAD:refs/heads/main"]) == ["upstream", "HEAD"])
        #expect(parsed(["push", "-u", "--end-of-options", "origin", "chat/one"]) == ["origin", "chat/one"])
        #expect(parsed(["push", "-u", "--end-of-options", "origin", "\(sha):refs/heads/b"]) == ["origin", sha])
        #expect(parsed(["-c", "core.hooksPath=/dev/null", "push", "-u", "--end-of-options", "origin", "main"])
                == ["origin", "main"])
        let refused: [[String]] = [
            ["push", "--end-of-options", "--all", "origin"], ["push", "--end-of-options", "origin", "--all"],
            ["push", "--end-of-options", "-x", "main"], ["push", "--end-of-options", "origin", "-\u{301}x"],
            ["push", "--end-of-options", "origin"], ["push", "--end-of-options"],
        ]
        for arguments in refused {
            #expect(parsed(arguments) == nil, "\(arguments)")
        }
    }

    /// Round 6d (item 12, review 10 S5-5): the dash and `..` tests are by bytes. `-\u{301}x` starts with the byte `-`
    /// (git takes it as an option) and `a..\u{301}b` holds `..`; both passed the `Character` tests before this round.
    @Test func refNameChecksAreByBytes() {
        #expect(parsed(["push", "origin", "-\u{301}x"]) == nil)
        #expect(parsed(["push", "origin", "a..\u{301}b"]) == nil)
        #expect(parsed(["push", "origin", "HEAD:refs/heads/a..\u{301}b"]) == nil)
        #expect(parsed(["push", "origin", "caf\u{E9}"]) == ["origin", "caf\u{E9}"])
    }

    // MARK: Part I: usesLFS and "a repository that does not use LFS is left untouched"

    @Test func nonLfsRepositoryUntouched() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let lfsAttributes = "*.bin filter=lfs diff=lfs merge=lfs -text\n"
        let user = HostGitUserPrograms(
            credentialHelpers: [], sshCommand: nil, signing: [],
            lfsFilter: [HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f")],
            repositoryDefinesLFS: false, droppedEntries: 0, truncated: false)
        var local = HostGitUserPrograms.none
        local.repositoryDefinesLFS = true
        let capture = HostGitLogCapture()

        // Layouts, each with the work tree's files before and after the calls.
        let plain = try skeleton(folder, "plain", attributes: lfsAttributes, lfsDirectory: true)
        let noRouting = try skeleton(folder, "no-routing", attributes: "*.txt text\n# *.bin filter=lfs\nfilter=lfs diff=x\n")
        let routed = try skeleton(folder, "routed", attributes: lfsAttributes)
        let routedCRLF = try skeleton(folder, "routed-crlf", attributes: "* text=auto\r\n*.psd filter=lfs -text\r\n")
        let objectsOnly = try skeleton(folder, "objects-only", lfsDirectory: true)
        let linkedObjects = try skeleton(folder, "linked-objects")
        try FileManager.default.createSymbolicLink(
            atPath: linkedObjects.common + "/lfs", withDestinationPath: folder.path)
        let linkedAttributes = try skeleton(folder, "linked-attributes")
        try FileManager.default.createSymbolicLink(
            atPath: linkedAttributes.workTree + "/.gitattributes", withDestinationPath: folder.path + "/nowhere")
        let bare = try skeleton(folder, "bare", lfsDirectory: true, bare: true)
        let bareWithout = try skeleton(folder, "bare-without", bare: true)
        let before = folder.listing()

        HostGitNotices.$testCapture.withValue(capture) {
            // Neither the user's nor the repository's config defines `filter.lfs`: not LFS, whatever the files say.
            #expect(!HostGitLFS.usesLFS(plain.location, userPrograms: .none))
            #expect(!HostGitLFS.usesLFS(routed.location, userPrograms: .none))
            // Defined, but nothing routes files to it and there are no LFS objects.
            #expect(!HostGitLFS.usesLFS(noRouting.location, userPrograms: local))
            #expect(!HostGitLFS.usesLFS(noRouting.location, userPrograms: user))
            #expect(!HostGitLFS.usesLFS(bareWithout.location, userPrograms: local))
            // A link at `<C>/lfs` is not the directory (git-lfs's objects are not found through it).
            #expect(!HostGitLFS.usesLFS(linkedObjects.location, userPrograms: local))
            // Defined, and either source of the two conditions holds.
            #expect(HostGitLFS.usesLFS(routed.location, userPrograms: local))
            #expect(HostGitLFS.usesLFS(routed.location, userPrograms: user))
            #expect(HostGitLFS.usesLFS(routedCRLF.location, userPrograms: local))
            #expect(HostGitLFS.usesLFS(plain.location, userPrograms: local))
            #expect(HostGitLFS.usesLFS(objectsOnly.location, userPrograms: user))
            #expect(HostGitLFS.usesLFS(bare.location, userPrograms: local))
            // A `.gitattributes` the app cannot read as a regular file counts as routing: refusing an LFS push is the safe side.
            #expect(HostGitLFS.usesLFS(linkedAttributes.location, userPrograms: local))
        }

        // Nothing was created, changed or removed, and nothing was logged or posted.
        #expect(folder.listing() == before)
        #expect(capture.lines.isEmpty)
        #expect(capture.notices.isEmpty)
    }

    // MARK: Part I: where git-lfs comes from

    @Test func missingGitLfsDetectedWithoutGit() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let empty = try folder.directory("empty")
        let withoutLFS = try folder.directory("without-lfs")
        let withLFS = try folder.directory("with-lfs")
        let gitCalls = folder.path + "/git-calls.log"
        // A git that records any call, ahead of everything on the search path: the decision starts no process.
        try folder.write(withoutLFS + "/git", "#!/bin/sh\necho called >> '\(gitCalls)'\n")
        try folder.write(withLFS + "/git", "#!/bin/sh\necho called >> '\(gitCalls)'\n")
        #if !os(Windows)
        try folder.script(withoutLFS + "/git", "#!/bin/sh\necho called >> '\(gitCalls)'\n")
        try folder.script(withLFS + "/git", "#!/bin/sh\necho called >> '\(gitCalls)'\n")
        try folder.script(withLFS + "/git-lfs", "#!/bin/sh\necho called >> '\(gitCalls)'\n")
        // A directory, a file that is not executable and a link to nothing are not programs.
        let notPrograms = try folder.directory("not-programs")
        try FileManager.default.createDirectory(atPath: notPrograms + "/git-lfs", withIntermediateDirectories: true)
        let notExecutable = try folder.directory("not-executable")
        try folder.write(notExecutable + "/git-lfs", "not a program\n")
        #endif
        let capture = HostGitLogCapture()

        HostGitNotices.$testCapture.withValue(capture) {
            // Missing: nothing on the path, an empty path, a relative entry, and git alone.
            HostGitLFS.$testSearchPath.withValue([empty, withoutLFS]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == nil)
            }
            HostGitLFS.$testSearchPath.withValue([]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == nil)
            }
            HostGitLFS.$testSearchPath.withValue(["with-lfs", "./with-lfs", ""]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == nil)
            }
            #if !os(Windows)
            HostGitLFS.$testSearchPath.withValue([folder.path + "/not-programs", folder.path + "/not-executable"]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == nil)
            }

            // Found: an absolute path, the `realpath` of the file, in the first directory that has one.
            HostGitLFS.$testSearchPath.withValue([empty, withLFS, withoutLFS]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == canonical(withLFS + "/git-lfs"))
            }
            // A link outside every root to the program is resolved to the program.
            let linked = folder.path + "/linked"
            try? FileManager.default.createDirectory(atPath: linked, withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: linked + "/git-lfs", withDestinationPath: withLFS + "/git-lfs")
            HostGitLFS.$testSearchPath.withValue([linked]) {
                #expect(HostGitLFS.executable(trust: emptyTrust()) == canonical(withLFS + "/git-lfs"))
            }
            // Inside an agent-writable root, or resolving into one, it is not found.
            let inRoot = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: [canonical(withLFS)], exemptCommonDirectories: [])
            HostGitLFS.$testSearchPath.withValue([withLFS]) {
                #expect(HostGitLFS.executable(trust: inRoot) == nil)
            }
            HostGitLFS.$testSearchPath.withValue([linked]) {
                #expect(HostGitLFS.executable(trust: inRoot) == nil)
            }
            HostGitLFS.$testSearchPath.withValue([withLFS, linked]) {
                #expect(HostGitLFS.executable(trust: inRoot) == nil)
            }
            #endif
        }

        // The real search path (the login shell's, which ranks first) with every file system path an agent-writable root
        // finds nothing, and decides it by search alone.
        let everything = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/"], exemptCommonDirectories: [])
        #expect(HostGitLFS.executable(trust: everything) == nil)

        #expect(folder.lines(gitCalls).isEmpty)
        #expect(capture.lines.isEmpty)
        #expect(capture.notices.isEmpty)
    }

    // MARK: Part I: the command

    #if !os(Windows)
    @Test func gitLfsRunByAbsolutePathNeverGitLfs() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        let marker = bin + "/git-lfs"
        try folder.script(marker, standInForGitLFS(log: log))
        let sha = String(repeating: "c3", count: 20)

        let prepared = try preparedPush(["push", "-u", "origin", "HEAD:refs/heads/work"], profile: .inertQuery)
        let command = HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["HEAD", sha], prepared: prepared)

        // The program is the absolute path, the verb is `push`; `lfs` is never a word of git's.
        #expect(command.executablePath == marker)
        #expect(command.executablePath.hasPrefix("/"))
        #expect(command.arguments == ["push", "origin", "HEAD", sha])
        #expect(!command.arguments.contains("lfs"))
        #expect(!command.arguments.contains("-c"))
        #expect(URL(fileURLWithPath: command.executablePath).lastPathComponent == "git-lfs")

        // The pins travel as `GIT_CONFIG_PARAMETERS`, each `-c` of git's argv once, in order, single-quoted; the rest of
        // the environment is the prepared one.
        let pins = configPairs(of: prepared.arguments)
        #expect(pins.count > 10)
        #expect(command.environment["GIT_CONFIG_PARAMETERS"] == pins.map { "'\($0)'" }.joined(separator: " "))
        #expect(pins.contains("core.hooksPath=/dev/null"))
        #expect(command.environment["GIT_CONFIG_PARAMETERS"]?.contains("'core.hooksPath=/dev/null'") == true)
        var withoutParameters = command.environment
        withoutParameters.removeValue(forKey: "GIT_CONFIG_PARAMETERS")
        #expect(withoutParameters == prepared.environment)
        #expect(command.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        #expect(command.environment["GIT_COMMON_DIR"] == "/nucleic-tests/project/.git")

        // A value with a quote is quoted as git reads it back; a valueless entry is a bare key; none gives no variable.
        let odd = HostGitPreparedCommand(
            executablePath: "/usr/bin/git",
            arguments: ["-c", "alias.x=it's", "-c", "core.autocrlf", "-C", "/elsewhere", "push", "-c", "after.verb=1"],
            environment: ["GIT_CONFIG_PARAMETERS": "stale", "PATH": "/usr/bin"])
        #expect(HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["main"], prepared: odd)
            .environment["GIT_CONFIG_PARAMETERS"] == "'alias.x=it'\\''s' 'core.autocrlf'")
        let none = HostGitPreparedCommand(
            executablePath: "/usr/bin/git", arguments: ["push", "origin", "main"],
            environment: ["GIT_CONFIG_PARAMETERS": "stale", "PATH": "/usr/bin"])
        #expect(HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["main"], prepared: none).environment
            == ["PATH": "/usr/bin"])

        // Run: the marker is what starts, with the argv and the variables above.
        #expect(try run(command, in: folder.path) == 0)
        let lines = folder.lines(log)
        #expect(lines.first == "argv:push origin HEAD \(sha)")
        #expect(lines.contains("common:/nucleic-tests/project/.git"))
        #expect(lines.contains { $0.hasPrefix("params:'") && $0.contains("'core.hooksPath=/dev/null'") })
    }

    @Test func aliasLfsNeverRuns() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        let aliasLog = folder.path + "/alias.log"
        let marker = bin + "/git-lfs"
        try folder.script(marker, standInForGitLFS(log: log))
        // A throwaway repository whose own config defines `alias.lfs`, and whose `alias.push` and `lfs` look-alikes too.
        let repository = try folder.directory("repository")
        try plainGit(["init", "-q"], in: repository)
        try plainGit(["config", "alias.lfs", "!echo alias-ran >> '\(aliasLog)'; :"], in: repository)
        try plainGit(["config", "alias.push", "!echo push-alias-ran >> '\(aliasLog)'; :"], in: repository)

        // The control: `git lfs push` is exactly what an alias captures. git runs an external `git-lfs` found on its search
        // path before it considers an alias of that name, so a machine that has git-lfs (as a Mac with Homebrew's does)
        // would never fire the alias: the control runs git by a search path that holds nothing but a link to this machine's
        // own git, which is also what a machine without git-lfs looks like.
        let searchDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            .split(separator: ":").map(String.init)
        let machineGit = try #require(
            searchDirectories.map { $0 + "/git" }.first { FileManager.default.isExecutableFile(atPath: $0) })
        let gitOnly = try folder.directory("git-only")
        try FileManager.default.createSymbolicLink(atPath: gitOnly + "/git", withDestinationPath: machineGit)
        let control = Process()
        control.executableURL = URL(fileURLWithPath: gitOnly + "/git")
        control.arguments = ["lfs", "push", "origin", "HEAD"]
        var controlEnvironment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        controlEnvironment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        controlEnvironment["GIT_CONFIG_NOSYSTEM"] = "1"
        controlEnvironment["GIT_TERMINAL_PROMPT"] = "0"
        controlEnvironment["PATH"] = gitOnly
        control.environment = controlEnvironment
        control.currentDirectoryURL = URL(fileURLWithPath: repository)
        control.standardInput = FileHandle.nullDevice
        control.standardOutput = FileHandle.nullDevice
        control.standardError = FileHandle.nullDevice
        try control.run()
        control.waitUntilExit()
        #expect(folder.lines(aliasLog) == ["alias-ran"])
        try? FileManager.default.removeItem(atPath: aliasLog)

        // The app's command: `git-lfs` by its absolute path with the verb `push`. Neither alias is a word it can be given.
        let location = HostGitLocation(
            workTree: canonical(repository), gitDirectory: canonical(repository) + "/.git",
            commonDirectory: canonical(repository) + "/.git", isLinkedWorktree: false)
        let prepared = try preparedPush(["push", "-u", "origin", "main"], profile: .inertQuery, location: location)
        let command = HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["main"], prepared: prepared)
        #expect(try run(command, in: repository) == 0)
        #expect(folder.lines(log).first == "argv:push origin main")
        #expect(folder.lines(aliasLog).isEmpty)
        #expect(command.executablePath == marker)
        #expect(command.arguments.first == "push")
    }
    #endif

    // MARK: Part R5: the endpoint check, with an `S/config` written by hand in R1's format

    @Test func lfsEndpointFileSchemeRefused() throws {
        // A `file://` `lfs.url` in the tree's `.lfsconfig`: no push, LOG9 `endpoint` and the notice.
        let refused = try endpointCheck(lfsconfig: "[lfs]\n\turl = file:///srv/lfs-store\n")
        #expect(refused.refused)
        let hash = HostGitNotices.repositoryHash(commonDirectory: refused.commonDirectory)
        #expect(refused.capture.lines.map { $0.line } == ["hostgit.lfs.missing repo=\(hash) reason=endpoint"])
        #expect(refused.capture.lines.map { $0.level } == ["notice"])
        #expect(refused.capture.notices == [HostGitNotice(
            kind: .lfsMissing, commonDirectory: refused.commonDirectory, workTree: refused.workTree, redactedKeys: [],
            verb: "push", detail: "endpoint")])

        // The error is the one a missing git-lfs throws, and its text covers both.
        #expect(refused.error == HostGitRefusal.gitLFSMissing)

        // A carried `insteadOf` rewriting an https remote to a local path or to a `file:` URL (the plan's second case).
        let rewriting = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "/srv/mirror/"]
            \tinsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: rewriting).refused)
        let rewritingToFile = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "file:///srv/mirror/"]
            \tinsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: rewritingToFile).refused)
        // `pushInsteadOf` rewrites the push URL, and the longest `insteadOf` prefix wins.
        let pushRewriting = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "/srv/mirror/"]
            \tpushInsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: pushRewriting).refused)
        let longest = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "https://other.example/"]
            \tinsteadOf = "https://example.com/"
            [url "file:///srv/"]
            \tinsteadOf = "https://example.com/team/"
            """
        #expect(try endpointCheck(config: longest).refused)

        // Every key that can name an endpoint, from either file; a plain path, `file:` without slashes, `ext::`, `git://`.
        for text in [
            "[lfs]\n\tpushurl = /srv/lfs\n",
            "[remote \"origin\"]\n\tlfsurl = file:///srv/lfs\n",
            "[remote \"origin\"]\n\tlfspushurl = ../lfs\n",
            "[remote \"origin\"]\n\turl = file:/srv/repo\n",
            "[lfs]\n\turl = ext::sh -c touch% /tmp/x\n",
            "[lfs]\n\turl = git://example.com/repo\n",
            "[lfs]\n\turl\n",
        ] {
            #expect(try endpointCheck(lfsconfig: text).refused, "\(text)")
        }
        let carriedBad = "[remote \"origin\"]\n\turl = \"/srv/repo.git\"\n"
        #expect(try endpointCheck(config: carriedBad).refused)
        #expect(try endpointCheck(config: "[lfs]\n\turl = \"file:///x\"\n").refused)
        // An `S/config` that is missing or not the app's own is not trusted either.
        #expect(try endpointCheck(config: nil).refused)
    }

    @Test func lfsEndpointHttpsSshHttpAllowed() throws {
        let allowedURLs = [
            "https://example.com/team/repo.git", "HTTPS://Example.com/x", "ssh://git@example.com/team/repo.git",
            "http://example.com/team/repo.git", "git@github.com:team/repo.git", "example.com:team/repo.git",
            "[::1]:team/repo.git", "user@host:~/repo",
        ]
        for url in allowedURLs {
            let config = "[remote \"origin\"]\n\turl = \"\(url)\"\n"
            let outcome = try endpointCheck(config: config)
            #expect(!outcome.refused, "\(url)")
            #expect(outcome.capture.lines.isEmpty && outcome.capture.notices.isEmpty, "\(url)")
        }

        // The `.lfsconfig` endpoint keys, `pushurl`, and a rewrite to a network URL.
        let lfsconfigs = [
            "[lfs]\n\turl = https://lfs.example.com/team/repo\n\tpushurl = ssh://git@lfs.example.com/team/repo\n",
            "[remote \"origin\"]\n\tlfsurl = http://lfs.example.com/team/repo\n",
            "[remote \"origin\"]\n\tlfspushurl = git@lfs.example.com:team/repo\n",
            "# the server\n[lfs]\n\turl =\n",
        ]
        for text in lfsconfigs {
            #expect(try !endpointCheck(lfsconfig: text).refused, "\(text)")
        }
        let rewriting = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "git@example.com:"]
            \tinsteadOf = "https://example.com/"
            [url "file:///srv/"]
            \tinsteadOf = "https://elsewhere.example/"
            """
        #expect(try !endpointCheck(config: rewriting).refused)

        // Another remote's endpoint is not this push's; no endpoint at all is nothing to refuse; the remote name is exact.
        let other = "[remote \"origin\"]\n\turl = \"https://example.com/x.git\"\n[remote \"other\"]\n\tlfsurl = file:///x\n"
        #expect(try !endpointCheck(config: other).refused)
        #expect(try endpointCheck(config: other, remote: "other").refused)
        #expect(try !endpointCheck(config: "[core]\n\trepositoryformatversion = \"0\"\n").refused)
        #expect(try !endpointCheck(config: "[remote \"Origin\"]\n\turl = \"/local\"\n").refused)

        // The scheme rule itself, pure. Round 6e (review A2, A2-2): it now says whether the location lies inside an
        // agent-writable root; this test's locations lie outside every root (`emptyTrust()`), so `insideRoot: false`.
        // Inside a root `example.com:team/repo.git` is refused too (git-lfs stats it as a local path first):
        // `HostGitRoundSixEResolverTests.lfsEndpointIsCheckedByBytes`.
        #expect(HostGitLFS.endpointSchemesAllowed([], insideRoot: false))
        #expect(HostGitLFS.endpointSchemesAllowed(allowedURLs, insideRoot: false))
        #expect(!HostGitLFS.endpointSchemesAllowed(allowedURLs + ["file:///x"], insideRoot: false))
        for url in [
            "file:///x", "file://localhost/x", "FILE:///x", "file:/x", "File:x", "/local/path", "./x", "../x", "x", "",
            "git://example.com/x", "ftp://example.com/x", "ext::sh -c id", "ext::https://example.com", "-oProxyCommand=x",
            "git+ssh://example.com/x", "ssh+git://example.com/x", "https://a/b\nfile:///x", ":path", "a/b:c", "[::1]path",
            "ht tp://x", "1http://x", "://x", "x://y",
        ] {
            #expect(!HostGitLFS.endpointSchemesAllowed([url], insideRoot: false), "\(url)")
            #expect(!HostGitLFS.endpointSchemesAllowed([url], insideRoot: true), "\(url)")
        }
    }

    @Test func lfsconfigThatIsALinkRefuses() throws {
        let good = "[lfs]\n\turl = https://lfs.example.com/team/repo\n"
        #expect(try !endpointCheck(lfsconfig: good).refused)
        #expect(try !endpointCheck(lfsconfig: nil).refused)

        // A link, to a good file or to nothing; a directory; a file over 64 KiB; a file git would not parse.
        let linkToGoodFile = try endpointCheck(lfsconfig: nil, workTreeSetup: { work in
            try Data(good.utf8).write(to: URL(fileURLWithPath: work + "/real-lfsconfig"))
            try FileManager.default.createSymbolicLink(atPath: work + "/.lfsconfig", withDestinationPath: work + "/real-lfsconfig")
        })
        #expect(linkToGoodFile.refused)
        let danglingLink = try endpointCheck(lfsconfig: nil, workTreeSetup: { work in
            try FileManager.default.createSymbolicLink(atPath: work + "/.lfsconfig", withDestinationPath: work + "/nowhere")
        })
        #expect(danglingLink.refused)
        let directory = try endpointCheck(lfsconfig: nil, workTreeSetup: { work in
            try FileManager.default.createDirectory(atPath: work + "/.lfsconfig", withIntermediateDirectories: true)
        })
        #expect(directory.refused)
        let comment = String(repeating: "# padding padding padding\n", count: 3000)
        #expect(try endpointCheck(lfsconfig: comment + good).refused)
        let justUnder = String(repeating: "#", count: 65_536 - good.utf8.count - 1) + "\n" + good
        #expect(try !endpointCheck(lfsconfig: justUnder).refused)
        #expect(try endpointCheck(lfsconfig: String(repeating: "#", count: 65_537)).refused)
        #if !os(Windows)
        // A FIFO is refused without blocking.
        let fifo = try endpointCheck(lfsconfig: nil, workTreeSetup: { work in
            let status = mkfifo(work + "/.lfsconfig", 0o600)
            if status != 0 { throw PlainGitFailure(arguments: ["mkfifo"], status: status) }
        })
        #expect(fifo.refused)
        #endif

        // What fails git's own parser fails here too (the safe direction).
        for text in [
            "url = https://x.example\n", "\u{FEFF}[lfs]\n\turl = https://x.example\n", "[lfs]\n\turl = \"https://x\n",
            "[lfs]\n\turl = https://x\\q\n", "[lfs\n\turl = https://x\n", "[lfs]\n\t= x\n", "[]\n\turl = x\n",
            "[lfs]\n\turl = https://x\u{0}y\n", "[lfs \"a\n\"]\n\turl = x\n",
        ] {
            #expect(try endpointCheck(lfsconfig: text).refused, "\(text.debugDescription)")
        }
    }

    @Test func lfsconfigParsedAsGitParses() throws {
        // Refused: the endpoint is local, however the file spells the key.
        for text in [
            "[lfs] url = file:///x",
            "[lfs]\r\n\turl = file:///x\r\n",
            "[LFS]\n\tURL = file:///x\n",
            "[lfs]\n\turl = \"file:///x\"   ; trailing comment\n",
            "[remote.origin]\n\tlfsurl = file:///x\n",
            "[remote   \"origin\"]\n\tlfsurl = file:///x\n",
            "[lfs]\n\turl = https://example.com/ok\n\turl = file:///x\n",
            "[a]\n\tb = c \\\n\tcontinued\n[lfs]\n\turl = /x\n",
            "[lfs]\n\turl = file:\\\n///x\n",
            "[lfs]\n\turl = \"fi\"le:///x\n",
            // Every value is checked, so a later empty one does not hide an earlier local one (the safe direction).
            "[lfs]\n\turl = file:///x\n\turl =\n",
        ] {
            #expect(try endpointCheck(lfsconfig: text).refused, "\(text.debugDescription)")
        }
        // Allowed: a comment is not a value, a continuation joins, quotes keep spaces, escapes read as git reads them, a
        // later empty value resets, and the sections of other keys are not endpoints.
        for text in [
            "[lfs]\n\turl = https://example.com/ok # file:///x\n",
            "# [lfs]\n# \turl = file:///x\n[lfs]\n\turl = https://example.com/ok\n",
            "[lfs]\n\turl = https://example\\\n.com/ok\n",
            "[lfs]\n\turl = \"https://example.com/o\\\\k\"\n",
            "[lfs \"other\"]\n\turl = file:///x\n",
            "[lfs]\n\tfetchinclude = file:///x\n\tstandalonetransferagent = x\n",
            "[remote \"origin\"]\n\tpushurl = ssh://git@example.com/x\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n",
            "[lfs]\n\turl = https://example.com/ok\r\n",
            "\n\n  \t [lfs]  \n  url=https://example.com/ok",
        ] {
            #expect(try !endpointCheck(lfsconfig: text).refused, "\(text.debugDescription)")
        }
    }

    @Test func endpointRefusalNamesNoUrl() throws {
        let secrets = ["URL-MARKER-1", "HOST-MARKER-2", "KEY-MARKER-3"]
        let outcome = try endpointCheck(
            lfsconfig: "[lfs]\n\turl = file:///srv/\(secrets[0])/lfs\n[remote \"origin\"]\n\tlfspushurl = ext::\(secrets[1])\n",
            config: "[remote \"origin\"]\n\turl = \"https://\(secrets[2])@example.com/x\"\n")
        #expect(outcome.refused)

        // The line and the notice carry the repository hash and the fixed code only.
        let shown = outcome.capture.lines.map { $0.line }
            + outcome.capture.notices.map { String(describing: $0) }
            + [HostGitRefusal.gitLFSMissing.description, HostGitRefusal.gitLFSMissing.localizedDescription,
               String(describing: HostGitRefusal.gitLFSMissing)]
        #expect(shown.count == 5)
        for secret in secrets {
            #expect(!shown.contains { $0.contains(secret) }, "\(secret)")
        }
        #expect(!shown.contains { $0.contains("file://") || $0.contains("ext::") || $0.contains("example.com") })
        let notice = try #require(outcome.capture.notices.first)
        #expect(notice.redactedKeys.isEmpty)
        #expect(notice.detail == "endpoint")
        #expect(notice.verb == "push")
    }
}

#if !os(Windows)

// MARK: - Part R1: the push and the check against an `S` the profile builder wrote

@Suite("Git LFS push through the app-owned directory, part R1")
struct HostGitLFSAppOwnedDirectoryTests {
    @Test func lfsPushReadsNoRepositoryConfig() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let agentLog = folder.path + "/agent.log"
        let lfsLog = folder.path + "/lfs.log"
        let agent = bin + "/transfer-agent"
        try folder.script(agent, "#!/bin/sh\necho ran >> '\(agentLog)'\n")
        let marker = bin + "/git-lfs"
        try folder.script(marker, standInReadingConfig(log: lfsLog))

        // The agent's setup in the repository's own config: a custom transfer agent for every push.
        let built = try await buildProfile(in: folder, configure: [
            ["lfs.standalonetransferagent", "x"], ["lfs.customtransfer.x.path", agent],
            ["remote.origin.url", "https://example.invalid/team/repo.git"],
        ])
        // R1's `lfs` link, where git-lfs keeps the objects it pushes.
        #expect(canonical(built.readLocation.commonDirectory + "/lfs") == canonical(built.common + "/lfs"))

        // Control: with the repository's own common directory the stand-in finds and starts the agent, as git-lfs would.
        let prepared = try preparedPush(
            ["push", "-u", "origin", "HEAD:refs/heads/work"], profile: .inertQuery, location: built.location)
        let plain = HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["HEAD"], prepared: prepared)
        #expect(plain.environment["GIT_COMMON_DIR"] == built.common)
        #expect(try run(plain, in: built.repository) == 0)
        #expect(folder.lines(lfsLog).contains("agent-config:[x]"))
        #expect(folder.lines(agentLog) == ["ran"])
        try? FileManager.default.removeItem(atPath: agentLog)
        try? FileManager.default.removeItem(atPath: lfsLog)

        // R5's form: `GIT_COMMON_DIR` is `S`, so the config git-lfs reads has no agent, and the remote's URL is there as data.
        let command = HostGitLFS.pushCommand(
            gitLFSPath: marker, remote: "origin", sources: ["HEAD"], prepared: prepared, readLocation: built.readLocation)
        #expect(command.executablePath == marker)
        #expect(command.arguments == ["push", "origin", "HEAD"])
        #expect(command.environment["GIT_COMMON_DIR"] == built.readLocation.commonDirectory)
        #expect(command.environment["GIT_COMMON_DIR"] != built.common)
        // Everything else is the plain form's, to the variable.
        var otherThanCommonDirectory = command.environment
        otherThanCommonDirectory["GIT_COMMON_DIR"] = built.common
        #expect(otherThanCommonDirectory == plain.environment)
        #expect(command.arguments == plain.arguments)
        #expect(try run(command, in: built.repository) == 0)
        let lines = folder.lines(lfsLog)
        #expect(lines.first == "argv:push origin HEAD")
        #expect(lines.contains("agent-config:[]"))
        #expect(lines.contains("url:https://example.invalid/team/repo.git"))
        #expect(folder.lines(agentLog).isEmpty)

        // The same through the profile's own prepared command: `prepare` already puts `S` there, and R5's form keeps it.
        let profiled = try preparedPush(
            ["push", "-u", "origin", "HEAD:refs/heads/work"], profile: .appOwned, location: built.location,
            readLocation: built.readLocation)
        let throughProfile = HostGitLFS.pushCommand(
            gitLFSPath: marker, remote: "origin", sources: ["HEAD"], prepared: profiled, readLocation: built.readLocation)
        try? FileManager.default.removeItem(atPath: lfsLog)
        #expect(try run(throughProfile, in: built.repository) == 0)
        #expect(folder.lines(lfsLog).contains("agent-config:[]"))
        #expect(folder.lines(agentLog).isEmpty)
    }

    @Test func endpointCheckReadsWhatTheProfileCarries() async throws {
        // `url.<base>.insteadOf` is carried as data: an https remote rewritten to a local folder is refused ...
        // Round 6f (class T, h3-6f-plan RC-2 (b)): a repository's own `insteadOf` is carried only for an exempt location,
        // so the two rewrite cases build an exempt one. For any other location the rewrite never reaches `S`, and the
        // endpoint is the remote's own https URL (checked below).
        let local = try await buildProfile(configure: [
            ["remote.origin.url", "https://example.com/team/repo.git"],
            ["url./srv/mirror/.insteadOf", "https://example.com/"],
        ], exempt: true)
        defer { local.folder.remove() }
        let capture = HostGitLogCapture()
        HostGitNotices.$testCapture.withValue(capture) {
            #expect(throws: HostGitRefusal.gitLFSMissing) {
                try HostGitLFS.checkEndpoints(
                    location: local.location, readLocation: local.readLocation, remote: "origin", trust: local.trust)
            }
        }
        #expect(capture.notices.count == 1)
        #expect(capture.notices.first?.detail == "endpoint")
        #expect(capture.lines.count == 1)

        // Round 6f: the same repository not exempt: its rewrite is not carried, the endpoint stays https, nothing refused.
        let notExempt = try await buildProfile(configure: [
            ["remote.origin.url", "https://example.com/team/repo.git"],
            ["url./srv/mirror/.insteadOf", "https://example.com/"],
        ])
        defer { notExempt.folder.remove() }
        HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            #expect(throws: Never.self) {
                try HostGitLFS.checkEndpoints(
                    location: notExempt.location, readLocation: notExempt.readLocation, remote: "origin",
                    trust: notExempt.trust)
            }
        }

        // ... and one rewritten to ssh is not; a `.lfsconfig` in the tree adds its own.
        let network = try await buildProfile(configure: [
            ["remote.origin.url", "https://example.com/team/repo.git"],
            ["url.git@example.com:.insteadOf", "https://example.com/"],
        ], exempt: true)
        defer { network.folder.remove() }
        HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            #expect(throws: Never.self) {
                try HostGitLFS.checkEndpoints(
                    location: network.location, readLocation: network.readLocation, remote: "origin", trust: network.trust)
            }
        }
        try Data("[lfs]\n\turl = file:///srv/lfs\n".utf8).write(to: URL(fileURLWithPath: network.repository + "/.lfsconfig"))
        HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            #expect(throws: HostGitRefusal.gitLFSMissing) {
                try HostGitLFS.checkEndpoints(
                    location: network.location, readLocation: network.readLocation, remote: "origin", trust: network.trust)
            }
        }
        // An `S` inside an agent-writable root is not the app's.
        let exposed = HostGitTrustSnapshot(
            recordedCommonDirectories: [network.common], agentWritableRoots: [canonical(network.folder.path)],
            exemptCommonDirectories: [])
        HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            #expect(throws: HostGitRefusal.gitLFSMissing) {
                try HostGitLFS.checkEndpoints(
                    location: network.location, readLocation: network.readLocation, remote: "origin", trust: exposed)
            }
        }
    }
}

// MARK: - Part D: the app runner's LFS step

@Suite("Git LFS push in the app runner, part D", .localGitTransport, .hostGitTestTrust)
struct HostGitLFSRunnerTests {
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func lfsPushRunsBeforePush() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let remote = try await repo.addBareRemote()
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        // The stand-in records its argv and whether the remote already had the branch when it ran.
        try folder.script(bin + "/git-lfs", """
            #!/bin/sh
            {
              echo "argv:$*"
              echo "common:$GIT_COMMON_DIR"
              if [ -e '\(remote)/refs/heads/main' ]; then echo "remote:had-branch"; else echo "remote:empty"; fi
            } >> '\(log)'
            """ + "\n")

        // A repository that defines `filter.lfs` and routes files to it (nothing is added that the filter would touch).
        for key in ["clean", "smudge"] {
            try plainGit(["config", "filter.lfs.\(key)", "git-lfs \(key) -- %f"], in: repo.root)
        }
        try plainGit(["config", "filter.lfs.process", "git-lfs filter-process"], in: repo.root)
        try plainGit(["config", "filter.lfs.required", "true"], in: repo.root)
        try repo.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        try plainGit(["add", ".gitattributes"], in: repo.root)
        try plainGit(["commit", "-q", "-m", "route binaries to LFS"], in: repo.root)

        // The endpoint rule (part I) refuses a push in an LFS repository when ANY URL git-lfs could use is not https, ssh or
        // http, and the remote's own `url` is one of them (git-lfs derives its endpoint from it): a remote that is a local
        // folder is refused whatever `lfs.url` says. So the remote is named by an allowed `ssh://` URL on a host that does not
        // exist, and `ssh` itself is a stand-in (the caller's `GIT_SSH_COMMAND`, which the runner keeps) that ignores the host
        // and runs the command git gives it on this Mac, against the local bare repository. Nothing contacts that host: the
        // stand-in for git-lfs makes no request, and git reaches the repository only through the stand-in for ssh.
        try plainGit(["remote", "set-url", "origin", "ssh://lfs.example.invalid" + remote], in: repo.root)
        let ssh = folder.path + "/fake-ssh"
        try folder.script(ssh, """
            #!/bin/sh
            while [ $# -gt 0 ]; do
              case "$1" in
                -o|-p|-i|-l|-F) shift 2 ;;
                -*) shift ;;
                *) break ;;
              esac
            done
            shift
            exec sh -c "$*"
            """ + "\n")

        // Round 6d (item 8a, delta review 8 F9): the form `WorktreeManager.push` builds, `--end-of-options` included (the
        // test pushed `push -u origin HEAD:…`, which no app call site builds since round 6b, and so missed F4).
        let result = try await HostGitLFS.$testSearchPath.withValue([bin]) {
            try await repo.git.run(
                ["push", "-u", "--end-of-options", "origin", "HEAD:refs/heads/main"], in: repo.root,
                env: ["GIT_SSH_COMMAND": "'\(ssh)'"])
        }
        #expect(result.ok, "\(result.stderr)")

        // git-lfs ran once, by the push's own arguments, before git pushed, against the app-owned directory.
        let lines = folder.lines(log)
        #expect(lines.filter { $0.hasPrefix("argv:") } == ["argv:push origin HEAD"])
        #expect(lines.contains("remote:empty"))
        let common = try #require(lines.first { $0.hasPrefix("common:") })
        #expect(common != "common:" && common != "common:" + canonical(repo.root + "/.git"))
        let head = try await repo.revParse("HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let pushed = try plainGitOutput(["--git-dir", remote, "rev-parse", "refs/heads/main"], in: remote)
        #expect(pushed.trimmingCharacters(in: .whitespacesAndNewlines) == head)
    }

    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

    @Test(.pinIgnored) func pushInNonLfsRepositoryStartsNoGitLFS() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        _ = try await repo.addBareRemote()
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        try folder.script(bin + "/git-lfs", "#!/bin/sh\necho \"argv:$*\" >> '\(log)'\n")

        // No `filter.lfs` in the repository's config, no LFS objects, no routing in `.gitattributes`.
        let result = try await HostGitLFS.$testSearchPath.withValue([bin]) {
            try await repo.run(["push", "-u", "origin", "HEAD:refs/heads/main"])
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(folder.lines(log).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: repo.root + "/.git/lfs"))
    }
}

#endif

// MARK: - Helpers (private to this file)

private func emptyTrust() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

private func canonical(_ path: String) -> String {
    #if os(Windows)
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    #else
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
    #endif
}

/// `[remote]` followed by `sources` as `pushSources` returns them; nil when the arguments are not the app's forms.
private func parsed(_ arguments: [String]) -> [String]? {
    HostGitLFS.pushSources(fromPushArgs: arguments).map { [$0.remote] + $0.sources }
}

/// A temporary directory, removed by `remove()`.
private struct ScratchFolder {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-lfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }

    func directory(_ relative: String) throws -> String {
        let directory = path + "/" + relative
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    func write(_ file: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: file))
    }

    func script(_ file: String, _ contents: String) throws {
        try write(file, contents)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func lines(_ file: String) -> [String] {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    /// Every path below the folder, sorted: the comparison of "nothing was touched".
    func listing() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: path)) ?? []).sorted()
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// A git directory laid out by hand (enough for the LFS rules, which look at `<C>/lfs` and `.gitattributes` only).
private struct Skeleton {
    let workTree: String
    let common: String
    let location: HostGitLocation
}

private func skeleton(
    _ folder: ScratchFolder, _ name: String, attributes: String? = nil, lfsDirectory: Bool = false, bare: Bool = false
) throws -> Skeleton {
    let root = try folder.directory(name)
    let common = bare ? root : root + "/.git"
    for child in ["objects", "refs"] {
        try FileManager.default.createDirectory(atPath: common + "/" + child, withIntermediateDirectories: true)
    }
    try folder.write(common + "/HEAD", "ref: refs/heads/main\n")
    if lfsDirectory {
        try FileManager.default.createDirectory(atPath: common + "/lfs/objects", withIntermediateDirectories: true)
    }
    if let attributes, !bare { try folder.write(root + "/.gitattributes", attributes) }
    let canonicalCommon = canonical(common)
    return Skeleton(
        workTree: canonical(root), common: canonicalCommon,
        location: HostGitLocation(
            workTree: bare ? nil : canonical(root), gitDirectory: canonicalCommon, commonDirectory: canonicalCommon,
            isLinkedWorktree: false))
}

// MARK: Commands

/// What stands in for git-lfs: records its argv and the two variables the push step sets.
private func standInForGitLFS(log: String) -> String {
    """
    #!/bin/sh
    {
      echo "argv:$*"
      echo "common:$GIT_COMMON_DIR"
      echo "params:$GIT_CONFIG_PARAMETERS"
    } >> '\(log)'

    """
}

/// What stands in for git-lfs when the point is the config it reads: it asks git (as git-lfs does) for the standalone
/// transfer agent and starts the program the config names for it, then records the remote's URL.
private func standInReadingConfig(log: String) -> String {
    """
    #!/bin/sh
    {
      echo "argv:$*"
      agent=$(git config --get lfs.standalonetransferagent)
      echo "agent-config:[$agent]"
      if [ -n "$agent" ]; then
        program=$(git config --get "lfs.customtransfer.$agent.path")
        if [ -n "$program" ]; then "$program" > /dev/null 2>&1; fi
      fi
      echo "url:$(git config --get remote.origin.url)"
    } >> '\(log)'

    """
}

private let defaultLocation = HostGitLocation(
    workTree: "/nucleic-tests/project", gitDirectory: "/nucleic-tests/project/.git",
    commonDirectory: "/nucleic-tests/project/.git", isLinkedWorktree: false)

/// The prepared command of git's own push, from part C's `prepare` with the pins of 3.6.1 (git is a placeholder path: nothing
/// starts). `.inertQuery` keeps the location's common directory in `GIT_COMMON_DIR`; `.appOwned` puts `S` there.
private func preparedPush(
    _ arguments: [String], profile: HostGitProfileKind, location: HostGitLocation = defaultLocation,
    readLocation: HostGitReadLocation? = nil
) throws -> HostGitPreparedCommand {
    let executable = HostGitExecutable(
        path: "/nucleic-tests/bin/git", version: HostGitVersion(major: 2, minor: 47, patch: 1))
    let inherited = [
        "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": NSTemporaryDirectory(),
    ]
    let request = HostGitSpawnRequest(
        executable: executable, isGit: true, arguments: arguments, callerEnvironment: [:], inheritedEnvironment: inherited,
        cwd: location.workTree ?? location.gitDirectory, location: location, profileKind: profile,
        readLocation: readLocation, noLocationGlobalConfigPath: "/nucleic-tests/data/global", userPrograms: .none,
        gitLFSPath: nil, policy: .standard, trust: emptyTrust(), extraPins: [], keepsRepositoryPrograms: false)
    return try HostGitHardening.prepare(request).get()
}

/// The `key=value` of each leading `-c` of an argv, in order.
private func configPairs(of arguments: [String]) -> [String] {
    var pairs: [String] = []
    var index = 0
    while index + 1 < arguments.count, arguments[index] == "-c" {
        pairs.append(arguments[index + 1])
        index += 2
    }
    return pairs
}

/// Starts the command as prepared, with nothing added, and returns its exit status.
@discardableResult
private func run(_ command: HostGitPreparedCommand, in directory: String) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command.executablePath)
    process.arguments = command.arguments
    process.environment = command.environment
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private struct PlainGitFailure: Error, CustomStringConvertible {
    let arguments: [String]
    let status: Int32
    var description: String { "git \(arguments.joined(separator: " ")) exited \(status)" }
}

/// Plain git in a throwaway repository, with no system or global config.
private func plainGit(_ arguments: [String], in directory: String, allowFailure: Bool = false) throws {
    _ = try plainGitOutput(arguments, in: directory, allowFailure: allowFailure)
}

private func plainGitOutput(_ arguments: [String], in directory: String, allowFailure: Bool = false) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    process.environment = environment
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard allowFailure || process.terminationStatus == 0 else {
        throw PlainGitFailure(arguments: arguments, status: process.terminationStatus)
    }
    return String(decoding: data, as: UTF8.self)
}

// MARK: The endpoint check with an `S/config` written by hand

private let defaultCarriedConfig = """
    [core]
    \trepositoryformatversion = "0"
    [remote "origin"]
    \turl = "https://example.com/team/repo.git"
    """ + "\n"

private struct EndpointOutcome {
    let refused: Bool
    let error: HostGitRefusal?
    let capture: HostGitLogCapture
    let commonDirectory: String
    let workTree: String
}

/// Runs `checkEndpoints` for `remote` in a fresh layout: a work tree (with `lfsconfig` as its `.lfsconfig`, then
/// `workTreeSetup`) and an app-owned directory whose `config` is `config` (absent when nil), outside every root.
private func endpointCheck(
    lfsconfig: String? = nil, config: String? = defaultCarriedConfig, remote: String = "origin",
    workTreeSetup: (String) throws -> Void = { _ in }
) throws -> EndpointOutcome {
    let folder = try ScratchFolder()
    defer { folder.remove() }
    let layout = try skeleton(folder, "work")
    let profile = try folder.directory("data/s")
    if let config { try folder.write(profile + "/config", config) }
    if let lfsconfig { try folder.write(layout.workTree + "/.lfsconfig", lfsconfig) }
    try workTreeSetup(layout.workTree)
    let readLocation = HostGitReadLocation(
        commonDirectory: canonical(profile), globalConfigPath: canonical(profile) + "/global", requiredFilters: [],
        isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
    let capture = HostGitLogCapture()
    var failure: HostGitRefusal?
    try HostGitNotices.$testCapture.withValue(capture) {
        do {
            try HostGitLFS.checkEndpoints(
                location: layout.location, readLocation: readLocation, remote: remote, trust: emptyTrust())
        } catch let refusal as HostGitRefusal {
            failure = refusal
        }
    }
    return EndpointOutcome(
        refused: failure != nil, error: failure, capture: capture, commonDirectory: layout.common,
        workTree: layout.workTree)
}

// MARK: The profile as part R1 builds it

#if !os(Windows)
private struct BuiltRepository {
    let folder: ScratchFolder
    let repository: String
    let common: String
    let location: HostGitLocation
    let readLocation: HostGitReadLocation
    let trust: HostGitTrustSnapshot
}

/// A throwaway repository (real git) with `configure` applied as `git config` arguments, and its `S` built by part R1 under a
/// data root of its own; the repository's folders are not an agent-writable root.
/// Round 6f (class T, h3-6f-plan RC-2 (b)): `exempt` records the repository as exempt (section 3.6.6), the only kind
/// whose own `url.*.insteadOf` and `remote.*.pushurl` the profile carries; default false, as before.
private func buildProfile(
    in existing: ScratchFolder? = nil, configure: [[String]], exempt: Bool = false
) async throws -> BuiltRepository {
    let folder = try existing ?? ScratchFolder()
    let repository = canonical(try folder.directory("repository"))
    try plainGit(["init", "-q"], in: repository)
    for arguments in configure { try plainGit(["config"] + arguments, in: repository) }
    let common = repository + "/.git"
    // The LFS objects git-lfs would push live here; `S/lfs` links to it.
    try FileManager.default.createDirectory(atPath: common + "/lfs/objects", withIntermediateDirectories: true)
    let location = HostGitLocation(
        workTree: repository, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    let trust = HostGitTrustSnapshot(
        recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: exempt ? [common] : [])
    let dataRoot = try folder.directory("data")
    let result = await HostGitReadRepository.readLocation(
        for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: exempt,
        dataRoot: URL(fileURLWithPath: dataRoot),
        probe: { arguments, directory in try plainGitOutput(arguments, in: directory) })
    return BuiltRepository(
        folder: folder, repository: repository, common: common, location: location, readLocation: try result.get(),
        trust: trust)
}
#endif
