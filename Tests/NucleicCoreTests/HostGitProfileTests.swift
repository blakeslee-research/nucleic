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

@testable import NucleicCore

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

    @Test func fixtureHeaderCountsAreTrue() throws {
        let text = try FixtureKeys.text()
        let header = text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("#") }
        #expect(header.contains { $0.contains("git: 2.56.") })
        #expect(header.contains { $0.contains("git help --config") })
        guard let counts = header.first(where: { $0.hasPrefix("# Counts: keys ") }) else {
            Issue.record("no counts line")
            return
        }
        let keys = try FixtureKeys.load()
        let carried = keys.filter(Lists.carriedMatches).count
        let never = keys.filter(Lists.neverMatches).count
        let irrelevant = keys.filter(Lists.irrelevantMatches).count
        let none = keys.filter { !Lists.carriedMatches($0) && !Lists.neverMatches($0) && !Lists.irrelevantMatches($0) }
        let both = keys.filter { Lists.carriedMatches($0) && Lists.neverMatches($0) }
        #expect(counts == "# Counts: keys \(keys.count); carried \(carried); neverCarried \(never); "
            + "irrelevant \(irrelevant); none \(none.count); carried and neverCarried \(both.count) "
            + "(\(both.joined(separator: ", "))).")
        #expect(keys == keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) })
        #expect(Set(keys).count == keys.count)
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

    @Test func matcherFollowsGitCaseRules() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let file = scratch.path("config")
        try writeText(
            "[CORE]\n\tAutoCRLF = true\n[Remote \"MixedCase\"]\n\tURL = https://h.example/r\n"
                + "[fetch \"FSCK\"]\n\tbadDate = ignore\n[lfs \"Extension.x\"]\n\tclean = marker\n"
                + "[Section.Sub]\n\tKey = v\n",
            to: file)
        // git folds the section and the name, keeps a quoted subsection's case, and folds a legacy `[s.sub]`.
        let listing = try Git.output(["config", "--file", file, "--null", "--list"], in: scratch.base)
        let keys = Listing.parse(listing).map { $0.key }
        #expect(keys == [
            "core.autocrlf", "remote.MixedCase.url", "fetch.FSCK.baddate", "lfs.Extension.x.clean", "section.sub.key",
        ])
        #expect(HostGitProfileKeys.isCarried("core.autocrlf"))
        #expect(HostGitProfileKeys.isCarried("remote.MixedCase.url"))
        // A literal subsection of `carried` compares byte for byte: `fetch.fsck.*` does not carry `FSCK`.
        #expect(!HostGitProfileKeys.matches("fetch.fsck.*", key: "fetch.FSCK.baddate", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.isCarried("fetch.FSCK.baddate"))
        #expect(HostGitProfileKeys.isCarried("fetch.fsck.baddate"))
        // One of `neverCarried` compares case-insensitively: `lfs.extension.**` refuses `Extension`.
        #expect(HostGitProfileKeys.matches("lfs.extension.**", key: "lfs.Extension.x.clean", caseInsensitiveSubsection: true))
        #expect(!HostGitProfileKeys.matches(
            "lfs.extension.**", key: "lfs.Extension.x.clean", caseInsensitiveSubsection: false))
        // Sections and names fold whatever the case of the key or the pattern.
        #expect(HostGitProfileKeys.matches("core.autocrlf", key: "CORE.AutoCRLF", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("Remote.*.URL", key: "remote.x.url", caseInsensitiveSubsection: false))
    }

    @Test func sectionWidePatternsMatchEveryKeyOfTheSection() {
        let neverCarried = [
            "hook.pre-commit.command", "hook.jobs", "filter.crypt.clean", "filter.lfs.process", "gpg.ssh.program",
            "gpg.program", "includeif.gitdir:/tmp/x/.path", "include.path", "receive.fsck.baddate", "receive.denycurrentbranch",
            "lfs.extension.foo.clean", "lfs.extension.foo.bar.clean", "alias.st", "alias.st.command", "trailer.sign.cmd",
            "uploadpack.packobjectshook", "bundle.heuristic", "bundle.x.uri",
        ]
        for key in neverCarried {
            #expect(Lists.neverMatches(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
        }
        // The five forms.
        #expect(HostGitProfileKeys.matches("s.**", key: "s.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.**", key: "s.a.b.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.*", key: "s.n", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.matches("s.*", key: "s.x.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.*.n", key: "s.a.b.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.*.n", key: "s..n", caseInsensitiveSubsection: false))   // empty subsection
        #expect(!HostGitProfileKeys.matches("s.*.n", key: "s.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.x.*", key: "s.x.anything", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.matches("s.x.*", key: "s.y.anything", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.x.**", key: "s.x.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.matches("s.x.**", key: "s.x.y.n", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.matches("s.x.**", key: "s.xy.n", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.matches("s.x.**", key: "s.n", caseInsensitiveSubsection: false))
        #expect(HostGitProfileKeys.isCarried("url.https://h.example/.insteadof"))   // a dotted subsection
        #expect(HostGitProfileKeys.isCarried("http.https://h.example/.proxy"))
        #expect(HostGitProfileKeys.isCarried("http.proxy"))
    }

    @Test func neverCarriedWinsOverCarried() {
        // `fetch.fsck.*` is carried and `fetch.fsck.skiplist` (a file) never is.
        #expect(HostGitProfileKeys.matches("fetch.fsck.*", key: "fetch.fsck.skiplist", caseInsensitiveSubsection: false))
        #expect(!HostGitProfileKeys.isCarried("fetch.fsck.skiplist"))
        #expect(HostGitProfileKeys.isCarried("fetch.fsck.missingemail"))
        // `branch.*.mergeoptions` is never carried beside the carried `branch.*.*` keys; `credential.*.helper` beside
        // the carried `credential.*.username`.
        #expect(!HostGitProfileKeys.isCarried("branch.main.mergeoptions"))
        #expect(HostGitProfileKeys.isCarried("branch.main.merge"))
        #expect(!HostGitProfileKeys.isCarried("credential.https://h.example/.helper"))
        #expect(HostGitProfileKeys.isCarried("credential.https://h.example/.username"))
        // The case-insensitive subsection of `neverCarried` wins over a byte-for-byte carried one.
        #expect(!HostGitProfileKeys.isCarried("fetch.fsck.SkipList"))
    }

    @Test func keyInNeitherListIsNotCarried() {
        for key in ["merge.autostash", "color.ui", "advice.detachedhead", "pack.window", "x-unknown.key", "core.bare",
                    "safe.directory", "trace2.eventtarget", "extensions.submodulepathconfig", "remote.origin.proxy"] {
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
        }
        #expect(!HostGitProfileKeys.isCarried("nodot"))
        #expect(HostGitProfileKeys.lockTimeoutCapMilliseconds == 5000)
    }

    /// Fifth review, M1: every autostash switch makes git start `stash` children, so none is carried; they sit with
    /// `merge.autostash` in `irrelevant`, whatever the case or the source.
    @Test func autostashSwitchesAreNotCarried() throws {
        for key in ["rebase.autostash", "merge.autostash", "pull.autostash", "REBASE.AutoStash"] {
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
            #expect(!Lists.carriedMatches(key), "\(key)")
            #expect(Lists.irrelevantMatches(key), "\(key)")
        }
        #expect(!HostGitProfileKeys.carried.contains("rebase.autostash"))
        #expect(HostGitProfileKeys.isCarried("rebase.autosquash"))
        #expect(try FixtureKeys.load().contains("rebase.autostash"))
    }

    /// Fourth review, SF1: the keys that make git read the index on threads (or write the blocks it reads them from)
    /// are never carried, by precedence, so no wider carried pattern added later can bring them in.
    @Test func indexReadingKeysAreNeverCarried() throws {
        let keys = try FixtureKeys.load()
        for key in ["index.threads", "index.recordoffsettable", "index.recordendofindexentries"] {
            #expect(keys.contains(key), "\(key) is not in the fixture")
            #expect(Lists.neverMatches(key), "\(key)")
            #expect(!Lists.irrelevantMatches(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key.uppercased()), "\(key)")
        }
        // The index keys that only describe the format git writes stay carried.
        for key in ["index.version", "index.skiphash", "index.sparse", "index.maxpathlen"] {
            #expect(HostGitProfileKeys.isCarried(key), "\(key)")
        }
    }

    /// Round 4b, delta review 2 D6: `fetch.writeCommitGraph` makes a fetch write commit-graph files below
    /// `objects/info/commit-graphs`, so it is never carried (and the runner pins it off). Protects its entry in
    /// `neverCarried` and its removal from `carried`; `gc.writeCommitGraph`, which only a pinned-off gc reads, stays
    /// dropped by being irrelevant.
    @Test func commitGraphWritingKeyIsNeverCarried() throws {
        let keys = try FixtureKeys.load()
        for key in ["fetch.writecommitgraph", "FETCH.writeCommitGraph", "Fetch.WRITECOMMITGRAPH"] {
            #expect(Lists.neverMatches(key), "\(key)")
            #expect(!Lists.carriedMatches(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
        }
        #expect(keys.contains("fetch.writecommitgraph"))
        #expect(!HostGitProfileKeys.carried.contains("fetch.writecommitgraph"))
        #expect(HostGitProfileKeys.neverCarried.contains("fetch.writecommitgraph"))
        #expect(keys.contains("gc.writecommitgraph"))
        #expect(!HostGitProfileKeys.isCarried("gc.writecommitgraph"))
        #expect(Lists.irrelevantMatches("gc.writecommitgraph"))
        // Its neighbours that only prune stay carried.
        for key in ["fetch.prune", "fetch.prunetags"] {
            #expect(HostGitProfileKeys.isCarried(key), "\(key)")
        }
    }

    /// Round 5a, plan 3.14 and H3-D66: `core.splitIndex` makes git write `sharedindex.<hash>` into the repository's own git
    /// directory and turn the app's copy of the index into a split index, which the index guard refuses; so it is never
    /// carried (and the runner pins it off), and the two `splitindex.*` tuning keys, which mean nothing without it, go
    /// with it. Protects the three entries in `neverCarried` and their removal from `carried`.
    @Test func splitIndexKeysAreNeverCarried() throws {
        let keys = try FixtureKeys.load()
        for key in ["core.splitindex", "splitindex.maxpercentchange", "splitindex.sharedindexexpire"] {
            #expect(keys.contains(key), "\(key) is not in the fixture")
            #expect(Lists.neverMatches(key), "\(key)")
            #expect(!Lists.carriedMatches(key), "\(key)")
            #expect(!Lists.irrelevantMatches(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key), "\(key)")
            #expect(!HostGitProfileKeys.isCarried(key.uppercased()), "\(key)")
            #expect(!HostGitProfileKeys.carried.contains(key), "\(key)")
            #expect(HostGitProfileKeys.neverCarried.contains(key), "\(key)")
        }
        // The index and sparse keys that only describe what git writes stay carried.
        for key in ["core.untrackedcache", "index.version", "index.sparse", "core.sparsecheckout"] {
            #expect(HostGitProfileKeys.isCarried(key), "\(key)")
        }
    }

    // MARK: Refusals and the commit pre-check

    @Test func shallowWritingFlagsListed() {
        #expect(HostGitProfile.shallowWritingFlags == [
            "--depth", "--deepen", "--shallow-since", "--shallow-exclude", "--unshallow", "--update-shallow",
        ])
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "--depth=1", "origin"]) == "--depth")
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "--depth", "1", "origin"]) == "--depth")
        #expect(HostGitProfile.refusedArgument(in: ["-c", "a=b", "fetch", "--unshallow"]) == "--unshallow")
        #expect(HostGitProfile.refusedArgument(in: ["pull", "--shallow-since=2020-01-01"]) == "--shallow-since")
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "--update-shallow"]) == "--update-shallow")
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "--dept=1"]) == "--depth")   // git's abbreviation
        #expect(HostGitProfile.refusedArgument(in: ["-c", "x=--depth", "fetch", "origin"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "origin", "--", "--depth"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["fetch", "origin", "main"]) == nil)
        // The other refused forms.
        #expect(HostGitProfile.refusedArgument(in: ["branch", "-m", "a", "b"]) == "branch -m")
        #expect(HostGitProfile.refusedArgument(in: ["branch", "-M", "b"]) == "branch -M")
        #expect(HostGitProfile.refusedArgument(in: ["branch", "--move", "a", "b"]) == "branch --move")
        #expect(HostGitProfile.refusedArgument(in: ["branch", "-fm", "a", "b"]) == "branch -m")
        #expect(HostGitProfile.refusedArgument(in: ["branch", "-D", "a"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["branch", "--track", "a", "origin/a"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["branch", "-u", "origin/m", "a"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "prune"]) == "worktree prune")
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "repair", "/p"]) == "worktree repair")
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "remove", "/p"]) == "worktree remove without --force")
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "remove", "--force", "/p"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "remove", "-f", "-f", "/p"]) == nil)
        #expect(HostGitProfile.refusedArgument(in: ["worktree", "add", "-b", "x", "/p", "main"]) == nil)
        // Every result is an entry of a fixed table, never a byte of the caller's arguments (H3-D119).
        let hostile = "--depth=\u{1B}[31m/Users/someone/secret"
        let result = HostGitProfile.refusedArgument(in: ["fetch", hostile])
        #expect(result == "--depth")
        for refused in [result, HostGitProfile.refusedArgument(in: ["commit", "--fixup=\(hostile)"])].compactMap({ $0 }) {
            #expect(refused.count <= 40)
            #expect(refused.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == " ") })
        }
    }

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

    /// Review 1, SF4 and test 9: git's option parser takes a unique prefix of a long option (`rebase --cont`, `--sk`,
    /// `--ed`, `am --con`: V on 2.47.3), so every prefix of a refused sequencer action is refused too; an ambiguous one
    /// (`--c`, `--s`) git refuses anyway. `cherry-pick` and `revert` take `--edit` exactly as their own option. The other
    /// tables' minimum prefix lengths stop where git's prefixes become ambiguous (`branch --m`, `merge --st`,
    /// `fetch --de`/`--sh`/`--u`: V), so they need no change. Protects `RefusedForms.sequencerAction`.
    @Test func sequencerActionAbbreviationsAreRefused() {
        let refused: [([String], String)] = [
            (["rebase", "--cont"], "rebase --continue"), (["rebase", "--con"], "rebase --continue"),
            (["rebase", "--c"], "rebase --continue"), (["rebase", "--sk"], "rebase --skip"),
            (["rebase", "--ski"], "rebase --skip"), (["rebase", "--ed"], "rebase --edit-todo"),
            (["rebase", "--edit"], "rebase --edit-todo"), (["rebase", "--edit-t"], "rebase --edit-todo"),
            (["cherry-pick", "--ski"], "cherry-pick --skip"), (["cherry-pick", "--cont"], "cherry-pick --continue"),
            (["revert", "--edit-t"], "revert --edit-todo"), (["revert", "--sk"], "revert --skip"),
            (["am", "--con"], "am --continue"), (["am", "--sk"], "am --skip"),
            (["-c", "a=b", "rebase", "--conti"], "rebase --continue"), (["rebase", "--continue=x"], "rebase --continue"),
        ]
        for (arguments, text) in refused {
            #expect(HostGitProfile.refusedArgument(in: arguments) == text, "\(arguments)")
        }
        let allowed: [[String]] = [
            ["rebase", "--abort"], ["rebase", "--abo"], ["rebase", "--quit"], ["rebase", "main"],
            ["rebase", "--onto", "main", "x"], ["cherry-pick", "--edit", "abc"], ["revert", "--edit", "abc"],
            ["revert", "--no-edit", "abc"], ["rebase", "--", "--continue"], ["am", "--end-of-options", "--continue"],
            ["cherry-pick", "--abort"], ["merge", "--continue"],
        ]
        for arguments in allowed {
            #expect(HostGitProfile.refusedArgument(in: arguments) == nil, "\(arguments)")
        }
    }

    @Test func commitPrecheckForEveryAppCommitForm() {
        let signing = ["-c", "commit.gpgsign=false", "-c", "user.name=Nucleic"]
        // The app's `-m` commit on the index, with global `-c` options before the verb (not `commit -c`).
        let indexCommit = signing + ["commit", "-q", "-m", "message"]
        #expect(HostGitProfile.refusedArgument(in: indexCommit) == nil)
        #expect(HostGitProfile.commitPrecheck(indexCommit, pathspecFilePaths: nil) == .index)
        // nvrsion's per-edit commit through `runPathspecFile`.
        let nvrsion = ["commit", "-m", "edit", "--pathspec-from-file=/tmp/paths", "--pathspec-file-nul"]
        #expect(HostGitProfile.refusedArgument(in: nvrsion) == nil)
        #expect(HostGitProfile.commitPrecheck(nvrsion, pathspecFilePaths: ["a.txt", "b/c.txt"]) == .paths(["a.txt", "b/c.txt"]))
        // `initRepo`'s empty commit.
        let initial = ["commit", "--allow-empty", "-m", "Initial commit"]
        #expect(HostGitProfile.refusedArgument(in: initial) == nil)
        #expect(HostGitProfile.commitPrecheck(initial, pathspecFilePaths: nil) == .none)
        // Paths after `--`, and positional paths with `-o`.
        #expect(HostGitProfile.commitPrecheck(["commit", "-m", "x", "--", "a.txt", "-b"], pathspecFilePaths: nil)
            == .paths(["a.txt", "-b"]))
        #expect(HostGitProfile.commitPrecheck(["commit", "-o", "-m", "x", "p"], pathspecFilePaths: nil) == .paths(["p"]))
        // A message is a value, not an option or a path.
        #expect(HostGitProfile.commitPrecheck(["commit", "-m", "--allow-empty"], pathspecFilePaths: nil) == .index)
        #expect(HostGitProfile.commitPrecheck(["commit", "--message", "a.txt"], pathspecFilePaths: nil) == .index)
        #expect(HostGitProfile.commitPrecheck(["commit", "-mfoo"], pathspecFilePaths: nil) == .index)
        #expect(HostGitProfile.commitPrecheck(["commit", "-F", "/tmp/msg", "--no-verify"], pathspecFilePaths: nil) == .index)
        // The forms the pre-check does not decide are refused, after the verb only.
        let refused: [([String], String)] = [
            (["commit", "-a", "-m", "x"], "commit -a"), (["commit", "-am", "x"], "commit -a"),
            (["commit", "--all", "-m", "x"], "commit --all"), (["commit", "-i", "p"], "commit -i"),
            (["commit", "--include", "p"], "commit --include"), (["commit", "--amend"], "commit --amend"),
            (["commit", "--amen"], "commit --amend"), (["commit", "-p"], "commit -p"),
            (["commit", "--patch"], "commit --patch"), (["commit", "--interactive"], "commit --interactive"),
            (["commit", "--dry-run"], "commit --dry-run"), (["commit", "--fixup=HEAD"], "commit --fixup"),
            (["commit", "--squash", "HEAD"], "commit --squash"), (["commit", "-c", "HEAD"], "commit -c"),
            (["commit", "-C", "HEAD"], "commit -C"), (["commit", "--reuse-message=HEAD"], "commit --reuse-message"),
            (signing + ["commit", "-qa", "-m", "x"], "commit -a"),
        ]
        for (arguments, entry) in refused {
            #expect(HostGitProfile.refusedArgument(in: arguments) == entry, "\(arguments)")
        }
        // Not a commit: nothing to pre-check.
        #expect(HostGitProfile.commitPrecheck(["status"], pathspecFilePaths: nil) == .none)
    }
}

extension HostGitProfileTests {
    // MARK: Paths and the listed name

    @Test func profileDirectoryIsPathArithmeticOnly() {
        let missing = "/nonexistent-hostgit-r6-" + UUID().uuidString
        let dataRoot = URL(fileURLWithPath: missing + "/data")
        let common = "/x/repo/.git"
        let key = HostGitProfile.repositoryKey(commonDirectory: common)
        #expect(key.count == 16 && key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        let folder = "\(missing)/data/host-git/\(key)"
        #expect(HostGitProfile.profileDirectory(commonDirectory: common, adminDirectoryName: nil, dataRoot: dataRoot)
            == folder + "/main")
        // SHA-256("abc") starts ba7816bf8f01cfea.
        #expect(HostGitProfile.profileDirectory(commonDirectory: common, adminDirectoryName: "abc", dataRoot: dataRoot)
            == folder + "/wt-ba7816bf8f01cfea")
        // No byte of a name becomes a path component: `main`, `..`, a slash and case all hash.
        var seen = Set<String>()
        for name in ["main", "..", "../../etc", "a/b", "", "Foo", "foo"] {
            let directory = HostGitProfile.profileDirectory(
                commonDirectory: common, adminDirectoryName: name, dataRoot: dataRoot)
            #expect(directory.hasPrefix(folder + "/wt-"))
            #expect(directory.count == folder.count + "/wt-".count + 16)
            seen.insert(directory)
        }
        #expect(seen.count == 7)
        // A trailing slash on the data root changes nothing; nothing was created on disk.
        #expect(HostGitProfile.profileDirectory(
            commonDirectory: common, adminDirectoryName: nil, dataRoot: URL(fileURLWithPath: missing + "/data/"))
            == folder + "/main")
        #expect(!exists(missing))
    }

    @Test func listedNameMatchedByIdentity() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let common = try scratch.directory("r/.git")
        let admin = try scratch.directory("r/.git/worktrees/foo")
        try scratch.directory("r/.git/worktrees/bar")
        func identity(admin: String) throws -> HostGitLocationIdentity {
            HostGitLocationIdentity(
                common: try lstatIdentity(common), admin: try lstatIdentity(admin), commondirContent: "../..",
                workTree: nil, commonChildren: ["worktrees": try lstatIdentity(common + "/worktrees")])
        }
        // The pointer spelled `Foo` (as a case-insensitive disk would reach `foo`): the listed name is returned.
        let location = HostGitLocation(
            workTree: scratch.path("wt"), gitDirectory: common + "/worktrees/Foo", commonDirectory: common,
            isLinkedWorktree: true)
        #expect(try HostGitProfile.listedAdminDirectoryName(location: location, identity: identity(admin: admin)) == "foo")
        // A main checkout has no name.
        let main = HostGitLocation(
            workTree: scratch.path("r"), gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        #expect(try HostGitProfile.listedAdminDirectoryName(location: main, identity: identity(admin: admin)) == nil)
        // The admin directory swapped for another folder of the same name: no listed entry has the identity.
        let taken = try identity(admin: admin)
        try FileManager.default.moveItem(atPath: admin, toPath: common + "/moved-away")
        try scratch.directory("r/.git/worktrees/foo")
        #expect(throws: HostGitProfileFailure.buildFailed) {
            try HostGitProfile.listedAdminDirectoryName(location: location, identity: taken)
        }
        // The common directory's identity differs: refused before anything is listed.
        let foreign = HostGitLocationIdentity(
            common: try lstatIdentity(scratch.base), admin: try lstatIdentity(common + "/worktrees/foo"),
            commondirContent: nil, workTree: nil, commonChildren: [:])
        #expect(throws: HostGitProfileFailure.buildFailed) {
            try HostGitProfile.listedAdminDirectoryName(location: location, identity: foreign)
        }
    }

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

    @Test func commitLockFailureLeavesTheLockForAbandon() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try scratch.directory("d")
        let fd = try HostGitDescriptorFiles.openDirectory(directory, expected: nil)
        defer { HostGitDescriptorFiles.close(fd) }

        // A non-empty directory at the name makes the rename fail: the lock file and its descriptor stay the caller's.
        let held = try HostGitDescriptorFiles.lock(named: "cfg", in: fd, retryFor: 0)
        try scratch.directory("d/cfg/inner")
        #expect(throws: SessionFileOpen.Failure.self) {
            try HostGitDescriptorFiles.commitLock(named: "cfg", in: fd, lockDescriptor: held, contents: Data("x".utf8))
        }
        #expect(exists(directory + "/cfg.lock"))
        #expect(fcntl(held, F_GETFD) != -1)
        // While it is held, a second taker is refused.
        #expect(throws: SessionFileOpen.Failure.self) { try HostGitDescriptorFiles.lock(named: "cfg", in: fd, retryFor: 0) }
        HostGitDescriptorFiles.abandonLock(named: "cfg", in: fd, lockDescriptor: held)
        #expect(!exists(directory + "/cfg.lock"))
        #expect(isDirectory(directory + "/cfg"))

        // The success path: the bytes land under the name, the lock file is gone.
        let plain = try HostGitDescriptorFiles.lock(named: "plain", in: fd, retryFor: 0)
        try HostGitDescriptorFiles.commitLock(named: "plain", in: fd, lockDescriptor: plain, contents: Data("y\n".utf8))
        #expect(readText(directory + "/plain") == "y\n")
        #expect(!exists(directory + "/plain.lock"))
    }

    @Test func abandonLockToleratesAMissingLockFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try scratch.directory("d")
        let fd = try HostGitDescriptorFiles.openDirectory(directory, expected: nil)
        defer { HostGitDescriptorFiles.close(fd) }
        let held = try HostGitDescriptorFiles.lock(named: "cfg", in: fd, retryFor: 0)
        try removeEntry(directory + "/cfg.lock")
        HostGitDescriptorFiles.abandonLock(named: "cfg", in: fd, lockDescriptor: held)
        #expect(!exists(directory + "/cfg.lock"))
        // The name is free again.
        let again = try HostGitDescriptorFiles.lock(named: "cfg", in: fd, retryFor: 0)
        HostGitDescriptorFiles.abandonLock(named: "cfg", in: fd, lockDescriptor: again)
        #expect(!exists(directory + "/cfg.lock"))
    }

    // MARK: The replay plan (pure)

    @Test func replayChangesOnlyCarriedKeys() {
        let before = [
            kv("remote.origin.url", "https://h.example/a.git"), kv("core.fsmonitor", "marker-a"), kv("user.name", "A"),
        ]
        let after = [
            kv("remote.origin.url", "https://h.example/b.git"), kv("core.fsmonitor", "marker-b"), kv("user.name", "A"),
            kv("branch.main.remote", "origin"), kv("alias.x", "!marker"), kv("remote.origin.proxy", "http://p.invalid"),
        ]
        #expect(HostGitProfile.replayChanges(before: before, after: after) == [
            HostGitConfigChange(key: "remote.origin.url", values: ["https://h.example/b.git"]),
            HostGitConfigChange(key: "branch.main.remote", values: ["origin"]),
        ])
        // A carried key that vanished is unset (empty values); one that is unchanged is no change.
        #expect(HostGitProfile.replayChanges(before: before, after: []) == [
            HostGitConfigChange(key: "remote.origin.url", values: []), HostGitConfigChange(key: "user.name", values: []),
        ])
        #expect(HostGitProfile.replayChanges(before: before, after: before) == [])
        // `nil` (no value) and `""` are different values. Integration round 5a (class T): on a carried key; round 6d (W1)
        // took `rerere.*` off the carried list (`rerere.**` is never carried, pin a21), so `core.autocrlf` stands in for it.
        #expect(HostGitProfile.replayChanges(before: [kv("core.autocrlf", nil)], after: [kv("core.autocrlf", "")])
            == [HostGitConfigChange(key: "core.autocrlf", values: [""])])
        #expect(HostGitProfile.replayChanges(before: [kv("rerere.enabled", nil)], after: [kv("rerere.enabled", "")]) == [])
    }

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

    @Test func replayRemovesSubsectionOnlyForRemoveAndDelete() {
        let remote = [kv("remote.origin.url", "https://h.example/r.git"), kv("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")]
        let branch = [kv("branch.feature.remote", "origin"), kv("branch.feature.merge", "refs/heads/feature")]
        // `remote remove` and `branch -d|-D`: the whole subsection, and no per-key change for it.
        let removed = HostGitProfile.replayPlan(before: remote, after: [], verb: "remote", arguments: ["remove", "origin"])
        #expect(removed == HostGitReplayPlan(renames: [], removals: ["remote.origin"], changes: []))
        #expect(HostGitProfile.replayPlan(before: remote, after: [], verb: "remote", arguments: ["rm", "origin"]).removals
            == ["remote.origin"])
        for flag in ["-d", "-D", "--delete"] {
            let plan = HostGitProfile.replayPlan(before: branch, after: [], verb: "branch", arguments: [flag, "feature"])
            #expect(plan == HostGitReplayPlan(renames: [], removals: ["branch.feature"], changes: []), "\(flag)")
        }
        // Any other call that made the same keys vanish unsets the carried keys one by one, never the subsection.
        let other = HostGitProfile.replayPlan(before: remote, after: [], verb: "push", arguments: ["origin"])
        #expect(other.removals == [] && other.renames == [])
        #expect(other.changes == [
            HostGitConfigChange(key: "remote.origin.url", values: []),
            HostGitConfigChange(key: "remote.origin.fetch", values: []),
        ])
        // `remote rename X Y` is a rename, then only the carried keys that differ.
        let renamedAfter = [kv("remote.new.url", "https://h.example/r.git"), kv("remote.new.fetch", "+refs/heads/*:refs/remotes/new/*")]
        let oldBefore = [kv("remote.old.url", "https://h.example/r.git"), kv("remote.old.fetch", "+refs/heads/*:refs/remotes/old/*")]
        let rename = HostGitProfile.replayPlan(before: oldBefore, after: renamedAfter, verb: "remote", arguments: ["rename", "old", "new"])
        #expect(rename.renames == [HostGitSectionRename(from: "remote.old", to: "remote.new")])
        #expect(rename.removals == [])
        #expect(rename.changes == [HostGitConfigChange(key: "remote.new.fetch", values: ["+refs/heads/*:refs/remotes/new/*"])])
        #expect(HostGitProfile.replayArguments(rename, configFile: "/c").first
            == ["config", "--file", "/c", "--rename-section", "remote.old", "remote.new"])
        // A subsection that did not vanish is not removed, even for `remote remove`.
        #expect(HostGitProfile.replayPlan(before: remote, after: remote, verb: "remote", arguments: ["remove", "origin"]).isEmpty)
    }

    @Test func replayKeepsMultiValuedOrder() {
        let before = [kv("remote.origin.fetch", "a"), kv("remote.origin.fetch", "b")]
        let after = [kv("remote.origin.fetch", "a"), kv("remote.origin.fetch", "b"), kv("remote.origin.fetch", "c")]
        let plan = HostGitReplayPlan(renames: [], removals: [], changes: HostGitProfile.replayChanges(before: before, after: after))
        #expect(plan.changes == [HostGitConfigChange(key: "remote.origin.fetch", values: ["a", "b", "c"])])
        #expect(HostGitProfile.replayArguments(plan, configFile: "/c") == [
            ["config", "--file", "/c", "--replace-all", "remote.origin.fetch", "a"],
            ["config", "--file", "/c", "--add", "remote.origin.fetch", "b"],
            ["config", "--file", "/c", "--add", "remote.origin.fetch", "c"],
        ])
        // The same values in another order are a change.
        #expect(HostGitProfile.replayChanges(before: before, after: before.reversed()) == [
            HostGitConfigChange(key: "remote.origin.fetch", values: ["b", "a"]),
        ])
        // An unset, and a valueless value that `git config` cannot write (applyReplay decides those against the copy).
        let unset = HostGitReplayPlan(renames: [], removals: [], changes: [
            HostGitConfigChange(key: "user.name", values: []),
            HostGitConfigChange(key: "rerere.enabled", values: [nil, "true"]),
        ])
        #expect(HostGitProfile.replayArguments(unset, configFile: "/c") == [["config", "--file", "/c", "--unset-all", "user.name"]])
        #expect(HostGitReplayPlan(renames: [], removals: [], changes: []).isEmpty)
    }

    @Test func pointerFixUpRewritesOnlyPointersNamingS() {
        let s = "/data/host-git/0123456789abcdef/main"
        let c = "/q/r/.git"
        func fixed(_ text: String) -> String? {
            HostGitProfile.fixedPointer(Array(text.utf8), profileCommonDirectory: s, commonDirectory: c)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(fixed("gitdir: \(s)/worktrees/w1\n") == "gitdir: \(c)/worktrees/w1\n")
        #expect(fixed("gitdir: \(s)/worktrees/w1") == "gitdir: \(c)/worktrees/w1\n")
        #expect(fixed("gitdir: \(s)/worktrees/w1\r\n") == "gitdir: \(c)/worktrees/w1\n")
        #expect(fixed("gitdir: \(c)/worktrees/w1\n") == nil)                          // already the real one
        #expect(fixed("gitdir: /elsewhere/worktrees/w1\n") == nil)
        #expect(fixed("gitdir: \(s)/worktrees/a/b\n") == nil)                         // not one component
        #expect(fixed("gitdir: \(s)/worktrees/\n") == nil)
        #expect(fixed("gitdir: \(s)-other/worktrees/w1\n") == nil)                    // a sibling of S
        #expect(fixed("gitdir: data/host-git/0123456789abcdef/main/worktrees/w1\n") == nil)   // relative
        #expect(fixed("gitdir: \(s)/worktrees/w1\nextra\n") == nil)
        #expect(fixed("\(s)/worktrees/w1\n") == nil)
        #expect(fixed("") == nil)
    }

    // MARK: The journal

    @Test func journalRecordsTheProfileDirectory() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        let common = "/q/r/.git"
        let before = [kv("remote.origin.url", "https://h.example/r.git"), kv("rerere.enabled", nil), kv("user.name", "")]
        #expect(HostGitReplayJournal.pending(commonDirectory: common, dataRoot: dataRoot) == nil)
        try HostGitReplayJournal.record(
            before, verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: common,
            profileDirectory: "/data/host-git/x/wt-0123456789abcdef", dataRoot: dataRoot)
        let pending = try #require(HostGitReplayJournal.pending(commonDirectory: common, dataRoot: dataRoot))
        #expect(pending.before == before)
        #expect(pending.verb == "push")
        #expect(pending.arguments == ["-u", "origin", "main"])
        #expect(pending.profileDirectory == "/data/host-git/x/wt-0123456789abcdef")
        // One entry per repository, mode 0600, named by the repository key.
        let entry = dataRoot.path + "/host-git/journal/" + HostGitProfile.repositoryKey(commonDirectory: common)
        #expect(permissions(entry) == 0o600)
        #expect(HostGitReplayJournal.pending(commonDirectory: "/q/other/.git", dataRoot: dataRoot) == nil)
        HostGitReplayJournal.clear(commonDirectory: common, dataRoot: dataRoot)
        #expect(HostGitReplayJournal.pending(commonDirectory: common, dataRoot: dataRoot) == nil)
        #expect(!exists(entry))
    }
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

    @Test func pruneRemovesOnlyTheStaleEntryForItsPath() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let a = try repo.worktree("a")
        let b = try repo.worktree("b")
        try repo.makeProfiles(["a", "b"])
        // An agent-written admin directory whose `gitdir` names a path that does not exist either.
        try repo.scratch.directory("q/r/.git/worktrees/c")
        try writeText(repo.root + "/elsewhere/.git\n", to: repo.common + "/worktrees/c/gitdir")

        try FileManager.default.removeItem(atPath: a)
        #expect(try HostGitWorktreeAdmin.prune(location: repo.mainLocation, path: a, dataRoot: repo.dataRoot))
        #expect(!exists(repo.common + "/worktrees/a"))
        #expect(!exists(repo.profile(admin: "a")))
        #expect(isDirectory(repo.common + "/worktrees/b"))
        #expect(isDirectory(repo.profile(admin: "b")))
        #expect(isDirectory(repo.common + "/worktrees/c"))
        // A path that still exists, and one already pruned: nothing removed.
        #expect(try !HostGitWorktreeAdmin.prune(location: repo.mainLocation, path: b, dataRoot: repo.dataRoot))
        #expect(try !HostGitWorktreeAdmin.prune(location: repo.mainLocation, path: a, dataRoot: repo.dataRoot))
        #expect(isDirectory(repo.common + "/worktrees/b"))
    }

    @Test func removeAdminDirectoryAcceptsOneComponentOnly() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        _ = try repo.worktree("a")
        try repo.makeProfiles(["a"])
        try writeText("sentinel", to: repo.root + "/sentinel")
        for name in ["", ".", "..", "../a", "a/../a", "worktrees/a", repo.common + "/worktrees/a", "../../sentinel"] {
            #expect(throws: (any Error).self, "\(name)") {
                try HostGitWorktreeAdmin.removeAdminDirectory(location: repo.mainLocation, named: name, dataRoot: repo.dataRoot)
            }
        }
        #expect(isDirectory(repo.common + "/worktrees/a"))
        #expect(readText(repo.root + "/sentinel") == "sentinel")
        // A name with no entry removes nothing; the real one removes the entry and its `S`.
        try HostGitWorktreeAdmin.removeAdminDirectory(location: repo.mainLocation, named: "nope", dataRoot: repo.dataRoot)
        try HostGitWorktreeAdmin.removeAdminDirectory(location: repo.mainLocation, named: "a", dataRoot: repo.dataRoot)
        #expect(!exists(repo.common + "/worktrees/a"))
        #expect(!exists(repo.profile(admin: "a")))
    }

    @Test func profileRemovedWithItsAdminDirectory() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        for name in ["a", "b", "c"] { _ = try repo.worktree(name) }
        try repo.makeProfiles(["a", "b", "c"])
        try FileManager.default.createDirectory(atPath: repo.profile, withIntermediateDirectories: true)
        // Entries the sweep must leave: not `wt-` and 16 hex digits.
        let folder = (repo.profile as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder + "/.build-x", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: folder + "/wt-zz", withIntermediateDirectories: true)

        try HostGitWorktreeAdmin.removeAdminDirectory(location: repo.mainLocation, named: "a", dataRoot: repo.dataRoot)
        #expect(!exists(repo.profile(admin: "a")))
        try HostGitProfile.removeProfile(commonDirectory: repo.common, adminDirectoryName: "b", dataRoot: repo.dataRoot)
        #expect(!exists(repo.profile(admin: "b")))
        #expect(isDirectory(repo.common + "/worktrees/b"))
        // `c`'s admin directory removed by someone else's git: the sweep finds its `S`; `b`'s (re-made) stays.
        try repo.makeProfiles(["b"])
        try FileManager.default.removeItem(atPath: repo.common + "/worktrees/c")
        try HostGitProfile.sweep(location: repo.mainLocation, dataRoot: repo.dataRoot)
        #expect(!exists(repo.profile(admin: "c")))
        #expect(isDirectory(repo.profile(admin: "b")))
        #expect(isDirectory(repo.profile))
        #expect(isDirectory(folder + "/.build-x"))
        #expect(isDirectory(folder + "/wt-zz"))
        // Nothing to remove, and no folder at all: no error.
        try HostGitProfile.removeProfile(commonDirectory: repo.common, adminDirectoryName: "c", dataRoot: repo.dataRoot)
        try HostGitProfile.sweep(location: repo.mainLocation, dataRoot: URL(fileURLWithPath: repo.scratch.path("none")))
    }

    @Test func fixUpOnlyTouchesThePathItPassed() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let w1 = try repo.worktree("w1")
        let s = repo.profile
        try writeText("gitdir: \(s)/worktrees/w1\n", to: w1 + "/.git")
        // An agent-written admin directory whose `gitdir` names another folder, holding a pointer that names `S`.
        let victim = try repo.scratch.directory("q/victim")
        try repo.scratch.directory("q/r/.git/worktrees/evil")
        try writeText(victim + "/.git\n", to: repo.common + "/worktrees/evil/gitdir")
        try writeText("gitdir: \(s)/worktrees/evil\n", to: victim + "/.git")

        #expect(try HostGitProfile.fixUpWorktree(
            location: repo.mainLocation, profile: repo.readLocation, path: w1, trust: repo.trust))
        #expect(readText(w1 + "/.git") == "gitdir: \(repo.common)/worktrees/w1\n")
        #expect(readText(victim + "/.git") == "gitdir: \(s)/worktrees/evil\n")
        // Plain git works in the fixed worktree; a second fix-up has nothing to do.
        _ = try Git.output(["status", "--porcelain"], in: w1)
        #expect(try !HostGitProfile.fixUpWorktree(
            location: repo.mainLocation, profile: repo.readLocation, path: w1, trust: repo.trust))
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

    @Test func fixUpCopiesFilteredWorktreeConfigIntoNewAdminDirectoryOnly() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        // The worktrees are added before the extension is on, so git itself copies nothing.
        let w1 = try repo.worktree("w1")
        let w2 = try repo.worktree("w2")
        try repo.scratch.directory("q/r/.git/worktrees/other")
        try writeText(repo.root + "/other/.git\n", to: repo.common + "/worktrees/other/gitdir")
        try Git.run(["config", "core.repositoryformatversion", "1"], in: repo.work)
        try Git.run(["config", "extensions.worktreeConfig", "true"], in: repo.work)
        try writeText(
            "[core]\n\tsparseCheckout = true\n\tworktree = /elsewhere\n[user]\n\tname = Sparse\n",
            to: repo.common + "/config.worktree")
        // `w2`'s admin directory names another folder: its pointer is fixed, but nothing is copied into it.
        try writeText(repo.root + "/elsewhere/.git\n", to: repo.common + "/worktrees/w2/gitdir")
        for (path, name) in [(w1, "w1"), (w2, "w2")] {
            try writeText("gitdir: \(repo.profile)/worktrees/\(name)\n", to: path + "/.git")
            #expect(try HostGitProfile.fixUpWorktree(
                location: repo.mainLocation, profile: repo.readLocation, path: path, trust: repo.trust))
        }
        let copied = try configListing(repo.common + "/worktrees/w1/config.worktree")
        #expect(copied == [kv("core.sparsecheckout", "true"), kv("user.name", "Sparse")])
        #expect(!exists(repo.common + "/worktrees/w2/config.worktree"))
        #expect(!exists(repo.common + "/worktrees/other/config.worktree"))
        // Without the extension git makes no copy, and neither does the fix-up.
        try Git.run(["config", "extensions.worktreeConfig", "false"], in: repo.work)
        let w3 = try repo.worktree("w3")
        try writeText("gitdir: \(repo.profile)/worktrees/w3\n", to: w3 + "/.git")
        #expect(try HostGitProfile.fixUpWorktree(
            location: repo.mainLocation, profile: repo.readLocation, path: w3, trust: repo.trust))
        #expect(!exists(repo.common + "/worktrees/w3/config.worktree"))
    }

    @Test func fixUpDropsOnlyTrueCoreBare() throws {
        // Each source against plain git's own copy (`copy_filtered_worktree_config`), compared by git's listing.
        let variants = [
            "\tbare = true\n", "\tbare = false\n", "\tbare\n", "\tbare = yes\n", "\tbare = true\n\tbare = false\n",
            "\tworktree = /elsewhere\n", "\tbare = true\n\tworktree = /elsewhere\n\tfilemode = false\n",
        ]
        for (index, variant) in variants.enumerated() {
            let source = "[core]\n" + variant + "[user]\n\tname = Copied\n"
            let plain = try Repo()
            defer { plain.scratch.remove() }
            try plain.enableWorktreeConfig(source)
            let plainPath = plain.root + "/wt/p\(index)"
            try Git.run(["--git-dir=" + plain.common, "worktree", "add", "-q", "-b", "p\(index)", plainPath], in: plain.root)
            let gitsCopy = try configListing(plain.common + "/worktrees/p\(index)/config.worktree")

            let ours = try Repo()
            defer { ours.scratch.remove() }
            let path = try ours.worktree("o\(index)")
            try ours.enableWorktreeConfig(source)
            try writeText("gitdir: \(ours.profile)/worktrees/o\(index)\n", to: path + "/.git")
            _ = try HostGitProfile.fixUpWorktree(
                location: ours.mainLocation, profile: ours.readLocation, path: path, trust: ours.trust)
            let ourCopy = try configListing(ours.common + "/worktrees/o\(index)/config.worktree")
            #expect(ourCopy == gitsCopy, "variant \(index)")
            #expect(!ourCopy.contains(where: { $0.key == "core.worktree" }), "variant \(index)")
        }
        // Two `core.worktree` entries: git's unset refuses a multi-valued key and keeps both; the fix-up drops every one
        // (3.12.4: "every `core.worktree`"), the safe side.
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let path = try repo.worktree("two")
        try repo.enableWorktreeConfig("[core]\n\tworktree = /a\n\tworktree = /b\n[user]\n\tname = Copied\n")
        try writeText("gitdir: \(repo.profile)/worktrees/two\n", to: path + "/.git")
        _ = try HostGitProfile.fixUpWorktree(
            location: repo.mainLocation, profile: repo.readLocation, path: path, trust: repo.trust)
        #expect(try configListing(repo.common + "/worktrees/two/config.worktree") == [kv("user.name", "Copied")])
    }

    @Test func launchFixUpRewritesAPointerNamingAnySOfItsRepository() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let w1 = try repo.worktree("w1")
        let folder = (repo.profile as NSString).deletingLastPathComponent
        let fixed = "gitdir: \(repo.common)/worktrees/w1\n"
        func launch(_ pointer: String) throws -> Bool {
            try writeText(pointer, to: w1 + "/.git")
            return try HostGitProfile.fixUpWorktreeAtLaunch(
                location: repo.mainLocation, path: w1, dataRoot: repo.dataRoot, trust: repo.trust)
        }
        for s in ["main", "wt-0123456789abcdef", "any-one-component"] {
            #expect(try launch("gitdir: \(folder)/\(s)/worktrees/w1\n"), "\(s)")
            #expect(readText(w1 + "/.git") == fixed)
        }
        // Another repository's folder, two components, the real admin directory, a relative path: untouched.
        let otherFolder = repo.dataRoot.path + "/host-git/" + HostGitProfile.repositoryKey(commonDirectory: "/other/.git")
        for pointer in [
            "gitdir: \(otherFolder)/main/worktrees/w1\n", "gitdir: \(folder)/a/b/worktrees/w1\n", fixed,
            "gitdir: \(folder)/main/worktrees/w1/extra\n", "gitdir: ../main/worktrees/w1\n",
        ] {
            #expect(try !launch(pointer), "\(pointer)")
            #expect(readText(w1 + "/.git") == pointer)
        }
        // A recorded worktree that is gone: nothing to do.
        #expect(try !HostGitProfile.fixUpWorktreeAtLaunch(
            location: repo.mainLocation, path: repo.root + "/wt/gone", dataRoot: repo.dataRoot, trust: repo.trust))
    }

    @Test func repairRewritesTheMovedWorktreeAndItsGitdir() throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let old = try repo.worktree("w1")
        try repo.scratch.directory("q/moved")
        let moved = repo.root + "/moved/w1"
        try FileManager.default.moveItem(atPath: old, toPath: moved)
        // An agent-written admin directory naming a folder outside the recorded worktrees.
        let victim = try repo.scratch.directory("q/victim")
        try repo.scratch.directory("q/r/.git/worktrees/evil")
        try writeText(victim + "/.git\n", to: repo.common + "/worktrees/evil/gitdir")

        try HostGitWorktreeAdmin.repair(location: repo.mainLocation, worktreePath: moved, trust: repo.trust)
        #expect(readText(moved + "/.git") == "gitdir: \(repo.common)/worktrees/w1\n")
        #expect(readText(repo.common + "/worktrees/w1/gitdir") == moved + "/.git\n")
        #expect(!exists(victim + "/.git"))
        _ = try Git.output(["status", "--porcelain"], in: moved)
    }
}

// MARK: - Suite 3: needs part C (the empty working directory, the log hash)

@Suite("Host git profile: the config replay into the repository (part R6, after part C)")
struct HostGitProfileAfterPartCTests {
    @Test func repositoryKeyExtendsTheLogHash() {
        // The fixed vector: SHA-256("abc") = ba7816bf 8f01cfea …
        #expect(HostGitProfile.repositoryKey(commonDirectory: "abc") == "ba7816bf8f01cfea")
        #expect(HostGitNotices.repositoryHash(commonDirectory: "abc") == "ba7816bf")
        for path in ["/", "/Users/someone/code/project/.git", "/tmp/caf\u{E9}/.git", "/tmp/cafe\u{301}/.git", "",
                     String(repeating: "/deep", count: 400)] {
            let key = HostGitProfile.repositoryKey(commonDirectory: path)
            #expect(key.count == 16)
            #expect(String(key.prefix(8)) == HostGitNotices.repositoryHash(commonDirectory: path), "\(path)")
        }
        // Byte-different spellings of one Unicode string are different repositories.
        #expect(HostGitProfile.repositoryKey(commonDirectory: "/tmp/caf\u{E9}/.git")
            != HostGitProfile.repositoryKey(commonDirectory: "/tmp/cafe\u{301}/.git"))
    }

    @Test func replayNeverWritesThroughALinkedConfig() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        // `<C>/config` a link to a fake home's `.gitconfig` (git's own lock would write the link's target).
        let home = try repo.scratch.directory("home")
        let userConfig = "[user]\n\tname = Someone\n"
        try writeText(userConfig, to: home + "/.gitconfig")
        try removeEntry(repo.common + "/config")
        try makeLink(repo.common + "/config", to: home + "/.gitconfig")

        let installed = try await HostGitProfile.applyReplay(
            Plans.upstream, location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe)
        #expect(!installed)
        #expect(readText(home + "/.gitconfig") == userConfig)
        #expect(isLink(repo.common + "/config"))
        #expect(!exists(repo.common + "/config.lock"))
        #expect(directoryEntries(repo.dataRoot.path + "/host-git/replay").isEmpty)
    }

    @Test func replaySkippedWhenCommonDirectoryIdentityDiffers() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let before = readText(repo.common + "/config")
        let foreign = HostGitLocationIdentity(
            common: try lstatIdentity(repo.root), admin: nil, commondirContent: nil, workTree: nil, commonChildren: [:])
        #expect(try await !HostGitProfile.applyReplay(
            Plans.upstream, location: repo.mainLocation, identity: foreign, dataRoot: repo.dataRoot, probe: gitProbe))
        #expect(readText(repo.common + "/config") == before)
        #expect(!exists(repo.common + "/config.lock"))
    }

    @Test func replayWaitsForAHeldConfigLock() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let lockPath = repo.common + "/config.lock"
        // Held for good: the replay gives up after its two seconds, installs nothing and leaves the other writer's lock.
        try writeText("held", to: lockPath)
        let before = readText(repo.common + "/config")
        #expect(try await !HostGitProfile.applyReplay(
            Plans.upstream, location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe))
        #expect(readText(lockPath) == "held")
        #expect(readText(repo.common + "/config") == before)

        // Released while it waits: the replay takes the lock and installs the change.
        let completion = Completion()
        let location = repo.mainLocation
        let identity = repo.identity
        let dataRoot = repo.dataRoot
        let task = Task {
            let installed = (try? await HostGitProfile.applyReplay(
                Plans.upstream, location: location, identity: identity, dataRoot: dataRoot, probe: gitProbe)) ?? false
            completion.finish(installed)
        }
        #expect(await completion.wait(seconds: 0.4) == nil)
        #expect(readText(repo.common + "/config") == before)
        try removeEntry(lockPath)
        #expect(await completion.wait(seconds: 30) == true)
        await task.value
        #expect(try configValues(repo.common + "/config", "branch.main.remote") == ["origin"])
        #expect(try configValues(repo.common + "/config", "branch.main.merge") == ["refs/heads/main"])
        #expect(!exists(lockPath))
    }

    @Test func remoteRenameKeepsUncarriedKeys() async throws {
        let config: [(String, String)] = [
            ("remote.old.url", "https://h.example/r.git"), ("remote.old.fetch", "+refs/heads/*:refs/remotes/old/*"),
            ("remote.old.proxy", "http://proxy.invalid:3128"), ("remote.old.skipFetchAll", "true"),
        ]
        // Plain git's own rename, for comparison.
        let plain = try Repo()
        defer { plain.scratch.remove() }
        for (key, value) in config { try Git.run(["config", "--add", key, value], in: plain.work) }
        try Git.run(["remote", "rename", "old", "new"], in: plain.work)
        let expected = try configListing(plain.common + "/config").filter { $0.key.hasPrefix("remote.") }

        let repo = try Repo()
        defer { repo.scratch.remove() }
        for (key, value) in config { try Git.run(["config", "--add", key, value], in: repo.work) }
        // `S/config` before and after the call, as the profile holds them: carried keys only.
        let before = [kv("remote.old.url", "https://h.example/r.git"), kv("remote.old.fetch", "+refs/heads/*:refs/remotes/old/*")]
        let after = [kv("remote.new.url", "https://h.example/r.git"), kv("remote.new.fetch", "+refs/heads/*:refs/remotes/new/*")]
        let plan = HostGitProfile.replayPlan(before: before, after: after, verb: "remote", arguments: ["rename", "old", "new"])
        #expect(try await HostGitProfile.applyReplay(
            plan, location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe))
        let ours = try configListing(repo.common + "/config").filter { $0.key.hasPrefix("remote.") }
        #expect(ours.sorted(by: KeyValueOrder.less) == expected.sorted(by: KeyValueOrder.less))
        #expect(ours.contains(kv("remote.new.proxy", "http://proxy.invalid:3128")))
        #expect(ours.contains(kv("remote.new.skipfetchall", "true")))
        #expect(!ours.contains(where: { $0.key.hasPrefix("remote.old.") }))
    }

    @Test func replayAppendsValuelessOrGivesUp() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        // A valueless `push` entry someone wrote by hand.
        let configPath = repo.common + "/config"
        try writeText((readText(configPath) ?? "") + "[remote \"origin\"]\n\turl = https://h.example/r.git\n\tpush\n",
                      to: configPath)
        func apply(_ values: [String?]) async throws -> Bool {
            try await HostGitProfile.applyReplay(
                HostGitReplayPlan(renames: [], removals: [], changes: [HostGitConfigChange(key: "remote.origin.push", values: values)]),
                location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe)
        }
        // The old values are a prefix and the appended one has a value: `--add`, the valueless entry kept as it was.
        #expect(try await apply([nil, "refs/heads/a:refs/heads/a"]))
        #expect(try configValues(configPath, "remote.origin.push") == [nil, "refs/heads/a:refs/heads/a"])
        // Not a prefix, or a valueless value to append: gives up, and the file is unchanged.
        let unchanged = readText(configPath)
        #expect(try await !apply(["x", nil]))
        #expect(try await !apply([nil, "refs/heads/a:refs/heads/a", nil]))
        #expect(readText(configPath) == unchanged)
        #expect(!exists(repo.common + "/config.lock"))
        // A change with no valueless value replaces every entry, the valueless one included.
        #expect(try await apply(["refs/heads/b:refs/heads/b"]))
        #expect(try configValues(configPath, "remote.origin.push") == ["refs/heads/b:refs/heads/b"])
    }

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

    /// Fix round 3 of part D, item 6(a) (delta review 5, N2): the new overload decides under `config.lock`, against the
    /// listing of `<C>/config` it read under the lock. A change whose key `<C>/config` still holds with the before-values
    /// is applied; one it already holds is dropped as present; one someone else changed meanwhile is dropped as
    /// contradicted; a key carried only from the user's files never reaches `<C>/config`. Protects `installReplay`'s
    /// `ReplayNarrowing.threeWay` and `carriedFromRepository`.
    @Test func replayWithBeforeValuesChecksUnderTheLock() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        try Git.run(["config", "remote.origin.url", "https://h.example/later.git"], in: repo.work)
        try Git.run(["config", "remote.origin.pushurl", "https://h.example/push.git"], in: repo.work)
        // Round 6f (class T, h3-6f-plan RC-2 (b)): `remote.*.pushurl` is now carried from the user's files only, so the
        // narrowing drops a change of it before the three-way rule. The "already present" case is shown with another key
        // carried from the repository, `remote.origin.fetch`, which `<C>/config` already holds with the plan's value.
        try Git.run(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], in: repo.work)
        let before = [kv("remote.origin.url", "https://h.example/original.git")]
        let plan = HostGitReplayPlan(renames: [], removals: [], changes: [
            HostGitConfigChange(key: "remote.origin.url", values: ["https://h.example/refreshed.git"]),
            HostGitConfigChange(key: "remote.origin.fetch", values: ["+refs/heads/*:refs/remotes/origin/*"]),
            HostGitConfigChange(key: "remote.origin.pushurl", values: ["https://h.example/other-push.git"]),
            HostGitConfigChange(key: "branch.main.remote", values: ["origin"]),
            HostGitConfigChange(key: "http.sslverify", values: ["false"]),
        ])
        let outcome = try await HostGitProfile.applyReplay(
            plan, before: before, location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot,
            probe: gitProbe)
        #expect(outcome.installed)
        #expect(outcome.applied == 1)
        #expect(outcome.alreadyPresent == 1)
        #expect(outcome.contradicted == 1)
        let config = repo.common + "/config"
        #expect(try configValues(config, "remote.origin.url") == ["https://h.example/later.git"])
        #expect(try configValues(config, "branch.main.remote") == ["origin"])
        #expect(try configValues(config, "http.sslverify") == [])
        // Round 6f: the user's own push URL in `<C>/config` is untouched by a replayed change of it (narrowed away).
        #expect(try configValues(config, "remote.origin.pushurl") == ["https://h.example/push.git"])
        #expect(try configValues(config, "remote.origin.fetch") == ["+refs/heads/*:refs/remotes/origin/*"])
        #expect(!exists(repo.common + "/config.lock"))

        // Nothing left once narrowed: installed, nothing written, the lock abandoned.
        let unchanged = readText(config)
        let none = try await HostGitProfile.applyReplay(
            HostGitReplayPlan(renames: [], removals: [], changes: [
                HostGitConfigChange(key: "remote.origin.url", values: ["https://h.example/refreshed.git"]),
            ]),
            before: before, location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe)
        #expect(none.installed && none.applied == 0 && none.contradicted == 1)
        #expect(readText(config) == unchanged)
        #expect(!exists(repo.common + "/config.lock"))
    }

    /// Fix round 3 of part D, item 6(b) (delta review 5, N2: the launch path had neither narrowing): a replay completed
    /// from the journal applies only keys carried from a repository, and only where `<C>/config` still holds the
    /// journal's before-values; the entry is cleared. Protects `LaunchSteps.completePendingReplay`'s use of the overload.
    @Test func pendingReplayNarrowsAndChecks() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        try Git.run(["config", "remote.origin.url", "https://h.example/later.git"], in: repo.work)
        // The crashed call's `S/config` after git ran: a refreshed URL, an upstream, a user-files-only key.
        try FileManager.default.createDirectory(atPath: repo.profile, withIntermediateDirectories: true)
        try writeText(
            "[remote \"origin\"]\n\turl = https://h.example/refreshed.git\n[branch \"main\"]\n\tremote = origin\n"
                + "[http]\n\tsslVerify = false\n",
            to: repo.profile + "/config")
        try HostGitReplayJournal.record(
            [kv("remote.origin.url", "https://h.example/original.git")], verb: "push", arguments: ["-u", "origin", "main"],
            commonDirectory: repo.common, profileDirectory: repo.profile, dataRoot: repo.dataRoot)
        let replay = await HostGitLaunchRecovery.completePendingReplay(
            location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe)
        // Round 6i (class T, review Y §7 X1): the refreshed URL is contradicted (`<C>/config` holds a later one), so the
        // replay is `lost` although the upstream was applied (round 6h answered `ok`).
        #expect(replay == "lost")
        let config = repo.common + "/config"
        #expect(try configValues(config, "remote.origin.url") == ["https://h.example/later.git"])
        #expect(try configValues(config, "branch.main.remote") == ["origin"])
        #expect(try configValues(config, "http.sslverify") == [])
        #expect(HostGitReplayJournal.pending(commonDirectory: repo.common, dataRoot: repo.dataRoot) == nil)

        // Everything contradicted: `lost`, nothing written.
        try writeText("[remote \"origin\"]\n\turl = https://h.example/refreshed.git\n", to: repo.profile + "/config")
        try HostGitReplayJournal.record(
            [kv("remote.origin.url", "https://h.example/original.git")], verb: "remote", arguments: ["set-url", "origin", "x"],
            commonDirectory: repo.common, profileDirectory: repo.profile, dataRoot: repo.dataRoot)
        let unchanged = readText(config)
        #expect(await HostGitLaunchRecovery.completePendingReplay(
            location: repo.mainLocation, identity: repo.identity, dataRoot: repo.dataRoot, probe: gitProbe) == "lost")
        #expect(readText(config) == unchanged)
    }
}

// MARK: - Suite 4: needs parts B, C and R1 (the repository lock and the launch sweep)

@Suite("Host git profile: the launch recovery (part R6, after parts B, C and R1)")
struct HostGitProfileAfterPartR1Tests {
    @Test func fixUpRunsForRecordedWorktreesAtLaunch() async throws {
        let repo = try Repo()
        defer { repo.scratch.remove() }
        let w1 = try repo.worktree("w1")
        let w2 = try repo.worktree("w2")
        let folder = (repo.profile as NSString).deletingLastPathComponent
        // Crashes between `worktree add` and its fix-up, in two different `S` of the repository.
        try writeText("gitdir: \(folder)/main/worktrees/w1\n", to: w1 + "/.git")
        try writeText("gitdir: \(folder)/wt-0123456789abcdef/worktrees/w2\n", to: w2 + "/.git")
        // And a pending replay.
        try FileManager.default.createDirectory(atPath: repo.profile, withIntermediateDirectories: true)
        try writeText("[branch \"main\"]\n\tremote = origin\n", to: repo.profile + "/config")
        try HostGitReplayJournal.record(
            [], verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: repo.common,
            profileDirectory: repo.profile, dataRoot: repo.dataRoot)

        let trust = repo.trust
        let dataRoot = repo.dataRoot
        let worktrees: [(projectRoot: String, worktreePath: String)] = [(repo.work, w1), (repo.work, w2)]
        #if DEBUG
        let capture = HostGitLogCapture()
        await HostGitTrust.$override.withValue(trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await HostGitLaunchRecovery.run(worktrees: worktrees, trust: trust, dataRoot: dataRoot, probe: gitProbe)
            }
        }
        let hash = HostGitNotices.repositoryHash(commonDirectory: repo.common)
        let launchLine = capture.lines.contains(where: { entry in
            entry.line.hasPrefix("hostgit.profile.after repo=\(hash) verb=launch ")
                && entry.line.contains(" replay=ok ") && entry.line.contains(" fixedPointers=2 ")
        })
        #expect(launchLine)
        #else
        await HostGitTrust.$override.withValue(trust) {
            await HostGitLaunchRecovery.run(worktrees: worktrees, trust: trust, dataRoot: dataRoot, probe: gitProbe)
        }
        #endif
        #expect(readText(w1 + "/.git") == "gitdir: \(repo.common)/worktrees/w1\n")
        #expect(readText(w2 + "/.git") == "gitdir: \(repo.common)/worktrees/w2\n")
        _ = try Git.output(["status", "--porcelain"], in: w1)
        #expect(try configValues(repo.common + "/config", "branch.main.remote") == ["origin"])
        #expect(HostGitReplayJournal.pending(commonDirectory: repo.common, dataRoot: repo.dataRoot) == nil)
        // The recorded repository's folder survives the launch sweep.
        #expect(isDirectory(repo.profile))
    }
}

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

    /// An `S` folder with one file for each listed admin directory name.
    func makeProfiles(_ names: [String]) throws {
        for name in names {
            try FileManager.default.createDirectory(atPath: profile(admin: name), withIntermediateDirectories: true)
            try writeText("[core]\n\tbare = false\n", to: profile(admin: name) + "/config")
        }
    }

    /// `extensions.worktreeConfig` on, and the main checkout's `config.worktree`.
    func enableWorktreeConfig(_ text: String) throws {
        try Git.run(["config", "core.repositoryformatversion", "1"], in: work)
        try Git.run(["config", "extensions.worktreeConfig", "true"], in: work)
        try writeText(text, to: common + "/config.worktree")
    }
}

private enum Plans {
    /// What `push -u origin main` writes.
    static let upstream = HostGitReplayPlan(renames: [], removals: [], changes: [
        HostGitConfigChange(key: "branch.main.remote", values: ["origin"]),
        HostGitConfigChange(key: "branch.main.merge", values: ["refs/heads/main"]),
    ])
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

private enum KeyValueOrder {
    static func less(_ a: HostGitKeyValue, _ b: HostGitKeyValue) -> Bool {
        (a.key, a.value ?? "") < (b.key, b.value ?? "")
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

/// A one-shot result set on one task and awaited on another, with a deadline, never by sleeping: the wait blocks a
/// thread of its own, not one of the concurrency pool's.
private final class Completion: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Bool?

    func finish(_ value: Bool) {
        condition.lock()
        result = value
        condition.broadcast()
        condition.unlock()
    }

    func wait(seconds: TimeInterval) async -> Bool? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let deadline = Date().addingTimeInterval(seconds)
                self.condition.lock()
                while self.result == nil, self.condition.wait(until: deadline) {}
                let value = self.result
                self.condition.unlock()
                continuation.resume(returning: value)
            }
        }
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

private func permissions(_ path: String) -> Int {
    var info = stat()
    guard lstat(path, &info) == 0 else { return -1 }
    return Int(info.st_mode & 0o777)
}

private func directoryEntries(_ path: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
}
#endif
