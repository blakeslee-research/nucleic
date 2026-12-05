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

// Round 6d, wave 1 (`.orchestra-notes/h3-6d-w1.md`): the runner's and the rule's part of the fix round.
// - `RoundSixDRuleTests`: `HostGitHardening` alone (no process): pin a21, the row e cap, the value-taking options, the
//   byte-level argv reading, the signing decision.
// - `RoundSixDRunnerTests`: the app runner with a recording `git` (a shell script that logs its argv and runs the real git)
//   in throwaway repositories, each test in its own data root, trust snapshot and log capture: the autostash gate, rerere
//   off, `init` and `clone` walked by identity, the quarantine before `init`, the exempt `http.*` keys, the unsigned
//   fallback, the notices' detail codes, the `git:` remote. The set-up of a state the user's or the agent's own git would
//   leave uses plain git (`SixDFixture.plain`).
// Each test names the code it protects; each would fail on the code before this round (said per test).

// MARK: - The rule, pure

@Suite("Round 6d: the hardening rule")
struct RoundSixDRuleTests {
    /// Delta review 6, R6-2: a21 `rerere.enabled=false` once, among the fixed pins, for every kind of call (profiled,
    /// no location, inert query, exempt or not), and for gh as a `GIT_CONFIG_COUNT` entry; a caller's own entry for it is
    /// refused. Before this round no such pin existed (the `rerere` key was carried). Protects a21 in `fixedPairs(fromRow:)`.
    @Test func rerereIsPinnedOffForEveryKindOfCall() throws {
        let calls: [([String], Bool)] = [
            (["merge", "--no-edit", "topic"], true), (["cherry-pick", "a"], true), (["status"], true),
            (["rev-parse", "--git-dir"], true), (["clone", "https://example.invalid/x.git"], false),
            (["init", "-b", "main"], false),
        ]
        for (call, located) in calls {
            for exempt in [false, true] {
                let pins = try leading(prepared(request(call, located: located, exempt: exempt)).arguments)
                #expect(pins.filter { $0 == "rerere.enabled=false" }.count == 1, "\(call)")
                #expect(!pins.contains { $0.lowercased().hasPrefix("rerere.enabled=t") }, "\(call)")
            }
        }
        #expect(HostGitHardening.fixedPins().suffix(2) == ["-c", "rerere.enabled=false"])
        let gh = try prepared(request(["pr", "view"], isGit: false)).environment
        let entryCount = try #require(Int(gh["GIT_CONFIG_COUNT"] ?? ""))
        #expect((0..<entryCount).contains {
            gh["GIT_CONFIG_KEY_\($0)"] == "rerere.enabled" && gh["GIT_CONFIG_VALUE_\($0)"] == "false"
        })
        #expect(refusal(request(["-c", "rerere.enabled=true", "merge", "topic"])) == "-c rerere.enabled")
        #expect(refusal(request(["status"], caller: count(of: [("Rerere.Enabled", "true")]))) == "-c rerere.enabled")
    }

    /// Delta review 6, R6-7: row e (the caller's counted entries `prepare` re-emits as `-c`) is capped at
    /// `maxReemittedEntries`: 24 pass and the prefix stays within `maxPrefixCount` with every other bound at its cap; 25
    /// are refused. Before this round 25 (or 1024) were re-emitted. Protects the guard on `reemitted.count` in `prepare`.
    @Test func reemittedCallerEntriesAreCapped() throws {
        #expect(HostGitHardening.maxReemittedEntries == 24)
        let helpers = (0..<HostGitUserProgramCache.maxHelpers).map {
            HostGitKeyValue(key: "credential.https://user\($0).invalid.helper", value: "helper-\($0)")
        }
        let signing = ["gpg.program", "gpg.openpgp.program", "gpg.x509.program", "gpg.ssh.program",
                       "gpg.ssh.defaultkeycommand", "gpg.format", "user.signingkey", "commit.gpgsign", "tag.gpgsign"]
            .map { HostGitKeyValue(key: $0, value: "/nucleic-tests/\($0)") }
        let lfs = ["filter.lfs.clean", "filter.lfs.smudge", "filter.lfs.process", "filter.lfs.required"]
            .map { HostGitKeyValue(key: $0, value: "/nucleic-tests/\($0)") }
        let user = HostGitUserPrograms(credentialHelpers: helpers, sshCommand: "ssh", signing: signing, lfsFilter: lfs,
                                       repositoryDefinesLFS: true, droppedEntries: 0, truncated: false)
        let filters = (0..<16).map { "filter\($0)" }
        let landing2 = Array(repeating: ["-c", "filter.x.clean="], count: 64).flatMap { $0 }
        func entries(_ number: Int) -> [String: String] {
            count(of: (0..<number).map { ("credential.https://caller\($0).invalid.helper", "store") })
        }
        for call in [["add", "-A"], ["diff", "HEAD", "--"], ["fetch", "origin"]] {
            let atCap = request(call, caller: entries(24), filters: filters, programs: user,
                                gitLFSPath: "/opt/homebrew/bin/git-lfs", extraPins: landing2, version: nil)
            let command = try prepared(atCap)
            #expect(command.arguments.count - atCap.arguments.count <= HostGitHardening.maxPrefixCount, "\(call)")
            #expect(refusal(request(call, caller: entries(25))) == "GIT_CONFIG_COUNT", "\(call)")
        }
    }

    /// Delta review 6, R6-6: an option that takes its value as the next argument keeps the scan for undoing options going
    /// past a following `--end-of-options` (git reads that as the option's value and the next argument as an option).
    /// Before this round `--bundle-uri`, `--revision`, `--ref-format`, `--object-format` (and the others the `-h` listings
    /// gave) were missing, so `--upload-pack=<p>` after them was not refused. Protects `separateValueLong`.
    @Test func valueTakingOptionsKeepTheScanGoing() throws {
        for option in ["--bundle-uri", "--revision", "--ref-format", "--object-format", "--initial-branch"] {
            let args = ["clone", option, "--end-of-options", "--upload-pack=/nucleic-tests/p",
                        "https://example.invalid/x.git", "/nucleic-tests/dst"]
            // Integration round 5a (class T): since round 6e (E1 item 8) a caller's `--ref-format` other than `files` is an
            // undoing option of `init` and `clone` itself (new repositories are files repositories), so the scan refuses
            // there, before it reaches `--upload-pack`; the call is refused either way.
            let expected = option == "--ref-format" ? "clone --ref-format" : "clone --upload-pack"
            #expect(refusal(request(args, located: false)) == expected, "\(option)")
        }
        let diff = ["diff", "--diff-algorithm", "--end-of-options", "--ext-diff", "HEAD"]
        #expect(refusal(request(diff)) == "diff --ext-diff")
    }

    /// Review 10 (bytes): git cuts `--<name>=<value>` at the first `=` byte and reads a short cluster byte by byte, so an
    /// `=` or a `u` followed by a combining mark is still the option to git. Before this round each was one grapheme
    /// cluster to `Character` reading and these forms passed unrefused. Protects `reading(_:as:)` and the `clone -u` test
    /// in `refusedUndoingOption`.
    @Test func undoingOptionsAreReadByBytes() throws {
        #expect(refusal(request(["fetch", "--upload-pack=\u{301}x", "origin"])) == "fetch --upload-pack")
        #expect(refusal(request(["push", "--receive-pack=\u{301}x", "origin", "main"])) == "push --receive-pack")
        #expect(refusal(request(["clone", "-nu\u{301}", "https://example.invalid/x.git", "/nucleic-tests/d"],
                                located: false)) == "clone -u")
        #expect(refusal(request(["diff", "--no-ext-diff", "--ext-diff=\u{301}", "HEAD"])) == "diff --ext-diff")
        // Honest names outside ASCII still pass where they are values.
        #expect(refusal(request(["log", "-1", "--end-of-options", "caf\u{E9}"])) == nil)
    }

    /// Review 10 (bytes): a repository filter name holding an `=` followed by a combining mark cannot be one `-c` key (git
    /// would cut the key at that `=`); before this round `contains("=")` missed it and the marker went out half-way.
    /// Protects row g's name check in `prepare`.
    @Test func filterNamesAreCheckedByBytes() {
        let bad = request(["add", "-A"], filters: ["crypt=\u{301}x"])
        guard case .failure(.profileUnavailable(.unwritableEntry, _)) = HostGitHardening.prepare(bad) else {
            Issue.record("a filter name with an `=` byte was passed")
            return
        }
    }

    /// Review 10, S2-2 (`leadingLocationMismatch`): git receives the caller's `--git-dir` as written and the kernel walks
    /// `x/\u{301}y/..` to `x`. The old normaliser cut at clusters (`x/\u{301}y` was one piece, which `..` removed) and found
    /// the location itself, so the call ran with `GIT_DIR` one folder down. Now the joined bytes are resolved by
    /// `realpath` and compared by bytes. Protects `leadingLocationMismatch`, `joined`, `samePlace`.
    @Test func leadingGitDirIsComparedAsGitReadsIt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let git = scratch.path + "/repo/.git"
        try FileManager.default.createDirectory(atPath: git + "/x/\u{301}y", withIntermediateDirectories: true)
        let place = HostGitLocation(workTree: scratch.path + "/repo", gitDirectory: git, commonDirectory: git,
                                    isLinkedWorktree: false)
        #expect(refusal(request(["--git-dir=" + git + "/x/\u{301}y/..", "status"], location: place)) == "--git-dir")
        #expect(refusal(request(["--git-dir=" + git, "status"], location: place)) == nil)
        #expect(refusal(request(["--git-dir", git + "/x/..", "status"], location: place)) == nil)
    }

    // MARK: Signing (H1-2, H1-3, H1-4)

    /// The one signing answer, combination by combination (`signingPlan` / `signingDecision`). Before this round there was
    /// no such function, and d2 always pinned `user.signingKey` (empty without a key) and never turned signing off.
    /// Round 6e (review A1, S1-1; S4-4): changed on purpose. The rows that codified round 6d's downgrade (the repository's
    /// key or program NAME alone turned off a global-key signer's signatures) are inverted: the repository's entries never
    /// decide; the fallback is only for a commit that would fail under the user's and the caller's settings. git's
    /// default programs are given (`found`: all three on the PATH), so the table does not depend on the machine.
    @Test func signingDecisionTable() {
        let key = "/nucleic-tests/home/.ssh/id_ed25519.pub"
        let managed = "/nucleic-tests/managed/key"
        let found = HostGitHardening.SigningDefaultPrograms(
            gpg: "/nucleic-tests/bin/gpg", gpgsm: "/nucleic-tests/bin/gpgsm", sshKeygen: "/nucleic-tests/bin/ssh-keygen")
        func plan(
            _ arguments: [String] = ["commit", "-m", "x"], caller: [String: String] = [:], user: [(String, String)] = [],
            repository: Set<String> = [], exemptRepository: [(String, String)] = [], exempt: Bool = false,
            defaults: HostGitHardening.SigningDefaultPrograms? = nil
        ) -> HostGitHardening.SigningPlan {
            var programs = HostGitUserPrograms.none
            programs.signing = user.map { HostGitKeyValue(key: $0.0, value: $0.1) }
            programs.repositorySigning = HostGitRepositorySigning(
                names: repository, exemptEntries: exemptRepository.map { HostGitKeyValue(key: $0.0, value: $0.1) })
            return HostGitHardening.signingPlan(
                arguments: arguments, callerEnvironment: caller, userPrograms: programs, keepsRepositoryPrograms: exempt,
                defaultPrograms: defaults ?? found)
        }
        // Signing off anywhere: unsigned, no notice.
        #expect(plan() == .init(decision: .unsigned, fallback: false, noticeDetail: nil))
        #expect(plan(repository: ["user.signingkey", "commit.gpgsign"]).decision == .unsigned)
        // The user's own key.
        #expect(plan(user: [("commit.gpgsign", "true"), ("user.signingkey", key)])
            == .init(decision: .signed(key: key), fallback: false, noticeDetail: nil))
        // The user's own key where the repository names another: signed with the user's, told once.
        #expect(plan(user: [("commit.gpgsign", "true"), ("user.signingkey", key)], repository: ["user.signingkey"])
            == .init(decision: .signed(key: key), fallback: false, noticeDetail: "global-key"))
        // openpgp, no key anywhere: git asks gpg for the committer's key.
        #expect(plan(user: [("commit.gpgsign", "yes")]).decision == .signedWithDefaultKey)
        // H1-2: ssh, the key only in the repository's (not carried) config: unsigned, d2 turned off, told once. (Still
        // so in round 6e: with no key and no `gpg.ssh.defaultKeyCommand` from the user, the ssh commit would fail.)
        #expect(plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh")], repository: ["user.signingkey"])
            == .init(decision: .unsigned, fallback: true, noticeDetail: "unsigned"))
        // Round 6e (S1-1), inverted: openpgp with the repository's key or program named: the repository's names do not
        // decide; git asks the default `gpg` for the committer's key, as without them.
        #expect(plan(user: [("commit.gpgsign", "true")], repository: ["user.signingkey"])
            == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        #expect(plan(user: [("commit.gpgsign", "true")], repository: ["gpg.program"])
            == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        // Round 6e (S1-1), inverted: the user's key with the repository's own ssh program (a 1Password set-up) named:
        // signed with the user's key and git's default `ssh-keygen`, no notice.
        #expect(plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", key)],
                     repository: ["gpg.ssh.program"])
            == .init(decision: .signed(key: key), fallback: false, noticeDetail: nil))
        #expect(!plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", key),
                             ("gpg.ssh.program", "/usr/bin/ssh-keygen")], repository: ["gpg.ssh.program"]).fallback)
        // The fallbacks of round 6e, judged from the user's and the caller's settings alone: ssh with no key and no
        // default-key command (`no-key`); no program for the format, none named and git's default not found
        // (`no-program`); `unsigned` when the repository names a key or a program of the format.
        #expect(plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh")])
            == .init(decision: .unsigned, fallback: true, noticeDetail: "no-key"))
        #expect(!plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh"),
                             ("gpg.ssh.defaultkeycommand", "ssh-add -L")]).fallback)
        #expect(plan(user: [("commit.gpgsign", "true")], defaults: .notLookedUp)
            == .init(decision: .unsigned, fallback: true, noticeDetail: "no-program"))
        #expect(plan(user: [("commit.gpgsign", "true")], repository: ["gpg.program"], defaults: .notLookedUp)
            == .init(decision: .unsigned, fallback: true, noticeDetail: "unsigned"))
        #expect(plan(user: [("commit.gpgsign", "true"), ("gpg.program", "/nucleic-tests/user/gpg")], defaults: .notLookedUp)
            == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        // Managed Git's key (the caller's `-c`): signed with it, never a notice, never the fallback.
        let managedFlags = ["-c", "gpg.format=ssh", "-c", "gpg.ssh.program=/usr/bin/ssh-keygen", "-c",
                            "user.signingkey=" + managed, "-c", "commit.gpgsign=true", "commit", "-m", "x"]
        #expect(plan(managedFlags, user: [("commit.gpgsign", "true")], repository: ["user.signingkey", "gpg.ssh.program"])
            == .init(decision: .signed(key: managed), fallback: false, noticeDetail: nil))
        // `.forceOff` (the caller's `-c commit.gpgsign=false`) beats the user's switch.
        #expect(plan(["-c", "commit.gpgsign=false", "commit", "-m", "x"], user: [("commit.gpgsign", "true")],
                     repository: ["user.signingkey"]) == .init(decision: .unsigned, fallback: false, noticeDetail: nil))
        // A caller's counted key (`provisionHost`'s form).
        #expect(plan(caller: count(of: [("commit.gpgsign", "true"), ("user.signingkey", managed)])).decision
            == .signed(key: managed))
        // Signing turned on by the caller without a key is never turned off here (d2 could not beat its `-c`).
        #expect(!plan(["-c", "commit.gpgsign=true", "commit", "-m", "x"], repository: ["user.signingkey"]).fallback)
        // An exempt repository reads its own config: its key signs, its names never trigger the fallback.
        #expect(plan(user: [("commit.gpgsign", "true"), ("gpg.format", "ssh")], repository: ["user.signingkey"],
                     exemptRepository: [("user.signingkey", key)], exempt: true)
            == .init(decision: .signed(key: key), fallback: false, noticeDetail: nil))
        // `signingDecision` is the plan's decision.
        var programs = HostGitUserPrograms.none
        programs.signing = [HostGitKeyValue(key: "commit.gpgsign", value: "true"), HostGitKeyValue(key: "gpg.format", value: "ssh")]
        programs.repositorySigning = HostGitRepositorySigning(names: ["user.signingkey"], exemptEntries: [])
        #expect(HostGitHardening.signingDecision(
            arguments: ["commit-tree", "t", "-m", "x"], callerEnvironment: [:], userPrograms: programs,
            keepsRepositoryPrograms: false, defaultPrograms: found) == .unsigned)
    }

    /// H1-2 and H1-3 in the argv: the fallback turns d2's switches off for the call; no empty `user.signingKey=` is pinned
    /// when the user names no key, and the user's own key is still pinned. Before this round d2 pinned the user's `true` and
    /// `user.signingKey=` (empty). Protects `signingDataPairs(_:unsignedFallback:)`.
    @Test func signingPinsFollowTheDecision() throws {
        var fallback = HostGitUserPrograms.none
        fallback.signing = [HostGitKeyValue(key: "commit.gpgsign", value: "true"),
                            HostGitKeyValue(key: "tag.gpgsign", value: "true"), HostGitKeyValue(key: "gpg.format", value: "ssh")]
        fallback.repositorySigning = HostGitRepositorySigning(names: ["user.signingkey"], exemptEntries: [])
        let off = try leading(prepared(request(["commit", "-m", "x"], programs: fallback)).arguments)
        #expect(off.contains("commit.gpgSign=false") && off.contains("tag.gpgSign=false"))
        #expect(!off.contains { $0.hasPrefix("user.signingKey") })
        var withKey = fallback
        withKey.signing.append(HostGitKeyValue(key: "user.signingkey", value: "/nucleic-tests/k.pub"))
        // Round 6e (review A1, S1-1), changed on purpose: this request's PATH is empty, so git's default `ssh-keygen` is
        // found nowhere; the user names the program, or the commit would fail and get the unsigned fallback.
        withKey.signing.append(HostGitKeyValue(key: "gpg.ssh.program", value: "/nucleic-tests/ssh-keygen"))
        let on = try leading(prepared(request(["commit", "-m", "x"], programs: withKey)).arguments)
        #expect(on.contains("commit.gpgSign=true") && on.contains("user.signingKey=/nucleic-tests/k.pub"))
        let none = try leading(prepared(request(["commit", "-m", "x"])).arguments)
        #expect(!none.contains { $0.hasPrefix("user.signingKey") })
    }
}

// MARK: - The runner, real git

@Suite("Round 6d: the hardened runner")
struct RoundSixDRunnerTests {
    // MARK: Item 1, the autostash gate (delta review 8, F1 and F10)

    /// A planted `MERGE_AUTOSTASH` (a stash-shaped commit whose tree adds `marker.txt`) refuses `merge --ff-only` (exempt
    /// from the merge gate), a porcelain `commit` and `merge --abort` before any spawn, with M16's refusal and notice; the
    /// stash is never applied (`marker.txt` absent), HEAD does not move, and `status` (not gated) still runs. Before this
    /// round the merge and the commit ran and git applied the stash (2.47.3: "Applied autostash."). Protects the gate in
    /// `prepareHardened`, `HostGitArgs.isAutostashGated` and `HostGitAutostash.find`.
    @Test func plantedMergeAutostashRefusesEveryGatedVerb() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        try f.prepareFastForwardBranch()
        let stash = try f.plantableStash()
        try "\(stash)\n".write(toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        try "staged\n".write(toFile: f.repo + "/staged.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "staged.txt"])
        let head = try f.plain(["rev-parse", "HEAD"]).out
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        for (args, verb) in [(["merge", "--ff-only", "side"], "merge"), (["commit", "-m", "x"], "commit"),
                             (["merge", "--abort"], "merge"), (["pull", "--no-rebase", ".", "side"], "pull")] {
            let capture = HostGitLogCapture()
            do {
                _ = try await f.scope(capture: capture) { try await f.runner.run(args, in: f.repo) }
                Issue.record("expected M16 for \(args)")
            } catch let refusal as HostGitRefusal {
                // Round 6e (review B, B5), changed on purpose: the refusal names the folder to act in (the work tree).
                #expect(refusal == .autostashPresent(verb: verb, repositoryHash: hash, folder: f.repo), "\(args)")
            }
            #expect(capture.notices.contains { $0.kind == .autostashPresent && $0.verb == verb }, "\(args)")
            #expect(capture.lines.contains { $0.line.hasSuffix("reason=autostash-merge") }, "\(args)")
        }
        #expect(f.calls(verb: "merge").isEmpty && f.calls(verb: "commit").isEmpty && f.calls(verb: "pull").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))
        #expect(try f.plain(["rev-parse", "HEAD"]).out == head)
        let status = try await f.scope { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
        #expect(status.ok)
        // Without the file the same merge runs (the control).
        try FileManager.default.removeItem(atPath: f.common + "/MERGE_AUTOSTASH")
        let merged = try await f.scope { try await f.runner.run(["merge", "--ff-only", "side"], in: f.repo) }
        #expect(merged.ok, "\(merged.stderr)")
    }

    /// The other places git reads an autostash from: an entry `MERGE_AUTOSTASH` only in `packed-refs` (git 2.47.3 applied
    /// it: the files backend falls back to `packed-refs`), `rebase-merge/autostash` and `rebase-apply/autostash` for the
    /// aborting and quitting forms of a rebase (and of `cherry-pick`, `revert`, `am`, by the decision; their `--continue`
    /// and `--skip` are refused earlier still, by the profile's sequencer rule of 3.12.4), and a `rebase-merge` that is a
    /// link (git would read through it). Round 6e: a rebase or cherry-pick that starts is gated too, a lone `--quit` is
    /// not. Before this round nothing looked at any of them. Protects `HostGitAutostash.find` and `isAutostashGated`.
    @Test func autostashInPackedRefsOrRebaseStateIsRefused() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let stash = try f.plantableStash()
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        try f.plain(["pack-refs", "--all"])
        let packed = try String(contentsOfFile: f.common + "/packed-refs", encoding: .utf8)
        try (packed + "\(stash) MERGE_AUTOSTASH\n").write(toFile: f.common + "/packed-refs", atomically: true, encoding: .utf8)
        await f.expectAutostashRefusal(["commit", "--allow-empty", "-m", "x"], verb: "commit", hash: hash, code: "packed-refs")
        try packed.write(toFile: f.common + "/packed-refs", atomically: true, encoding: .utf8)

        for state in ["rebase-merge", "rebase-apply"] {
            try FileManager.default.createDirectory(atPath: f.common + "/" + state, withIntermediateDirectories: true)
            try "\(stash)\n".write(toFile: f.common + "/\(state)/autostash", atomically: true, encoding: .utf8)
            // Round 6e (review A1, S2-1), changed on purpose: the starting forms are gated too (`cherry-pick -e`,
            // `rebase -r` apply an autostash through a child `git commit`), and a lone `--quit` no longer is (it only
            // stores it: `GitRunnerRoundSixETests` pins that).
            for args in [["rebase", "--abort"], ["rebase", "--abo"], ["rebase", "--end-of-options", "main"],
                         ["cherry-pick", "-e", "HEAD"], ["revert", "--abort"], ["am", "--abort"]] {
                await f.expectAutostashRefusal(args, verb: args[0], hash: hash, code: state)
            }
            for args in [["rebase", "--continue"], ["rebase", "--skip"], ["cherry-pick", "--continue"]] {
                await f.expectRefusedBeforeSpawn(args)
            }
            try FileManager.default.removeItem(atPath: f.common + "/" + state)
        }
        // A `rebase-merge` that is a link: refused (by the gate, or before it by the resolver's look at G's children).
        let outside = f.scratch + "/outside-state"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "\(stash)\n".write(toFile: outside + "/autostash", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/rebase-merge", withDestinationPath: outside)
        await f.expectRefusedBeforeSpawn(["rebase", "--abort"])
        #expect(GitRunner.HostGitTestHooks.autostashGated(["rebase", "--abort"]))
        // Round 6e (review A1, S2-1), changed on purpose: every starting form is gated; a lone `--quit` is not.
        #expect(GitRunner.HostGitTestHooks.autostashGated(["rebase", "--end-of-options", "main"]))
        #expect(GitRunner.HostGitTestHooks.autostashGated(["cherry-pick", "--end-of-options", "abc"]))
        #expect(!GitRunner.HostGitTestHooks.autostashGated(["reset", "--merge", "HEAD"]))
        #expect(!GitRunner.HostGitTestHooks.autostashGated(["stash", "apply", "--end-of-options", "abc"]))
        #expect(!GitRunner.HostGitTestHooks.autostashGated(["checkout", "main"]))
        #expect(!GitRunner.HostGitTestHooks.autostashGated(["-c", "a.b=c", "merge", "--quit"]))
        #expect(GitRunner.HostGitTestHooks.autostashGated(["am", "--abort"]))
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))
    }

    /// The known race: an autostash planted after the gate's look and before git's own read (here by the recording git,
    /// right before the real one) is applied by git, and the after-call look logs it with its own code
    /// (`hostgit.autostash.raced`); it is not prevented. Before this round nothing looked after the call either. Protects
    /// the after-call look in `finishAfterCall`.
    @Test func autostashAppearingDuringTheCallIsLogged() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let stash = try f.plantableStash()
        // The recording git plants the file and exits before the real git, so the file is still there after the call.
        try f.setAction("commit", "printf '%s\\n' '\(stash)' > '\(f.common)/MERGE_AUTOSTASH'; exit 1")
        let raced = HostGitLogCapture()
        _ = try await f.scope(capture: raced) { try await f.runner.run(["commit", "--allow-empty", "-m", "y"], in: f.repo) }
        #expect(f.calls(verb: "commit").count == 1)
        #expect(raced.lines.contains { $0.line.hasPrefix("hostgit.autostash.raced ") && $0.line.hasSuffix("what=merge") })
    }

    // MARK: Item 2, rerere off (delta review 6, R6-2)

    /// With `rr-cache/` present and the repository's own `rerere.enabled=true`, a conflicting `cherry-pick` through the
    /// runner records nothing below `rr-cache` (a21 and the key never carried). Before this round the key was carried and
    /// git wrote `rr-cache/<id>/preimage` (through a link an agent could plant there). Protects a21 and `rerere.**` on
    /// `neverCarried`.
    @Test func rerereRecordsNothingWithRrCachePresent() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        try f.plain(["checkout", "-q", "-b", "side"])
        try "side\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        try f.plain(["commit", "-q", "-am", "side"])
        try f.plain(["checkout", "-q", "main"])
        try "main\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        try f.plain(["commit", "-q", "-am", "main"])
        try f.plain(["config", "rerere.enabled", "true"])
        try FileManager.default.createDirectory(atPath: f.common + "/rr-cache", withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["cherry-pick", "side"], in: f.repo) }
        #expect(!result.ok, "the cherry-pick was meant to conflict")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.common + "/rr-cache").isEmpty)
        let pick = try #require(f.calls(verb: "cherry-pick").first)
        #expect(pick.args.contains("rerere.enabled=false"))
    }

    // MARK: Item 5, `init` and `clone` walked by identity (delta review 7, F2 and F4)

    /// A folder above the would-be `.git` swapped for a link while `init` runs (here right after the last check, by the
    /// DEBUG hook): since round 6e git creates the repository in the held (original) folder, and the after-call walk finds a different folder: the
    /// call throws `setupDestinationReplaced(.initialise)`, LOG3 `what=worktree-identity`, the would-be repository is
    /// quarantined, M31 is posted. Before this round the after-call scan followed the link, found an honest `.git` and said
    /// nothing. Protects `finishNoLocationAfterCall`'s walk and `recordSetupReplaced`.
    @Test func initFolderSwappedDuringTheCallIsReported() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let parent = f.agent + "/p"
        let folder = parent + "/fresh"
        let elsewhere = f.scratch + "/elsewhere"
        for path in [folder, elsewhere + "/fresh"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        // `run` checks twice before it spawns (before and after the LFS step): the swap goes in at the second, the last.
        let counter = f.scratch + "/hook-count"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "init", hookCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: elsewhere)
        }
        let capture = HostGitLogCapture()
        do {
            try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                _ = try await f.scope(capture: capture) { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
            Issue.record("expected M31")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .setupDestinationReplaced(
                .initialise, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: folder + "/.git")))
        }
        #expect(f.calls(verb: "init").count == 1)
        // Inverted on purpose in round 6e (worker E-fd): git now starts in the folder the app HOLDS by descriptor, so a
        // swap after the check no longer reaches git: the repository is made in the original folder (now at
        // `p.moved/fresh`) and the link's target stays empty. The after-call report (refusal, LOG3, M31, quarantine)
        // stays, because the caller's path no longer leads to that folder.
        #expect(FileManager.default.fileExists(atPath: parent + ".moved/fresh/.git/HEAD"), "git did not write into the held folder")
        #expect(!FileManager.default.fileExists(atPath: elsewhere + "/fresh/.git"), "the swap reached git")
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=init what=worktree-identity") })
        #expect(capture.notices.contains { $0.kind == .setupReplaced && $0.verb == "init" })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")))
    }

    /// The same swap right before the spawn (the DEBUG hook at the start of the last check): nothing is spawned, the call
    /// throws `setupDestinationReplaced`, the location is quarantined, the link's target stays empty. Before this round the
    /// check by path found `<folder>/.git` absent through the link and git ran. Protects `changedBeforeSpawn`'s walk.
    @Test func initFolderSwappedBeforeTheSpawnIsRefused() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let parent = f.agent + "/q"
        let folder = parent + "/fresh"
        let elsewhere = f.scratch + "/elsewhere-q"
        for path in [folder, elsewhere + "/fresh"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "init", !FileManager.default.fileExists(atPath: parent + ".moved") else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: elsewhere)
        }
        do {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
                _ = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
            Issue.record("expected M31")
        } catch let refusal as HostGitRefusal {
            // Round 6e (review A1, S3-3), changed on purpose: found before the spawn, so the refusal says git never ran
            // (M31b, `beforeSpawn: true`), not "replaced while git ran".
            guard case .setupDestinationReplaced(.initialise, _, true) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
            #expect(refusal.description.contains("before git started"))
            #expect(!refusal.description.contains("while git ran"))
        }
        #expect(f.calls(verb: "init").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere + "/fresh").isEmpty)
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")))
    }

    /// `clone`: the destination's parent swapped while git runs; the clone lands in the held parent (round 6e), the call throws
    /// `setupDestinationReplaced(.clone)`, `<destination>/.git` is quarantined. Before this round the after-call check
    /// followed the link and said nothing. Protects the clone branch of `finishNoLocationAfterCall`.
    @Test func cloneParentSwappedDuringTheCallIsReported() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let bare = try f.bareRemote()
        let parent = f.agent + "/clones"
        let elsewhere = f.scratch + "/elsewhere-clones"
        for path in [parent, elsewhere] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let counter = f.scratch + "/hook-count"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "clone", hookCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: elsewhere)
        }
        do {
            try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                    _ = try await f.scope { try await f.runner.run(["clone", "-q", bare, "copy"], in: parent) }
                }
            }
            Issue.record("expected M31")
        } catch let refusal as HostGitRefusal {
            // Round 6e (review A1, S3-3): the case carries `beforeSpawn` too (false here: found after the call).
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        // Inverted on purpose in round 6e (worker E-fd): the swap no longer reaches git. Round 6f (class T, review RA
        // S1-1/S3-1, H3-D124; restated by W1): git clones into the app's staging folder outside every root; the finished
        // clone is moved into the HELD parent (now at `clones.moved`), the walk then finds the path leading elsewhere, and
        // the moved clone is removed again through the held parent before M31 is thrown (round 6e left it at
        // `clones.moved/copy`). So nothing of the clone exists under the swapped-in folder, none under the renamed
        // parent, and none in the staging folder. The after-call report stays.
        #expect(!FileManager.default.fileExists(atPath: parent + ".moved/copy"), "the clone was left behind")
        #expect(!FileManager.default.fileExists(atPath: elsewhere + "/copy"), "the swap reached git")
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: parent + "/copy/.git")))
    }

    /// Delta review 7, F4: a would-be repository quarantined earlier in the run refuses `init` (and `clone` into it) before
    /// git runs. Before this round a call with no location never asked the quarantine. Protects the quarantine look in
    /// `prepareHardened`'s no-location branch.
    @Test func quarantinedSetupTargetIsRefusedBeforeGitRuns() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let folder = f.agent + "/again"
        let clones = f.agent + "/clones-again"
        for path in [folder, clones] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        for gitDirectory in [folder + "/.git", clones + "/copy/.git"] {
            HostGitQuarantine.add(
                repositoryHash: HostGitProfile.repositoryKey(commonDirectory: gitDirectory), commonDirectory: gitDirectory)
        }
        for (args, cwd) in [(["init", "-q", "-b", "main"], folder),
                            (["clone", "-q", "https://example.invalid/x.git", "copy"], clones)] {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: cwd) }
                Issue.record("expected the quarantine for \(args)")
            } catch let refusal as HostGitRefusal {
                guard case .quarantined = refusal else {
                    Issue.record("unexpected refusal \(refusal)")
                    continue
                }
            }
        }
        #expect(f.calls(verb: "init").isEmpty && f.calls(verb: "clone").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder + "/.git"))
    }

    // MARK: Item 3, `http.*` for an exempt repository (honest-use review H2-6)

    /// An exempt repository (no agent can write it) gets its own `http.extraHeader` in its profile, and the user's global
    /// one exactly once (not a second time as an "exempt" entry: `userExempt` skips what is carried anyway). The same
    /// repository when it is not exempt does not get its own. Before this round the repository's `http.*` keys were lost
    /// even when exempt. Protects `ProfileKeyGuard.isExemptKey`'s `http` rule, `exemptOnly`'s `http.**` and the `userExempt`
    /// filter.
    @Test func exemptRepositoryCarriesItsHttpKeysOnce() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let global = f.scratch + "/user-gitconfig"
        try "[http]\n\textraHeader = X-User: one\n".write(toFile: global, atomically: true, encoding: .utf8)
        try f.plain(["config", "http.extraHeader", "X-Repository: two"])
        try f.plain(["config", "http.https://h.example/.extraHeader", "X-Scoped: three"])
        func profileText(exempt: Bool) async throws -> String {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [f.common], agentWritableRoots: [f.scratch + "/no-root-here"],
                exemptCommonDirectories: exempt ? [f.common] : [])
            let dataRoot = URL(fileURLWithPath: f.scratch + "/data-\(exempt)", isDirectory: true)
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            _ = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope(trust: trust, dataRoot: dataRoot) { try await f.runner.run(["status"], in: f.repo) }
            }
            let profile = HostGitProfile.profileDirectory(commonDirectory: f.common, adminDirectoryName: nil, dataRoot: dataRoot)
            let config = (try? String(contentsOfFile: profile + "/config", encoding: .utf8)) ?? ""
            let userFile = (try? String(contentsOfFile: profile + "/global", encoding: .utf8)) ?? ""
            return config + "\n" + userFile
        }
        let exempt = try await profileText(exempt: true)
        #expect(exempt.components(separatedBy: "X-Repository: two").count - 1 == 1)
        #expect(exempt.components(separatedBy: "X-Scoped: three").count - 1 == 1)
        #expect(exempt.components(separatedBy: "X-User: one").count - 1 == 1)
        let sandboxed = try await profileText(exempt: false)
        #expect(!sandboxed.contains("X-Repository"))
        #expect(!sandboxed.contains("X-Scoped"))
        #expect(sandboxed.components(separatedBy: "X-User: one").count - 1 == 1)
    }

    // MARK: Item 4, the unsigned fallback (honest-use review H1-2)

    /// The user's global config signs with ssh (`gpg.format=ssh`, `commit.gpgSign=true`) and only the repository's own
    /// config names the key (not carried for a sandboxed project). The app's commit is made, unsigned, and M19 is posted
    /// once with detail `unsigned`. Before this round every such commit failed ("user.signingKey needs to be set for ssh
    /// signing"). Protects `signingPlan`'s fallback, d2's `unsignedFallback` and the notice in `prepareHardened`.
    @Test func sshSignerWithTheKeyOnlyInTheRepositoryCommitsUnsigned() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let global = f.scratch + "/user-gitconfig"
        try "[commit]\n\tgpgSign = true\n[gpg]\n\tformat = ssh\n".write(toFile: global, atomically: true, encoding: .utf8)
        try f.plain(["config", "user.signingKey", f.scratch + "/repository-key.pub"])
        try "staged\n".write(toFile: f.repo + "/staged.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "staged.txt"])
        let capture = HostGitLogCapture()
        let result = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await f.scope(capture: capture) { try await f.runner.run(["commit", "-m", "x"], in: f.repo) }
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(capture.notices.contains { $0.kind == .signingSkipped && $0.detail == "unsigned" })
        let commit = try #require(f.calls(verb: "commit").first)
        #expect(commit.args.contains("commit.gpgSign=false"))
        #expect(!commit.args.contains { $0.hasPrefix("user.signingKey") })
        #expect(try f.plain(["cat-file", "commit", "HEAD"]).out.contains("gpgsig") == false)
    }

    // MARK: Item 6, the notices' detail codes and the `git:` remote

    /// Delta review 9: a location refusal's notice carries its detail code (`pointer-mismatch` here) and the staging gate's
    /// carries the profile's own failure (`excludes-outside`). Before this round both posted `detail: nil`. Protects
    /// `HostGitRunnerLog.postLocationNotice` and the staging gate.
    @Test func noticesCarryTheirDetailCodes() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let planted = f.agent + "/planted"
        try FileManager.default.createDirectory(atPath: planted, withIntermediateDirectories: true)
        try "gitdir: \(f.common)\n".write(toFile: planted + "/.git", atomically: true, encoding: .utf8)
        let location = HostGitLogCapture()
        _ = try? await f.scope(capture: location) { try await f.runner.run(["init", "-q", "-b", "main"], in: planted) }
        #expect(location.notices.contains { $0.kind == .locationRefused && $0.detail == "pointer-mismatch" })

        let elsewhere = f.agent + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try "*.tmp\n".write(toFile: elsewhere + "/excludes", atomically: true, encoding: .utf8)
        try f.plain(["config", "core.excludesFile", elsewhere + "/excludes"])
        let staging = HostGitLogCapture()
        _ = try? await f.scope(capture: staging) { try await f.runner.run(["add", "-A"], in: f.repo) }
        #expect(staging.notices.contains { $0.kind == .excludesOutside && $0.detail == "excludes-outside" })
    }

    /// T10: a fetch from a `git:` remote is refused by git (`GIT_ALLOW_PROTOCOL`) and posts M28 (`gitProtocolRemote`, the
    /// remote's name) and LOG7 `reason=git-protocol`. Before this round only the `file` transport was told. Protects
    /// `mapRefusedFileTransport`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func gitProtocolRemoteIsTold() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        try f.plain(["remote", "add", "origin", "git://example.invalid/x.git"])
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) { try await f.runner.run(["fetch", "origin"], in: f.repo) }
        #expect(!result.ok)
        #expect(result.stderr.contains("transport 'git' not allowed"))
        #expect(capture.notices.contains { $0.kind == .gitProtocolRemote && $0.detail == "origin" })
        #expect(capture.lines.contains { $0.line.hasSuffix("reason=git-protocol") })
    }
}

// MARK: - The signing entry point (wave 1b: `.orchestra-notes/h3-6d-w1b.md`)

@Suite("Round 6d: the signing entry point")
struct RoundSixDSigningEntryTests {
    private static let userKey = "/nucleic-tests/user/key.pub"
    private static let repositoryKey = "/nucleic-tests/repository/key.pub"
    private static let managedKey = "/nucleic-tests/managed/key"

    /// What git does under the pins in a recorded argv: the last `-c` entry of a key wins (the caller's own flags sit
    /// after d2's, the fixed pins after both), `commit.gpgSign` true signs, and `user.signingKey` names the key.
    private static func implied(_ arguments: [String]) -> HostGitHardening.SigningDecision {
        var values: [String: String] = [:]
        var index = 0
        while index + 1 < arguments.count, arguments[index] == "-c" {
            let entry = arguments[index + 1]
            if let equals = entry.firstIndex(of: "=") {
                values[entry[..<equals].lowercased()] = String(entry[entry.index(after: equals)...])
            }
            index += 2
        }
        guard ["true", "yes", "on", "1"].contains((values["commit.gpgsign"] ?? "").lowercased()) else { return .unsigned }
        if let key = values["user.signingkey"], !key.isEmpty { return .signed(key: key) }
        return .signedWithDefaultKey
    }

    /// The entry point returns, for every combination of the signing table (`signingDecisionTable`: the user's own files,
    /// the repository's own names, the caller's flags, an exempt location), the decision the runner's own pins imply: the
    /// same location, the same user programs (the user's global file through the DEBUG seam), the same exemption. It is
    /// asked first and a `commit-tree` call follows it (the plumbing commit's own two steps): its recorded argv implies
    /// the same decision, and the `signingSkipped` notice (the repository's own key or program not carried) shows once
    /// for the two paths together. A fresh repository for each combination (the user programs are cached per git
    /// directory). Before this change there was no such entry point (the plumbing commit did not compile).
    /// Protects `GitRunner.signingDecision(commitArguments:in:env:)` and `userProgramsAndExemption`.
    @Test func entryPointAnswersWhatThePinsImply() async throws {
        struct Combination {
            let name: String
            var user: [(String, String)] = []
            var repository: [(String, String)] = []
            var caller: [String] = []
            var exempt = false
            let decision: HostGitHardening.SigningDecision
            var notice: String?
        }
        let user = Self.userKey
        let other = Self.repositoryKey
        let managed = Self.managedKey
        // Round 6e (review A1, S1-1; S4-4): changed on purpose. The user's own program is named in the openpgp rows, so the
        // answer does not depend on whether `gpg` is installed on the machine that runs the test (without one, the
        // commit would fail and get the `no-program` fallback). "openpgp with the program only in the repository" is
        // inverted: the repository naming `gpg.program` no longer turns the user's signing off.
        let gpg = ("gpg.program", "/nucleic-tests/user/gpg")
        let combinations: [Combination] = [
            Combination(name: "signing off everywhere", repository: [("user.signingKey", other)], decision: .unsigned),
            Combination(name: "the user's own key",
                        user: [("commit.gpgSign", "true"), ("gpg.format", "ssh"), ("user.signingKey", user),
                               ("gpg.ssh.program", "/nucleic-tests/user/ssh-keygen")],
                        decision: .signed(key: user)),
            Combination(name: "the user's key where the repository names another",
                        user: [("commit.gpgSign", "true"), ("user.signingKey", user), gpg],
                        repository: [("user.signingKey", other)], decision: .signed(key: user), notice: "global-key"),
            Combination(name: "openpgp with no key anywhere", user: [("commit.gpgSign", "true"), gpg],
                        decision: .signedWithDefaultKey),
            Combination(name: "ssh with the key only in the repository",
                        user: [("commit.gpgSign", "true"), ("gpg.format", "ssh")],
                        repository: [("user.signingKey", other)], decision: .unsigned, notice: "unsigned"),
            Combination(name: "openpgp with a program named in the repository (round 6e: not decisive)",
                        user: [("commit.gpgSign", "true"), gpg],
                        repository: [("gpg.program", "/nucleic-tests/repository/gpg")],
                        decision: .signedWithDefaultKey),
            Combination(name: "the caller turns signing off",
                        user: [("commit.gpgSign", "true"), ("user.signingKey", user)],
                        repository: [("user.signingKey", other)], caller: ["-c", "commit.gpgsign=false"],
                        decision: .unsigned),
            Combination(name: "Managed Git's key",
                        user: [("commit.gpgSign", "true")], repository: [("user.signingKey", other)],
                        caller: ["-c", "gpg.format=ssh", "-c", "gpg.ssh.program=/nucleic-tests/managed/ssh-keygen",
                                 "-c", "user.signingkey=" + managed, "-c", "commit.gpgsign=true"],
                        decision: .signed(key: managed)),
            Combination(name: "an exempt repository's own key",
                        user: [("gpg.format", "ssh")],
                        repository: [("commit.gpgSign", "true"), ("user.signingKey", other)], exempt: true,
                        decision: .signed(key: other)),
        ]
        for combination in combinations {
            let f = try SixDFixture()
            defer { f.cleanup() }
            let global = f.scratch + "/user-gitconfig"
            try Data().write(to: URL(fileURLWithPath: global))
            for (key, value) in combination.user { try f.plainIn(f.scratch, ["config", "--file", global, key, value]) }
            for (key, value) in combination.repository { try f.plain(["config", key, value]) }
            let trust: HostGitTrustSnapshot? = combination.exempt
                ? HostGitTrustSnapshot(
                    recordedCommonDirectories: [f.common], agentWritableRoots: [f.scratch + "/no-root-here"],
                    exemptCommonDirectories: [f.common])
                : nil
            let capture = HostGitLogCapture()
            let answer = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope(trust: trust, capture: capture) {
                    try await f.runner.signingDecision(
                        commitArguments: combination.caller + ["commit-tree"], in: f.repo, env: [:])
                }
            }
            #expect(answer == combination.decision, "\(combination.name)")
            // The call that follows the answer: the pins its argv carries imply the same decision (no `-S` is passed
            // here: `commit-tree` signs only when told to, so the witness starts no signing program).
            if !combination.exempt {
                let witness = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                    try await f.scope(trust: trust, capture: capture) {
                        try await f.runner.run(
                            combination.caller + ["commit-tree", "HEAD^{tree}", "-m", "witness"], in: f.repo)
                    }
                }
                #expect(witness.ok, "\(combination.name): \(witness.stderr)")
                let call = try #require(f.calls(verb: "commit-tree").last, "\(combination.name)")
                #expect(Self.implied(call.args) == answer, "\(combination.name)")
            }
            let told = capture.notices.filter { $0.kind == .signingSkipped }.map { $0.detail ?? "" }
            #expect(told == (combination.notice.map { [$0] } ?? []), "\(combination.name)")
        }
    }

    /// A `commit-tree` call that carries `-S`, `-S<key>`, `--gpg-sign` or `--gpg-sign=<key>` gets exactly the signing
    /// pins (rows d1 and d2: the programs, the format, `commit.gpgSign`, `tag.gpgSign` and the user's key) a porcelain
    /// `commit` under the same user programs gets, and stays a read form. These pins are in `prepare`'s variable rows for
    /// every call outside an exempt location, whatever its verb, so no change of `commit-tree`'s class was needed;
    /// this pins that. Protects `prepare`'s variable rows and `isReadForm`'s `commit-tree`.
    @Test func commitTreeSigningFlagGetsTheCommitPins() throws {
        var programs = HostGitUserPrograms.none
        programs.signing = [
            ("commit.gpgsign", "true"), ("tag.gpgsign", "true"), ("gpg.format", "ssh"),
            ("gpg.ssh.program", "/nucleic-tests/user/ssh-sign"), ("gpg.program", "/nucleic-tests/user/gpg"),
            ("user.signingkey", Self.userKey),
        ].map { HostGitKeyValue(key: $0.0, value: $0.1) }
        func signingPins(_ arguments: [String]) throws -> [String] {
            try leading(prepared(request(arguments, programs: programs)).arguments).filter { pin in
                let key = pin.split(separator: "=", maxSplits: 1).first.map { $0.lowercased() } ?? ""
                return key.hasPrefix("gpg.") || ["commit.gpgsign", "tag.gpgsign", "user.signingkey"].contains(key)
            }
        }
        let commit = try signingPins(["commit", "-m", "x"])
        #expect(commit.contains("gpg.format=ssh"))
        #expect(commit.contains("commit.gpgSign=true"))
        #expect(commit.contains("gpg.ssh.program=/nucleic-tests/user/ssh-sign"))
        #expect(commit.contains("user.signingKey=" + Self.userKey))
        for flag in ["-S", "-S" + Self.userKey, "--gpg-sign", "--gpg-sign=" + Self.userKey] {
            let call = ["commit-tree", flag, "HEAD^{tree}", "-p", "HEAD", "-m", "x"]
            #expect(try signingPins(call) == commit, "\(flag)")
            #expect(HostGitHardening.verbClass(of: call) == .read, "\(flag)")
        }
        #expect(HostGitHardening.verbClass(of: ["commit-tree", "HEAD^{tree}", "-m", "x"]) == .read)
    }

    /// Through the runner, with git itself: a `commit-tree -S` call reaches the user's signing program (named by the
    /// user's global file, pinned as `gpg.ssh.program`) with the format and key pins in its argv; the same call without
    /// `-S` starts no signing program although `commit.gpgSign` is true, and its commit carries no signature. The
    /// program here records its start and fails, so nothing signs. Protects the claim the plumbing commit relies on
    /// (`-S` is the only thing that starts a signer) and the pins above, in a real call.
    @Test func commitTreeStartsASignerOnlyWithTheFlag() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let signer = f.scratch + "/signer.sh"
        let started = f.scratch + "/signer.log"
        try "#!/bin/sh\necho started >> '\(started)'\nexit 1\n".write(toFile: signer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: signer)
        let global = f.scratch + "/user-gitconfig"
        try Data().write(to: URL(fileURLWithPath: global))
        for (key, value) in [("commit.gpgSign", "true"), ("gpg.format", "ssh"), ("user.signingKey", Self.userKey),
                             ("gpg.ssh.program", signer)] {
            try f.plainIn(f.scratch, ["config", "--file", global, key, value])
        }
        func startCount() -> Int {
            ((try? String(contentsOfFile: started, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        let flagged = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await f.scope { try await f.runner.run(["commit-tree", "-S", "HEAD^{tree}", "-m", "signed"], in: f.repo) }
        }
        #expect(!flagged.ok, "the signer fails, so the commit is not made")
        #expect(startCount() == 1)
        let call = try #require(f.calls(verb: "commit-tree").first)
        #expect(call.args.contains("gpg.ssh.program=" + signer))
        #expect(call.args.contains("gpg.format=ssh"))
        #expect(call.args.contains("user.signingKey=" + Self.userKey))
        let plain = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await f.scope { try await f.runner.run(["commit-tree", "HEAD^{tree}", "-m", "unsigned"], in: f.repo) }
        }
        #expect(plain.ok, "\(plain.stderr)")
        #expect(startCount() == 1, "no signing program started without -S")
        let id = plain.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try !f.plain(["cat-file", "commit", id]).out.contains("gpgsig"))
    }

    /// A location a porcelain `commit` is refused for is refused by the entry point with the same refusal, and nothing is
    /// answered `unsigned`: a quarantined repository, and a repository inside the agent's root the app did not record
    /// (its pointer rule). No `commit-tree` is spawned for either. Protects the location, quarantine and identity steps
    /// of `signingDecision(commitArguments:in:env:)`.
    @Test func entryPointRefusesWhereACommitIsRefused() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        let unrecorded = f.agent + "/unrecorded"
        try FileManager.default.createDirectory(atPath: unrecorded, withIntermediateDirectories: true)
        try f.plainIn(unrecorded, ["init", "-q", "-b", "main"])
        HostGitQuarantine.add(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common), commonDirectory: f.common)
        for place in [f.repo, unrecorded] {
            var viaCommit: HostGitRefusal?
            do {
                _ = try await f.scope { try await f.runner.run(["commit", "-m", "x"], in: place) }
            } catch let refusal as HostGitRefusal {
                viaCommit = refusal
            }
            var viaEntry: HostGitRefusal?
            do {
                _ = try await f.scope {
                    try await f.runner.signingDecision(commitArguments: ["commit-tree"], in: place, env: [:])
                }
                Issue.record("the entry point answered for \(place)")
            } catch let refusal as HostGitRefusal {
                viaEntry = refusal
            }
            #expect(viaCommit != nil, "\(place)")
            #expect(viaEntry == viaCommit, "\(place)")
            if place == f.repo {
                #expect(viaEntry == .quarantined(
                    repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
            }
        }
        #expect(f.calls(verb: "commit-tree").isEmpty && f.calls(verb: "commit").isEmpty)
    }
}

// MARK: - The wiring: the named unknown extension and the `lfs/` walk around git-lfs (`.orchestra-notes/h3-6d-wiring.md`)

@Suite("Round 6d: the unknown extension's name and the LFS folder walk in the runner")
struct RoundSixDWiringTests {
    /// T6: a repository that declares an extension this version does not know is refused with the named case
    /// (`HostGitRefusal.unknownExtension`), whose text names the extension, and the notice carries `extensions.<name>`
    /// in `redactedKeys` (detail `unknown-extension`). Before the wiring the runner threw the unnamed
    /// `profileUnavailable(.unknownExtension)` and posted a notice with no key. Protects `profileFailureRefusal`.
    @Test func anUnknownExtensionIsRefusedByName() async throws {
        let f = try SixDFixture()
        defer { f.cleanup() }
        try f.plain(["config", "core.repositoryformatversion", "1"])
        try f.plain(["config", "extensions.submodulePathConfig", "true"])
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        var thrown: HostGitRefusal?
        do {
            _ = try await f.scope(capture: capture) { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
            Issue.record("expected the named refusal")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .unknownExtension(name: "submodulepathconfig", repositoryHash: hash))
        let text = thrown?.description ?? ""
        #expect(text.contains("`submodulepathconfig`"), "\(text)")
        #expect(text.contains("this version of Nucleic doesn't support"), "\(text)")
        let notice = try #require(capture.notices.first { $0.kind == .profileUnavailable })
        #expect(notice.detail == "unknown-extension")
        #expect(notice.redactedKeys == ["extensions.submodulepathconfig"])
        // The banner's text for that notice names it too (the same text as the refusal's).
        #expect(HostGitNoticeTexts.extensionName(in: notice.redactedKeys) == "submodulepathconfig")
        #expect(f.calls(verb: "status").isEmpty, "git was spawned for a repository with an unknown extension")
    }

    /// The name is agent-written text. The case shows it only as 1 to 40 ASCII letters, digits, `-` and spaces, and the
    /// runner passes the notice a key only in the banner's checked form (1 to 40 letters, digits, `-`), so a hostile name
    /// (very long, control characters, escape sequences, a right-to-left mark, backticks) reaches neither the text nor the
    /// notice's de-duplication key. Pure part: the case and the banner's reader. Runner part: a 200-character name,
    /// which git accepts as a key. Before the wiring no name reached any text; this pins the bound the wiring relies on.
    @Test func aHostileExtensionNameNeverReachesTheTextOrTheNoticeUnbounded() async throws {
        let hostile = [
            String(repeating: "a", count: 5000), String(repeating: "a", count: 41), "x\u{1B}[31mred", "line\nbreak",
            "tab\tname", "`code`", "caf\u{E9}", "\u{202E}rtl", "nul\u{0}byte", "back\\slash",
        ]
        let fallback = "a git extension that this version of Nucleic doesn't support"
        for name in hostile {
            let text = HostGitRefusal.unknownExtension(name: name, repositoryHash: "-").description
            #expect(!text.contains(name), "\(name.unicodeScalars.count) scalars")
            #expect(text.contains(fallback), "\(name.unicodeScalars.count) scalars")
            #expect(text.utf8.count < 400)
            #expect(!text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0.value > 0x7E })
            #expect(HostGitNoticeTexts.extensionName(in: ["extensions." + name]) == nil)
        }
        // The edge: 40 is shown, 41 is not.
        let forty = String(repeating: "b", count: 40)
        #expect(HostGitRefusal.unknownExtension(name: forty, repositoryHash: "-").description.contains("`\(forty)`"))
        #expect(HostGitNoticeTexts.extensionName(in: ["extensions." + forty]) == forty)

        let f = try SixDFixture()
        defer { f.cleanup() }
        let long = String(repeating: "a", count: 200)
        try f.plain(["config", "core.repositoryformatversion", "1"])
        try f.plain(["config", "extensions.\(long)", "true"])
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        var thrown: HostGitRefusal?
        do {
            _ = try await f.scope(capture: capture) { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        // Named (the key was obtained), with an empty name: the text says "a git extension".
        #expect(thrown == .unknownExtension(name: "", repositoryHash: hash))
        let text = thrown?.description ?? ""
        #expect(!text.contains(long))
        #expect(text.contains(fallback), "\(text)")
        let notices = capture.notices.filter { $0.kind == .profileUnavailable }
        #expect(!notices.isEmpty)
        for notice in notices {
            #expect(notice.detail == "unknown-extension")
            #expect(notice.redactedKeys.isEmpty, "a 200-character name was put in the notice's keys")
        }
        #expect(!capture.lines.contains { $0.line.contains(long) })
    }

    /// Item 8b: a link planted below `<C>/lfs`, at any depth, refuses the LFS step of a push with `linkBelowRoot` before
    /// git-lfs starts (the stand-in is not run again, nor is git's own push). The control before the plant runs the
    /// stand-in once. Before the wiring the step started git-lfs through the link. Round 6e (review A1 S3-1, review A2
    /// A2-5), changed on purpose: the repository now lies inside an agent-writable root (recorded), where the walk applies;
    /// outside every root it no longer does (`aLinkBelowLFSOutsideEveryRootDoesNotRefuseThePush`). Inside a root the
    /// resolver's own step 5b may be what refuses first; either way it is `linkBelowRoot` before git-lfs starts.
    /// Protects the walk before the spawn in `lfsPushStep`.
    @Test func aLinkPlantedBelowLFSRefusesTheStepBeforeGitLFSStarts() async throws {
        let setup = try lfsPushSetup(standIn: "exit 7", insideRoot: true)
        let f = setup.fixture
        defer { f.cleanup() }
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        // Landing 1b (TEST-1): the configuration production reaches. The repository lies inside an agent-writable root, so
        // the pin governs it: a pin is registered and the push names ITS address (a governed location refuses a push that
        // names a remote), which is what git-lfs is then started with.
        let address = "ssh://lfs.example.invalid/team/repo.git"
        let pin = HostGitOriginPin(
            projectID: ProjectID.generate(), fetchURL: address, source: .confirmed, confirmedOnDeviceID: "pin-tests")
        HostGitOriginPinRegistry.shared.set(pin, canonicalRoot: GitWorktreeManager.canonical(f.repo), commonDirectory: f.common)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: pin.projectID) }
        func runPush(_ setup: LFSPushSetup, capture: HostGitLogCapture? = nil) async throws -> GitCommandResult {
            try await HostGitLFS.$testSearchPath.withValue([setup.lfsBin]) {
                try await f.scope(trust: setup.trust, capture: capture) {
                    try await f.runner.run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "main"), in: f.repo)
                }
            }
        }

        // Control: no link; the stand-in runs, fails with 7, and that is the call's result (git's push does not run).
        let control = try await runPush(setup)
        #expect(control.status == 7, "\(control.stderr)")
        #expect(setup.recorded() == ["argv:push \(address) HEAD"])
        #expect(f.calls(verb: "push").isEmpty)

        // A link two levels down, where git-lfs keeps its objects: `lfs/objects/aa` -> a folder elsewhere.
        let elsewhere = f.scratch + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: f.common + "/lfs/objects/aa", withDestinationPath: elsewhere)
        let capture = HostGitLogCapture()
        var thrown: HostGitRefusal?
        do {
            _ = try await runPush(setup, capture: capture)
            Issue.record("expected the step to be refused")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .location(.linkBelowRoot, repositoryHash: hash))
        #expect(setup.recorded() == ["argv:push \(address) HEAD"], "git-lfs was started again")
        #expect(f.calls(verb: "push").isEmpty, "git's own push ran")
        #expect(capture.lines.contains { $0.line.hasSuffix("reason=link-below-root") })
        #expect(capture.notices.contains { $0.kind == .locationRefused && $0.detail == "link-below-root" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    /// Round 6e (review A1 S3-1, review A2 A2-5): outside every agent-writable root nothing below `lfs/` is an agent's,
    /// so a link there (a user's own LFS store on another disk) no longer refuses the push with a text about agents:
    /// git-lfs runs (the stand-in's exit status is the call's result), no location refusal or notice. Before this round
    /// the step refused it with `linkBelowRoot`. Protects the `appliesInsideRootChecks` condition in `lfsPushStep`.
    @Test func aLinkBelowLFSOutsideEveryRootDoesNotRefuseThePush() async throws {
        let setup = try lfsPushSetup(standIn: "exit 7", insideRoot: false)
        let f = setup.fixture
        defer { f.cleanup() }
        let elsewhere = f.scratch + "/other-disk"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/lfs/objects/aa", withDestinationPath: elsewhere)
        let capture = HostGitLogCapture()
        let result = try await runPush(setup, capture: capture)
        #expect(result.status == 7, "\(result.stderr)")
        #expect(setup.recorded() == ["argv:push origin HEAD"])
        #expect(!capture.lines.contains { $0.line.hasSuffix("reason=link-below-root") })
        #expect(!capture.notices.contains { $0.kind == .locationRefused || $0.kind == .identityChanged })
    }

    /// Item 8b, after the step: a link that git-lfs itself leaves below `lfs/` (here the stand-in plants it and exits 0) is
    /// logged (`hostgit.lfs.after … links=found`) and quarantines the location as a change found after any call does
    /// (M5, and the next call is refused as `quarantined`); git's own push does not run. Round 6e (review A1 S3-1, review
    /// A2 A2-5), changed on purpose: the repository lies inside an agent-writable root (recorded), where the walk applies.
    /// Protects the walk after the spawn in `lfsPushStep`.
    @Test func aLinkLeftBelowLFSByGitLFSQuarantinesTheLocation() async throws {
        let setup = try lfsPushSetup(standIn: """
            mkdir -p 'COMMON/lfs/objects'
            ln -s 'SCRATCH' 'COMMON/lfs/objects/planted'
            exit 0
            """, insideRoot: true)
        let f = setup.fixture
        defer { f.cleanup() }
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        // Landing 1b (TEST-1): the configuration production reaches. The repository lies inside an agent-writable root, so
        // the pin governs it: a pin is registered and the push names ITS address (a governed location refuses a push that
        // names a remote), which is what git-lfs is then started with.
        let address = "ssh://lfs.example.invalid/team/repo.git"
        let pin = HostGitOriginPin(
            projectID: ProjectID.generate(), fetchURL: address, source: .confirmed, confirmedOnDeviceID: "pin-tests")
        HostGitOriginPinRegistry.shared.set(pin, canonicalRoot: GitWorktreeManager.canonical(f.repo), commonDirectory: f.common)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: pin.projectID) }
        func runPush(_ setup: LFSPushSetup, capture: HostGitLogCapture? = nil) async throws -> GitCommandResult {
            try await HostGitLFS.$testSearchPath.withValue([setup.lfsBin]) {
                try await f.scope(trust: setup.trust, capture: capture) {
                    try await f.runner.run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "main"), in: f.repo)
                }
            }
        }
        let capture = HostGitLogCapture()
        var thrown: HostGitRefusal?
        do {
            _ = try await runPush(setup, capture: capture)
            Issue.record("expected the quarantine")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .quarantined(repositoryHash: hash))
        #expect(setup.recorded() == ["argv:push \(address) HEAD"])
        #expect(f.calls(verb: "push").isEmpty, "git's own push ran after the finding")
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.lfs.after ") && $0.line.hasSuffix("links=found") })
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.quarantine ") })
        #expect(capture.notices.contains { $0.kind == .identityChanged })
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common), commonDirectory: f.common))
        // The next call of any verb in that repository is refused.
        do {
            _ = try await f.scope(trust: setup.trust) { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
            Issue.record("expected the quarantine for the next call")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: hash))
        }
    }
}

/// A repository that uses LFS (`filter.lfs.*` in its config and a `lfs/objects` folder), an `ssh` remote the endpoint
/// rule allows (nothing contacts it: the step ends before git pushes), and a stand-in `git-lfs` in a folder outside the
/// roots that appends its argv to a log and then runs `standIn`. In `standIn`, the words `COMMON` and `SCRATCH` stand for
/// the repository's common directory and the scratch folder. Round 6e (review A1 S3-1, A2-5): `insideRoot` puts the
/// repository (recorded) inside the fixture's agent-writable root, where `lfsPushStep` walks `lfs/`; false keeps it
/// outside every root, where it no longer does.
private struct LFSPushSetup {
    let fixture: SixDFixture
    let trust: HostGitTrustSnapshot
    let lfsBin: String
    let lfsLog: String

    func recorded() -> [String] {
        ((try? String(contentsOfFile: lfsLog, encoding: .utf8)) ?? "")
            .components(separatedBy: "\n").filter { !$0.isEmpty }
    }
}

private func lfsPushSetup(standIn: String, insideRoot: Bool) throws -> LFSPushSetup {
    let f = try SixDFixture()
    let lfsBin = f.scratch + "/lfs-bin"
    let lfsLog = f.scratch + "/lfs.log"
    try FileManager.default.createDirectory(atPath: lfsBin, withIntermediateDirectories: true)
    let body = standIn
        .replacingOccurrences(of: "COMMON", with: f.common)
        .replacingOccurrences(of: "SCRATCH", with: f.scratch)
    try "#!/bin/sh\necho \"argv:$*\" >> '\(lfsLog)'\n\(body)\n".write(
        toFile: lfsBin + "/git-lfs", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lfsBin + "/git-lfs")
    for key in ["clean", "smudge"] {
        try f.plain(["config", "filter.lfs.\(key)", "git-lfs \(key) -- %f"])
    }
    try f.plain(["config", "filter.lfs.process", "git-lfs filter-process"])
    try f.plain(["config", "filter.lfs.required", "true"])
    try f.plain(["remote", "add", "origin", "ssh://lfs.example.invalid/team/repo.git"])
    try FileManager.default.createDirectory(atPath: f.common + "/lfs/objects", withIntermediateDirectories: true)
    // Inside the root: the fixture's own snapshot (the repository recorded, `agent` the root). Outside: no
    // agent-writable root at all.
    let trust = insideRoot
        ? f.trust()
        : HostGitTrustSnapshot(recordedCommonDirectories: [f.common], agentWritableRoots: [], exemptCommonDirectories: [])
    return LFSPushSetup(fixture: f, trust: trust, lfsBin: lfsBin, lfsLog: lfsLog)
}

/// The app's push form (`WorktreeManager.push`), with the stand-in on git-lfs's search path.
private func runPush(_ setup: LFSPushSetup, capture: HostGitLogCapture? = nil) async throws -> GitCommandResult {
    let f = setup.fixture
    return try await HostGitLFS.$testSearchPath.withValue([setup.lfsBin]) {
        try await f.scope(trust: setup.trust, capture: capture) {
            try await f.runner.run(["push", "-u", "--end-of-options", "origin", "HEAD:refs/heads/main"], in: f.repo)
        }
    }
}

// MARK: - Helpers (private to this file)

private let fixedWorkTree = "/nucleic-tests/project"
private let fixedCommon = "/nucleic-tests/project/.git"
private let fixedProfile = "/nucleic-tests/data/host-git/0123456789abcdef/main"

private func request(
    _ arguments: [String], isGit: Bool = true, caller: [String: String] = [:], located: Bool = true,
    location: HostGitLocation? = nil, filters: [String] = [], programs: HostGitUserPrograms = .none,
    gitLFSPath: String? = nil, extraPins: [String] = [], exempt: Bool = false,
    version: HostGitVersion? = HostGitVersion(major: 2, minor: 56, patch: 1)
) -> HostGitSpawnRequest {
    let place = located
        ? (location ?? HostGitLocation(workTree: fixedWorkTree, gitDirectory: fixedCommon, commonDirectory: fixedCommon,
                                       isLinkedWorktree: false))
        : nil
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: place != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: fixedProfile, globalConfigPath: fixedProfile + "/global",
                              requiredFilters: filters, isPartialClone: false, partialCloneFetchMatchesPlainGit: true,
                              stagingUnavailable: nil)
        : nil
    let trust = HostGitTrustSnapshot(recordedCommonDirectories: [place?.commonDirectory ?? fixedCommon],
                                     agentWritableRoots: ["/nucleic-tests/control"], exemptCommonDirectories: [])
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: isGit ? "/usr/bin/git" : "/opt/homebrew/bin/gh", version: version),
        isGit: isGit, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: [:],
        cwd: place?.workTree ?? fixedWorkTree, location: place, profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/data/host-git/global", userPrograms: programs, gitLFSPath: gitLFSPath,
        policy: .standard, trust: trust, extraPins: extraPins, keepsRepositoryPrograms: exempt)
}

private func prepared(_ request: HostGitSpawnRequest) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(request).get()
}

/// The `verbRefusedInProfile` argument, nil when prepared, `other: …` for any other refusal.
private func refusal(_ request: HostGitSpawnRequest) -> String? {
    switch HostGitHardening.prepare(request) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other): return "other: \(other)"
    }
}

/// The values of the leading `-c` pairs, as `key=value`.
private func leading(_ arguments: [String]) -> [String] {
    var result: [String] = []
    var index = 0
    while index + 1 < arguments.count, ["-c", "-C", "--git-dir", "--work-tree"].contains(arguments[index]) {
        if arguments[index] == "-c" { result.append(arguments[index + 1]) }
        index += 2
    }
    return result
}

private func count(of entries: [(String, String)]) -> [String: String] {
    var environment = ["GIT_CONFIG_COUNT": String(entries.count)]
    for (index, entry) in entries.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = entry.0
        environment["GIT_CONFIG_VALUE_\(index)"] = entry.1
    }
    return environment
}

/// The number of this call of a hook, counted in a file (1 for the first call): the hooks run in the call's own task, one
/// at a time, and a file needs no shared mutable state in the test.
private func hookCall(_ counter: String) -> Int {
    let url = URL(fileURLWithPath: counter)
    let calls = ((try? Data(contentsOf: url))?.count ?? 0) + 1
    try? Data(repeating: 0x2E, count: calls).write(to: url)
    return calls
}

private struct Scratch {
    let path: String

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        path = SixDFixture.realPath(base)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private struct SixDCall {
    var cwd = ""
    var args: [String] = []

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].utf8.first == 0x2D else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct SixDShell {
    let status: Int32
    let out: String
    let err: String
}

/// A throwaway agent root holding one repository, a data root, and a recording `git` (logs its argv, runs an optional
/// action, then the real git), as `GitRunnerHardeningTests`' fixture does. Used from one test task only (never captured by
/// a `@Sendable` closure).
private final class SixDFixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init() throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = SixDFixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = SixDFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, dataRoot: URL? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot ?? self.dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// A branch `side` one commit ahead of `main`, so `merge --ff-only side` fast-forwards.
    func prepareFastForwardBranch() throws {
        try plain(["checkout", "-q", "-b", "side"])
        try "side\n".write(toFile: repo + "/side.txt", atomically: true, encoding: .utf8)
        try plain(["add", "side.txt"])
        try plain(["commit", "-q", "-m", "side"])
        try plain(["checkout", "-q", "main"])
    }

    /// A stash-shaped commit (plain `stash create`) whose tree adds `marker.txt`; the work tree is clean afterwards.
    func plantableStash() throws -> String {
        try "planted\n".write(toFile: repo + "/marker.txt", atomically: true, encoding: .utf8)
        try plain(["add", "marker.txt"])
        let stash = try plain(["stash", "create"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try plain(["reset", "-q", "--hard"])
        try? FileManager.default.removeItem(atPath: repo + "/marker.txt")
        return stash
    }

    func bareRemote() throws -> String {
        let path = scratch + "/origin.git"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try plainIn(path, ["init", "-q", "--bare"])
        try plain(["remote", "add", "origin", path])
        try plain(["push", "-q", "origin", "main"])
        return path
    }

    /// The call is refused with M16 before any spawn of its verb, with LOG2 `reason=autostash-<code>`.
    func expectAutostashRefusal(_ args: [String], verb: String, hash: String, code: String) async {
        let capture = HostGitLogCapture()
        let before = calls(verb: verb).count
        do {
            _ = try await scope(capture: capture) { try await runner.run(args, in: repo) }
            Issue.record("expected M16 for \(args)")
        } catch let refusal as HostGitRefusal {
            // Round 6e (review B, B5), changed on purpose: the refusal names the folder to act in (the work tree).
            #expect(refusal == .autostashPresent(verb: verb, repositoryHash: hash, folder: repo), "\(args)")
        } catch {
            Issue.record("unexpected error \(error) for \(args)")
        }
        #expect(calls(verb: verb).count == before, "\(args) was spawned")
        #expect(capture.lines.contains { $0.line.hasSuffix("reason=autostash-\(code)") }, "\(args)")
    }

    /// The call is refused (any `HostGitRefusal`) before any spawn of its verb.
    func expectRefusedBeforeSpawn(_ args: [String]) async {
        let before = calls(verb: args[0]).count
        do {
            _ = try await scope { try await runner.run(args, in: repo) }
            Issue.record("expected a refusal for \(args)")
        } catch is HostGitRefusal {
        } catch {
            Issue.record("unexpected error \(error) for \(args)")
        }
        #expect(calls(verb: args[0]).count == before, "\(args) was spawned")
    }

    func setAction(_ verb: String, _ script: String) throws {
        try "case \" $* \" in *\" \(verb) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func plain(_ args: [String]) throws -> SixDShell {
        try plainIn(repo, args)
    }

    @discardableResult
    func plainIn(_ cwd: String, _ args: [String]) throws -> SixDShell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = SixDShell(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [SixDCall] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [SixDCall] = []
        var current: SixDCall?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = SixDCall()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("CWD ") {
                current?.cwd = String(line.dropFirst(4))
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { $0.verb == verb }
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

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
