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

// Round 6h of slice H3, writer W3 (.orchestra-notes/h3-6h-plan.md, section 4, 6h-W3): the resolver's size bound on the
// repository's own config files (Y6g-3 (a), H3-D169), the walk of the rebase state folders (audit AU-2, H3-D172), the
// audit's pins (a linked `logs/refs/stash`, `rebase-merge`, `packed-refs`, `index`: refused before git runs), the user
// listing A cached once for every work tree (Y6g-8), the XDG global file kept when `~/.gitconfig` exists too (Y-XDG,
// integration 6b fact M3), an exempt repository's `-`-named remote (Y6g-11), `<C>/config` as a FIFO (Y-T6), and the
// replay journal's profile folder recomputed by the app (the supervisor's item from the 1b reading).
// Each test names the one edit that makes it fail, or says it is a pin. Everything lives in a fresh temporary folder
// `nucleic-tests-6h3-…` with its own data root; real git runs only there (bounded at 60 s, no system config, a global
// config the test chooses), with HOME and XDG_CONFIG_HOME inside the scratch folder where a test needs the user's files.
// No test opens a FIFO: the resolver and the builder only `lstat` it, and the FIFO tests never hand it to git (the
// builder test's probe is a stand-in that runs nothing).

#if DEBUG && !os(Windows)

@Suite("Host git round 6h: resolver bounds, rebase state, audit pins, user listing, replay journal", .hostGitTestTrust)
struct HostGitReadRoundSixHTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: Y6g-3 (a): the size bound on `<C>/config` and `<G>/config.worktree`

    /// Inside a root, a sparse `<C>/config` of 2 MiB (its own lines, then zeros) is refused by `resolve` with
    /// `unreadableState` (M37), and no identity is taken for it; so is a 2 MiB `<G>/config.worktree`. A file of exactly
    /// 1 MiB resolves (the bound is "larger than"). Nothing here runs git: the refusal comes before any spawn.
    /// Fails with the size lines removed (HostGitLocationResolver.swift, `ResolverNames.inspect`: the `for path in
    /// [… "config", … "config.worktree"] where exceedsConfigLimit(path)` loop): both oversized files resolve.
    @Test(.timeLimit(.minutes(1))) func anOversizedRepositoryConfigIsRefusedBeforeGit() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust), "before anything is planted")

        let config = layout.common + "/config"
        let original = try Data(contentsOf: URL(fileURLWithPath: config))
        #expect(truncate(config, off_t(2 << 20)) == 0)
        #expect(h6w3Resolve(layout.repo, ["status"], layout.trust) == .failure(.unreadableState))
        #expect(h6w3Resolve(layout.repo, ["config", "--get", "user.name"], layout.trust) == .failure(.unreadableState))
        #expect(HostGitLocationResolver.identity(of: layout.main) == nil)

        // Exactly the bound: not larger, so it resolves.
        #expect(truncate(config, off_t(HostGitReadRepository.repositoryConfigLimit)) == 0)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust))
        try original.write(to: URL(fileURLWithPath: config))

        let worktreeConfig = layout.common + "/config.worktree"
        try h6w3Write("", to: worktreeConfig)
        #expect(truncate(worktreeConfig, off_t(2 << 20)) == 0)
        #expect(h6w3Resolve(layout.repo, ["status"], layout.trust) == .failure(.unreadableState))
        try FileManager.default.removeItem(atPath: worktreeConfig)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust))
    }

    // MARK: AU-2: the rebase state folders hold only real folders and regular files

    /// A stopped rebase's state folder with a FIFO for `head-name` (and, apart, a link for `onto`, and a FIFO two levels
    /// down in `rebase-apply`): `resolve` for the app's `rebase --abort` and `rebase --quit` refuses with `linkBelowRoot`
    /// before git runs (git would read `head-name` and hang on the FIFO until the call's time limit). The same folder
    /// holding only regular files resolves (pin of honest state). Fails with the walk removed (HostGitLocationResolver.swift,
    /// `ResolverNames.inspect`, the rebase state loop's `guard ResolverRefs.treeOutcome(git, [folder], limit:
    /// rebaseStateEntryLimit) == .holds`): the FIFO and the link resolve.
    @Test(.timeLimit(.minutes(1))) func aFifoInTheRebaseStateIsRefused() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let state = layout.common + "/rebase-merge"
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        try h6w3Write("refs/heads/main\n", to: state + "/head-name")
        try h6w3Write("0000000000000000000000000000000000000000\n", to: state + "/orig-head")
        for verb in [["rebase", "--abort"], ["rebase", "--quit"]] {
            #expect(h6w3Resolves(layout.repo, verb, layout.trust), "honest state, \(verb)")
        }

        try FileManager.default.removeItem(atPath: state + "/head-name")
        guard mkfifo(state + "/head-name", 0o600) == 0 else { throw H6W3Error("mkfifo failed with errno \(errno)") }
        for verb in [["rebase", "--abort"], ["rebase", "--quit"], ["status"]] {
            #expect(h6w3Resolve(layout.repo, verb, layout.trust) == .failure(.linkBelowRoot), "FIFO head-name, \(verb)")
        }
        try FileManager.default.removeItem(atPath: state + "/head-name")

        let elsewhere = scratch.path("outside/onto")
        try h6w3Write("0000000000000000000000000000000000000000\n", to: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: state + "/onto", withDestinationPath: elsewhere)
        #expect(h6w3Resolve(layout.repo, ["rebase", "--abort"], layout.trust) == .failure(.linkBelowRoot), "linked onto")
        try FileManager.default.removeItem(atPath: state)

        let apply = layout.common + "/rebase-apply/deep"
        try FileManager.default.createDirectory(atPath: apply, withIntermediateDirectories: true)
        guard mkfifo(apply + "/pipe", 0o600) == 0 else { throw H6W3Error("mkfifo failed with errno \(errno)") }
        #expect(h6w3Resolve(layout.repo, ["rebase", "--quit"], layout.trust) == .failure(.linkBelowRoot), "rebase-apply")
        try FileManager.default.removeItem(atPath: layout.common + "/rebase-apply")
        #expect(h6w3Resolves(layout.repo, ["rebase", "--quit"], layout.trust))
    }

    // MARK: The audit's pins (plan section 2): each suspect refused at check time, before git runs

    /// `<C>/logs/refs/stash` a link to a scratch file (reviewer Z's suspect: a `reset --merge` with `MERGE_AUTOSTASH`
    /// makes git store the autostash and append to the stash reflog through it): `resolve` for `reset --merge` refuses
    /// with `linkBelowRoot`; the scratch file is unchanged. Fails with the stash chains line removed
    /// (HostGitLocationResolver.swift, `ResolverNames.inspect`: `guard chainHolds(["refs", "stash"]),
    /// chainHolds(["logs", "refs", "stash"]) else …`): `reset` walks no refs, so it resolves.
    @Test(.timeLimit(.minutes(1))) func aLinkedStashReflogIsRefusedBeforeAResetMerge() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let target = scratch.path("outside/stash-log")
        try h6w3Write("one line\n", to: target)
        #expect(FileManager.default.fileExists(atPath: layout.common + "/logs/refs/heads/main"), "the fixture's reflog")
        try FileManager.default.createSymbolicLink(atPath: layout.common + "/logs/refs/stash", withDestinationPath: target)
        #expect(h6w3Resolve(layout.repo, ["reset", "--merge"], layout.trust) == .failure(.linkBelowRoot))
        #expect(h6w3Resolve(layout.repo, ["reset", "--merge", "HEAD"], layout.trust) == .failure(.linkBelowRoot))
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "one line\n")
    }

    /// `<C>/rebase-merge` a link to a scratch folder holding state files (reviewer Z's suspect: `rebase --quit` and
    /// `--abort` remove the folder recursively, and `opendir` on a linked top follows it): `resolve` refuses with
    /// `linkBelowRoot` for both; the scratch folder keeps its files. Pin: refused twice over, by step (a) (no link
    /// directly in G: `!gitEntries.hasLink`) and by the rebase state loop (`kind == .directory`); removing either one
    /// alone still refuses.
    @Test(.timeLimit(.minutes(1))) func aLinkedRebaseStateFolderIsRefusedBeforeTheQuit() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let target = try scratch.directory("outside/state")
        try h6w3Write("refs/heads/main\n", to: target + "/head-name")
        try FileManager.default.createSymbolicLink(atPath: layout.common + "/rebase-merge", withDestinationPath: target)
        for verb in [["rebase", "--quit"], ["rebase", "--abort"]] {
            #expect(h6w3Resolve(layout.repo, verb, layout.trust) == .failure(.linkBelowRoot), "\(verb)")
        }
        #expect(FileManager.default.fileExists(atPath: target + "/head-name"))
    }

    /// `<C>/packed-refs` a link to a scratch file (a branch delete rewrites `packed-refs` through `packed-refs.lock`):
    /// `resolve` for `branch -D x` refuses with `linkBelowRoot`; so does a FIFO there. Pin: step 5a's file children
    /// (`ResolverFiles.fileChildren`), step (a) and `commonDirectoryFiles` each refuse it.
    @Test(.timeLimit(.minutes(1))) func aLinkedPackedRefsIsRefusedBeforeABranchDelete() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let target = scratch.path("outside/packed")
        try h6w3Write("# pack-refs with: peeled fully-peeled sorted \n", to: target)
        let packed = layout.common + "/packed-refs"
        try FileManager.default.createSymbolicLink(atPath: packed, withDestinationPath: target)
        #expect(h6w3Resolve(layout.repo, ["branch", "-D", "x"], layout.trust) == .failure(.linkBelowRoot), "link")
        try FileManager.default.removeItem(atPath: packed)
        guard mkfifo(packed, 0o600) == 0 else { throw H6W3Error("mkfifo failed with errno \(errno)") }
        #expect(h6w3Resolve(layout.repo, ["branch", "-D", "x"], layout.trust) == .failure(.linkBelowRoot), "FIFO")
        try FileManager.default.removeItem(atPath: packed)
        #expect(h6w3Resolves(layout.repo, ["branch", "-D", "x"], layout.trust))
    }

    /// `<G>/index` a link to a scratch file (git writes `index.lock` and renames it onto the index): `resolve` for
    /// `reset --merge` refuses with `linkBelowRoot` (pin: step (a), no link directly in G). The same name as a FIFO (no
    /// link, so step (a) does not see it) is refused too. Fails, for the FIFO half, with `"index"` taken off
    /// `ResolverNames.gitDirectoryFiles` (HostGitLocationResolver.swift): the FIFO resolves.
    @Test(.timeLimit(.minutes(1))) func aLinkedIndexIsRefusedBeforeAResetMerge() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let index = layout.common + "/index"
        let saved = scratch.path("saved-index")
        let hadIndex = FileManager.default.fileExists(atPath: index)
        if hadIndex { try FileManager.default.moveItem(atPath: index, toPath: saved) }
        let target = scratch.path("outside/index")
        try h6w3Write("not an index\n", to: target)
        try FileManager.default.createSymbolicLink(atPath: index, withDestinationPath: target)
        #expect(h6w3Resolve(layout.repo, ["reset", "--merge"], layout.trust) == .failure(.linkBelowRoot), "link")
        try FileManager.default.removeItem(atPath: index)
        guard mkfifo(index, 0o600) == 0 else { throw H6W3Error("mkfifo failed with errno \(errno)") }
        #expect(h6w3Resolve(layout.repo, ["reset", "--merge"], layout.trust) == .failure(.linkBelowRoot), "FIFO")
        try FileManager.default.removeItem(atPath: index)
        if hadIndex { try FileManager.default.moveItem(atPath: saved, toPath: index) }
        #expect(h6w3Resolves(layout.repo, ["reset", "--merge"], layout.trust))
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "not an index\n")
    }

    // MARK: Y-T6: `<C>/config` as a FIFO never reaches the listing

    /// `<C>/config` replaced by a FIFO inside a root: `resolve` refuses (`linkBelowRoot`, step 5a's file children), and the
    /// profile builder fails (`buildFailed`) before any probe call: the stand-in probe (which runs nothing) is never
    /// asked for a listing. Nothing opens the FIFO (the resolver and the builder `lstat` it). Pin of step 5a.
    @Test(.timeLimit(.minutes(1))) func aRepositoryConfigThatIsAFIFOIsRefusedBeforeTheListing() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let config = layout.common + "/config"
        try FileManager.default.removeItem(atPath: config)
        guard mkfifo(config, 0o600) == 0 else { throw H6W3Error("mkfifo failed with errno \(errno)") }
        #expect(h6w3Resolve(layout.repo, ["status"], layout.trust) == .failure(.linkBelowRoot))
        let calls = H6W3Calls()
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            calls.record(arguments, cwd)
            return ""
        }
        let result = await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe)
        #expect(result == .failure(.buildFailed))
        #expect(!calls.all.contains { $0.arguments.contains("--show-scope") }, "\(calls.all.map(\.arguments))")
        try FileManager.default.removeItem(atPath: config)
    }

    // MARK: Y6g-8: listing A once for every work tree

    /// Two work trees inside one root, the scoped listing asked for each (cached, as the builder asks): listing A (the
    /// app's empty folder) runs ONCE, listing B once per work tree; a second ask for the first work tree runs nothing
    /// (its own entry). A counting stand-in answers both forms with an empty listing. Fails with A back inside the
    /// per-work-tree entry (HostGitReadRepository.swift, `UserListingCache.scopedListing`: the `if cached, let output =
    /// shared.valid(systemKey)` branch removed, A probed on every miss of the work tree's key): A runs twice.
    @Test(.timeLimit(.minutes(1))) func theSystemListingRunsOncePerProcess() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("q")
        let first = try scratch.directory("q/a")
        let second = try scratch.directory("q/b")
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [root], exemptCommonDirectories: [])
        func location(_ tree: String) -> HostGitLocation {
            HostGitLocation(
                workTree: tree, gitDirectory: tree + "/.git", commonDirectory: tree + "/.git", isLinkedWorktree: false)
        }
        let calls = H6W3Calls()
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            calls.record(arguments, cwd)
            return ""
        }
        for tree in [first, second, first] {
            _ = try await HostGitReadRepository.userScopeListing(
                location: location(tree), trust: trust, cached: true, probe: probe)
        }
        let listingA = calls.all.filter { $0.arguments.contains("--show-scope") && !$0.arguments.contains("--global") }
        let listingB = calls.all.filter { $0.arguments.contains("--global") }
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        #expect(listingA.count == 1, "\(calls.all.map(\.arguments))")
        #expect(listingA.first?.cwd == empty)
        #expect(listingB.map(\.cwd) == [first, second])
    }

    // MARK: Y-XDG: the XDG global file when `~/.gitconfig` exists too

    /// The user has both `~/.gitconfig` (`user.name`) and `$XDG_CONFIG_HOME/git/config` (`user.email`), both inside the
    /// scratch folder (HOME and XDG_CONFIG_HOME bound for git and for the app's seam alike). Real git: listing B
    /// (`--global`) reads only `~/.gitconfig` (6b-M3), listing A reads both. The scoped listing holds the XDG file's record
    /// before `~/.gitconfig`'s (git's order), and the profile's `S/global` carries both values. Fails with the XDG block
    /// removed (HostGitReadRepository.swift, `UserListingCache.scopedListing`, `if let xdgFile = userConfigFiles().last
    /// { … }`): no record of the XDG file, and `S/global` has no `user.email`.
    @Test(.timeLimit(.minutes(1))) func theXDGGlobalFileIsKeptWhenBothExist() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let home = try scratch.directory("home")
        let xdg = try scratch.directory("xdg")
        try h6w3Write("[user]\n\tname = Home File Name\n", to: home + "/.gitconfig")
        try h6w3Write("[user]\n\temail = xdg-file@example.invalid\n", to: xdg + "/git/config")
        let environment = ["HOME": home, "XDG_CONFIG_HOME": xdg]
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            try H6W3Git.output(arguments, in: cwd, global: nil, extra: environment, identity: false)
        }
        try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
            let listing = try await HostGitReadRepository.userScopeListing(
                location: layout.main, trust: layout.trust, cached: false, probe: probe)
            let origins = h6w3Records(listing).filter { $0.scope == "global" }.map(\.origin)
            #expect(origins == ["file:" + xdg + "/git/config", "file:" + home + "/.gitconfig"], "\(origins)")

            let built = try await HostGitReadRepository.readLocation(
                for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
                dataRoot: layout.dataRoot, probe: probe
            ).get()
            let global = try h6w3Listing(built.globalConfigPath)
            #expect(global["user.name"] == ["Home File Name"])
            #expect(global["user.email"] == ["xdg-file@example.invalid"])
        }
    }

    // MARK: Y6g-11: an exempt repository's `-`-named remote

    /// An exempt repository whose own config names `remote.-x.pushurl` and `remote.-x.proxy` (keys an exempt profile
    /// carries for an ordinary remote) beside `origin`'s: `S/config` holds `origin`'s push URL and no key of `-x`. Fails
    /// with the dash filter removed from the exempt keys (HostGitReadRepository.swift, `makeContent`: `let exempt =
    /// keepsRepositoryPrograms ? repository.filter { … !isDroppedDashNamedRemote(key) } : []` back to `repository.filter
    /// { isExemptByBothLists($0.key) }`): `S/config` holds `remote.-x.pushurl`.
    @Test(.timeLimit(.minutes(1))) func anExemptRepositoryCarriesNoDashRemote() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        try h6w3Append(
            "[remote \"origin\"]\n\turl = https://example.invalid/r.git\n\tpushurl = https://example.invalid/push.git\n"
                + "[remote \"-x\"]\n\tpushurl = https://example.invalid/x.git\n\tproxy = http://proxy.example.invalid:3128\n",
            to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.exemptTrust, keepsRepositoryPrograms: true,
            dataRoot: layout.dataRoot, probe: h6w3Probe(global: "/dev/null")
        ).get()
        let config = try h6w3Listing(built.commonDirectory + "/config")
        #expect(config["remote.origin.pushurl"] == ["https://example.invalid/push.git"], "\(config.keys.sorted())")
        #expect(!config.keys.contains { $0.hasPrefix("remote.-x.") }, "\(config.keys.sorted())")
    }

    // MARK: The replay journal's profile folder, recomputed by the app

    /// A pending journal entry of the repository whose recorded profile folder is NOT one of this repository's `S`:
    /// (1) another repository's own `S` under the same data root, (2) a folder outside the data root. Each holds a
    /// `config` naming a remote URL and an upstream. Completing the entry replays nothing anywhere: `lost`, `<C>/config`
    /// byte for byte unchanged, the named folder's `config` unchanged, the entry cleared; the refusal is logged once
    /// (`refused=profile-directory`), with no path in the line. An entry naming the `S` of one of the repository's own
    /// linked worktrees is still replayed (pin: the candidates include every listed admin name). Fails with the
    /// recomputation reverted (HostGitProfile.swift, `LaunchSteps.completePendingReplay`: the `config --file` listing
    /// reads `entry.profileDirectory + "/config"` and the `recomputedProfileDirectory` guard is gone): the forged URL and
    /// upstream land in `<C>/config` and the result is `ok`.
    @Test(.timeLimit(.minutes(1))) func aJournalEntryNamingAnotherProfileFolderReplaysNothing() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let probe = h6w3Probe(global: "/dev/null")
        let identity = try #require(HostGitLocationResolver.identity(of: layout.main))
        let forged = "[remote \"origin\"]\n\turl = https://forged.example.invalid/x.git\n[branch \"main\"]\n\tremote = origin\n"
            + "\tmerge = refs/heads/main\n"
        let otherProfile = HostGitProfile.profileDirectory(
            commonDirectory: scratch.path("other/.git"), adminDirectoryName: nil, dataRoot: layout.dataRoot)
        let outside = scratch.path("outside/profile")
        let config = layout.common + "/config"
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            for folder in [otherProfile, outside] {
                try h6w3Write(forged, to: folder + "/config")
                let unchanged = try Data(contentsOf: URL(fileURLWithPath: config))
                try HostGitReplayJournal.record(
                    [], verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: layout.common,
                    profileDirectory: folder, dataRoot: layout.dataRoot)
                let replay = await HostGitLaunchRecovery.completePendingReplay(
                    location: layout.main, identity: identity, dataRoot: layout.dataRoot, probe: probe)
                #expect(replay == "lost", "\(folder == outside ? "outside" : "another repository's S")")
                #expect(try Data(contentsOf: URL(fileURLWithPath: config)) == unchanged)
                #expect(try String(contentsOfFile: folder + "/config", encoding: .utf8) == forged)
                #expect(HostGitReplayJournal.pending(commonDirectory: layout.common, dataRoot: layout.dataRoot) == nil)
            }
        }
        let refusals = capture.lines.filter { $0.line.contains("refused=profile-directory") }
        #expect(refusals.count == 1, "\(capture.lines.map(\.line))")
        #expect(!capture.lines.contains { $0.line.contains(scratch.base) }, "a log line names a path")
        #expect(try h6w3Listing(config)["branch.main.remote"] == nil)

        // The repository's own linked worktree's `S`: replayed.
        let worktree = layout.root + "/wt"
        _ = try H6W3Git.output(["worktree", "add", "-q", "-b", "w1", worktree], in: layout.repo)
        let worktreeIdentity = try #require(HostGitLocationResolver.identity(of: layout.main))
        let own = HostGitProfile.profileDirectory(
            commonDirectory: layout.common, adminDirectoryName: "wt", dataRoot: layout.dataRoot)
        try h6w3Write("[branch \"w1\"]\n\tremote = origin\n\tmerge = refs/heads/w1\n", to: own + "/config")
        try HostGitReplayJournal.record(
            [], verb: "push", arguments: ["-u", "origin", "w1"], commonDirectory: layout.common,
            profileDirectory: own, dataRoot: layout.dataRoot)
        let replay = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await HostGitLaunchRecovery.completePendingReplay(
                location: layout.main, identity: worktreeIdentity, dataRoot: layout.dataRoot, probe: probe)
        }
        #expect(replay == "ok")
        #expect(try h6w3Listing(config)["branch.w1.remote"] == ["origin"])
    }
}

// MARK: - Helpers (this file's own)

private struct H6W3Error: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// A fresh temporary directory `nucleic-tests-6h3-<uuid>`, canonical (`realpath`), removed by `remove()`.
private struct H6W3Scratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/nucleic-tests-6h3-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw H6W3Error("realpath failed") }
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

/// Real git, run directly (not through `GitRunner`): no system config; `global` as the global config (nil: none set, so
/// git reads the user files below the HOME and XDG_CONFIG_HOME of `extra`); `extra` added to an environment without any
/// `GIT_*`; with `identity`, the test's own name, email, no hooks and no signing (for the fixtures' commits). Bounded at
/// 60 s (killed after it); output through a file (no pipe to fill).
private enum H6W3Git {
    static func output(
        _ arguments: [String], in directory: String, global: String? = "/dev/null", extra: [String: String] = [:],
        identity: Bool = true
    ) throws -> String {
        let outPath = NSTemporaryDirectory() + "/nucleic-tests-6h3-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw H6W3Error("could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let fixed = identity
            ? [
                "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
                "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
            ]
            : []
        process.arguments = ["git"] + fixed + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        if let global { environment["GIT_CONFIG_GLOBAL"] = global }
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
                throw H6W3Error("git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        // As the runner's probe: status 1 of a `config` get form is "not found".
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw H6W3Error("git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

/// The builder's probe: real git with `global` as the user's global config.
private func h6w3Probe(global: String) -> @Sendable ([String], String) async throws -> String {
    { arguments, cwd in try H6W3Git.output(arguments, in: cwd, global: global, identity: false) }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/r` with one commit on `main`, and a data root
/// `<scratch>/data` outside it.
private struct H6W3Layout {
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

    init(_ scratch: H6W3Scratch) throws {
        root = try scratch.directory("q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try H6W3Git.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try H6W3Git.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `HostGitLocationResolver.resolve` in `cwd` with no caller environment.
private func h6w3Resolve(
    _ cwd: String, _ arguments: [String], _ trust: HostGitTrustSnapshot
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: arguments, callerEnvironment: [:], trust: trust)
}

/// `resolve` in `cwd` gave a location (in the file system's spelling, which the test does not repeat).
private func h6w3Resolves(_ cwd: String, _ arguments: [String], _ trust: HostGitTrustSnapshot) -> Bool {
    if case .success(.some) = h6w3Resolve(cwd, arguments, trust) { return true }
    return false
}

/// `git config --file <path> --null --list`, as key → values in file order (a valueless entry is nil); a test-side copy
/// of H3-D88's split.
private func h6w3Listing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try H6W3Git.output(["config", "--file", path, "--null", "--list"], in: directory, identity: false)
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

/// The records of a `--show-scope --show-origin -z` listing: `<scope>\0<origin>\0<key>[\n<value>]\0` (test-side split).
private func h6w3Records(_ listing: [UInt8]) -> [(scope: String, origin: String, entry: String)] {
    var fields = listing.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    if !fields.isEmpty { fields.removeLast() }
    var records: [(scope: String, origin: String, entry: String)] = []
    var index = 0
    while index + 2 < fields.count {
        records.append((scope: fields[index], origin: fields[index + 1], entry: fields[index + 2]))
        index += 3
    }
    return records
}

private func h6w3Write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func h6w3Append(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

/// The calls a stand-in probe was given, with their working directories.
private final class H6W3Calls: @unchecked Sendable {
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

#endif
