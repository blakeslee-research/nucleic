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

// Round 6h, writer W2 (`.orchestra-notes/h3-6h-plan.md` section 4 "6h-W2", report `.orchestra-notes/h3-6h-w2.md`): the
// answers to review Y of round 6g in the hardening rule, the programs probe and the git lookup, and the package's S8-12.
// - `HostGitHardeningRoundSixHTests`: `prepare` and its pure helpers (no process), then, in DEBUG on POSIX, real git
//   through the app runner (a recording stand-in git in a throwaway agent root, data root, trust snapshot, log capture and
//   bound user global file; never the real home or the real data root; no key, gpg or agent).
//   - Y6g-4: `--reason` abbreviated to three bytes takes its value; an explicit `-b`/`-B` value starting with `-` is
//     refused, also in a short cluster and after the path; the option scan's `--` rule reads one-byte abbreviations and
//     clusters.
//   - Y6g-5 / AU-4 (H3-D168): inert reads of a located, non-exempt repository run with trace2 off; every located
//     non-exempt call with `GIT_ADVICE=0`; end to end, a user's trace2 `configParams` never makes the programs probe open
//     a file the repository's config includes.
//   - Y6g-10: the signing pin and the M45 comparison use the address as git cleans it.
//   - S8-12: the staging forms (`isStagingCall`), a superset of the exact list match; one runner test that depends on the
//     wiring step's line in GitRunner.swift.
// - `HostGitExecutablesRoundSixHTests`: Y6g-9, the back-off after a timed-out `git version`.
// Each test names the code it protects and the one-edit revert that makes it fail.

// MARK: - The rule, pure

@Suite("Round 6h: the hardening rule (W2)", .serialized)
struct HostGitHardeningRoundSixHTests {
    init() { TestProcessGuards.install() }

    // MARK: Y6g-4: `--reason` and the explicit branch name

    /// Every prefix of `--reason` of at least three bytes (`--r` … `--reaso`) and the full name take the next argument as
    /// their value, so `/w/-x` is the path and its derived branch name `-x` is refused as `worktree add` (`--r` and `--re`
    /// were refused before only as `--recurse-submodules`). `--reason=r` takes no next argument. The rule's shape pinned
    /// on `spellsLongOption`.
    /// Revert (proof): HostGitHardening.swift `spellsLongOption`, `bytes.count >= 3` → `bytes.count >= 5` (the `--r` and
    /// `--re` rows answer `--recurse-submodules`, and the shape rows fail).
    @Test func everyReasonPrefixTakesItsValue() {
        for reason in ["--r", "--re", "--rea", "--reas", "--reaso", "--reason"] {
            let args = ["worktree", "add", "--lock", reason, "r", "/w/-x"]
            #expect(h6Refusal(args) == "worktree add", "\(args)")
            #expect(HostGitHardening.spellsLongOption(reason, "--reason"), "\(reason)")
        }
        #expect(h6Refusal(["worktree", "add", "--lock", "--reason=r", "/w/-x"]) == "worktree add")
        for args in [["worktree", "add", "--lock", "--rea", "r", "/w/lane"], ["worktree", "add", "--lock", "--reason=r", "/w/lane"]] {
            #expect(h6Refusal(args) == nil, "\(args)")
        }
        for argument in ["--", "-r", "--reasons", "--reason=x", "--re=x", "--x", "reason", ""] {
            #expect(!HostGitHardening.spellsLongOption(argument, "--reason"), "\(argument)")
        }
    }

    /// An explicit branch name (`-b`/`-B`: the next argument, attached, or in a short cluster) that starts with `-` is
    /// refused (`worktree add`): git hands it to a child `git branch` with no `--`. Also when it comes after the path
    /// (git parses options after operands) or after an earlier plain `-b`. A plain explicit name, given before or after the
    /// path, makes the path's name irrelevant (git derives no name then).
    /// Revert (proof): HostGitHardening.swift `forwardedBranchName`, the line `if named.name.first == 0x2D { return
    /// "worktree add" }` removed (every refused row is prepared).
    @Test func aDashBranchValueIsRefused() {
        let refused: [[String]] = [
            ["worktree", "add", "-b", "-x", "/w/p"], ["worktree", "add", "-B", "--track", "/w/p"],
            ["worktree", "add", "-b-x", "/w/p"], ["worktree", "add", "-fb", "-x", "/w/p"],
            ["worktree", "add", "-qB", "-x", "/w/p", "HEAD"], ["worktree", "add", "/w/p", "-b", "-x"],
            ["worktree", "add", "-b", "ok", "/w/p", "-B", "-y"],
        ]
        for args in refused { #expect(h6Refusal(args) == "worktree add", "\(args)") }
        let allowed: [[String]] = [
            ["worktree", "add", "-b", "nb", "/w/--x"], ["worktree", "add", "-bnb", "/w/--x"], ["worktree", "add", "/w/lane"],
            ["worktree", "add", "/w/--x", "-b", "nb"], ["worktree", "add", "--no-checkout", "--detach", "/w/--x", "HEAD"],
            ["worktree", "add", "-B", "nb", "--end-of-options", "/w/--x"],
            ["worktree", "add", "-b", "six-h/chat", "--end-of-options", "/w/chat", "origin/main"],
        ]
        for args in allowed { #expect(h6Refusal(args) == nil, "\(args)") }
    }

    /// The option scan's `--` rule (`takesSeparateValue`): a long option abbreviated to `--` and one byte (`log --a`, a
    /// prefix of `--author`) and a short cluster ending in a value-taking letter (`log -qn`) take the `--` after them as
    /// their value, so the scan goes on and `--ext-diff` after it is refused. `-n5` (value attached) and a lone `--` still
    /// end the scan.
    /// Revert (proof): HostGitHardening.swift `takesSeparateValue`, `name.utf8.count >= 1` → `>= 2` (the `--a` row is
    /// prepared), or the cluster block removed (the `-qn` row is prepared).
    @Test func aShortOrAbbreviatedValueOptionKeepsTheScanGoing() {
        #expect(h6Refusal(["log", "--a", "--", "--ext-diff"]) == "log --ext-diff")
        #expect(h6Refusal(["log", "-qn", "--", "--ext-diff"]) == "log --ext-diff")
        // Round 6i (review Y, Y-T1): a verb where git does not cut at `--` first: `-qx` takes the `--` as its exec value,
        // so `--autostash` after it is an option (the cluster block's revert prepares it).
        #expect(h6Refusal(["rebase", "-qx", "--", "--autostash"]) == "rebase --autostash")
        #expect(h6Refusal(["log", "-n5", "--", "--ext-diff"]) == nil)
        #expect(h6Refusal(["log", "--", "--ext-diff"]) == nil)
    }

    /// The bundle test's source (`sourceArgument`): an abbreviated value-taking option (`fetch --dep <file>`, `--depth`)
    /// and a short cluster ending in one (`-qj <file>`) take the next argument as their value, so a regular file outside
    /// every root given there is never the source: the call keeps the `--upload-pack` pin and gets no `file` protocol.
    /// The file as the real source is still a bundle (pin).
    /// Revert (proof): HostGitHardening.swift `sourceArgument`, `index += valued(argument) ? 2 : 1` → `index +=
    /// takesValue.contains(argument) ? 2 : 1` (both rows read as bundle fetches).
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func anAbbreviatedValueIsNeverTakenForTheBundle() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6h2-bundle-\(UUID().uuidString)").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        for args in [["fetch", "--dep", file, "origin"], ["fetch", "-qj", file, "origin"]] {
            let command = try h6Prepared(args)
            #expect(command.arguments.contains("--upload-pack=git-upload-pack"), "\(args)")
            #expect(command.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http", "\(args)")
        }
        let bundle = try h6Prepared(["fetch", file, "main"])
        #expect(!bundle.arguments.contains("--upload-pack=git-upload-pack"))
        #expect(bundle.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
    }

    // MARK: Y6g-5 and AU-4: the environment

    /// A located inert read of a repository that is not exempt (`rev-parse --git-dir`, and a probe-shaped `config` call
    /// that `GitRunner.makeProbe` sends as `.inertQuery`) runs with `GIT_TRACE2`, `GIT_TRACE2_EVENT` and `GIT_TRACE2_PERF`
    /// at `0`, over the inherited AND the caller's values. A profiled call and an exempt repository's inert read keep them;
    /// round 6i (class T, review Y §7 X2): a call with no location runs with them at `0` too.
    /// Revert (proof): HostGitHardening.swift `baseEnvironment`, the line `if !exempt, request.profileKind == .inertQuery
    /// { locked.merge(trace2Disabled) … }` removed.
    @Test func inertReadsInsideRootsRunWithoutTrace2() throws {
        let inherited = [
            "GIT_TRACE2": "1", "GIT_TRACE2_EVENT": "/nucleic-tests-6h2/inherited-events",
            "GIT_TRACE2_PERF": "/nucleic-tests-6h2/inherited-perf", "GIT_TRACE2_CONFIG_PARAMS": "user.*",
        ]
        let caller = ["GIT_TRACE2_EVENT": "/nucleic-tests-6h2/caller-events"]
        let probeShaped = ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"]
        let inertRows: [([String], HostGitProfileKind)] = [(["rev-parse", "--git-dir"], .inertQuery), (probeShaped, .inertQuery)]
        for (args, kind) in inertRows {
            let environment = try h6Prepared(args, kind: kind, inherited: inherited, caller: caller).environment
            for key in ["GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF"] {
                #expect(environment[key] == "0", "\(args) \(key)")
            }
        }
        #expect(HostGitHardening.trace2Disabled == ["GIT_TRACE2": "0", "GIT_TRACE2_EVENT": "0", "GIT_TRACE2_PERF": "0"])
        let profiled = try h6Prepared(["status"], inherited: inherited, caller: caller).environment
        #expect(profiled["GIT_TRACE2_EVENT"] == "/nucleic-tests-6h2/caller-events")
        #expect(profiled["GIT_TRACE2"] == "1")
        let exempt = try h6Prepared(["rev-parse", "--git-dir"], exempt: true, inherited: inherited).environment
        #expect(exempt["GIT_TRACE2_EVENT"] == "/nucleic-tests-6h2/inherited-events")
        let nowhere = try h6Prepared(["version"], located: false, inherited: inherited).environment
        #expect(nowhere["GIT_TRACE2"] == "0")
    }

    /// Every located call of a repository that is not exempt, profiled or inert, runs with `GIT_ADVICE=0` over the
    /// inherited and the caller's values; an exempt repository keeps what it had. Round 6i (class T, review Y §7 X2): a
    /// call with no location runs with `GIT_ADVICE=0` too.
    /// Revert (proof): HostGitHardening.swift `baseEnvironment`, the line `if !exempt { locked["GIT_ADVICE"] = "0" }`
    /// removed.
    @Test func adviceIsOffInsideRoots() throws {
        let inherited = ["GIT_ADVICE": "1"]
        let caller = ["GIT_ADVICE": "1"]
        for args in [["merge", "--no-ff", "-m", "m", "--end-of-options", "0123abcd"], ["rev-parse", "--git-dir"], ["status"]] {
            #expect(try h6Prepared(args, inherited: inherited, caller: caller).environment["GIT_ADVICE"] == "0", "\(args)")
        }
        #expect(try h6Prepared(["status"], exempt: true, inherited: inherited).environment["GIT_ADVICE"] == "1")
        #expect(try h6Prepared(["version"], located: false, inherited: inherited).environment["GIT_ADVICE"] == "0")
    }

    // MARK: Y6g-10: the pinned address

    /// The pin is the address git itself would use (`strbuf_addstr_without_crud`): crud dropped at both ends, `<`, `>` and
    /// line feeds dropped inside, then wrapped; so `" me@x. "` pins `<me@x.>` (round 6i, class T, fact Y-F4: git keeps a
    /// trailing `.`; round 6h pinned `<me@x>`). M45's comparison cleans both sides the same way (a repository address with
    /// a trailing space is the same address; one with a trailing dot is now another address, as it is for git; another one
    /// is still told).
    /// Revert (proof): HostGitHardening.swift `exactAddressForm`, its body back to round 6g's (`<` + identity + `>`, an
    /// identity already in `<…>` kept): the first rows fail (`< me@example.invalid. >`).
    @Test func thePinUsesGitsCleanedAddress() {
        let rows: [(String, String)] = [
            (" me@example.invalid. ", "<me@example.invalid.>"), ("Me <me@example.invalid>", "<Me me@example.invalid>"),
            ("\"me@example.invalid\";", "<me@example.invalid>"), ("<me@example.invalid>", "<me@example.invalid>"),
            ("me@example.invalid", "<me@example.invalid>"),
        ]
        for (email, pin) in rows {
            let plan = h6Plan(email: email)
            #expect(plan.pinnedKeyIdentity == pin, "\(email)")
            #expect(plan.decision == .signed(key: pin), "\(email)")
        }
        #expect(h6Plan(caller: ["GIT_COMMITTER_EMAIL": "'env@example.invalid'"]).pinnedKeyIdentity == "<env@example.invalid>")
        #expect(h6Plan(repository: " me@example.invalid ").noticeDetail == nil, "the same address as git uses it")
        // Round 6i (class T, Y-F4): git keeps the trailing dot, so this is another address than the user's.
        #expect(h6Plan(repository: "me@example.invalid. ").noticeDetail == "pinned-identity")
        #expect(h6Plan(repository: "<ME@example.invalid>").noticeDetail == nil)
        #expect(h6Plan(repository: "work@example.invalid").noticeDetail == "pinned-identity")
    }

    // MARK: S8-12: the staging forms

    /// `isStagingCall`: the forms git writes the index or the work tree through the filters with: the package's five
    /// (`apply --3way`/`-3`/`--cached`, `checkout-index`, `pull`), `update-index` with a path, `--stdin` or `--again`/`-g`,
    /// and the shared list's flags as git abbreviates and clusters them. `update-index --force-remove` (the app's own
    /// form), `--refresh`, `apply --check`/`--stat`, plain `apply` and `read-tree <tree>` stay outside.
    /// Revert (proof): HostGitHardening.swift `isStagingForm`, `stagingVerbs + stagingFormsBeyondTheSharedList` →
    /// `stagingVerbs` (the five forms' rows), its last line → `return false` (the `update-index` rows), or `given`'s
    /// `|| spellsLongOption($0, word)` removed (the abbreviated rows).
    @Test func theStagingFormsGitWritesAreCounted() {
        let staging: [[String]] = [
            ["apply", "--3way", "/nucleic-tests-6h2/p.patch"], ["apply", "-3", "p"], ["apply", "-R3", "p"],
            ["apply", "--3w", "p"], ["apply", "--cached", "p"], ["apply", "--cach", "p"], ["apply", "--ind", "p"],
            ["checkout-index", "-a"], ["checkout-index", "--", "f"], ["pull"], ["pull", "origin", "main"],
            ["update-index", "f"], ["update-index", "--", "f"], ["update-index", "--stdin"], ["update-index", "--std"],
            ["update-index", "--again"], ["update-index", "-g"], ["update-index", "-qg"], ["update-index", "--ad", "f"],
            ["read-tree", "-mu", "HEAD"], ["-c", "core.quotePath=false", "apply", "--3way", "p"],
            // Round 6i: the carried patch on standard input (C-8), `clean` with the exclude files (X §7c), and
            // `update-index` paths outside `--force-remove` (Y6h-3).
            ["apply", "--3way"], ["clean", "-ffdX", "--", "a"], ["clean", "-x", "-f"],
            ["update-index", "f", "--force-remove"], ["update-index", "--force-remove", "--no-force-remove", "f"],
            // Round 6j (Y6i-7; the package's R9-6): `bisect` checks out through the smudge filter (every form).
            ["bisect", "start", "bad", "good"],
        ]
        for args in staging { #expect(HostGitHardening.isStagingCall(args), "\(args)") }
        let others: [[String]] = [
            ["update-index", "--force-remove", "--", "f"], ["update-index", "--refresh"], ["update-index", "-q", "--refresh"],
            ["update-index", "--really-refresh"], ["apply", "--check", "p"], ["apply", "--stat", "p"], ["apply", "p"],
            ["read-tree", "HEAD"], ["status"], ["worktree", "list"], ["log", "-1"], [],
            // Round 6i: `clean` without the exclude files, and a path after `--force-remove`.
            ["clean", "-fd", "--", "a"], ["update-index", "--force-remove", "f"],
        ]
        for args in others { #expect(!HostGitHardening.isStagingCall(args), "\(args)") }
    }

    /// The wiring step swaps the runner's exact match (`HostGitArgs.matchesAny(HostGitHardening.stagingVerbs, args)`) for
    /// `isStagingCall`; this pins that nothing the exact match counts is lost: every staging form the app sends today
    /// (taken from the call sites), the shared list's forms and some edge spellings. `h6ExactStagingMatch` is a copy of the
    /// runner's matcher. A pin (passes before and after).
    @Test func theStagingCheckIsASupersetOfTheExactList() {
        var calls: [[String]] = [
            ["add", "-A"], ["add", "-A", "--"], ["add", "-A", "--", "."], ["add", "-N", "a"],
            ["commit", "--allow-empty", "-m", "Initial commit"], ["commit", "-m", "m"],
            ["stash", "push", "--include-untracked", "-m", "m"], ["stash", "apply", "--end-of-options", "0123abcd"],
            ["stash", "store", "-m", "m", "0123abcd"], ["stash", "drop", "stash@{0}"], ["stash", "create"],
            ["checkout", "trunk", "--"], ["checkout", "main"], ["reset", "--hard", "--no-recurse-submodules"],
            ["reset", "--merge", "HEAD"], ["reset", "--merge"], ["reset", "-q", "0123abcd", "--"],
            ["merge", "--ff-only", "--end-of-options", "0123abcd"], ["merge", "--squash", "--end-of-options", "0123abcd"],
            ["merge", "--no-edit", "-m", "Merge branch 'x'", "--end-of-options", "0123abcd"], ["rebase", "--abort"],
            ["rebase", "--quit"], ["rebase", "--end-of-options", "0123abcd"],
            ["worktree", "add", "-b", "trunk", "--end-of-options", "/w/trunk", "0123abcd"],
            ["worktree", "add", "--end-of-options", "/w/trunk", "trunk"], ["worktree", "remove", "--force", "/w/x"],
            ["update-index", "--force-remove", "--"], ["update-index", "--add", "f"], ["apply", "--index", "p"],
            // Round 6i (C-8): the app now sends `apply --3way` reading the patch on standard input
            // (`AppStore.applyCarriedPatch`); this path form stays as an edge row.
            ["apply", "--3way", "/w/.nucleic/carried-changes.patch"], ["read-tree", "-u", "-m", "HEAD"], ["read-tree", "HEAD"],
            ["-C", "/w", "add", "-A"], ["--git-dir", "/w/.git", "rm", "--cached", "f"], ["mv", "a", "b"],
            ["restore", "f"], ["switch", "main"], ["cherry-pick", "a"], ["revert", "a"], ["am", "p"],
            ["apply", "--", "--index"], ["read-tree", "--", "-u"], ["worktree", "list", "add"],
        ]
        calls += HostGitHardening.stagingVerbs.map { $0.split(separator: " ").map(String.init) + ["x"] }
        for args in calls where h6ExactStagingMatch(args) {
            #expect(HostGitHardening.isStagingCall(args), "\(args): counted by the exact list, not by isStagingCall")
        }
        #expect(HostGitHardening.stagingVerbs.count == 18)
    }

    /// Row g (`filter.<name>.required=true`) reaches the new forms through `prepare`: `apply --3way` (the app's own
    /// call), `apply --ind`, `update-index --ad`; not `update-index --force-remove` or `apply --check`.
    /// Revert (proof): HostGitHardening.swift `prepare`, row g's `isStagingForm(verb: verb, rest: rest)` → the exact list
    /// match (`stagingVerbs.contains(where: { HostGitArgv.matches(form: $0, verb: verb, rest: rest) })`).
    @Test func rowGReachesTheNewStagingForms() throws {
        for args in [["apply", "--3way", "p"], ["apply", "--ind", "p"], ["update-index", "--ad", "f"]] {
            #expect(try h6Prepared(args, filters: ["crypt"]).arguments.contains("filter.crypt.required=true"), "\(args)")
        }
        for args in [["update-index", "--force-remove", "--", "f"], ["apply", "--check", "p"]] {
            let marked = try h6Prepared(args, filters: ["crypt"]).arguments.contains("filter.crypt.required=true")
            #expect(!marked, "\(args)")
        }
    }
}

// MARK: - Through real git

#if DEBUG && !os(Windows)
extension HostGitHardeningRoundSixHTests {
    /// Y6g-5 end to end. The user's global file (bound, never the real home) sets a trace2 event target with
    /// `configParams = user.*` and a credential helper; the repository, inside a root, includes a named pipe from its own
    /// config. The programs probe through the real runner answers with the user's helper and git never opens the pipe:
    /// the probe's located calls (B: `config --global --includes`, C: `config --no-includes`) run with trace2 off. Without
    /// the lock, trace2's config listing reads the repository's config WITH its includes before the verb (measured on
    /// 2.39.5 to 2.56.1), and the watcher counts git's open of the pipe. The proof is the watcher, not the time.
    /// Revert (proof): HostGitHardening.swift `baseEnvironment`, the line `if !exempt, request.profileKind == .inertQuery
    /// { locked.merge(trace2Disabled) … }` removed.
    @Test(.timeLimit(.minutes(3))) func aTrace2SettingNeverMakesTheProgramsProbeOpenAnInclude() async throws {
        let f = try H6W2Fixture()
        defer { f.cleanup() }
        let fifo = f.scratch + "/include-pipe"
        try f.plain(["config", "include.path", fifo])
        #expect(mkfifo(fifo, 0o600) == 0)
        let global = f.scratch + "/user-gitconfig"
        try """
            [credential]
            \thelper = store
            [trace2]
            \teventTarget = \(f.scratch)/trace2-events
            \tconfigParams = user.*

            """.write(toFile: global, atomically: true, encoding: .utf8)
        let watch = RoundSixHFifoWatch(fifo)
        watch.start()
        let programs = try await NucleicCore.GitRunner.HostGitTestHooks.$probeTimeout.withValue(60) {
            try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope {
                    let probe = await f.runner.inertProbe(trust: f.trust())
                    return await HostGitUserProgramCache().programs(location: f.location, trust: f.trust(), probe: probe)
                }
            }
        }
        watch.stop()
        #expect(watch.opened == 0, "a process opened the pipe the repository's config includes")
        #expect(!programs.probeFailed)
        #expect(programs.credentialHelpers.contains(HostGitKeyValue(key: "credential.helper", value: "store")))
    }

    /// S8-12 through the runner: with the profile's staging unavailable (the repository's `core.excludesFile` names a file
    /// elsewhere in the agent root: M11b), `apply --3way <patch>` is refused before git runs, as `add -A` is. (Round 6i,
    /// C-8: `AppStore.applyCarriedPatch` sends `apply --3way` reading the patch on standard input; the same staging form.)
    /// DEPENDS ON THE WIRING LINE in GitRunner.swift (the `stagingUnavailable` check, `HostGitArgs.matchesAny(
    /// HostGitHardening.stagingVerbs, args)` → `HostGitHardening.isStagingCall(args)`): fails until then (git runs the
    /// apply on the real index).
    /// Revert (proof, after the wiring): that line back to `HostGitArgs.matchesAny(HostGitHardening.stagingVerbs, args)`.
    @Test(.timeLimit(.minutes(3))) func anApplyThreeWayIsRefusedWhileStagingIsUnavailable() async throws {
        let f = try H6W2Fixture()
        defer { f.cleanup() }
        let elsewhere = f.agent + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try "*.tmp\n".write(toFile: elsewhere + "/excludes", atomically: true, encoding: .utf8)
        try f.plain(["config", "core.excludesFile", elsewhere + "/excludes"])
        let patch = f.scratch + "/carried.patch"
        try "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-# repo\n+# carried\n".write(
            toFile: patch, atomically: true, encoding: .utf8)
        let expected = HostGitRefusal.profileUnavailable(
            .excludesOutsideRepository, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common))
        do {
            let result = try await f.scope { try await f.runner.run(["apply", "--3way", patch], in: f.repo) }
            Issue.record("expected M11b; git ran: ok \(result.ok)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == expected)
        }
        #expect(f.calls(verb: "apply").isEmpty, "git ran the apply")
    }
}
#endif

// MARK: - The git lookup's back-off

#if DEBUG && !os(Windows)
@Suite("Round 6h: the git lookup's back-off (W2)", .serialized)
struct HostGitExecutablesRoundSixHTests {
    init() { TestProcessGuards.install() }

    /// Y6g-9: a `git version` that timed out (the stand-in sleeps until the TEST makes its answer file, which it makes only
    /// after the first lookup returned: no race with the stand-in's start) holds the lookups of that file identity at
    /// "version unknown" without probing while the back-off lasts, although the program would now answer; once the window
    /// is over the next lookup probes again and gets the version. Each lookup's window is the DEBUG `testVersionBackoff`
    /// of its caller (600 s, then 0 s). The proof is the version each lookup returns.
    /// Revert (proof): HostGitExecutables.swift `git(searchPath:trust:)`, the `HostGitExecutableCache.shared
    /// .recordTimeout(identity: identity)` line removed (the second lookup probes and gets 2.50.1).
    @Test(.timeLimit(.minutes(1))) func aTimedOutVersionBacksOff() async throws {
        let folder = try H6W2ExecScratch()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let answer = folder.path + "/answer"
        try folder.script(bin + "/git", """
            #!/bin/sh
            if [ "$1" = version ]; then
              if [ -e '\(answer)' ]; then echo 'git version 2.50.1'; exit 0; fi
              exec /bin/sleep 20
            fi

            """)
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let first = await HostGitExecutables.$testCaptureTimeout.withValue(3) {
            await HostGitExecutables.git(searchPath: [bin], trust: trust)
        }
        #expect(first != nil && first?.version == nil, "the first probe timed out")
        try Data("yes\n".utf8).write(to: URL(fileURLWithPath: answer))
        let held = await HostGitExecutables.$testVersionBackoff.withValue(600) {
            await HostGitExecutables.$testCaptureTimeout.withValue(10) {
                await HostGitExecutables.git(searchPath: [bin], trust: trust)
            }
        }
        #expect(held != nil, "the program is still found")
        #expect(held?.version == nil, "a lookup inside the back-off probed again")
        let after = await HostGitExecutables.$testVersionBackoff.withValue(0) {
            await HostGitExecutables.$testCaptureTimeout.withValue(10) {
                await HostGitExecutables.git(searchPath: [bin], trust: trust)
            }
        }
        #expect(after?.version == HostGitVersion(major: 2, minor: 50, patch: 1), "after the window it probes again")
        #expect(HostGitExecutables.versionBackoffInterval == 60)
    }
}
#endif

// MARK: - Helpers

#if DEBUG && !os(Windows)
/// Round 6h (Y-T2): counts the opens of a named pipe by other processes. A non-blocking write-open of a FIFO succeeds only
/// while a reader is inside `open`, so each success is a reader's open, which it also lets go on (the reader then reads
/// end of file). The listing test's watcher (`HostGitProfileRoundSixGTests`), shared with
/// `HostGitHardeningRoundSixGTests.aFifoIncludeNeverReachesTheProgramsProbe`. `stop()` waits at most 5 s.
final class RoundSixHFifoWatch: @unchecked Sendable {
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

    func stop() {
        lock.withLock { stopping = true }
        for _ in 0..<5_000 {
            if lock.withLock({ finished }) { return }
            usleep(1_000)
        }
    }

    var opened: Int { lock.withLock { openedCount } }

    private var isStopping: Bool { lock.withLock { stopping } }
}
#endif

private let h6WorkTree = "/nucleic-tests-6h2/agent/project"
private let h6Common = "/nucleic-tests-6h2/agent/project/.git"
private let h6Profile = "/nucleic-tests-6h2/data/host-git/0123456789abcdef/main"
private let h6Defaults = HostGitHardening.SigningDefaultPrograms(
    gpg: "/nucleic-tests-6h2/bin/gpg", gpgsm: "/nucleic-tests-6h2/bin/gpgsm", sshKeygen: "/nucleic-tests-6h2/bin/ssh-keygen")

private func h6Trust(exempt: Bool) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [h6Common], agentWritableRoots: ["/nucleic-tests-6h2/agent"],
                         exemptCommonDirectories: exempt ? [h6Common] : [])
}

/// A request for `prepare` at the fixed project (or with no location); `kind` overrides the verb's own profile kind (the
/// runner's probe sends every call as `.inertQuery`).
private func h6Request(
    _ arguments: [String], kind: HostGitProfileKind? = nil, located: Bool = true, exempt: Bool = false,
    inherited: [String: String] = [:], caller: [String: String] = [:], filters: [String] = []
) -> HostGitSpawnRequest {
    let profileKind = kind ?? HostGitHardening.profileKind(of: arguments, hasLocation: located)
    let read = profileKind == .appOwned
        ? HostGitReadLocation(commonDirectory: h6Profile, globalConfigPath: h6Profile + "/global", requiredFilters: filters,
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    let location = located
        ? HostGitLocation(workTree: h6WorkTree, gitDirectory: h6Common, commonDirectory: h6Common, isLinkedWorktree: false)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: h6WorkTree,
        location: location, profileKind: profileKind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests-6h2/data/host-git/global", userPrograms: .none, gitLFSPath: nil,
        policy: .standard, trust: h6Trust(exempt: exempt), extraPins: [], keepsRepositoryPrograms: exempt)
}

private func h6Prepared(
    _ arguments: [String], kind: HostGitProfileKind? = nil, located: Bool = true, exempt: Bool = false,
    inherited: [String: String] = [:], caller: [String: String] = [:], filters: [String] = []
) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(h6Request(
        arguments, kind: kind, located: located, exempt: exempt, inherited: inherited, caller: caller, filters: filters)
    ).get()
}

/// `verbRefusedInProfile`'s argument for `arguments` at the fixed project, nil when `prepare` succeeds (any other
/// refusal is recorded as an issue).
private func h6Refusal(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(h6Request(arguments)) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other):
        Issue.record("\(arguments): unexpected refusal \(other)")
        return "unexpected"
    }
}

/// `signingPlan` with the user's signing on (openpgp, a stand-in program, no key), the user's address `email`, the
/// repository's own committer address `repository`.
private func h6Plan(
    caller: [String: String] = [:], email: String? = "me@example.invalid", repository: String? = nil
) -> HostGitHardening.SigningPlan {
    var programs = HostGitUserPrograms.none
    programs.signing = [
        HostGitKeyValue(key: "commit.gpgsign", value: "true"), HostGitKeyValue(key: "gpg.program", value: "/nucleic-tests-6h2/user/gpg"),
    ]
    programs.userEmail = email
    programs.repositoryCommitterEmail = repository
    return HostGitHardening.signingPlan(
        arguments: ["commit", "-m", "x"], callerEnvironment: caller, userPrograms: programs, keepsRepositoryPrograms: false,
        defaultPrograms: h6Defaults)
}

/// A copy of the runner's exact staging match (`GitRunner.swift`, `HostGitArgs.matchesAny(HostGitHardening.stagingVerbs,
/// _:)`), for the superset pin.
private func h6ExactStagingMatch(_ args: [String]) -> Bool {
    let withValue: Set<String> = [
        "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
    ]
    var index = 0
    var verbIndex: Int?
    while index < args.count {
        guard args[index].utf8.first == 0x2D else {
            verbIndex = index
            break
        }
        index += withValue.contains(args[index]) ? 2 : 1
    }
    guard let verbIndex else { return false }
    let verb = args[verbIndex]
    let rest = Array(args[(verbIndex + 1)...])
    let before = rest.firstIndex(of: "--").map { Array(rest[..<$0]) } ?? rest
    return HostGitHardening.stagingVerbs.contains { form in
        let words = form.split(separator: " ").map(String.init)
        guard words.first == verb else { return false }
        return words.dropFirst().allSatisfy { word in
            word.hasPrefix("-") ? before.contains(word) : rest.first == word
        }
    }
}

#if DEBUG && !os(Windows)
/// A temporary folder in the file system's spelling (`nucleic-tests-6h2-exec-…`), removed by `remove()`.
private struct H6W2ExecScratch {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6h2-exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let resolved = realpath(url.path, nil) else {
            path = url.path
            return
        }
        defer { free(resolved) }
        path = String(cString: resolved)
    }

    func directory(_ relative: String) throws -> String {
        let directory = path + "/" + relative
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    func script(_ file: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// A throwaway agent root (`nucleic-tests-6h2-…`) holding one repository (inside the root, recorded), a data root, and a
/// recording stand-in `git` that answers `version`, logs `CWD <pwd -P>` and its arguments, then runs the real git. The
/// round-6g W2 fixture's shape. Used from one test task.
private final class H6W2Fixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }
    var location: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6h2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = H6W2Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin, repo] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = H6W2Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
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

    func scope<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// The logged calls whose verb is `verb`: each call's arguments.
    func calls(verb: String) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { call in
            var index = 0
            while index < call.count {
                guard call[index].utf8.first == 0x2D else { return call[index] == verb }
                index += withValue.contains(call[index]) ? 2 : 1
            }
            return false
        }
    }

    /// Plain git in the repository (never the runner); throws on a non-zero exit. Bounded: terminated after 60 s.
    func plain(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let box = H6W2ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                                         stderr: "")
        }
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

/// The child, for the watchdog's queue block.
private final class H6W2ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
