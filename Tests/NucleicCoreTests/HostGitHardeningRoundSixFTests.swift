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

// Round 6f, writer W2 (`.orchestra-notes/h3-6f-plan.md` section 3 W2, report `.orchestra-notes/h3-6f-w2.md`): the rule,
// the user programs, the LFS walk's verb list.
// - `RoundSixFRuleTests`: no process (`prepare`, `signingPlan`, `parse`, the walk's verbs, the cache with an injected
//   probe).
// - `RoundSixFHardenedRunnerTests`: the app runner with a recording `git` in throwaway repositories, each test in its own
//   data root, trust snapshot and log capture (the round 6e fixture's shape).
// Each test names the code it protects and the revert that makes it fail.

// MARK: - The rule, pure

@Suite("Round 6f: the hardening rule and the user programs")
struct RoundSixFRuleTests {
    init() { TestProcessGuards.install() }

    // MARK: S2-3: a failed probe refuses commit-making calls

    /// While the user-programs probe failed (`probeFailed`), every commit-making verb at a location is refused with
    /// `.profileUnavailable(.unreadableConfig)` (M11); reads, pushes and calls with no location still run; with the probe
    /// answered, a commit runs. Fails with `prepare`'s probe-failed guard off (`if false`): the commit is prepared with
    /// `commit.gpgSign=false`. Protects `HostGitHardening.prepare` and `HostGitCommitVerbs`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func aFailedProbeRefusesCommitMakingCalls() throws {
        var failed = HostGitUserPrograms.none
        failed.probeFailed = true
        let hash = HostGitNotices.repositoryHash(commonDirectory: w2Common)
        let commits: [[String]] = [
            ["commit", "-m", "x"], ["merge", "--no-edit", "topic"], ["pull", "origin", "main"], ["rebase", "main"],
            ["cherry-pick", "abc"], ["revert", "abc"], ["am", "patch.mbox"],
            ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "x"], ["-c", "user.name=N", "commit", "-m", "x"],
        ]
        for call in commits {
            let result = HostGitHardening.prepare(w2Request(call, programs: failed))
            guard case .failure(.profileUnavailable(let failure, let repositoryHash)) = result else {
                Issue.record("\(call): expected profileUnavailable, got \(result)")
                continue
            }
            #expect(failure == .unreadableConfig, "\(call)")
            #expect(repositoryHash == hash, "\(call)")
        }
        for call in [["status", "--porcelain"], ["diff", "HEAD", "--"], ["push", "origin", "main"], ["fetch", "origin"],
                     ["rev-parse", "--git-dir"], ["update-ref", "refs/heads/x", "HEAD"]] {
            #expect((try? HostGitHardening.prepare(w2Request(call, programs: failed)).get()) != nil, "\(call)")
        }
        #expect((try? HostGitHardening.prepare(
            w2Request(["clone", "https://example.invalid/x.git"], programs: failed, located: false)).get()) != nil)
        #expect((try? HostGitHardening.prepare(w2Request(["commit", "-m", "x"])).get()) != nil)
    }

    #if DEBUG
    /// The cache answers a failed probe with `.none` and `probeFailed` set, not cached; the DEBUG seam `testFailProbe`
    /// counts the probe as thrown without starting it. Protects `HostGitUserProgramCache.programs`.
    @Test func aFailedProbeIsSaidAndNotCached() async throws {
        let scratch = try W2Scratch()
        defer { scratch.remove() }
        let place = scratch.location("project")
        let probes = W2Counter()
        let probe: @Sendable ([String], String) async throws -> String = { _, _ in
            probes.increment()
            return ""
        }
        let cache = HostGitUserProgramCache()
        let failed = await HostGitUserProgramCache.$testFailProbe.withValue(true) {
            await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
        }
        var expected = HostGitUserPrograms.none
        expected.probeFailed = true
        #expect(failed == expected)
        #expect(probes.value == 0, "the seam starts no probe")
        let answered = await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
        #expect(!answered.probeFailed)
        #expect(probes.value == 1, "a failure is not cached")
    }
    #endif

    // MARK: S2-4, S2-5, RB-8: the facts `parse` reads from the user's own files

    /// `includeIf "hasconfig:…"` and `"onbranch:…"` in the user's own system or global file set
    /// `repositoryStateIncludes`; `gitdir:` does not, nor the same sections in the repository's config, nor in a global
    /// file inside an agent-writable root. Fails before: nothing set the field (the probe did not list `includeif`).
    /// Protects `HostGitUserProgramRecord.fact(of:)`, `parse` and `keyPattern`.
    @Test func parseSeesTheUsersRepositoryStateIncludes() {
        let home = "/nucleic-tests/w2/home/.gitconfig"
        func parsed(_ records: [String]) -> HostGitUserPrograms {
            HostGitUserProgramCache.parse(zOutput: records.joined(), location: w2Location(), trust: w2Trust())
        }
        #expect(parsed([w2Record("global", "file:" + home,
                                 "includeif.hasconfig:remote.*.url:https://example.invalid/**.path", "/w2/work")])
            .repositoryStateIncludes)
        #expect(parsed([w2Record("system", "file:/nucleic-tests/w2/etc/gitconfig", "includeIf.onbranch:main.path",
                                 "/w2/branch")]).repositoryStateIncludes)
        #expect(!parsed([w2Record("global", "file:" + home, "includeif.gitdir:~/work/.path", "/w2/work")])
            .repositoryStateIncludes)
        #expect(!parsed([w2Record("local", "file:" + w2Common + "/config", "includeif.onbranch:main.path", "x")])
            .repositoryStateIncludes)
        #expect(!parsed([w2Record("global", "file:/nucleic-tests/w2/agent/planted", "includeif.onbranch:main.path", "x")])
            .repositoryStateIncludes)
        // The condition prefix is case-sensitive in git (`include_condition`): `OnBranch:` is no condition git knows.
        #expect(!parsed([w2Record("global", "file:" + home, "includeif.OnBranch:main.path", "x")]).repositoryStateIncludes)
        // A fact never becomes a program.
        let mixed = parsed([w2Record("global", "file:" + home, "includeif.onbranch:main.path", "x"),
                            w2Record("global", "file:" + home, "credential.helper", "osxkeychain")])
        #expect(mixed.credentialHelpers == [HostGitKeyValue(key: "credential.helper", value: "osxkeychain")])
        #expect(mixed.signing.isEmpty && mixed.lfsFilter.isEmpty && mixed.droppedEntries == 0)
    }

    /// The user's own `user.email` (the last one, system or global, a user file) is `userEmail`; the repository's own
    /// and one from a file inside a root are not. Fails before: the field stayed nil. Protects `parse`.
    @Test func userEmailComesFromTheUsersFilesOnly() {
        let home = "/nucleic-tests/w2/home/.gitconfig"
        let programs = HostGitUserProgramCache.parse(zOutput: [
            w2Record("system", "file:/nucleic-tests/w2/etc/gitconfig", "user.email", "first@example.invalid"),
            w2Record("global", "file:" + home, "user.email", "me@example.invalid"),
            w2Record("local", "file:" + w2Common + "/config", "user.email", "work@example.invalid"),
            w2Record("global", "file:/nucleic-tests/w2/agent/planted", "user.email", "agent@example.invalid"),
        ].joined(), location: w2Location(), trust: w2Trust())
        #expect(programs.userEmail == "me@example.invalid")
    }

    /// RB-8: a filter driver other than `lfs` in the user's own files sets `otherFilterDrivers` (for `clean`, `smudge`
    /// or `process`, a driver name with dots included, and `LFS`, which git takes for another driver); `filter.lfs.*`,
    /// `filter.x.required`, the repository's own and a planted file's do not; and the walk's condition counts it.
    /// Fails with `filterReachesGit` without `otherFilterDrivers` (and before this round: the field was never set).
    /// Protects `parse`, `fact(of:)` and `HostGitLFS.filterReachesGit`.
    @Test func anyUserFilterDriverCountsForTheWalk() {
        let home = "/nucleic-tests/w2/home/.gitconfig"
        func parsed(_ record: String) -> HostGitUserPrograms {
            HostGitUserProgramCache.parse(zOutput: record, location: w2Location(), trust: w2Trust())
        }
        for key in ["filter.x.process", "filter.x.clean", "filter.x.smudge", "filter.a.b.process", "filter.LFS.process"] {
            #expect(parsed(w2Record("global", "file:" + home, key, "git-lfs filter-process")).otherFilterDrivers, "\(key)")
        }
        #expect(!parsed(w2Record("global", "file:" + home, "filter.lfs.process", "git-lfs filter-process")).otherFilterDrivers)
        #expect(!parsed(w2Record("global", "file:" + home, "filter.x.required", "true")).otherFilterDrivers)
        #expect(!parsed(w2Record("local", "file:" + w2Common + "/config", "filter.x.process", "x")).otherFilterDrivers)
        #expect(!parsed(w2Record("global", "file:/nucleic-tests/w2/agent/f", "filter.x.process", "x")).otherFilterDrivers)

        var programs = HostGitUserPrograms.none
        #expect(!HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: nil))
        programs.otherFilterDrivers = true
        #expect(HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: nil))
        #expect(HostGitLFS.filterReachesGit(userPrograms: programs, gitLFSPath: "/opt/git-lfs"))
    }

    // MARK: S2-5: the default key is the caller's or the user's own identity

    /// The plan: with the user's signing on, no key named and openpgp or x509, the decision is `signed(key:)` with the
    /// caller's committer email (environment, then `committer.email`, then `user.email`, leading `-c` before counted
    /// entries), else the user's own email, pinned; never for ssh, an exempt location, a key the caller or the user
    /// names, or a caller's empty key. Fails with `pinnedKeyIdentity` left nil (`signedWithDefaultKey`). Protects
    /// `HostGitHardening.signingPlan`.
    @Test func theDefaultKeyPlanPinsTheUsersIdentity() {
        let me = "me@example.invalid"
        let on = [("commit.gpgsign", "true"), ("gpg.program", "/nucleic-tests/w2/user/gpg")]
        func plan(_ arguments: [String] = ["commit", "-m", "x"], caller: [String: String] = [:],
                  user: [(String, String)] = on, email: String? = me, repository: Set<String> = [],
                  exempt: Bool = false) -> HostGitHardening.SigningPlan {
            var programs = HostGitUserPrograms.none
            programs.signing = user.map { HostGitKeyValue(key: $0.0, value: $0.1) }
            programs.userEmail = email
            programs.repositorySigning = HostGitRepositorySigning(names: repository, exemptEntries: [])
            return HostGitHardening.signingPlan(
                arguments: arguments, callerEnvironment: caller, userPrograms: programs, keepsRepositoryPrograms: exempt,
                defaultPrograms: w2Defaults)
        }
        // Round 6g (review RB, RB6f-1; class T): the pin is the exact-match form `<address>`.
        func pinned(_ identity: String) -> HostGitHardening.SigningPlan {
            .init(decision: .signed(key: "<" + identity + ">"), fallback: false, noticeDetail: nil,
                  pinnedKeyIdentity: "<" + identity + ">")
        }
        #expect(plan() == pinned(me))
        #expect(plan(repository: ["user.signingkey"]) == pinned(me), "the repository's names change nothing")
        #expect(plan(user: on + [("gpg.format", "x509")]) == pinned(me))
        #expect(plan(caller: ["GIT_COMMITTER_EMAIL": "env@example.invalid"]) == pinned("env@example.invalid"))
        #expect(plan(["-c", "user.email=lead@example.invalid", "commit", "-m", "x"]) == pinned("lead@example.invalid"))
        #expect(plan(["-c", "user.email=lead@example.invalid", "-c", "committer.email=c@example.invalid", "commit"])
            == pinned("c@example.invalid"))
        #expect(plan(caller: w2Count([("user.email", "counted@example.invalid")])) == pinned("counted@example.invalid"))
        #expect(plan(["-c", "user.email=lead@example.invalid", "commit"],
                     caller: w2Count([("user.email", "counted@example.invalid")])) == pinned("lead@example.invalid"))
        #expect(plan(caller: ["GIT_COMMITTER_EMAIL": ""]) == pinned(me), "an empty value names nobody")

        // Unchanged: no identity, a named key, ssh, exempt, a caller's empty key, signing off.
        #expect(plan(email: nil) == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        #expect(plan(email: "") == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        #expect(plan(user: on + [("user.signingkey", "KEY-A")])
            == .init(decision: .signed(key: "KEY-A"), fallback: false, noticeDetail: nil))
        #expect(plan(["-c", "user.signingkey=KEY-B", "commit"])
            == .init(decision: .signed(key: "KEY-B"), fallback: false, noticeDetail: nil))
        #expect(plan(user: on + [("gpg.format", "ssh")]).pinnedKeyIdentity == nil)
        #expect(plan(user: on + [("gpg.format", "ssh")]).decision == .unsigned, "ssh without a key: the no-key fallback")
        #expect(plan(exempt: true).pinnedKeyIdentity == nil)
        #expect(plan(["-c", "user.signingkey=", "commit"]).pinnedKeyIdentity == nil)
        #expect(plan(user: [("gpg.program", "/nucleic-tests/w2/user/gpg")]).decision == .unsigned)
        #expect(plan(["-c", "commit.gpgsign=true", "commit"], user: [("gpg.program", "/x")]).pinnedKeyIdentity == nil,
                "signing turned on by the caller: the user's settings do not choose the key")
    }

    /// `prepare` pins the identity as `user.signingKey` in the variable rows (after d2, before the fixed pins), once,
    /// and the plumbing answer names the same key. Fails with `pinnedKeyIdentity` left nil (no `user.signingKey` pin).
    /// Protects `HostGitHardening.prepare`.
    @Test func prepareCarriesThePinnedIdentity() throws {
        var programs = HostGitUserPrograms.none
        programs.signing = [HostGitKeyValue(key: "commit.gpgsign", value: "true"),
                            HostGitKeyValue(key: "gpg.program", value: "/nucleic-tests/w2/user/gpg")]
        programs.userEmail = "me@example.invalid"
        let command = try HostGitHardening.prepare(w2Request(["commit", "-m", "x"], programs: programs)).get()
        let pins = w2LeadingPins(command.arguments)
        let keys = pins.filter { $0.key.lowercased() == "user.signingkey" }
        // Round 6g (review RB, RB6f-1; class T): the exact-match form.
        #expect(keys.map(\.value) == ["<me@example.invalid>"])
        let key = try #require(pins.firstIndex { $0.key.lowercased() == "user.signingkey" })
        let d2 = try #require(pins.firstIndex { $0.key == "gpg.format" })
        let fixed = try #require(pins.firstIndex { $0.key == "core.fsmonitor" })
        #expect(d2 < key && key < fixed)
        #expect(HostGitHardening.signingDecision(
            arguments: ["commit", "-m", "x"], callerEnvironment: [:], userPrograms: programs,
            keepsRepositoryPrograms: false, defaultPrograms: w2Defaults) == .signed(key: "<me@example.invalid>"))
    }

    // MARK: RB-3: replace refs

    /// `GIT_NO_REPLACE_OBJECTS=1` for every located call of a repository that is not exempt (profiled and inert), locked
    /// over the caller's environment; none for an exempt one or a call with no location. Fails with the line removed.
    /// Protects `HostGitHardening.baseEnvironment`. (The runner half is in `RoundSixFHardenedRunnerTests`.)
    @Test func replaceRefsAreNeverReadInsideRootsByTheRule() throws {
        for call in [["status"], ["cat-file", "-p", "HEAD"], ["rev-parse", "--git-dir"], ["read-tree", "HEAD"]] {
            let environment = try HostGitHardening.prepare(
                w2Request(call, caller: ["GIT_NO_REPLACE_OBJECTS": ""], inherited: ["GIT_NO_REPLACE_OBJECTS": ""])).get()
                .environment
            #expect(environment["GIT_NO_REPLACE_OBJECTS"] == "1", "\(call)")
        }
        let gh = try HostGitHardening.prepare(w2Request(["pr", "view"], isGit: false)).get().environment
        #expect(gh["GIT_NO_REPLACE_OBJECTS"] == "1")
        let exempt = try HostGitHardening.prepare(w2Request(["status"], exempt: true)).get().environment
        #expect(exempt["GIT_NO_REPLACE_OBJECTS"] == nil)
        let none = try HostGitHardening.prepare(
            w2Request(["clone", "https://example.invalid/x.git"], located: false)).get().environment
        #expect(none["GIT_NO_REPLACE_OBJECTS"] == nil)
    }

    // MARK: RB-7: the walk's verbs

    /// `merge-tree` walks (it runs filters under `merge.renormalize`), `archive` walks (smudge), and `read-tree` walks
    /// for any option before `--` (round 6g, review RB, RB6f-3: a merging `read-tree -m` checks the work tree and may run
    /// the clean filter; `-u` in a cluster, `--prefix=`, `--empty` and every other option walk too); an operand named
    /// `-u` after `--` and a plain `read-tree x` do not. Fails with `merge-tree` back in `refOnlyVerbs` (merge-tree), and
    /// with the `-u` rule back (`readTreeUpdatesTheWorkTree`: the `-m x`, `--prefix=u/ x` and `--empty` rows); `archive`
    /// already walked as `.hookFiring` (a pin). Protects `HostGitLFS.callMayStartGitLFS`.
    @Test func mergeTreeArchiveAndClusteredReadTreeWalk() {
        // Round 6g (class T, RB6f-3): `-m x`, `--prefix=u/ x` and `--empty` moved from `quiet` to `walking`.
        let walking: [[String]] = [
            ["merge-tree", "--write-tree", "a", "b"], ["-c", "merge.renormalize=true", "merge-tree", "--write-tree", "a", "b"],
            ["archive", "HEAD"], ["archive", "--format=tar", "HEAD"],
            ["read-tree", "-mu", "x"], ["read-tree", "-um", "x"], ["read-tree", "-vu", "x"], ["read-tree", "-u", "-m", "x"],
            ["read-tree", "-m", "-u", "x"], ["read-tree", "-m", "x"], ["read-tree", "--prefix=u/", "x"],
            ["read-tree", "--empty"],
        ]
        for args in walking { #expect(HostGitLFS.callMayStartGitLFS(args), "\(args)") }
        let quiet: [[String]] = [
            ["read-tree", "x"], ["read-tree", "--", "-u"],
            ["update-ref", "refs/heads/x", "HEAD"], ["write-tree"], ["cat-file", "-p", "HEAD"],
        ]
        for args in quiet { #expect(!HostGitLFS.callMayStartGitLFS(args), "\(args)") }
        #expect(!HostGitLFS.refOnlyVerbs.contains("merge-tree"))
        #expect(HostGitLFS.readFormsThatMayFilter.contains("archive"))
    }

    // MARK: D-2: options git forwards past a marker

    /// The package's 23 `prepare` cases (hydrangea/Tests/HydrangeaCoreTests/HostGitRunnerRoundSixTests.swift, same test
    /// name; h3-sdk-fix-6-r2): for `pull`, `remote update` and `remote add` an option after `--` or `--end-of-options` is
    /// scanned (with `fetch`'s table), and `worktree add` whose branch name would start with `-` is refused; the other
    /// verbs still stop at the marker. Fails with `forwardsPastMarkers` → false (the eight forwarded rows) and with
    /// `forwardedBranchName` → nil (the four `worktree add` rows). Protects `HostGitHardening.refusedUndoingOption`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func optionsAfterAMarkerThatGitForwardsAreScanned() {
        // Round 6g (review RB, RB-T1): every row asserts the refusal's own argument (the option scanned past the
        // marker, as `refusedUndoingOption` names it), so a row refused by another rule no longer passes.
        let refused: [([String], String)] = [
            (["pull", "--end-of-options", "--upload-pack=/x", "s", "main"], "pull --upload-pack"),
            (["pull", "--", "--upload-pack=/x", "s"], "pull --upload-pack"),
            (["pull", "--rebase", "--end-of-options", "--recurse-submodules", "s"], "pull --recurse-submodules"),
            (["pull", "--end-of-options", "--write-fetch-head", "s"], "pull --write-fetch-head"),
            (["remote", "update", "--end-of-options", "--upload-pack=/x"], "--upload-pack"),
            (["remote", "update", "--", "--upl=/x"], "--upload-pack"),
            (["remote", "add", "-f", "--", "--upload-pack=/x", "u"], "--upload-pack"),
            (["remote", "add", "--fetch", "--end-of-options", "--recurse-submodules", "u"], "--recurse-submodules"),
            (["worktree", "add", "/w/--recurse-submodules"], "worktree add"),
            (["worktree", "add", "--end-of-options", "/w/--edit-description"], "worktree add"),
            (["worktree", "add", "/w/-f/"], "worktree add"),
            (["worktree", "add", "--lock", "--reason", "r", "/w/--x"], "worktree add"),
        ]
        for (args, expected) in refused {
            let result = HostGitHardening.prepare(w2Request(args))
            guard case .failure(.verbRefusedInProfile(let argument)) = result else {
                Issue.record("\(args): expected verbRefusedInProfile, got \(result)")
                continue
            }
            #expect(argument == expected, "\(args)")
        }
        let allowed: [[String]] = [
            ["fetch", "--end-of-options", "--upload-pack=/x"], ["fetch", "--", "--upload-pack=/x"],
            ["pull", "origin", "main"], ["remote", "add", "o", "u"], ["remote", "update", "origin"],
            ["worktree", "add", "--no-checkout", "--detach", "/w/--x", "HEAD"], ["worktree", "add", "-b", "nb", "/w/--x"],
            ["worktree", "add", "-B", "nb", "--end-of-options", "/w/--x"], ["worktree", "add", "/w/lane"],
            ["merge", "--end-of-options", "--upload-pack=/x"], ["log", "--", "--ext-diff"],
        ]
        for args in allowed {
            #expect((try? HostGitHardening.prepare(w2Request(args)).get()) != nil, "\(args)")
        }
        #expect(refused.count + allowed.count == 23)
    }

    // MARK: E(f): both caches watch the bound user files

    #if DEBUG
    /// With HOME bound through `HostGitReadRepository.testUserFileEnvironment` (as `UserListingCache` reads it), a new
    /// `<HOME>/.gitconfig` drops the program cache at once, and so does a new `$XDG_CONFIG_HOME/git/config`. Fails with
    /// `userConfigFiles` back on the process environment: the cached snapshot is served (one probe). Protects
    /// `HostGitUserProgramFiles.userConfigFiles`.
    @Test func bothCachesWatchTheBoundUserFiles() async throws {
        let scratch = try W2Scratch()
        defer { scratch.remove() }
        let home = try scratch.directory("home")
        let xdg = try scratch.directory("xdg")
        let place = scratch.location("project")
        let probes = W2Counter()
        let probe: @Sendable ([String], String) async throws -> String = { _, _ in
            probes.increment()
            return ""
        }
        let cache = HostGitUserProgramCache()
        try await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home, "XDG_CONFIG_HOME": xdg]) {
            _ = await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
            _ = await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
            #expect(probes.value == 1, "served from the cache while nothing changed")
            try "[user]\n\temail = me@example.invalid\n".write(toFile: home + "/.gitconfig", atomically: true, encoding: .utf8)
            _ = await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
            #expect(probes.value == 2, "the bound HOME's .gitconfig is watched")
            try FileManager.default.createDirectory(atPath: xdg + "/git", withIntermediateDirectories: true)
            try "[core]\n\tquotePath = false\n".write(toFile: xdg + "/git/config", atomically: true, encoding: .utf8)
            _ = await cache.programs(location: place, trust: w2NoRoots(), probe: probe)
            #expect(probes.value == 3, "the bound XDG_CONFIG_HOME's git/config is watched")
        }
    }
    #endif
}

// MARK: - The hardened runner

@Suite("Round 6f: the hardened runner (W2)")
struct RoundSixFHardenedRunnerTests {
    init() { TestProcessGuards.install() }

    /// The user signs by default key (global `commit.gpgsign=true`, `gpg.program` a stand-in outside every root, no
    /// `user.signingKey`) and has a global `user.email`; the repository (inside a root) sets another `user.email`. A
    /// commit through the runner asks the signing program for the USER's key: the stand-in logs its key operand
    /// (`-bsau <key>`), which is `me@example.invalid`, and the repository's address appears nowhere. Fails with
    /// `pinnedKeyIdentity` left nil: git asks for the committer identity, the repository's `work@example.invalid`.
    /// Protects `signingPlan` and `prepare` (S2-5).
    @Test func theDefaultKeyIsTheUsersNotTheRepositorys() async throws {
        #if os(Windows)
        return
        #else
        let f = try F6Fixture()
        defer { f.cleanup() }
        try f.plain(["config", "user.email", "work@example.invalid"])
        try f.plain(["config", "--unset", "commit.gpgsign"])
        let userBin = try f.directory("user-bin")
        let signed = f.scratch + "/gpg-calls.log"
        let program = userBin + "/gpg-standin"
        try f.script(program, """
            #!/bin/sh
            for a in "$@"; do printf '%s\\n' "$a" >> '\(signed)'; done
            cat > /dev/null
            printf '\\n[GNUPG:] SIG_CREATED D 1 8 00 1 W2\\n' >&2
            printf -- '-----BEGIN PGP SIGNATURE-----\\n\\nc3RhbmQtaW4=\\n-----END PGP SIGNATURE-----\\n'

            """)
        let global = f.scratch + "/user-gitconfig"
        try """
            [user]
            \tname = Me
            \temail = me@example.invalid
            [commit]
            \tgpgsign = true
            [gpg]
            \tprogram = \(program)

            """.write(toFile: global, atomically: true, encoding: .utf8)
        let result = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await f.scope { try await f.runner.run(["commit", "--allow-empty", "-m", "signed"], in: f.repo) }
        }
        #expect(result.ok, "\(result.stderr)")
        let lines = f.lines(signed)
        let flag = try #require(lines.firstIndex(of: "-bsau"), "the signing program was not asked: \(lines)")
        try #require(flag + 1 < lines.count)
        // Round 6g (review RB, RB6f-1; class T): the exact-match form `<address>`.
        #expect(lines[flag + 1] == "<me@example.invalid>")
        #expect(!lines.contains { $0.contains("work@example.invalid") })
        let call = try #require(f.calls(verb: "commit").last)
        #expect(call.args.contains("user.signingKey=<me@example.invalid>"))
        #endif
    }

    /// An agent writes `refs/replace/<blob>` naming another blob; plain git shows the replacement, the runner shows the
    /// real object (`GIT_NO_REPLACE_OBJECTS=1` inside a root). Fails with the line removed from `baseEnvironment`.
    /// Protects RB-3.
    @Test func replaceRefsAreNeverReadInsideRoots() async throws {
        #if os(Windows)
        return
        #else
        let f = try F6Fixture()
        defer { f.cleanup() }
        let realFile = f.scratch + "/real.txt"
        let fakeFile = f.scratch + "/fake.txt"
        try "real content\n".write(toFile: realFile, atomically: true, encoding: .utf8)
        try "replaced content\n".write(toFile: fakeFile, atomically: true, encoding: .utf8)
        let real = try f.plain(["hash-object", "-w", realFile]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        let fake = try f.plain(["hash-object", "-w", fakeFile]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try f.plain(["replace", real, fake])
        #expect(try f.plain(["cat-file", "-p", real]).out == "replaced content\n", "control: plain git replaces")
        let shown = try await f.scope { try await f.runner.run(["cat-file", "-p", real], in: f.repo) }
        #expect(shown.ok, "\(shown.stderr)")
        #expect(shown.stdout == "real content\n")
        #endif
    }

    /// RA S4-3 (a pin): the probe's own call (the argv `HostGitUserProgramCache` sends, prepared as the runner's probe
    /// prepares it: an inert query with `GIT_DIR` and `GIT_COMMON_DIR` of the location) prints the origin of the
    /// repository's own `<C>/config` with the bytes the location holds, for the main checkout and for a linked
    /// worktree, so the repository's own `filter.lfs.*` is seen (`repositoryDefinesLFS`). A mismatch would silently drop
    /// it for every repository. Protects `parse`'s own-file comparison against real git. Also (round 6f's new keys,
    /// through real git's `--get-regexp`): the user's global `user.email`, `includeIf "onbranch:…"` and `filter "x"` are
    /// listed and read (`userEmail`, `repositoryStateIncludes`, `otherFilterDrivers`); this part fails with the old
    /// `keyPattern`.
    @Test func theProbePrintsTheOriginsTheLocationHolds() async throws {
        #if os(Windows)
        return
        #else
        let f = try F6Fixture()
        defer { f.cleanup() }
        try f.plain(["config", "filter.lfs.clean", "git-lfs clean -- %f"])
        try f.plain(["worktree", "add", "-q", "-b", "lane", f.agent + "/lane"])
        let empty = f.scratch + "/user-global"
        try """
            [user]
            \temail = me@example.invalid
            [includeIf "onbranch:main"]
            \tpath = \(f.scratch)/no-such-include
            [filter "x"]
            \tprocess = cat

            """.write(toFile: empty, atomically: true, encoding: .utf8)
        let realGit = f.realGit
        let trust = f.trust()
        let main = HostGitLocation(workTree: f.repo, gitDirectory: f.common, commonDirectory: f.common,
                                   isLinkedWorktree: false)
        let linked = HostGitLocation(workTree: f.agent + "/lane", gitDirectory: f.common + "/worktrees/lane",
                                     commonDirectory: f.common, isLinkedWorktree: true)
        for location in [main, linked] {
            let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
                var inherited = ProcessInfo.processInfo.environment
                inherited["GIT_CONFIG_GLOBAL"] = empty
                let request = HostGitSpawnRequest(
                    executable: HostGitExecutable(path: realGit, version: nil), isGit: true, arguments: arguments,
                    callerEnvironment: [:], inheritedEnvironment: inherited, cwd: cwd, location: location,
                    profileKind: .inertQuery, readLocation: nil, noLocationGlobalConfigPath: "", userPrograms: .none,
                    gitLFSPath: nil, policy: .standard, trust: trust, extraPins: [], keepsRepositoryPrograms: false)
                let prepared = try HostGitHardening.prepare(request).get()
                return try F6Fixture.run(realGit, prepared.arguments, environment: prepared.environment, cwd: cwd)
            }
            let programs = await HostGitUserProgramCache().programs(location: location, trust: trust, probe: probe)
            #expect(!programs.probeFailed, "\(location.gitDirectory)")
            #expect(programs.repositoryDefinesLFS, "\(location.gitDirectory): the origin did not match the location")
            #expect(programs.userEmail == "me@example.invalid", "\(location.gitDirectory)")
            #expect(programs.repositoryStateIncludes, "\(location.gitDirectory)")
            #expect(programs.otherFilterDrivers, "\(location.gitDirectory)")
        }
        #endif
    }
}

// MARK: - Helpers (this file only)

private let w2WorkTree = "/nucleic-tests/w2/agent/project"
private let w2Common = "/nucleic-tests/w2/agent/project/.git"
private let w2Profile = "/nucleic-tests/w2/data/host-git/0123456789abcdef/main"

private let w2Defaults = HostGitHardening.SigningDefaultPrograms(
    gpg: "/nucleic-tests/w2/bin/gpg", gpgsm: "/nucleic-tests/w2/bin/gpgsm", sshKeygen: "/nucleic-tests/w2/bin/ssh-keygen")

private func w2Location() -> HostGitLocation {
    HostGitLocation(workTree: w2WorkTree, gitDirectory: w2Common, commonDirectory: w2Common, isLinkedWorktree: false)
}

private func w2Trust(exempt: Bool = false) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [w2Common], agentWritableRoots: ["/nucleic-tests/w2/agent"],
                         exemptCommonDirectories: exempt ? [w2Common] : [])
}

private func w2NoRoots() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

/// A request for `prepare` at the fixed project (nil location when `located` is false).
private func w2Request(
    _ arguments: [String], programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
    inherited: [String: String] = [:], located: Bool = true, isGit: Bool = true, exempt: Bool = false
) -> HostGitSpawnRequest {
    let place = located ? w2Location() : nil
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: place != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: w2Profile, globalConfigPath: w2Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: isGit ? "/usr/bin/git" : "/opt/homebrew/bin/gh",
                                      version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: isGit, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited,
        cwd: located ? w2WorkTree : "/nucleic-tests/w2", location: place, profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/w2/data/host-git/global", userPrograms: programs, gitLFSPath: nil,
        policy: .standard, trust: w2Trust(exempt: exempt), extraPins: [], keepsRepositoryPrograms: exempt)
}

/// The leading `-c` pairs of a prepared argv (location options skipped), in order.
private func w2LeadingPins(_ arguments: [String]) -> [(key: String, value: String)] {
    var pins: [(key: String, value: String)] = []
    var index = 0
    while index + 1 < arguments.count, ["-c", "-C", "--git-dir", "--work-tree"].contains(arguments[index]) {
        if arguments[index] == "-c" {
            let entry = arguments[index + 1]
            if let equals = entry.firstIndex(of: "=") {
                pins.append((key: String(entry[..<equals]), value: String(entry[entry.index(after: equals)...])))
            } else {
                pins.append((key: entry, value: ""))
            }
        }
        index += 2
    }
    return pins
}

private func w2Count(_ entries: [(String, String)]) -> [String: String] {
    var environment = ["GIT_CONFIG_COUNT": String(entries.count)]
    for (index, entry) in entries.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = entry.0
        environment["GIT_CONFIG_VALUE_\(index)"] = entry.1
    }
    return environment
}

/// One record of the probe's `-z` output: `<scope>\0<origin>\0<key>[\n<value>]\0`.
private func w2Record(_ scope: String, _ origin: String, _ key: String, _ value: String?) -> String {
    "\(scope)\u{0}\(origin)\u{0}\(key)" + (value.map { "\n" + $0 } ?? "") + "\u{0}"
}

private final class W2Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// A temporary folder in the file system's spelling, removed by `remove()`.
private struct W2Scratch {
    let path: String

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6f-w2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        path = F6Fixture.realPath(base)
    }

    func directory(_ relative: String) throws -> String {
        let folder = path + "/" + relative
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A location whose folders need not exist (the probe is injected).
    func location(_ name: String) -> HostGitLocation {
        HostGitLocation(workTree: path + "/" + name, gitDirectory: path + "/" + name + "/.git",
                        commonDirectory: path + "/" + name + "/.git", isLinkedWorktree: false)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private struct F6Call {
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

private struct F6Shell {
    let status: Int32
    let out: String
    let err: String
}

/// A throwaway agent root holding one repository, a data root, and a recording `git` that reports `version` (logs its
/// argv, then runs the real git): round 6e's `E6Fixture`. Used from one test task only.
private final class F6Fixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6f-w2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = F6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = F6Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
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
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    func directory(_ name: String) throws -> String {
        let folder = scratch + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    func script(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func lines(_ path: String) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
    }

    @discardableResult
    func plain(_ args: [String]) throws -> F6Shell {
        let environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let result = try F6Fixture.spawn(realGit, args, environment: environment, cwd: repo)
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [F6Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [F6Call] = []
        var current: F6Call?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = F6Call()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { $0.verb == verb }
    }

    /// Runs `executable` and returns its standard output; throws on a non-zero status.
    static func run(_ executable: String, _ args: [String], environment: [String: String], cwd: String) throws -> String {
        let result = try spawn(executable, args, environment: environment, cwd: cwd)
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git probe", status: result.status, stderr: result.err)
        }
        return result.out
    }

    /// A bounded child: killed after 60 s (no test here comes near it).
    static func spawn(_ executable: String, _ args: [String], environment: [String: String], cwd: String) throws -> F6Shell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = F6ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let errData = F6PipeDrain(err.fileHandleForReading)
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return F6Shell(status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
                       err: String(decoding: errData.finish(), as: UTF8.self))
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

/// Reads a pipe to its end on a thread of its own, so a child that fills standard error never blocks the reader of
/// standard output.
private final class F6PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private let handle: FileHandle
    private var data = Data()

    init(_ handle: FileHandle) {
        self.handle = handle
        let thread = Thread { [self] in self.drain() }
        thread.start()
    }

    private func drain() {
        let read = handle.readDataToEndOfFile()
        lock.withLock { data = read }
        done.signal()
    }

    /// Waits for the end of the pipe (the child's exit closes it; the spawn's 60 s watchdog bounds that).
    func finish() -> Data {
        done.wait()
        return lock.withLock { data }
    }
}

/// The child, for the watchdog's queue block.
private final class F6ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
