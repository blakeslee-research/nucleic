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

// Round 6g of slice H3, writer W3 (.orchestra-notes/h3-6g-plan.md, section 3, W3): the user listing that never makes git
// open a file the repository's config includes (decision a1, RC6f-5), `config.worktree` in the resolver's file checks
// (H3-D150), the carried keys of RC6f-6 (the first `remote.<n>.url`, the LFS push keys), `-`-named remotes from every
// source (H3-D158), the replay of `remote set-url` on a multi-URL remote, and the repository lock's tests (RC-T2, RC-T3).
// Each test names the one edit that makes it fail. Everything lives in a fresh temporary folder with its own data root;
// real git runs only there (bounded, no system config, a global config the test writes or none, except the FIFO test,
// which uses the runner's own inert probe exactly as the app does, with the global file bound through
// `GitRunner.HostGitTestHooks.$userGlobalConfig`). A FIFO is never opened for reading by a test: the FIFO watcher only
// tries a non-blocking open for writing, which succeeds only while some process has the FIFO open for reading. The lock
// tests use their own in-process lock registry (`HostGitRepositoryLock.$testProcess`). No wait is unbounded.

#if DEBUG && !os(Windows)

@Suite("Host git round 6g: the user listing, config.worktree, carried keys, the repository lock", .hostGitTestTrust)
struct HostGitProfileRoundSixGTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: Decision a1 (RC6f-5): the listing inside roots never opens a repository include

    /// A repository inside an agent-writable root whose `<C>/config` includes a FIFO. Its profile is built with the
    /// runner's real inert probe (`GitRunner.inertProbe`, `git --no-pager`, DEBUG probe bound 3 s): it builds with the
    /// user's own global record in `S/global`, and NO process ever opened the FIFO for reading during the build (a
    /// watcher thread tries `open(O_WRONLY | O_NONBLOCK)` every millisecond, which succeeds only while a reader has it
    /// open, and so also lets a reader that did open it go on at once: the test cannot hang). Round 6h (review Y, Y-T1):
    /// no time assertion; `opened == 0` is the proof (the build's duration depends on the machine).
    /// Fails with `HostGitReadRepository.userScopeListing`'s inside-roots branch back to the single
    /// `UserListingCache.listing` (HostGitReadRepository.swift, `userScopeListing`): git lists the repository's config
    /// with its includes in the work tree and opens the FIFO (the watcher counts it). Fails as well with `makeProbe`'s
    /// `--no-pager` removed (GitRunner.swift): listing B reads the pager setting with the repository's includes.
    @Test(.timeLimit(.minutes(1))) func aFifoIncludeNeverReachesTheListing() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let fifo = scratch.path("files/include-pipe")
        try FileManager.default.createDirectory(atPath: scratch.path("files"), withIntermediateDirectories: true)
        guard mkfifo(fifo, 0o600) == 0 else { throw G6PError(description: "mkfifo failed with errno \(errno)") }
        try g6pAppend("[include]\n\tpath = \"\(fifo)\"\n", to: layout.common + "/config")
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite("[user]\n\tname = Round Six G User\n", to: userGlobal)

        let watch = G6PFifoWatch(fifo)
        watch.start()
        let result = await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
            await GitRunner.HostGitTestHooks.$probeTimeout.withValue(3) {
                let probe = await GitRunner().inertProbe(trust: layout.trust)
                return await HostGitReadRepository.readLocation(
                    for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
                    dataRoot: layout.dataRoot, probe: probe)
            }
        }
        watch.stop()
        #expect(watch.opened == 0, "a process opened the FIFO the repository's config includes")
        let built = try result.get()
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["user.name"] == ["Round Six G User"], "the user's own global record")
    }

    /// The two calls inside roots, as sent (a stand-in records them): A, `config --show-scope --show-origin --includes -z
    /// --list` in the app's empty folder, then B, `config --global --includes --show-scope --show-origin -z --list` in the
    /// work tree. Only A's `system` records and B's `global` records are kept (A's `global` and B's `system` records here
    /// carry other values, which must not appear). B failing while A listed no global record is an empty global scope
    /// (no global file: `--global` exits 128 for a missing one): the profile builds with the system record (pin).
    @Test(.timeLimit(.minutes(1))) func aMissingGlobalFileIsAnEmptyGlobalScope() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let system = scratch.path("etc/gitconfig")
        try g6pWrite("", to: system)
        let calls = G6PCalls()
        let base = g6pProbe(global: "/dev/null")
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            guard arguments.contains("--show-scope") else { return try await base(arguments, cwd) }
            calls.record(arguments, cwd)
            if arguments.contains("--global") { throw G6PError(description: "no global file (stand-in)") }
            return "system\0file:\(system)\0user.name\nSystem Name\0"
        }
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        #expect(calls.all.map(\.arguments) == [
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--list"],
            ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"],
        ])
        #expect(calls.all.map(\.cwd) == [empty, layout.repo])
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["user.name"] == ["System Name"])
    }

    /// B failing while A listed a `global` record (a global file exists, so B's failure is a real one) makes the profile
    /// unavailable (`unreadableConfig`, M11), never a profile without the user's global settings (pin).
    @Test(.timeLimit(.minutes(1))) func aBrokenGlobalFileFailsTheProfile() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite("[user]\n\tname = Global Name\n", to: userGlobal)
        let base = g6pProbe(global: "/dev/null")
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            guard arguments.contains("--show-scope") else { return try await base(arguments, cwd) }
            if arguments.contains("--global") { throw G6PError(description: "a broken global file (stand-in)") }
            return "global\0file:\(userGlobal)\0user.name\nGlobal Name\0"
        }
        let result = await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe)
        #expect(result == .failure(.unreadableConfig))
    }

    /// Each call contributes only its own scope, byte for byte: A's `system` record and B's `global` record reach
    /// `S/global`; A's `global` record and B's `system` record (values that differ) do not (pin of the composition).
    @Test(.timeLimit(.minutes(1))) func eachListingGivesOnlyItsOwnScope() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let system = scratch.path("etc/gitconfig")
        try g6pWrite("", to: system)
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite("", to: userGlobal)
        let base = g6pProbe(global: "/dev/null")
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            guard arguments.contains("--show-scope") else { return try await base(arguments, cwd) }
            if arguments.contains("--global") {
                return "system\0file:\(system)\0user.name\nFrom B System\0"
                    + "global\0file:\(userGlobal)\0user.email\nb@example.invalid\0"
            }
            return "system\0file:\(system)\0user.name\nFrom A System\0"
                + "global\0file:\(userGlobal)\0user.email\na@example.invalid\0"
                + "command\0command line:\0user.name\nCommand Name\0"
        }
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["user.name"] == ["From A System"])
        #expect(global["user.email"] == ["b@example.invalid"])
    }

    // MARK: H3-D150: `config.worktree` in the resolver's file checks

    /// Inside a root, `<G>/config.worktree` that is a FIFO is refused (`linkBelowRoot`), for the main checkout (G is C)
    /// and for a linked worktree (G is its admin folder, and only that worktree is refused). The resolver never opens it.
    /// Fails with `"config.worktree"` taken off `ResolverNames.gitDirectoryFiles` (HostGitLocationResolver.swift): both
    /// resolve.
    @Test(.timeLimit(.minutes(1))) func aConfigWorktreeThatIsAFIFOIsRefused() throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let worktree = layout.root + "/wt"
        _ = try G6PGit.output(["worktree", "add", "-q", "-b", "w1", worktree], in: layout.repo)
        func resolves(_ cwd: String) -> Bool {
            if case .success(.some) = HostGitLocationResolver.resolve(
                cwd: cwd, args: ["status"], callerEnvironment: [:], trust: layout.trust)
            {
                return true
            }
            return false
        }
        func refused(_ cwd: String) -> Bool {
            HostGitLocationResolver.resolve(cwd: cwd, args: ["status"], callerEnvironment: [:], trust: layout.trust)
                == .failure(.linkBelowRoot)
        }
        #expect(resolves(layout.repo) && resolves(worktree), "the layout resolves before anything is planted")

        let mainFile = layout.common + "/config.worktree"
        guard mkfifo(mainFile, 0o600) == 0 else { throw G6PError(description: "mkfifo failed with errno \(errno)") }
        #expect(refused(layout.repo), "main checkout")
        #expect(resolves(worktree), "a linked worktree does not read C's config.worktree")
        try FileManager.default.removeItem(atPath: mainFile)

        let adminFile = layout.common + "/worktrees/wt/config.worktree"
        guard mkfifo(adminFile, 0o600) == 0 else { throw G6PError(description: "mkfifo failed with errno \(errno)") }
        #expect(refused(worktree), "linked worktree")
        #expect(resolves(layout.repo), "the main checkout does not read the admin folder")
        try FileManager.default.removeItem(atPath: adminFile)

        // A regular file is fine.
        try g6pWrite("[core]\n\tquotepath = false\n", to: mainFile)
        #expect(resolves(layout.repo))
    }

    // MARK: RC6f-6 (H3-D145): the first `remote.<n>.url`, the LFS push keys

    /// Landing 1b, class P (the supervisor approved it; it replaces round 6g's `onlyTheFirstRemoteURLIsCarried`, which
    /// pinned H3-D145's first-URL rule). The origin pin rule supersedes that rule for a non-exempt location: a repository
    /// inside a root whose `origin` has two `url` values and a `fetch` refspec carries NO `remote.*` key into `S/config`
    /// (so a `[remote "<pinned URL>"]` section cannot apply, fact F10), and profiled git finds no remote at all. The same
    /// repository exempt keeps both `url` values (pin). Fails with the drop off (HostGitReadRepository.swift, `makeContent`,
    /// `isRoutingKeyFromRepository` → `return false`): `S/config` holds the values and git lists the remote.
    @Test(.timeLimit(.minutes(1))) func noRepositoryRemoteKeyIsCarriedAndAnExemptOneKeepsEveryURL() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let first = "https://first.example.invalid/r.git"
        let second = "https://second.example.invalid/r.git"
        try g6pAppend(
            "[remote \"origin\"]\n\turl = \(first)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n\turl = \(second)\n",
            to: layout.common + "/config")
        let probe = g6pProbe(global: "/dev/null")

        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let config = try g6pListing(built.commonDirectory + "/config")
        #expect(config["remote.origin.url"] == nil)
        #expect(config["remote.origin.fetch"] == nil)
        let remotes = try G6PGit.output(
            ["remote"], in: layout.repo, global: built.globalConfigPath, extra: g6pProfiledEnvironment(layout, built))
        #expect(remotes.isEmpty, "profiled git lists a remote of the repository")

        let exempt = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.exemptTrust, keepsRepositoryPrograms: true,
            dataRoot: URL(fileURLWithPath: try scratch.directory("data-exempt")), probe: probe
        ).get()
        let exemptConfig = try g6pListing(exempt.commonDirectory + "/config")
        #expect(exemptConfig["remote.origin.url"] == [first, second])
    }

    /// The repository's own `lfs.pushurl` and `remote.<n>.lfspushurl` (in any letter case of section and variable) do not
    /// reach `S/config` of a repository inside a root, while the user's own values reach `S/global`; an exempt repository
    /// keeps its own. Fails with the two keys taken off `HostGitProfileKeys.userFilesOnly` (HostGitProfile.swift): the
    /// repository's values are in `S/config`. The exempt half fails with them taken off `exemptOnly` or off
    /// `ProfileKeyGuard.isExemptKey`'s `lfs` and `remote` arms (HostGitReadRepository.swift).
    @Test(.timeLimit(.minutes(1))) func lfsPushKeysComeFromTheUsersFilesOnly() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        try g6pAppend(
            "[lfs]\n\tpushurl = https://agent-lfs.example.invalid/one\n"
                + "[LFS]\n\tPushURL = https://agent-lfs.example.invalid/two\n"
                + "[remote \"origin\"]\n\turl = https://example.invalid/r.git\n"
                + "\tLfsPushUrl = https://agent-lfs.example.invalid/origin\n",
            to: layout.common + "/config")
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite(
            "[lfs]\n\tpushurl = https://user-lfs.example.invalid/one\n"
                + "[remote \"origin\"]\n\tlfspushurl = https://user-lfs.example.invalid/origin\n",
            to: userGlobal)
        let probe = g6pProbe(global: userGlobal)

        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let config = try g6pListing(built.commonDirectory + "/config")
        #expect(config["lfs.pushurl"] == nil, "\(config.keys.sorted())")
        #expect(config["remote.origin.lfspushurl"] == nil, "\(config.keys.sorted())")
        // Landing 1b, class P (pre-approved shape): the repository's own remote.<n>.url no longer reaches S inside a root.
        #expect(config["remote.origin.url"] == nil)
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["lfs.pushurl"] == ["https://user-lfs.example.invalid/one"])
        #expect(global["remote.origin.lfspushurl"] == ["https://user-lfs.example.invalid/origin"])

        let exempt = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.exemptTrust, keepsRepositoryPrograms: true,
            dataRoot: URL(fileURLWithPath: try scratch.directory("data-exempt")), probe: probe
        ).get()
        let exemptConfig = try g6pListing(exempt.commonDirectory + "/config")
        #expect(exemptConfig["lfs.pushurl"]
            == ["https://agent-lfs.example.invalid/one", "https://agent-lfs.example.invalid/two"])
        #expect(exemptConfig["remote.origin.lfspushurl"] == ["https://agent-lfs.example.invalid/origin"])
    }

    /// Round 6h (review Y, Y6g-1, Y-T4; H3-D167; class T: restated from round 6g's
    /// `theSetURLReplayNeverAddsOrReAddsAURL`, which pinned the loss as correct). The app's own `remote set-url` on a
    /// remote whose repository config holds two `url` values while `S/config` held only the first: with `firstURLOnly`
    /// (the runner's value for every non-exempt profile, the builder's own condition) the three-way rule compares against
    /// `<C>/config` reduced by the first-URL rule, finds it where `S/config` was before the call, and applies the change.
    /// `<C>/config` then holds the new URL ONLY: the second URL is not re-added (`--replace-all` replaced every value)
    /// and nothing else is added. A later change of the first URL by someone else is still contradicted under the same
    /// reduction (nothing written). Without the reduction (the default, as an exempt profile or the launch completion
    /// call it) the same change stays contradicted (pin of the default). With one repository value the change is applied
    /// and replaces it (pin). Fails with the reduction removed (HostGitProfile.swift, `installReplay`:
    /// `let compared = firstURLOnly ? ReplayNarrowing.firstRemoteURLs(current) : current` → `let compared = current`):
    /// `applied == 0`, `contradicted == 1`, `<C>/config` keeps both old URLs.
    @Test(.timeLimit(.minutes(1))) func aSetURLOnAMultiURLRemoteIsSaved() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let probe = g6pProbe(global: "/dev/null")
        let first = "https://first.example.invalid/r.git"
        let second = "https://second.example.invalid/r.git"
        let newURL = "https://new.example.invalid/r.git"
        let plan = HostGitReplayPlan(renames: [], removals: [], changes: [
            HostGitConfigChange(key: "remote.origin.url", values: [newURL]),
        ])
        let before = [HostGitKeyValue(key: "remote.origin.url", value: first)]

        let multi = try G6PLayout(scratch, name: "multi")
        try g6pAppend("[remote \"origin\"]\n\turl = \(first)\n\turl = \(second)\n", to: multi.common + "/config")
        _ = try await HostGitReadRepository.readLocation(
            for: multi.main, userPrograms: .none, trust: multi.trust, keepsRepositoryPrograms: false,
            dataRoot: multi.dataRoot, probe: probe
        ).get()
        let multiIdentity = try #require(HostGitLocationResolver.identity(of: multi.main))

        // The default (no reduction): contradicted, nothing written.
        let unreduced = try await HostGitProfile.applyReplay(
            plan, before: before, location: multi.main, identity: multiIdentity, dataRoot: multi.dataRoot, probe: probe)
        #expect(unreduced.installed && unreduced.applied == 0 && unreduced.contradicted == 1)
        #expect(try g6pListing(multi.common + "/config")["remote.origin.url"] == [first, second])

        // The runner's call for a non-exempt profile: applied, the new URL alone.
        let multiOutcome = try await HostGitProfile.applyReplay(
            plan, before: before, location: multi.main, identity: multiIdentity, dataRoot: multi.dataRoot,
            firstURLOnly: true, probe: probe)
        #expect(multiOutcome.installed)
        #expect(multiOutcome.applied == 1)
        #expect(multiOutcome.contradicted == 0)
        #expect(try g6pListing(multi.common + "/config")["remote.origin.url"] == [newURL])

        // Someone else changed the first URL meanwhile: still contradicted under the reduction, nothing written.
        let other = "https://other.example.invalid/r.git"
        let changed = try G6PLayout(scratch, name: "changed")
        try g6pAppend("[remote \"origin\"]\n\turl = \(other)\n\turl = \(second)\n", to: changed.common + "/config")
        let changedIdentity = try #require(HostGitLocationResolver.identity(of: changed.main))
        let changedOutcome = try await HostGitProfile.applyReplay(
            plan, before: before, location: changed.main, identity: changedIdentity, dataRoot: changed.dataRoot,
            firstURLOnly: true, probe: probe)
        #expect(changedOutcome.applied == 0 && changedOutcome.contradicted == 1)
        #expect(try g6pListing(changed.common + "/config")["remote.origin.url"] == [other, second])

        let single = try G6PLayout(scratch, name: "single")
        try g6pAppend("[remote \"origin\"]\n\turl = \(first)\n", to: single.common + "/config")
        _ = try await HostGitReadRepository.readLocation(
            for: single.main, userPrograms: .none, trust: single.trust, keepsRepositoryPrograms: false,
            dataRoot: single.dataRoot, probe: probe
        ).get()
        let singleIdentity = try #require(HostGitLocationResolver.identity(of: single.main))
        let singleOutcome = try await HostGitProfile.applyReplay(
            plan, before: before, location: single.main, identity: singleIdentity, dataRoot: single.dataRoot,
            probe: probe)
        #expect(singleOutcome.installed)
        #expect(singleOutcome.applied == 1)
        #expect(try g6pListing(single.common + "/config")["remote.origin.url"] == [newURL])
    }

    // MARK: H3-D158: a `-`-named remote from every source

    /// The repository's own `remote.-x.*` is not carried (round 6f's rule, pinned here beside the user's sources).
    @Test(.timeLimit(.minutes(1))) func aDashNamedRemoteFromTheRepositoryIsDropped() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        try g6pAppend(
            "[remote \"origin\"]\n\turl = https://example.invalid/r.git\n[remote \"-x\"]\n\turl = https://example.invalid/x.git\n",
            to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: g6pProbe(global: "/dev/null")
        ).get()
        let config = try g6pListing(built.commonDirectory + "/config")
        // Landing 1b, class P (pre-approved shape): the repository's own remote.<n>.url no longer reaches S inside a root.
        #expect(config["remote.origin.url"] == nil)
        #expect(!config.keys.contains { $0.hasPrefix("remote.-x.") }, "\(config.keys.sorted())")
    }

    /// The user's global file names `remote.-x.url` and `remote.-x.fetch` (beside an ordinary key): neither reaches
    /// `S/global`, the ordinary key does. A `-`-named promisor in the user's file still makes the profile unavailable
    /// (`unwritableEntry`: its hard guard, never a silent drop). Fails with the user-file half removed
    /// (HostGitReadRepository.swift, `makeContent`, the `.filter { … !isDroppedDashNamedRemote(key) }` on `users`):
    /// `S/global` holds `remote.-x.url`.
    @Test(.timeLimit(.minutes(1))) func aDashNamedRemoteFromTheGlobalFileIsDropped() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite(
            "[user]\n\tname = Global Name\n[remote \"-x\"]\n\turl = https://example.invalid/x.git\n"
                + "\tfetch = +refs/heads/*:refs/remotes/x/*\n",
            to: userGlobal)
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: g6pProbe(global: userGlobal)
        ).get()
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["user.name"] == ["Global Name"])
        #expect(!global.keys.contains { $0.hasPrefix("remote.-x.") }, "\(global.keys.sorted())")

        let promisorScratch = try G6PScratch()
        defer { promisorScratch.remove() }
        let promisor = try G6PLayout(promisorScratch)
        let promisorGlobal = promisorScratch.path("home/gitconfig")
        try g6pWrite("[remote \"-p\"]\n\tpromisor = true\n", to: promisorGlobal)
        let refused = await HostGitReadRepository.readLocation(
            for: promisor.main, userPrograms: .none, trust: promisor.trust, keepsRepositoryPrograms: false,
            dataRoot: promisor.dataRoot, probe: g6pProbe(global: promisorGlobal))
        #expect(refused == .failure(.unwritableEntry))
    }

    /// The system file names `remote.-z.url` (a stand-in gives listing A's `system` record): it does not reach
    /// `S/global`, the system file's ordinary key does. Fails with the user-file half removed, as above.
    @Test(.timeLimit(.minutes(1))) func aDashNamedRemoteFromTheSystemFileIsDropped() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let system = scratch.path("etc/gitconfig")
        try g6pWrite("", to: system)
        let base = g6pProbe(global: "/dev/null")
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            guard arguments.contains("--show-scope") else { return try await base(arguments, cwd) }
            if arguments.contains("--global") { return "" }
            return "system\0file:\(system)\0remote.-z.url\nhttps://example.invalid/z.git\0"
                + "system\0file:\(system)\0core.quotepath\nfalse\0"
        }
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["core.quotepath"] == ["false"])
        #expect(!global.keys.contains { $0.hasPrefix("remote.-z.") }, "\(global.keys.sorted())")
    }

    // MARK: RC-T2: the data-root wait and the zero bound

    /// Another task of this process holds the repository's in-process lock and does not let go: `withLock(dataRoot:)`
    /// waits at most until its one deadline (`testWaitBound` 1 s) and throws `repositoryBusy` with one
    /// `site=in-process` line. Raced against 10 s (the holder is released then, so nothing can hang). Fails with
    /// `withLock(dataRoot:site:bound:)` back to the plain `withLock` (HostGitReadRepository.swift): still waiting at 10 s.
    @Test(.timeLimit(.minutes(1))) func aDataRootWaitEndsAtItsDeadline() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        let hash = HostGitProfile.repositoryKey(commonDirectory: scratch.path("nowhere/.git"))
        let capture = HostGitLogCapture()
        try await HostGitRepositoryLock.$testProcess.withValue("g6-dataroot-" + UUID().uuidString) {
            try await HostGitRepositoryFileLock.$testWaitBound.withValue(1) {
                try await HostGitNotices.$testCapture.withValue(capture) {
                    let lock = HostGitRepositoryLock.forRepository(hash: hash)
                    let gate = G6PGate()
                    let holder = Task { await lock.withLock { await gate.wait() } }
                    try await g6pWaitUntil { lock.isHeld }
                    let started = Date()
                    let raced: G6PRaced<Result<String, HostGitProfileFailure>> = await g6pRace(gate) {
                        do {
                            return .success(try await lock.withLock(dataRoot: dataRoot, site: "g6-test") { "ran" })
                        } catch let failure as HostGitProfileFailure {
                            return .failure(failure)
                        } catch {
                            return .failure(.buildFailed)
                        }
                    }
                    let elapsed = Date().timeIntervalSince(started)
                    gate.open()
                    await holder.value
                    guard case .finished(let result) = raced else {
                        Issue.record("withLock(dataRoot:) was still waiting for the in-process lock after 10 s")
                        return
                    }
                    #expect(result == .failure(.repositoryBusy))
                    #expect(elapsed < 10)
                    #expect(capture.lines.contains {
                        $0.line.contains("hostgit.profile.busy") && $0.line.contains("site=in-process")
                    })
                    try await g6pWaitUntil { !lock.isHeld }
                    #expect(lock.testWaiterCount == 0)
                }
            }
        }
    }

    /// Round 6f's deviation, pinned: a `bound: 0` caller (the launch sweep, launch recovery) still waits for this
    /// process's own holder up to the context's bound (`testWaitBound` 5 s here), then tries `P/.lock` once and runs.
    /// With the in-process deadline taken from `bound` alone (`oneDeadline(atLeast:)` ignoring the context's bound) it
    /// would throw `repositoryBusy` at once.
    @Test(.timeLimit(.minutes(1))) func aZeroBoundStillWaitsForThisProcessHolder() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        let hash = HostGitProfile.repositoryKey(commonDirectory: scratch.path("nowhere/.git"))
        try await HostGitRepositoryLock.$testProcess.withValue("g6-zero-" + UUID().uuidString) {
            try await HostGitRepositoryFileLock.$testWaitBound.withValue(5) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    let lock = HostGitRepositoryLock.forRepository(hash: hash)
                    let gate = G6PGate()
                    let holder = Task { await lock.withLock { await gate.wait() } }
                    try await g6pWaitUntil { lock.isHeld }
                    let waiter = Task { () -> Result<String, HostGitProfileFailure> in
                        do {
                            return .success(try await lock.withLock(dataRoot: dataRoot, site: "g6-zero", bound: 0) {
                                "ran"
                            })
                        } catch let failure as HostGitProfileFailure {
                            return .failure(failure)
                        } catch {
                            return .failure(.buildFailed)
                        }
                    }
                    try await Task.sleep(nanoseconds: 300_000_000)
                    gate.open()
                    await holder.value
                    let outcome = await waiter.value
                    #expect(outcome == .success("ran"))
                    try await g6pWaitUntil { !lock.isHeld }
                }
            }
        }
    }

    // MARK: RC-T3: a release while the timer is between its sleep and `state`

    /// A holder H, a bounded waiter W1 (deadline 100 ms) and an unbounded waiter W2 queued behind it. W1's timer wakes,
    /// and before it takes `state` (`HostGitRepositoryLock.testBeforeExpireTakesState`) H lets go: the release hands the
    /// lock to W1 (removing it from the queue). The timer then resumes nothing: W1 runs exactly once (its continuation
    /// resumed with `true`, a second resume would trap), W2 does not run while W1 holds the lock, and runs once W1 lets go;
    /// the lock ends free with no waiter. Fails if `expire` removes an entry without checking that ITS entry is still
    /// queued (HostGitReadRepository.swift, `expire`: `firstIndex(where: { $0.id == id })` → `waiters.indices.first`):
    /// the timer then resumes W2, which runs while W1 holds the lock.
    @Test(.timeLimit(.minutes(1))) func aReleaseWhileTheTimerWaitsHandsOverOnce() async throws {
        try await HostGitRepositoryLock.$testProcess.withValue("g6-expire-" + UUID().uuidString) {
            try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                let lock = HostGitRepositoryLock.forRepository(hash: "6a6a6a6a6a6a6a6a")
                let holderGate = G6PGate()
                let firstGate = G6PGate()
                let firstRan = G6PFlag()
                let firstHolding = G6PFlag()
                let secondRan = G6PFlag()
                let secondRanWhileFirstHeld = G6PFlag()
                let hookRan = G6PFlag()
                let holder = Task { await lock.withLock { await holderGate.wait() } }
                try await g6pWaitUntil { lock.isHeld }

                // Runs on W1's timer task (cancelled by the release that hands W1 the lock, so it waits without
                // `Task.sleep`, bounded at 5 s each).
                let hook: @Sendable () async -> Void = {
                    g6pBlockingWait { lock.testWaiterCount == 2 }
                    holderGate.open()
                    g6pBlockingWait { firstRan.isSet }
                    hookRan.set()
                }
                let first = Task { () -> Bool in
                    await HostGitRepositoryLock.$testBeforeExpireTakesState.withValue(hook) {
                        do {
                            try await lock.withLock(until: DispatchTime.now().uptimeNanoseconds + 100_000_000) {
                                firstHolding.set()
                                firstRan.set()
                                await firstGate.wait()
                                firstHolding.clear()
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                }
                try await g6pWaitUntil { lock.testWaiterCount == 1 }
                let second = Task {
                    await lock.withLock {
                        if firstHolding.isSet { secondRanWhileFirstHeld.set() }
                        secondRan.set()
                    }
                }
                try await g6pWaitUntil { hookRan.isSet }
                // Time for a wrong timer to resume W2 after the hook returned.
                try await Task.sleep(nanoseconds: 300_000_000)
                #expect(firstRan.isSet)
                #expect(!secondRan.isSet, "W2 ran while W1 held the lock")
                #expect(!secondRanWhileFirstHeld.isSet)
                firstGate.open()
                let firstTookIt = await first.value
                #expect(firstTookIt, "W1 was handed the lock")
                await holder.value
                await second.value
                #expect(secondRan.isSet)
                #expect(!secondRanWhileFirstHeld.isSet)
                try await g6pWaitUntil { !lock.isHeld }
                #expect(lock.testWaiterCount == 0)
            }
        }
    }
}

// MARK: - Helpers (this file's own)

private struct G6PError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct G6PScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6g-p-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw G6PError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`): no system config, `global` as the global config, no hooks, `extra`
/// added to the environment; bounded at 60 s (killed after it); output through a file (no pipe to fill).
private enum G6PGit {
    static func output(
        _ arguments: [String], in directory: String, global: String = "/dev/null", extra: [String: String] = [:]
    ) throws -> String {
        let outPath = NSTemporaryDirectory() + "/hostgit-6g-p-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw G6PError(description: "could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = global
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? handle.close()
            throw error
        }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                try? handle.close()
                throw G6PError(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        // As the runner's probe: status 1 of a `config` get form is "not found".
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw G6PError(description: "git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

/// The builder's probe: real git with `global` as the user's global config.
private func g6pProbe(global: String) -> @Sendable ([String], String) async throws -> String {
    { arguments, cwd in try G6PGit.output(arguments, in: cwd, global: global) }
}

/// git run as the app's runner runs a profiled call in the main checkout (3.12.3): `GIT_DIR` the real git directory,
/// `GIT_COMMON_DIR` the profile, the work tree; the global file is passed to `G6PGit.output` apart.
private func g6pProfiledEnvironment(_ layout: G6PLayout, _ profile: HostGitReadLocation) -> [String: String] {
    ["GIT_DIR": layout.common, "GIT_COMMON_DIR": profile.commonDirectory, "GIT_WORK_TREE": layout.repo]
}

/// An agent-writable root `<scratch>/<name>-q` (or `<scratch>/q`) holding a recorded repository `…/r` with one commit on
/// `main`, and a data root outside it.
private struct G6PLayout {
    let root: String
    let repo: String
    let dataRoot: URL

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var exemptTrust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: [common])
    }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: G6PScratch, name: String? = nil) throws {
        let prefix = name.map { $0 + "-" } ?? ""
        root = try scratch.directory(prefix + "q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory(prefix + "data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try G6PGit.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try G6PGit.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `git config --file <path> --null --list`, as key → values in file order (a valueless entry is nil). Split as H3-D88
/// says (a test-side copy, so the test does not read the code under test's own parser).
private func g6pListing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try G6PGit.output(["config", "--file", path, "--null", "--list"], in: directory)
    var result: [String: [String?]] = [:]
    for entry in Array(output.utf8).split(separator: 0) {
        guard let newline = entry.firstIndex(of: 0x0A) else {
            result[String(decoding: entry, as: UTF8.self), default: []].append(nil)
            continue
        }
        let key = String(decoding: entry[..<newline], as: UTF8.self)
        result[key, default: []].append(String(decoding: entry[(newline + 1)...], as: UTF8.self))
    }
    return result
}

private func g6pWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func g6pAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

/// Polls `condition` every 2 ms for at most 5 s; throws when it never held.
private func g6pWaitUntil(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<2_500 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    if condition() { return }
    throw G6PError(description: "a condition did not hold within 5 s")
}

/// Polls `condition` every millisecond for at most 5 s without `Task.sleep` (for a task that may be cancelled). Returns
/// either way; the caller's assertions tell a condition that never held.
private func g6pBlockingWait(_ condition: () -> Bool) {
    for _ in 0..<5_000 {
        if condition() { return }
        usleep(1_000)
    }
}

/// What a race against the 10 s timer gave.
private enum G6PRaced<Value: Sendable>: Sendable {
    case finished(Value)
    case timedOut
}

/// `operation` raced against 10 s; `gate` is opened as soon as either ends, so an operation still waiting behind a
/// parked holder ends too before this returns.
private func g6pRace<Value: Sendable>(
    _ gate: G6PGate, _ operation: @escaping @Sendable () async -> Value
) async -> G6PRaced<Value> {
    await withTaskGroup(of: G6PRaced<Value>.self) { group in
        group.addTask { .finished(await operation()) }
        group.addTask {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return .timedOut
        }
        let first = await group.next() ?? .timedOut
        gate.open()
        group.cancelAll()
        for await _ in group {}
        return first
    }
}

/// A one-shot gate a parked lock holder waits on; `open()` lets it (and any later waiter) through. Idempotent.
private final class G6PGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if opened { return true }
                parked.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func open() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            let waiting = parked
            parked = []
            return waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

private final class G6PFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.withLock { value = true }
    }

    func clear() {
        lock.withLock { value = false }
    }

    var isSet: Bool { lock.withLock { value } }
}

/// The calls a stand-in probe was given, with their working directories.
private final class G6PCalls: @unchecked Sendable {
    struct Call {
        let arguments: [String]
        let cwd: String
    }

    private let lock = NSLock()
    private var calls: [Call] = []

    func record(_ arguments: [String], _ cwd: String) {
        lock.withLock { calls.append(Call(arguments: arguments, cwd: cwd)) }
    }

    var all: [Call] { lock.withLock { calls } }
}

/// Watches a FIFO from a thread of its own: every millisecond it tries `open(O_WRONLY | O_NONBLOCK)`, which succeeds only
/// while some process has the FIFO open for reading (a reader blocked in its own `open` included); each success is
/// counted and the descriptor closed at once (the reader then reads end-of-file and goes on). It never opens for reading.
private final class G6PFifoWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var finished = false
    private var openedCount = 0
    private let path: String

    init(_ path: String) {
        self.path = path
    }

    func start() {
        let thread = Thread { [self] in
            while !self.isStopping {
                let descriptor = open(self.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
                if descriptor >= 0 {
                    self.lock.withLock { self.openedCount += 1 }
                    _ = close(descriptor)
                }
                usleep(1_000)
            }
            self.lock.withLock { self.finished = true }
        }
        thread.start()
    }

    /// Stops the thread and waits for it (at most 5 s).
    func stop() {
        lock.withLock { stopping = true }
        g6pBlockingWait { lock.withLock { finished } }
    }

    var opened: Int { lock.withLock { openedCount } }

    private var isStopping: Bool { lock.withLock { stopping } }
}

#endif
