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

// Round 6e of slice H3, the wiring step (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.2, 3.3, 3.10, 3.11): what
// the step that connected the six workers' pieces added itself. Finding D (a `config` or `remote` read that ran without the
// profile followed the repository's `include.path`), the `lfs/` walk of `prepareHardened`, the URL values, the `host-git`
// folder's mode, the newer-build recovery item and the rebase autostash text. Each test says what it would have found on
// the code before this step. Everything lives in fresh temporary folders; real git runs only there; every credential is
// made up; the user's global git configuration is replaced by a file of the test's (`userGlobalConfig`).

#if DEBUG && !os(Windows)

@Suite("Host git round 6e: the wiring step", .serialized, .hostGitTestTrust)
struct HostGitRoundSixEWiringTests {
    static let token = "MADEUPTOKEN6EW"
    static let includedURL = "https://someone:\(token)@example.invalid/other.git"
    static let includedEmail = "included-6ew@example.invalid"

    // MARK: Finding D: a repository's include no longer reaches the app's reads

    /// A repository whose own config includes another file (as an agent can write it: `include.path` naming a file that
    /// defines `remote.origin.url` with a credential and `user.email`). Plain git, which is what the inert `config` and
    /// `remote` forms ran before this step, answers the included values (checked first, so the fixture is the review's
    /// shape). Through the runner, inside and outside an agent-writable root, no read answers them: the remote is absent
    /// (the repository has none of its own) and the identity is not the included one. Fails before this step: the four
    /// reads printed the included URL and `config --get user.email` the included address.
    @Test(arguments: [false, true])
    func aRepositorysIncludeNoLongerReachesTheAppsReads(insideRoot: Bool) async throws {
        let repo = try await GitTestRepo(controlled: insideRoot)
        defer { repo.cleanup() }
        let other = repo.container + "/other.config"
        try Wiring.write(
            "[remote \"origin\"]\n\turl = \(Self.includedURL)\n[user]\n\temail = \(Self.includedEmail)\n", to: other)
        try Wiring.append("[include]\n\tpath = \(other)\n", to: repo.root + "/.git/config")
        #expect(try Wiring.plainGit(["config", "--get", "remote.origin.url"], in: repo.root).contains(Self.token))
        #expect(try Wiring.plainGit(["config", "--get", "user.email"], in: repo.root).contains(Self.includedEmail))

        let global = repo.container + "/global.config"
        try Wiring.write("[user]\n\tname = Wiring Global\n\temail = global-6ew@example.invalid\n", to: global)
        try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            let reads: [[String]] = [
                ["remote", "get-url", "origin"], ["config", "--get", "remote.origin.url"], ["remote", "-v"],
                ["config", "--get-regexp", "^remote\\."], ["config", "--list"],
            ]
            for args in reads {
                #expect(HostGitHardening.profileKind(of: args, hasLocation: true) == .appOwned, "\(args)")
                let result = try await repo.git.run(args, in: repo.root)
                #expect(!result.stdout.contains(Self.token) && !result.stderr.contains(Self.token), "\(args)")
            }
            let email = try await repo.git.run(["config", "--get", "user.email"], in: repo.root)
            #expect(!email.stdout.contains(Self.includedEmail))
            let remotes = await GitRemoteManager(git: repo.git).list(in: repo.root)
            #expect(remotes.isEmpty, "the repository has no remote of its own: \(remotes.map(\.name))")
        }
    }

    /// A read where there is no repository (a global setting before any project exists) is `.noLocation`: it reads the
    /// app's own global file, rendered from the user's files, and still answers. The same read with a repository
    /// location is profiled whatever its flags (`HostGitHardeningTests.configReadsWithALocationAreNeverUnprofiled`).
    /// Passes before this step too: a pin that the change did not break it.
    @Test func aGlobalReadWithNoRepositoryStillWorks() async throws {
        let folder = try Wiring.scratch()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let global = folder + "/global.config"
        try Wiring.write("[user]\n\tname = Wiring Global\n", to: global)
        let empty = folder + "/empty"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let args = ["config", "--global", "--get", "user.name"]
        #expect(HostGitHardening.profileKind(of: args, hasLocation: false) == .noLocation)
        let result = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await GitRunner().run(args, in: empty)
        }
        #expect(result.status == 0, "\(result.stderr)")
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "Wiring Global")
    }

    /// The Remotes card's list leaves out a remote whose URL `validateURL` refuses (here one that git would read as an
    /// option) and keeps the honest one. Fails before this step: both were listed.
    @Test func aRemoteWithARefusedURLIsNotListed() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try await repo.git.checked(["remote", "add", "origin", "https://example.invalid/team/repo.git"], in: repo.root)
        try Wiring.append("[remote \"odd\"]\n\turl = -oProxyCommand=made-up\n", to: repo.root + "/.git/config")
        let remotes = await GitRemoteManager(git: repo.git).list(in: repo.root)
        #expect(!remotes.contains { $0.name == "odd" })
        #expect(remotes.map(\.name) == ["origin"])
    }

    /// The error `openPullRequest` throws for a remote that is not GitHub's carries the credential-free form of the URL
    /// (`ProjectDescriptor.publishableCloneURL`), or `origin` when there is none: the token and the user-info never
    /// reach its text. (The call itself provisions the Managed Git credential first, so the test builds the error the
    /// way the call does.) Fails before this step: the text was "Not a GitHub repository: <raw URL>".
    @Test func aRemoteURLInAnErrorTextIsRedacted() {
        for raw in [
            "https://someone:\(Self.token)@example.invalid/team/repo.git", "ssh://someone@example.invalid/\(Self.token)?x",
            "-o\(Self.token)",
        ] {
            let shown = GitHubAPIError.invalidRepoRemote(ProjectDescriptor.publishableCloneURL(raw) ?? "origin").description
            #expect(!shown.contains("someone:") && !shown.contains("@example.invalid"), "\(shown)")
            if raw.hasPrefix("https://") { #expect(!shown.contains(Self.token)) }
        }
    }

    // MARK: Wiring (A): the one `lfs/` walk of a call

    /// Inside an agent-writable root, with an LFS filter from the user's global file (so a filter reaches git) and a link
    /// below `<C>/lfs`, a `status` (a verb that can start git-lfs) is refused with `linkBelowRoot` before git runs.
    /// Fails before this step: since round 6e's resolver no longer walks `lfs/`, nothing did, and `status` ran.
    @Test func aLinkBelowLFSRefusesAStatusInsideARoot() async throws {
        // Integration round 5a (class F): the user's global file is in place from the start, before the repository's
        // set-up calls go through the app's runner. The user-program listing is cached per repository (up to 300 s; it
        // does not watch the global file a test names), so a global bound only around `status` was never read; the
        // premise held only on a Mac whose own global file defines `filter.lfs` (which the item-(a) default no longer lets
        // a test read).
        let globalFolder = try Wiring.scratch()
        defer { try? FileManager.default.removeItem(atPath: globalFolder) }
        let global = globalFolder + "/global.config"
        try Wiring.write(
            "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n"
                + "\tprocess = git-lfs filter-process\n\trequired = true\n", to: global)
        try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            let repo = try await GitTestRepo(controlled: true)
            defer { repo.cleanup() }
            let victim = repo.container + "/victim"
            try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                atPath: repo.root + "/.git/lfs/objects", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: repo.root + "/.git/lfs/objects/ab", withDestinationPath: victim)
            do {
                try await HostGitLFS.$testSearchPath.withValue([]) {
                    _ = try await repo.git.run(["status", "--porcelain"], in: repo.root)
                }
                Issue.record("expected the lfs/ walk to refuse")
            } catch let refusal as HostGitRefusal {
                guard case .location(.linkBelowRoot, _) = refusal else {
                    Issue.record("unexpected refusal \(refusal)")
                    return
                }
            }
        }
    }

    // MARK: Item 6: the `host-git` folder's mode

    /// The app's own folder and file are owner-only (0700, 0600) after a write, whatever the umask; a folder and file of
    /// the user's left group-writable (an older build, a wide umask) are repaired by the load through descriptors and are
    /// NOT damaged; a link in place of the folder still is. Fails before this step: the group-writable folder read as
    /// damaged (nothing exempt, deletions refused).
    @Test func theAppsOwnFolderIsRepairedNotDamaged() throws {
        let dataRoot = try Wiring.scratch()
        defer { try? FileManager.default.removeItem(atPath: dataRoot) }
        let url = URL(fileURLWithPath: dataRoot, isDirectory: true)
        let folder = dataRoot + "/host-git"
        let file = folder + "/remembered-roots.json"
        #expect(AppStore.storeHostGitRememberedRoots(["/nucleic-tests-6ew/gone"], dataRoot: url))
        #expect(Wiring.mode(folder) == 0o700 && Wiring.mode(file) == 0o600)

        #expect(chmod(folder, 0o775) == 0 && chmod(file, 0o664) == 0)
        let loaded = AppStore.loadHostGitRememberedRootsChecked(dataRoot: url)
        #expect(!loaded.damaged)
        #expect(loaded.roots == ["/nucleic-tests-6ew/gone"])
        #expect(Wiring.mode(folder) == 0o700 && Wiring.mode(file) == 0o600)

        // Made wide by another creator, then written: 0700 on the descriptor.
        #expect(chmod(folder, 0o777) == 0)
        #expect(AppStore.storeHostGitRememberedRoots(["/nucleic-tests-6ew/gone", "/nucleic-tests-6ew/b"], dataRoot: url))
        #expect(Wiring.mode(folder) == 0o700 && Wiring.mode(file) == 0o600)

        // A link in place of the folder stays damaged, and nothing is written through it.
        let elsewhere = dataRoot + "/elsewhere"
        try FileManager.default.moveItem(atPath: folder, toPath: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: elsewhere)
        #expect(AppStore.loadHostGitRememberedRootsChecked(dataRoot: url).damaged)
        #expect(!AppStore.storeHostGitRememberedRoots(["/nucleic-tests-6ew/c"], dataRoot: url))
    }

    // MARK: Items 2(b) and 3: the recovery list's texts

    /// The structured newer-build settlement becomes an item marked as such, whose text is the app's own. Round 6f
    /// (RC-11, class T; it pinned "never offered for discarding"): it is offered for discarding only behind a warning: it
    /// keeps its own newer-build text (not the rejected-record text), and the list's row for it carries the warning. The
    /// same file listed as merely unreadable (even with a reason that reads like the newer-build text) is offered with
    /// the rejected-record text and no warning: the decision is the structured case, not a text. Fails before this step:
    /// the switch had no arm for the case (the file did not compile), and the decision was a text match.
    @Test func aNewerBuildsRecordIsMarkedAndOfferedForDiscardOnlyWithAWarning() throws {
        let common = try Wiring.scratch()
        defer { try? FileManager.default.removeItem(atPath: common) }
        let journal = GitOperationJournal(commonDir: common)
        try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        let path = journal.directory + "/gop-newer.json"
        try Wiring.write("{}", to: path)

        var newer = try #require(GitRecoveryScanner.item(for: .newerBuild(path: path, version: 99), repository: common))
        #expect(newer.kind == .journalUnreadable && newer.fromNewerBuild)
        #expect(newer.summary.contains(GitRecoveryText.newerBuildMarker) && newer.summary.contains("99"))
        GitRecoveryText.offerDiscard(&newer, journal: journal)
        #expect(newer.discardAction == HostGitRecoveryTexts.discardAction && newer.discardListed != nil)
        #expect(newer.fromNewerBuild && newer.summary.contains(GitRecoveryText.newerBuildMarker))
        // What makes it safe: the row for it carries the warning, so the list never offers a plain Discard for it.
        let newerRow = try #require(GitRecoveryPresentation.rows(items: [newer], projects: []).first)
        #expect(newerRow.discardTitle == HostGitRecoveryTexts.discardAction)
        #expect(newerRow.discardWarning == GitRecoveryPresentation.newerBuildDiscardWarning)

        var plain = try #require(GitRecoveryScanner.item(
            for: .unreadable(path: path, reason: "schema 99 is newer than this build"), repository: common))
        GitRecoveryText.offerDiscard(&plain, journal: journal)
        #expect(plain.discardAction == HostGitRecoveryTexts.discardAction)
        #expect(!plain.fromNewerBuild)
        let plainRow = try #require(GitRecoveryPresentation.rows(items: [plain], projects: []).first)
        #expect(plainRow.discardWarning == nil)
    }

    /// The reason a deferred settlement carries for either autostash (merge, rebase) is recognised as the app's own text,
    /// in the one form its producer gives (`HostGitAutostashKept.recoveryReason`), not shown behind "recorded in the
    /// repository:". The rebase text leads with `git rebase --quit` and warns off `--continue`/`--abort`. Fails before
    /// this step: the rebase reason was shown behind the label and advised `--continue`/`--abort` first.
    @Test func bothAutostashReasonsAreTheAppsOwnAndTheRebaseOneLeadsWithQuit() throws {
        for verb in ["merge", "rebase"] {
            let reason = HostGitAutostashKept(verb: verb).recoveryReason
            #expect(GitRecoveryText.failure(reason) == reason, "\(verb)")
        }
        let text = HostGitRecoveryTexts.rebaseAutostashKept(subject: HostGitRefusal.thisRepository)
        // Round 6h (H3-D159, H3-D170): no command at all; the way out is the app's action End Rebase, which ends the
        // rebase without bringing the changes back. `--continue` and `--abort` are not named.
        let action = try #require(text.range(
            of: "Choose \(HostGitRecoveryTexts.endRebaseAction) on its item in the list of interrupted git operations"))
        // round 6i (class T): M16b-rebase'
        let without = try #require(text.range(of: "ends the rebase without bringing the changes back"))
        #expect(action.lowerBound < without.lowerBound)
        #expect(!text.contains("--continue") && !text.contains("--abort") && !text.contains("`git"))
        // No path at all (round 6h: no command span is left to remove).
        #expect(!HostGitTypesTests.withoutAgentCommandSpans(text).contains("/"))
    }
}

/// Small helpers of this file.
private enum Wiring {
    static func scratch() throws -> String {
        let path = NSTemporaryDirectory() + "nucleic-tests-6ew-" + UUID().uuidString.prefix(8).lowercased()
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    static func append(_ text: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// The permission bits of `path` (`lstat`), or -1.
    static func mode(_ path: String) -> Int {
        var info = stat()
        guard lstat(path, &info) == 0 else { return -1 }
        return Int(info.st_mode & 0o777)
    }

    /// Plain git (never the app's runner), with no system or global configuration and no variable that names a
    /// repository: what an inert query ran before this step. Its standard output; throws on a non-zero exit.
    static func plainGit(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_CONFIG_PARAMETERS",
                    "GIT_CONFIG_COUNT"] {
            environment[key] = nil
        }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

#endif
