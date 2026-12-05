// Round 6i (writer 6i-W1; `.orchestra-notes/h3-6i-w1.md`, plan section 6 "6i-W1" (e)): the argv rule, the resolver, the
// profile's journal and the git lookup.
// - Y6h-1: `remote add` with `--fetch` as git abbreviates it (or `f` in a cluster) walks the refs.
// - Y6h-2: an option before a fetch/clone/ls-remote source that is not known exactly for its verb makes it no bundle.
// - Y6h-3: `update-index --force-remove` read in order.  Y6h-4: `worktree add <path> -<x>` with no branch option.
// - X §7c: `clean -x`/`-X` is a staging form.  C-4: `hash-object -w` in a cluster is not a read.
// - Y §7 X1: a contradicted change makes the replay `lost` (the runner and the launch path).
// - Y §7 X2: calls with no location run without advice and trace2.  Y §7 X3: a failed `xcrun --find git` backs off.
// - Y6h-5: the journal's profile folder by path arithmetic.  Y6h-6: oversized loose refs and reflogs.
// - Y-F4: the pinned address keeps a trailing dot, as git does.
// - The supervisor's firmlink item: the resolver's remembered "found inside" set folds `/System/Volumes/Data`.
// Scratch folders `nucleic-tests-6i1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`); fixed request paths
// under `/nucleic-tests-6i1/` that are never created; nothing touches the real home, data root or control base. Each test
// names the one-edit revert that makes it fail (or says it is a pin). POSIX and DEBUG only (task-local seams).
#if DEBUG && !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6i (6i-W1): the argv rule, the resolver, the journal, the git lookup", .serialized)
struct HostGitHardeningRoundSixITests {
    init() { TestProcessGuards.install() }

    // MARK: Y6h-1

    /// A link at `<C>/refs/tags/deep` in a recorded repository inside a root: every spelling git reads as `--fetch`
    /// (`--f`, `--fe`, `--fetc`, `-f`, `--fetch`, and `-ft` with `-t main`) makes `remote add` walk the refs and refuse
    /// (`linkBelowRoot`); `remote add o u` and `remote add --tags o u` do not walk (they resolve).
    /// Revert (proof, row i-fetch): HostGitLocationResolver.swift `updatesOtherRefs`, the `case "add":` arm back to
    /// `return operands.contains { $0 == "-f" || $0 == "--fetch" }`: the abbreviated and clustered rows resolve.
    @Test func anAbbreviatedFetchOnRemoteAddWalksTheRefs() throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try FileManager.default.createDirectory(atPath: f.common + "/refs/tags", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/refs/tags/deep", withDestinationPath: f.scratch)
        let trust = f.trust()
        var walking: [[String]] = ["--f", "--fe", "--fetc", "-f", "--fetch"].map { ["remote", "add", $0, "o", "u"] }
        walking.append(["remote", "add", "-ft", "main", "o", "u"])
        for args in walking {
            let result = HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust)
            if case .failure(let refusal) = result {
                #expect(refusal == .linkBelowRoot, "\(args)")
            } else {
                Issue.record("\(args): resolved without walking the refs")
            }
        }
        for args in [["remote", "add", "o", "u"], ["remote", "add", "--tags", "o", "u"]] {
            let result = HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust)
            guard case .success(.some) = result else {
                Issue.record("\(args): \(result)")
                continue
            }
        }
    }

    // MARK: Y6h-2

    /// `ls-remote --t origin <file>`: `--t` is no option `ls-remote` knows exactly (git takes it as `--tags`, a boolean),
    /// so the call is no bundle, whatever the absolute regular file outside every root after it: it keeps
    /// `--upload-pack=git-upload-pack` and gets no `file`. Also `-b` (`--branches` for `ls-remote`), `--he` and `--sym`
    /// (round 6j: `--re` is refused by the profile as `--recurse-submodules`'s prefix, restated below). Pins: the
    /// app's own bundle fetch (`fetch --end-of-options <file> <refspec>`) and `clone --bare <file> <dir>` are still
    /// bundles.
    /// Revert (proof, row i-bundle): HostGitHardening.swift `sourceArgument`, the last `return nil` in its loop →
    /// `index += 2; continue` (an unknown option skips a value, round 6h's over-reading): the first rows read `<file>`
    /// as the source and become bundle calls.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func anUnknownOptionBeforeTheSourceIsNoBundle() throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        let file = f.scratch + "/plain-file"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        // Round 6j (supervisor's addendum P1, class T): the `--re` row is no "no bundle" row: `--re` is a byte prefix of
        // `recurse-submodules`, which the profile refuses for every verb (over-inclusive on purpose, pin a10), so the call is
        // refused for THAT reason before any bundle question. The rows that stay the proof are the ones the profile does not
        // refuse: `--t` and `--he`/`--sym` (an abbreviation of an exact flag the verb knows is no exact spelling), `-b` below.
        for args in [
            ["ls-remote", "--t", "origin", file], ["ls-remote", "--he", "origin", file],
            ["ls-remote", "--sym", "origin", file],
        ] {
            let command = try i6Prepared(args)
            #expect(command.arguments.contains("--upload-pack=git-upload-pack"), "\(args)")
            #expect(command.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http", "\(args)")
        }
        // The `--re` row, restated (pin of the profile's stricter answer; a refusal is the safe one): refused as an
        // abbreviation of the refused `--recurse-submodules`, no bundle question reached.
        #expect(i6Refusal(["ls-remote", "--re", "origin", file]) == "ls-remote --recurse-submodules")
        let branches = try i6Prepared(["ls-remote", "-b", "origin", file])
        #expect(branches.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        let appBundle = try i6Prepared(["fetch", "--end-of-options", file, "refs/heads/b:refs/heads/b"])
        #expect(appBundle.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
        #expect(!appBundle.arguments.contains("--upload-pack=git-upload-pack"))
        let bare = try i6Prepared(["clone", "--bare", file, "/nucleic-tests-6i1/dir"], located: false)
        #expect(bare.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
    }

    // MARK: Y6h-3, X §7c, C-4

    /// `update-index f --force-remove` and `update-index --force-remove --no-force-remove f` stage `f` (the clean filter
    /// runs for it); `update-index --force-remove -- f` (the app's form) and `--force-remove f` do not.
    /// Revert (proof, row i-forceremove): HostGitHardening.swift `updateIndexStagesAPath`, round 6h's first line back
    /// (`guard !rest.contains(where: { HostPathBytes.same($0, "--force-remove") }) else { return false }`).
    @Test func updateIndexPathsOutsideForceRemoveAreStaging() {
        #expect(HostGitHardening.isStagingCall(["update-index", "f", "--force-remove"]))
        #expect(HostGitHardening.isStagingCall(["update-index", "--force-remove", "--no-force-remove", "f"]))
        #expect(HostGitHardening.isStagingCall(["update-index", "--force-remove", "--no-f", "--", "f"]))
        #expect(!HostGitHardening.isStagingCall(["update-index", "--force-remove", "--", "f"]))
        #expect(!HostGitHardening.isStagingCall(["update-index", "--force-remove", "f"]))
    }

    /// `clean -ffdX -- a` (the app's own form in `WorktreeManager`) and `clean -x -f` read the exclude files: staging
    /// forms; `clean -fd -- a` and a `-x` after `--` (a path) are not.
    /// Revert (proof, row i-clean): HostGitHardening.swift `isStagingForm`, the `if HostPathBytes.same(verb, "clean"), …
    /// { return true }` block removed.
    @Test func cleanWithExcludesIsAStagingForm() {
        #expect(HostGitHardening.isStagingCall(["clean", "-ffdX", "--", "a"]))
        #expect(HostGitHardening.isStagingCall(["clean", "-x", "-f"]))
        #expect(!HostGitHardening.isStagingCall(["clean", "-fd", "--", "a"]))
        #expect(!HostGitHardening.isStagingCall(["clean", "-f", "--", "-x"]))
    }

    /// `hash-object -wt blob f` and `-tw` write the object: not a read; `hash-object f` is.
    /// Revert (proof, row i-hashobj): HostGitHardening.swift `isReadForm`, the `hash-object` arm back to
    /// `return !before.contains("-w")`.
    @Test func hashObjectWriteClusterIsNotARead() {
        #expect(HostGitHardening.verbClass(of: ["hash-object", "-wt", "blob", "f"]) != .read)
        #expect(HostGitHardening.verbClass(of: ["hash-object", "-w", "f"]) != .read)
        #expect(HostGitHardening.verbClass(of: ["hash-object", "f"]) == .read)
    }

    // MARK: Y6h-4

    /// `worktree add <path> -m` (after `--end-of-options` or `--`, git's commit-ish) with no branch option is refused
    /// (`worktree add`): git's remote-branch guess hands `-m` to a child `git branch` (fact Y-F3). A plain commit-ish is
    /// not refused here.
    /// Round 6j (review Y, Y6i-4; H3-D192; class T, INVERTED by H3-D192): a second operand that starts with `-` is refused
    /// whatever options precede it. Measured on Apple git 2.54: `-b nb`, `--detach --no-detach` and `--orphan --no-orphan`
    /// with `-m` as the second operand all let git rename the current branch. The two rows round 6i expected `nil` for
    /// (`--detach` and `-b nb` before `--end-of-options /w/lane -m`) now expect the refusal; rows added: the `-b nb --`,
    /// `--detach --no-detach` and `--orphan --no-orphan` forms.
    /// Revert (proof, row i-wtadd): HostGitHardening.swift `forwardedBranchName`, the after-loop line back to round 6i's
    /// `if !namesBranchOrDetaches, operands.count == 2, operands[1].utf8.first == 0x2D { return "worktree add" }` (with the
    /// variable): the `-b` and `--detach` rows answer nil.
    @Test func aWorktreeAddWithADashSecondOperandIsRefused() {
        #expect(i6Refusal(["worktree", "add", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "/w/lane", "--", "-m"]) == "worktree add")
        // Inverted by H3-D192 (round 6i expected nil for these two):
        #expect(i6Refusal(["worktree", "add", "--detach", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        // Rows added (Y6i-4):
        #expect(i6Refusal(["worktree", "add", "--detach", "--no-detach", "--end-of-options", "/w/lane", "-m"])
            == "worktree add")
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "--orphan", "--no-orphan", "--", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "--end-of-options", "/w/lane", "main"]) == nil)
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--end-of-options", "/w/lane", "main"]) == nil)
    }

    // MARK: Y §7 X1

    /// The replay's answer: a contradicted change makes it `lost` even when another change applied (then M51 for
    /// `remote`/`config`); otherwise as before.
    /// Revert (proof, row i-contradicted): GitRunner.swift `replayAnswer`, the line `if contradicted > 0 { return
    /// ("lost", applied) }` removed: the first row answers `ok`.
    @Test func aContradictedChangeIsLostEvenWhenAnotherApplied() {
        let mixed = NucleicCore.GitRunner.replayAnswer(installed: true, applied: 1, contradicted: 1, renamesOrRemovals: false)
        #expect(mixed.replay == "lost" && mixed.replayed == 1, "\(mixed)")
        let applied = NucleicCore.GitRunner.replayAnswer(installed: true, applied: 2, contradicted: 0, renamesOrRemovals: false)
        #expect(applied.replay == "ok" && applied.replayed == 2)
        let renamed = NucleicCore.GitRunner.replayAnswer(installed: true, applied: 0, contradicted: 0, renamesOrRemovals: true)
        #expect(renamed.replay == "ok" && renamed.replayed == 0)
        #expect(NucleicCore.GitRunner.replayAnswer(installed: true, applied: 0, contradicted: 0, renamesOrRemovals: false)
            .replay == "none")
        #expect(NucleicCore.GitRunner.replayAnswer(installed: false, applied: 3, contradicted: 0, renamesOrRemovals: true)
            .replay == "lost")
    }

    /// The launch path (`HostGitLaunchRecovery.completePendingReplay`): a crashed `push -u` whose profile holds a refreshed
    /// URL and an upstream, while `<C>/config` already holds a later URL: the upstream lands, the URL is contradicted, and
    /// the answer is `lost` (only LOG18 reads it there).
    /// Revert (proof, row i-contradicted-launch): HostGitProfile.swift `LaunchSteps.completePendingReplay`, the
    /// `return GitRunner.replayAnswer(…)` → round 6h's lines (`guard outcome.installed else { return ("lost", 0) }; if
    /// outcome.applied > 0 || … { return ("ok", outcome.applied) }; return (outcome.contradicted > 0 ? "lost" : "none",
    /// 0)`): the answer is `ok`.
    @Test(.timeLimit(.minutes(1))) func aContradictedChangeIsLostAtLaunchToo() async throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.plain(["config", "remote.origin.url", "https://example.invalid/later.git"])
        let profile = HostGitProfile.profileDirectory(commonDirectory: f.common, adminDirectoryName: nil, dataRoot: f.dataRoot)
        try f.write(
            "[remote \"origin\"]\n\turl = https://example.invalid/refreshed.git\n[branch \"main\"]\n\tremote = origin\n",
            to: profile + "/config")
        try HostGitReplayJournal.record(
            [HostGitKeyValue(key: "remote.origin.url", value: "https://example.invalid/original.git")], verb: "push",
            arguments: ["-u", "origin", "main"], commonDirectory: f.common, profileDirectory: profile,
            dataRoot: f.dataRoot)
        let identity = try f.identity()
        let replay = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await HostGitLaunchRecovery.completePendingReplay(
                location: f.location, identity: identity, dataRoot: f.dataRoot, probe: f.probe)
        }
        #expect(replay == "lost")
        #expect(try f.plain(["config", "branch.main.remote"]) == "origin")
        #expect(try f.plain(["config", "remote.origin.url"]) == "https://example.invalid/later.git")
    }

    // MARK: Y §7 X2

    /// A call with no location (a `clone`, and `version`) runs with `GIT_ADVICE=0` and the three trace2 targets at `0`,
    /// over the inherited and the caller's values.
    /// Revert (proof, row i-noloc): HostGitHardening.swift `baseEnvironment`, the `if !exempt { locked["GIT_ADVICE"] = "0";
    /// locked.merge(trace2Disabled) … }` block in the no-location branch removed.
    @Test func noLocationCallsRunWithoutAdviceAndTrace2() throws {
        let inherited = ["GIT_ADVICE": "1", "GIT_TRACE2": "1", "GIT_TRACE2_EVENT": "/nucleic-tests-6i1/events",
                         "GIT_TRACE2_PERF": "/nucleic-tests-6i1/perf"]
        let caller = ["GIT_TRACE2_EVENT": "/nucleic-tests-6i1/caller-events"]
        let rows = [["clone", "https://example.invalid/r.git", "/nucleic-tests-6i1/agent/clone"], ["version"]]
        for args in rows {
            let environment = try i6Prepared(args, located: false, inherited: inherited, caller: caller).environment
            #expect(environment["GIT_ADVICE"] == "0", "\(args)")
            for key in ["GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF"] {
                #expect(environment[key] == "0", "\(args) \(key)")
            }
        }
    }

    // MARK: Y §7 X3

    #if os(macOS)
    /// The Apple shim's `xcrun --find git` (a stand-in that counts its runs and fails): the first lookup runs it once;
    /// a second lookup inside the back-off (600 s) does not run it again; one with a back-off of 0 s runs it again. The
    /// proof is the count.
    /// Revert (proof, row i-xcrun): HostGitExecutables.swift `resolveThroughXcrun`, the
    /// `HostGitExecutableCache.shared.recordXcrunFailure(forKey: key)` line of the failed run removed: the second lookup
    /// runs `xcrun` again.
    @Test(.timeLimit(.minutes(1))) func aFailedXcrunIsNotRetriedAtOnce() async throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        let bin = f.scratch + "/shim-bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let count = f.scratch + "/xcrun-runs"
        try f.script(bin + "/git", "#!/bin/sh\nexit 0\n")
        try f.script(f.scratch + "/xcrun", "#!/bin/sh\necho run >> '\(count)'\nexit 1\n")
        let shim = HostGitAppleShimPaths(
            shim: bin + "/git", xcrun: f.scratch + "/xcrun", selectionLink: f.scratch + "/no-selection")
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        func runs() -> Int {
            ((try? String(contentsOfFile: count, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        func lookup(backoff: TimeInterval) async -> HostGitExecutable? {
            await HostGitExecutables.$testAppleShim.withValue(shim) {
                await HostGitExecutables.$testVersionBackoff.withValue(backoff) {
                    await HostGitExecutables.$testCaptureTimeout.withValue(10) {
                        await HostGitExecutables.git(searchPath: [bin], trust: trust)
                    }
                }
            }
        }
        let first = await lookup(backoff: 600)
        #expect(first == nil)
        #expect(runs() == 1)
        let held = await lookup(backoff: 600)
        #expect(held == nil)
        #expect(runs() == 1, "a lookup inside the back-off ran xcrun again")
        let after = await lookup(backoff: 0)
        #expect(after == nil)
        #expect(runs() == 2, "after the window it runs again")
    }
    #endif

    // MARK: Y6h-5

    /// A pending entry recorded for a linked worktree whose admin folder was renamed or removed since (no `<C>/worktrees`
    /// entry of that name exists): its `S` is still this repository's (`<P>/wt-<16 hex>`), so it replays (`ok`). The
    /// forged rows of round 6h stay refused: another repository's `S` and a folder outside the data root (`lost`, nothing
    /// written).
    /// Revert (proof, row i-journal): HostGitProfile.swift `recomputedProfileDirectory`, round 6h's body (the main
    /// candidate plus one per name listed in `<C>/worktrees`) back: the first entry is `lost`.
    @Test(.timeLimit(.minutes(1))) func aRenamedAdminFolderStillReplays() async throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let own = HostGitProfile.profileDirectory(
            commonDirectory: f.common, adminDirectoryName: "renamed-away", dataRoot: f.dataRoot)
        try f.write("[branch \"w1\"]\n\tremote = origin\n\tmerge = refs/heads/w1\n", to: own + "/config")
        try HostGitReplayJournal.record(
            [], verb: "push", arguments: ["-u", "origin", "w1"], commonDirectory: f.common, profileDirectory: own,
            dataRoot: f.dataRoot)
        let identity = try f.identity()
        let replay = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await HostGitLaunchRecovery.completePendingReplay(
                location: f.location, identity: identity, dataRoot: f.dataRoot, probe: f.probe)
        }
        #expect(replay == "ok")
        #expect(try f.plain(["config", "branch.w1.remote"]) == "origin")

        let forged = "[branch \"main\"]\n\tremote = forged\n"
        let other = HostGitProfile.profileDirectory(
            commonDirectory: f.scratch + "/other/.git", adminDirectoryName: nil, dataRoot: f.dataRoot)
        for folder in [other, f.scratch + "/outside/profile"] {
            try f.write(forged, to: folder + "/config")
            try HostGitReplayJournal.record(
                [], verb: "push", arguments: ["-u", "forged", "main"], commonDirectory: f.common, profileDirectory: folder,
                dataRoot: f.dataRoot)
            let refused = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                await HostGitLaunchRecovery.completePendingReplay(
                    location: f.location, identity: identity, dataRoot: f.dataRoot, probe: f.probe)
            }
            #expect(refused == "lost", "\(folder == other ? "another repository's S" : "outside")")
        }
        #expect((try? f.plain(["config", "branch.main.remote"])) == nil, "a forged upstream landed")
    }

    // MARK: Y6h-6

    /// In a recorded repository inside a root: (a) HEAD's branch `refs/heads/main` made a sparse 8 KiB file: `status`
    /// resolves to `unreadableState` (M37); (b) `refs/heads/main` back to its size and another loose ref
    /// `refs/heads/other` made 8 KiB: `status` resolves, a ref-walking `branch -f x main` is `unreadableState`; (c) the
    /// stash's reflog made a sparse 64 MiB + 1 file: `status` is `unreadableState`.
    /// Revert (proof, row i-looseref, restated by round 6j for Y6i-2): HostGitLocationResolver.swift
    /// `ResolverNames.inspect`, the size block (`for parts in targets + namedTargets + [["refs", "stash"]] where
    /// limitingSizes { … }`, now placed right after the `chainHolds` loops and BEFORE the D2 reads) removed: (a) gets
    /// `linkBelowRoot` (the D2 read of an 8 KiB loose ref fails) and (c) resolves. Step (a) passes as written once the
    /// block runs before the D2 reads (round 6i had it after them: (a) got `linkBelowRoot`).
    /// Revert (proof, row i-looseref-walk): `ResolverRefs.walkDirectory` (POSIX), the `if let sizeLimit { … }` block
    /// removed: (b)'s `branch` row resolves.
    @Test func anOversizedLooseRefIsRefused() throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        func refusal(_ args: [String]) -> HostGitLocationRefusal? {
            switch HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust) {
            case .failure(let refusal): return refusal
            case .success: return nil
            }
        }
        let main = f.common + "/refs/heads/main"
        let size = try f.size(main)
        try f.truncate(main, to: 8 << 10)
        #expect(refusal(["status"]) == .unreadableState)
        try f.truncate(main, to: size)
        #expect(refusal(["status"]) == nil)

        let other = f.common + "/refs/heads/other"
        try FileManager.default.copyItem(atPath: main, toPath: other)
        try f.truncate(other, to: 8 << 10)
        #expect(refusal(["status"]) == nil)
        #expect(refusal(["branch", "-f", "x", "main"]) == .unreadableState)
        try FileManager.default.removeItem(atPath: other)

        let stashLog = f.common + "/logs/refs/stash"
        try FileManager.default.createDirectory(atPath: f.common + "/logs/refs", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stashLog, contents: nil)
        try f.truncate(stashLog, to: (64 << 20) + 1)
        #expect(refusal(["status"]) == .unreadableState)
    }

    // MARK: Y-F4

    /// The pinned address keeps a trailing `.` as git 2.54 does (`me@example.invalid. ` is `<me@example.invalid.>`);
    /// leading and trailing spaces, `;` and quotes still go. A repository address with the trailing dot is then another
    /// address than the user's (M45 `pinned-identity`).
    /// Revert (proof, row i-dot): HostGitHardening.swift `gitCleanedAddress`, `0x2E` back at the head of `crudMarks`.
    @Test func aTrailingDotIsKeptAsGitKeepsIt() {
        #expect(i6Plan(email: " me@example.invalid. ").pinnedKeyIdentity == "<me@example.invalid.>")
        #expect(i6Plan(email: ".me@example.invalid.").pinnedKeyIdentity == "<.me@example.invalid.>")
        #expect(i6Plan(email: "\"me@example.invalid\";").pinnedKeyIdentity == "<me@example.invalid>")
        #expect(i6Plan(repository: "me@example.invalid.").noticeDetail == "pinned-identity")
        #expect(i6Plan(repository: " me@example.invalid ").noticeDetail == nil)
    }

    // MARK: The firmlink fold (the supervisor's item)

    /// A location remembered as found inside a root under its `/System/Volumes/Data/Users/…` spelling is the same
    /// remembered directory under `/Users/…` (and the reverse), with no root in the current snapshot: the inside-root
    /// checks still apply. An unremembered directory does not count. Pure: no folder is made.
    /// Revert (proof, row i-fold-resolver): HostGitLocationResolver.swift `ResolverPath.foldKey`, its body back to
    /// `HostPathBytes.apfsFoldKey(path)`: the other spelling is not found.
    @Test func aRememberedDirectoryIsFoundUnderItsFirmlinkName() {
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        func location(_ common: String) -> HostGitLocation {
            HostGitLocation(workTree: nil, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        }
        let long = location("/System/Volumes/Data/Users/nucleic-tests-6i1-\(tag)/r/.git")
        let short = location("/Users/nucleic-tests-6i1-\(tag)/r/.git")
        let longB = location("/System/Volumes/Data/Users/nucleic-tests-6i1-\(tag)/b/.git")
        let shortB = location("/Users/nucleic-tests-6i1-\(tag)/b/.git")
        let unknown = location("/Users/nucleic-tests-6i1-\(tag)/c/.git")
        let empty = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        HostGitLocationResolver.testRememberFoundInside(long)
        HostGitLocationResolver.testRememberFoundInside(shortB)
        HostGitTrust.$override.withValue(empty) {
            #expect(HostGitLocationResolver.appliesInsideRootChecks(to: short, trust: empty))
            #expect(HostGitLocationResolver.appliesInsideRootChecks(to: longB, trust: empty))
            #expect(!HostGitLocationResolver.appliesInsideRootChecks(to: unknown, trust: empty))
        }
    }
}

// MARK: - Requests for `prepare` (fixed paths, never created)

private let i6WorkTree = "/nucleic-tests-6i1/agent/project"
private let i6Common = "/nucleic-tests-6i1/agent/project/.git"
private let i6Profile = "/nucleic-tests-6i1/data/host-git/0123456789abcdef/main"

private func i6Request(
    _ arguments: [String], located: Bool = true, inherited: [String: String] = [:], caller: [String: String] = [:]
) -> HostGitSpawnRequest {
    let profileKind = HostGitHardening.profileKind(of: arguments, hasLocation: located)
    let read = profileKind == .appOwned
        ? HostGitReadLocation(commonDirectory: i6Profile, globalConfigPath: i6Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    let location = located
        ? HostGitLocation(workTree: i6WorkTree, gitDirectory: i6Common, commonDirectory: i6Common, isLinkedWorktree: false)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: i6WorkTree,
        location: location, profileKind: profileKind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests-6i1/data/host-git/global", userPrograms: .none, gitLFSPath: nil,
        policy: .standard,
        trust: HostGitTrustSnapshot(recordedCommonDirectories: [i6Common], agentWritableRoots: ["/nucleic-tests-6i1/agent"],
                                    exemptCommonDirectories: []),
        extraPins: [], keepsRepositoryPrograms: false)
}

private func i6Prepared(
    _ arguments: [String], located: Bool = true, inherited: [String: String] = [:], caller: [String: String] = [:]
) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(i6Request(arguments, located: located, inherited: inherited, caller: caller)).get()
}

/// `verbRefusedInProfile`'s argument for `arguments`, nil when `prepare` succeeds (any other refusal is an issue).
private func i6Refusal(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(i6Request(arguments)) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other):
        Issue.record("\(arguments): unexpected refusal \(other)")
        return "unexpected"
    }
}

/// `signingPlan` with the user's signing on (openpgp, a stand-in program, no key), the user's address `email`, the
/// repository's own committer address `repository`.
private func i6Plan(email: String? = "me@example.invalid", repository: String? = nil) -> HostGitHardening.SigningPlan {
    var programs = HostGitUserPrograms.none
    programs.signing = [
        HostGitKeyValue(key: "commit.gpgsign", value: "true"),
        HostGitKeyValue(key: "gpg.program", value: "/nucleic-tests-6i1/user/gpg"),
    ]
    programs.userEmail = email
    programs.repositoryCommitterEmail = repository
    return HostGitHardening.signingPlan(
        arguments: ["commit", "-m", "x"], callerEnvironment: [:], userPrograms: programs, keepsRepositoryPrograms: false,
        defaultPrograms: HostGitHardening.SigningDefaultPrograms(
            gpg: "/nucleic-tests-6i1/bin/gpg", gpgsm: "/nucleic-tests-6i1/bin/gpgsm",
            sshKeygen: "/nucleic-tests-6i1/bin/ssh-keygen"))
}

// MARK: - A real repository

/// `<scratch>/agent/repo` (a recorded repository inside the agent root `<scratch>/agent`) and a data root
/// `<scratch>/data`, below `<tmp>/nucleic-tests-6i1-<8 hex>` (in the file system's spelling). Plain git, bounded.
private final class I6HFixture: Sendable {
    let scratch: String
    let agent: String
    let repo: String
    let dataRoot: URL
    let realGit: String

    var common: String { repo + "/.git" }
    var location: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }
    /// The builder's probe as the launch path is given it in tests: plain git, its standard output whole.
    var probe: @Sendable ([String], String) async throws -> String {
        let git = realGit
        let home = scratch
        return { arguments, cwd in try I6HFixture.run(git, arguments, in: cwd, home: home) }
    }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = I6HFixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = I6HFixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH")
        }
        realGit = found
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try plain(["commit", "-q", "--allow-empty", "-m", "initial"])
    }

    /// Taken by `lstat`, as step 5a's check would.
    func identity() throws -> HostGitLocationIdentity {
        HostGitLocationIdentity(
            common: try I6HFixture.lstatIdentity(common), admin: nil, commondirContent: nil,
            workTree: try? I6HFixture.lstatIdentity(repo), commonChildren: [:])
    }

    /// Plain git in the repository, its trimmed standard output; throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String]) throws -> String {
        try I6HFixture.run(realGit, args, in: repo, home: scratch).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    func script(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func size(_ path: String) throws -> off_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_size
    }

    /// The file at `path` set to `length` bytes (`truncate(2)`: a longer file is sparse).
    func truncate(_ path: String, to length: off_t) throws {
        guard i6Truncate(path, length) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func lstatIdentity(_ path: String) throws -> SessionFileOpen.Identity {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return SessionFileOpen.Identity(info)
    }

    /// Runs `git` bounded (60 s, then terminated); its standard output whole; throws on a non-zero exit.
    static func run(_ git: String, _ args: [String], in cwd: String, home: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": home, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = I6HProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}

/// `truncate(2)` under a name that does not collide with the fixture's own `truncate(_:to:)`.
private func i6Truncate(_ path: String, _ length: off_t) -> Int32 {
    truncate(path, length)
}

/// The child, for the watchdog's queue block.
private final class I6HProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
