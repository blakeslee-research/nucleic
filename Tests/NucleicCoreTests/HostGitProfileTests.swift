// Part R6 of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.2, 3.12.4 and 5.4 R6): the key lists
// and their matcher against the documented-key fixture, the profile's paths, the config replay, the pointer fix-up, the
// worktree administration by descriptor, the replay journal and the launch recovery. Real git runs only in throwaway
// repositories under a fresh temporary directory, directly through `Process` (never through `GitRunner`, part D's), with
// no system or global config. The file uses links and FIFOs, so it is POSIX only.
//
// Suites, by what they reach besides part R6's own code:
//   1. `HostGitProfileTests`: part A only.
//   2. `HostGitProfileAfterPartBTests`: part B (`linkFreePath`, `checkCommonDirectoryChildren`).
//   3. `HostGitProfileAfterPartCTests`: part C (`HostGitExecutables.emptyWorkingDirectory`, `HostGitNotices.repositoryHash`).
//   4. `HostGitProfileAfterPartR1Tests`: parts B, C and R1 (`HostGitRepositoryLock`, `sweepUnrecordedRepositories`).
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@_spi(HostSafety) @testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

// MARK: - Suite 1: needs part A only

@Suite("Host git profile: lists, matcher, paths, replay plan and descriptor files (part R6)")
struct HostGitProfileTests {
    // MARK: The lists against the fixture

    @Test func listsClassifyEveryFixtureKey() throws {
        let keys = try FixtureKeys.load()
        #expect(keys.count > 900)
        var unclassified: [String] = []
        var overlap: [String] = []
        for key in keys {
            let carried = Lists.carriedMatches(key)
            let never = Lists.neverMatches(key)
            if !carried && !never && !Lists.irrelevantMatches(key) { unclassified.append(key) }
            if carried && never { overlap.append(key) }
        }
        #expect(unclassified == [])
        // The one named overlap (3.12.2), settled by precedence: never carried.
        #expect(overlap == ["fetch.fsck.skiplist"])
        #expect(!HostGitProfileKeys.isCarried("fetch.fsck.skiplist"))
        // No literal pattern of either list is matched by the other, but that one.
        for pattern in HostGitProfileKeys.carried where !pattern.contains("*") {
            #expect(!Lists.neverMatches(pattern), "carried \(pattern) is never carried")
        }
        for pattern in HostGitProfileKeys.neverCarried where !pattern.contains("*") && pattern != "fetch.fsck.skiplist" {
            #expect(!Lists.carriedMatches(pattern), "never carried \(pattern) is matched by carried")
        }
        // The two source lists: `userFilesOnly` inside what `carried` matches. Round 6d (honest-use review H2-6) restates
        // the `exemptOnly` invariant. The old one ("inside what `neverCarried` matches, never carried") no longer describes
        // the list: the exempt `http.**` keys are carried, but only from the user's files. The new one still catches a
        // key carried from an agent-writable repository by mistake: every fixture key `exemptOnly` matches is either
        // never carried, or carried only from the user's files, so the builder's `isCarriedFromRepository` (carried and
        // not user-files-only) refuses it for every location that is not exempt.
        for pattern in HostGitProfileKeys.userFilesOnly {
            #expect(HostGitProfileKeys.carried.contains(pattern), "\(pattern)")
        }
        func isUserFilesOnly(_ key: String) -> Bool {
            HostGitProfileKeys.userFilesOnly.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
            }
        }
        for pattern in HostGitProfileKeys.exemptOnly {
            let sample = pattern.replacingOccurrences(of: "**", with: "x").replacingOccurrences(of: "*", with: "https://h.example/")
            let neverCarried = Lists.neverMatches(sample) && !HostGitProfileKeys.isCarried(sample)
            #expect(neverCarried || isUserFilesOnly(sample), "\(pattern)")
        }
        for key in keys where HostGitProfileKeys.exemptOnly.contains(where: {
            HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
        }) {
            let fromRepository = HostGitProfileKeys.isCarried(key) && !isUserFilesOnly(key)
            #expect(!fromRepository, "exempt-only \(key) is carried from every repository")
        }
        // Round 6d: rerere (R6-2) and the two protect switches are never carried, from any source.
        for key in ["rerere.enabled", "rerere.autoupdate", "core.protecthfs", "core.protectntfs"] {
            #expect(Lists.neverMatches(key) && !HostGitProfileKeys.isCarried(key), "\(key)")
        }
    }

    @Test func noCarriedPatternMatchesAProgramKey() throws {
        // git runs `core.fsmonitor` for `commit` even with `-c core.fsmonitor=false` on the command line (2.47.3), so only
        // the lists keep a program key out of the profile. Every such key of the fixture must be matched by
        // `neverCarried` (not merely absent from both lists) and never be carried, whatever the source.
        let suffixes = ["program", "command", "helper", "textconv", "clean", "smudge", "process", "driver"]
        let explicit: Set<String> = [
            "core.fsmonitor", "core.sshcommand", "core.hookspath", "core.editor", "core.pager", "core.askpass",
            "core.gitproxy", "core.alternaterefscommand", "core.fsmonitorhookversion", "sequence.editor", "diff.external",
            "diff.tool", "diff.guitool", "merge.tool", "merge.guitool", "interactive.difffilter", "gc.recentobjectshook",
            "imap.tunnel", "sendemail.smtpserver", "ssh.variant", "web.browser", "man.viewer", "help.browser",
            "instaweb.browser", "instaweb.httpd", "gpg.ssh.defaultkeycommand", "credential.helper",
        ]
        // Names that end like a program key but hold data: `column.clean` (the layout of `git clean`'s listing) and
        // `diff.<driver>.cachetextconv` (a boolean).
        let data: Set<String> = ["column.clean", "diff.<driver>.cachetextconv"]
        let keys = try FixtureKeys.load()
        let programKeys = keys.filter { key in
            guard !data.contains(key) else { return false }
            let name = String(key.split(separator: ".").last ?? "")
            return explicit.contains(key) || key.hasPrefix("alias.") || key.hasPrefix("hook.") || key.hasPrefix("filter.")
                || suffixes.contains { name.hasSuffix($0) }
        }
        #expect(programKeys.count >= 35)
        for key in programKeys {
            #expect(Lists.neverMatches(key), "\(key) is not in neverCarried")
            #expect(!HostGitProfileKeys.isCarried(key), "\(key) is carried")
        }
        // The same keys as a repository or a user file would spell them, with real subsections.
        for key in [
            "core.fsmonitor", "core.hookspath", "filter.crypt.clean", "filter.crypt.smudge", "filter.crypt.process",
            "diff.pdf.textconv", "diff.pdf.command", "merge.ours.driver", "credential.https://h.example/.helper",
            "gpg.ssh.program", "hook.pre-commit.command", "alias.st.command", "trailer.sign.cmd",
            "lfs.customtransfer.x.path", "lfs.extension.x.clean", "remote.origin.uploadpack", "remote.origin.receivepack",
        ] {
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
        }
    }

    // MARK: The matcher

    // MARK: Refusals and the commit pre-check

    /// Fix round 3 of part D, item 7: the second line of the table. `rm` without `-f`/`--force` (delta review 5, MF3);
    /// the sequencer actions, a merge strategy, `submodule`, `sparse-checkout` and `bisect run` (review 5, N1). Every
    /// result is a fixed entry, and the forms the app issues (`rebase --abort`, `merge --abort`, `merge --no-ff -m <msg>`,
    /// `bisect start`, `rm -f`) are not refused. Protects `RefusedForms.rm`, `.sequencerAction`, `.strategy` and the
    /// verb cases of `refusedArgument`.
    @Test func rmWithoutForceAndTheSecondLineAreRefused() {
        #expect(HostGitProfile.refusedArgument(in: ["rm", "--cached", "-q", "--ignore-unmatch", "--", "x"])
            == "rm without --force")
        #expect(HostGitProfile.refusedArgument(in: ["rm", "-q", "--", "-f"]) == "rm without --force")
        #expect(HostGitProfile.refusedArgument(in: ["rm", "-rn", "x"]) == "rm without --force")
        #expect(HostGitProfile.refusedArgument(in: ["rm", "--cached", "-f", "-q", "--", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["rm", "-rf", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["rm", "--force", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["rm", "--forc", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["-c", "a=b", "rm", "x"]) == "rm without --force")

        #expect(HostGitProfile.refusedArgument(in: ["rebase", "--continue"]) == "rebase --continue")
        #expect(HostGitProfile.refusedArgument(in: ["cherry-pick", "--skip"]) == "cherry-pick --skip")
        #expect(HostGitProfile.refusedArgument(in: ["revert", "--continue"]) == "revert --continue")
        #expect(HostGitProfile.refusedArgument(in: ["am", "--continue"]) == "am --continue")
        #expect(HostGitProfile.refusedArgument(in: ["rebase", "--edit-todo"]) == "rebase --edit-todo")
        #expect(HostGitProfile.refusedArgument(in: ["rebase", "--abort"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["rebase", "main"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["merge", "-s", "ours", "x"]) == "merge --strategy")
        #expect(HostGitProfile.refusedArgument(in: ["merge", "-sours", "x"]) == "merge --strategy")
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--strategy=ours", "x"]) == "merge --strategy")
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--strat", "ours", "x"]) == "merge --strategy")
        #expect(HostGitProfile.refusedArgument(in: ["rebase", "-s", "ours", "main"]) == "rebase --strategy")
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--no-ff", "-m", "-s is in the message", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--squash", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--strategy-option=theirs", "x"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["merge", "--abort"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["submodule", "update", "--init"]) == "submodule")
        #expect(HostGitProfile.refusedArgument(in: ["sparse-checkout", "set", "a"]) == "sparse-checkout")
        #expect(HostGitProfile.refusedArgument(in: ["bisect", "run", "make"]) == "bisect run")
        #expect(HostGitProfile.refusedArgument(in: ["bisect", "start"]) == nil)
        for refused in ["rm without --force", "cherry-pick --continue", "merge --strategy", "sparse-checkout"] {
            #expect(refused.count <= 40)
            #expect(refused.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == " ") })
        }
    }

}

extension HostGitProfileTests {
    // MARK: Paths and the listed name

    // MARK: Descriptor files

    @Test func descriptorWritesNeverFollowALink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try scratch.directory("d")
        let outside = try scratch.directory("outside")
        try writeText("keep", to: outside + "/file")
        try makeLink(directory + "/file-link", to: outside + "/file")
        try makeLink(directory + "/dir-link", to: outside)
        try makeLink(directory + "/x.lock", to: outside + "/created-through-link")
        try makeFIFO(directory + "/fifo")

        // The final component of a path is never followed, and an identity that differs refuses.
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.openDirectory(directory + "/dir-link", expected: nil)
        }
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.openDirectory(directory, expected: try lstatIdentity(outside))
        }
        let fd = try HostGitDescriptorFiles.openDirectory(directory, expected: try lstatIdentity(directory))
        defer { HostGitDescriptorFiles.close(fd) }

        // Reads, opens and creations through a link refuse; a FIFO is refused without blocking.
        for name in ["file-link", "fifo", "dir-link"] {
            do {
                _ = try HostGitDescriptorFiles.readRegularFile(named: name, in: fd, limit: 1024)
                Issue.record("\(name) was read")
            } catch let failure as SessionFileOpen.Failure {
                #expect(failure.isNotRegularFile, "\(name): \(failure)")
            }
        }
        #expect(throws: SessionFileOpen.Failure.self) { try HostGitDescriptorFiles.openDirectory(named: "dir-link", in: fd) }
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.openOrCreateDirectory(named: "dir-link", in: fd, mode: 0o755)
        }
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.openOrCreateDirectory(named: "file-link", in: fd, mode: 0o755)
        }
        // git's lock over a dangling link at `<name>.lock`: refused, and nothing appears at the link's target.
        #expect(throws: SessionFileOpen.Failure.self) { try HostGitDescriptorFiles.lock(named: "x", in: fd, retryFor: 0) }
        #expect(!exists(outside + "/created-through-link"))
        // A replace over a link replaces the entry; the link's target keeps its bytes.
        try HostGitDescriptorFiles.replaceFile(named: "file-link", in: fd, contents: Data("new".utf8))
        #expect(readText(outside + "/file") == "keep")
        #expect(readText(directory + "/file-link") == "new")
        #expect(!isLink(directory + "/file-link"))
        // Removal: a link is removed as an entry, never followed, also inside a tree.
        try scratch.directory("d/tree/sub")
        try writeText("x", to: directory + "/tree/sub/f")
        try makeLink(directory + "/tree/inner-link", to: outside)
        try HostGitDescriptorFiles.removeTree(named: "dir-link", in: fd)
        try HostGitDescriptorFiles.removeTree(named: "tree", in: fd)
        try HostGitDescriptorFiles.removeTree(named: "missing", in: fd)
        #expect(!exists(directory + "/dir-link"))
        #expect(!exists(directory + "/tree"))
        #expect(readText(outside + "/file") == "keep")
        // One path component only.
        for name in ["", ".", "..", "a/b", "../outside"] {
            #expect(throws: SessionFileOpen.Failure.self) { try HostGitDescriptorFiles.openDirectory(named: name, in: fd) }
            #expect(throws: SessionFileOpen.Failure.self) {
                try HostGitDescriptorFiles.replaceFile(named: name, in: fd, contents: Data())
            }
        }
        // `openOrCreateDirectory` creates a real directory, and opens an existing one.
        let info = try HostGitDescriptorFiles.openOrCreateDirectory(named: "info", in: fd, mode: 0o755)
        HostGitDescriptorFiles.close(info)
        let again = try HostGitDescriptorFiles.openOrCreateDirectory(named: "info", in: fd, mode: 0o755)
        HostGitDescriptorFiles.close(again)
        #expect(isDirectory(directory + "/info"))
        #expect(try HostGitDescriptorFiles.readRegularFile(named: "file-link", in: fd, limit: 3) == Data("new".utf8))
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.readRegularFile(named: "file-link", in: fd, limit: 2)
        }
    }

    // MARK: The replay plan (pure)

    @Test func replayNeverWritesKeysOutsideCarried() {
        let hostile = [
            kv("core.fsmonitor", "marker"), kv("core.hookspath", "/tmp/h"), kv("hook.pre-commit.command", "marker"),
            kv("filter.x.clean", "marker"), kv("include.path", "/tmp/i"), kv("includeif.gitdir:/x/.path", "/tmp/i"),
            kv("lfs.customtransfer.x.path", "marker"), kv("core.worktree", "/elsewhere"),
            kv("branch.main.mergeoptions", "-s marker"), kv("remote.origin.uploadpack", "marker"),
            kv("fetch.fsck.skiplist", "/tmp/list"), kv("http.proxy", "http://p.invalid"),
        ]
        let plan = HostGitProfile.replayPlan(before: [], after: hostile, verb: "push", arguments: ["-u", "origin", "main"])
        #expect(plan.isEmpty || plan.changes.allSatisfy { HostGitProfileKeys.isCarried($0.key) })
        // `http.proxy` is carried (from the user's files): the only change; nothing else is written.
        #expect(plan.changes.map(\.key) == ["http.proxy"])
        let mixed = HostGitReplayPlan(
            renames: [], removals: [],
            changes: HostGitProfile.replayChanges(before: [], after: hostile + [kv("branch.main.remote", "origin")]))
        for arguments in HostGitProfile.replayArguments(mixed, configFile: "/tmp/copy") {
            #expect(Array(arguments.prefix(3)) == ["config", "--file", "/tmp/copy"])
            if ["--replace-all", "--add", "--unset-all"].contains(arguments[3]) {
                #expect(HostGitProfileKeys.isCarried(arguments[4]), "\(arguments)")
            }
        }
    }

    // MARK: The journal

}

// MARK: - Suite 2: needs part B (the link-free walk and step 5a)

@Suite("Host git profile: worktree administration and the pointer fix-up (part R6, after part B)")
struct HostGitProfileAfterPartBTests {
    @Test func pruneNeverFollowsALinkedWorktreesDirectory() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        // `<C>/worktrees` a link to a folder of the user's holding two folders.
        let outside = try repo.scratch.directory("outside")
        try repo.scratch.directory("outside/docs")
        try repo.scratch.directory("outside/photos")
        try writeText("gone/.git\n", to: outside + "/docs/gitdir")
        if exists(repo.common + "/worktrees") { try removeEntry(repo.common + "/worktrees") }
        try makeLink(repo.common + "/worktrees", to: outside)
        // Step 5a refuses first; nothing outside is removed.
        #expect(throws: HostGitLocationRefusal.linkBelowRoot) {
            try HostGitWorktreeAdmin.prune(location: repo.mainLocation, path: repo.root + "/gone", dataRoot: repo.dataRoot)
        }
        #expect(throws: HostGitLocationRefusal.linkBelowRoot) {
            try HostGitWorktreeAdmin.removeAdminDirectory(location: repo.mainLocation, named: "docs", dataRoot: repo.dataRoot)
        }
        #expect(isDirectory(outside + "/docs"))
        #expect(isDirectory(outside + "/photos"))
        #expect(isLink(repo.common + "/worktrees"))
    }

    @Test func fixUpRefusesALinkedParent() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        try repo.scratch.directory("q/real")
        let real = repo.root + "/real/w1"
        try Git.run(["worktree", "add", "-q", "-b", "w1", real], in: repo.work)
        try writeText("gitdir: \(repo.profile)/worktrees/w1\n", to: real + "/.git")
        try makeLink(repo.root + "/linked", to: repo.root + "/real")
        #expect(throws: HostGitLocationRefusal.pointerMismatch) {
            try HostGitProfile.fixUpWorktree(
                location: repo.mainLocation, profile: repo.readLocation, path: repo.root + "/linked/w1", trust: repo.trust)
        }
        #expect(throws: HostGitLocationRefusal.pointerMismatch) {
            try HostGitProfile.fixUpWorktreeAtLaunch(
                location: repo.mainLocation, path: repo.root + "/linked/w1", dataRoot: repo.dataRoot, trust: repo.trust)
        }
        #expect(readText(real + "/.git") == "gitdir: \(repo.profile)/worktrees/w1\n")
    }

}

// MARK: - Suite 3: needs part C (the empty working directory, the log hash)

@Suite("Host git profile: the config replay into the repository (part R6, after part C)")
struct HostGitProfileAfterPartCTests {

    @Test func replayCompletesAfterCrash() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        // `push -u` ran in `S` and wrote its upstream there; the app stopped before the replay.
        try FileManager.default.createDirectory(atPath: repo.profile, withIntermediateDirectories: true)
        try writeText(
            "[remote \"origin\"]\n\turl = https://h.example/r.git\n[branch \"main\"]\n\tremote = origin\n"
                + "\tmerge = refs/heads/main\n",
            to: repo.profile + "/config")
        try HostGitReplayJournal.record(
            [kv("remote.origin.url", "https://h.example/r.git")], verb: "push", arguments: ["-u", "origin", "main"],
            commonDirectory: repo.common, profileDirectory: repo.profile, dataRoot: repo.dataRoot)

        let first = await HostGitLaunchRecovery.completePendingReplay(
            location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe)
        #expect(first == "ok")
        #expect(try configValues(repo.common + "/config", "branch.main.remote") == ["origin"])
        #expect(try configValues(repo.common + "/config", "branch.main.merge") == ["refs/heads/main"])
        #expect(HostGitReplayJournal.pending(commonDirectory: repo.common, dataRoot: repo.dataRoot) == nil)
        #expect(await HostGitLaunchRecovery.completePendingReplay(
            location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe) == "none")

        // The recorded `S` is gone: the replay is lost and the entry cleared all the same.
        try HostGitReplayJournal.record(
            [], verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: repo.common,
            profileDirectory: repo.scratch.path("gone"), dataRoot: repo.dataRoot)
        #expect(await HostGitLaunchRecovery.completePendingReplay(
            location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe) == "lost")
        #expect(HostGitReplayJournal.pending(commonDirectory: repo.common, dataRoot: repo.dataRoot) == nil)
    }

}

// MARK: - Suite 4: needs parts B, C and R1 (the repository lock and the launch sweep)

// MARK: - Private helpers

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct Scratch {
    let base: String

    init() throws {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostgit-r6-" + UUID().uuidString, isDirectory: true).path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw FixtureError(description: "realpath failed") }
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

/// Real git, run directly (not through `GitRunner`), with no system or global config and no hooks.
private enum Git {
    private static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }

    /// `git <arguments>` in `directory`; its standard output; throws on a non-zero exit.
    static func output(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = environment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureError(description: "git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// As `output`, with an identity and no hooks or signing, for the fixtures' own commits and worktrees.
    static func run(_ arguments: [String], in directory: String) throws {
        _ = try output([
            "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments, in: directory)
    }
}

/// The replay's `probe`: `git config --file …` with no location, as the runner runs it.
private let gitProbe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
    try Git.output(arguments, in: cwd)
}

/// A recorded repository `Q/r` inside the agent-writable root `Q` = `<scratch>/q`, its worktrees under `Q/wt`, and a data
/// root outside `Q`.
private struct Repo {
    let scratch: Scratch
    let root: String
    let work: String
    let dataRoot: URL

    var common: String { work + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var mainLocation: HostGitLocation {
        HostGitLocation(workTree: work, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }
    /// Taken by `lstat`, as step 5a's check would.
    var identity: HostGitLocationIdentity {
        HostGitLocationIdentity(
            common: (try? lstatIdentity(common)) ?? SessionFileOpen.Identity(device: 0, inode: 0), admin: nil,
            commondirContent: nil, workTree: try? lstatIdentity(work), commonChildren: [:])
    }
    /// `P/main`.
    var profile: String {
        HostGitProfile.profileDirectory(commonDirectory: common, adminDirectoryName: nil, dataRoot: dataRoot)
    }
    var readLocation: HostGitReadLocation {
        HostGitReadLocation(
            commonDirectory: profile, globalConfigPath: profile + "/global", requiredFilters: [], isPartialClone: false,
            partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
    }

    init() throws {
        scratch = try Scratch()
        do {
            root = try scratch.directory("q")
            work = root + "/r"
            dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try Git.run(["init", "-q", "-b", "main", work], in: work)
            try Git.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: work)
        } catch {
            scratch.remove()
            throw error
        }
    }

    func profile(admin name: String) -> String {
        HostGitProfile.profileDirectory(commonDirectory: common, adminDirectoryName: name, dataRoot: dataRoot)
    }

    /// `git worktree add -b <name> Q/wt/<name>`; the admin directory is `<C>/worktrees/<name>`.
    func worktree(_ name: String) throws -> String {
        let path = root + "/wt/" + name
        try Git.run(["worktree", "add", "-q", "-b", name, path], in: work)
        return path
    }

}

/// `git config --null --list` output, split as H3-D88 says (a test-side copy, so the test does not read the code under
/// test's own parser).
private enum Listing {
    static func parse(_ output: String) -> [HostGitKeyValue] {
        Array(output.utf8).split(separator: 0).map { entry in
            guard let newline = entry.firstIndex(of: 0x0A) else {
                return HostGitKeyValue(key: String(decoding: entry, as: UTF8.self), value: nil)
            }
            return HostGitKeyValue(
                key: String(decoding: entry[..<newline], as: UTF8.self),
                value: String(decoding: entry[(newline + 1)...], as: UTF8.self))
        }
    }
}

/// The documented-key fixture.
private enum FixtureKeys {
    static func text() throws -> String {
        guard let url = Bundle.module.url(forResource: "git-config-keys", withExtension: "txt", subdirectory: "Fixtures")
        else { throw FixtureError(description: "missing fixture git-config-keys.txt") }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func load() throws -> [String] {
        try text().split(separator: "\n").map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}

/// The three classifying lists, each with its own subsection rule (3.12.2).
private enum Lists {
    static func carriedMatches(_ key: String) -> Bool {
        HostGitProfileKeys.carried.contains { HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: false) }
    }

    static func neverMatches(_ key: String) -> Bool {
        HostGitProfileKeys.neverCarried.contains { HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true) }
    }

    static func irrelevantMatches(_ key: String) -> Bool {
        HostGitProfileKeys.irrelevant.contains { HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: false) }
    }
}

private func kv(_ key: String, _ value: String?) -> HostGitKeyValue {
    HostGitKeyValue(key: key, value: value)
}

private func configListing(_ file: String) throws -> [HostGitKeyValue] {
    let directory = (file as NSString).deletingLastPathComponent
    return Listing.parse(try Git.output(["config", "--file", file, "--null", "--list"], in: directory))
}

private func configValues(_ file: String, _ key: String) throws -> [String?] {
    try configListing(file).filter { $0.key == key }.map(\.value)
}

private func lstatIdentity(_ path: String) throws -> SessionFileOpen.Identity {
    var info = stat()
    guard lstat(path, &info) == 0 else { throw FixtureError(description: "lstat \(path) failed with errno \(errno)") }
    return SessionFileOpen.Identity(info)
}

private func writeText(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func readText(_ path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return String(decoding: data, as: UTF8.self)
}

private func makeLink(_ path: String, to target: String) throws {
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
}

private func makeFIFO(_ path: String) throws {
    guard mkfifo(path, 0o600) == 0 else { throw FixtureError(description: "mkfifo failed with errno \(errno)") }
}

private func removeEntry(_ path: String) throws {
    try FileManager.default.removeItem(atPath: path)
}

/// By `lstat`: a link, dangling or not, counts as present.
private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func isLink(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
}

private func isDirectory(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
}

#endif
