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

// Round 6g, writer W2 (`.orchestra-notes/h3-6g-plan.md` section 3 W2, report `.orchestra-notes/h3-6g-w2.md`): the answers
// to review RB of round 6f and the programs part of decision a1.
// - `RoundSixGRuleTests`: no process (`prepare`, `signingPlan`, `parse`, `verbClass`, the walk).
//   - RB6f-1 (H3-D127 revised): the pinned key is `<address>`; `pinned-identity` (M45) when the repository's own
//     committer address is another; ssh is never pinned.
//   - RB6f-4 (H3-D148): abbreviated `--textconv`/`--filters`/`--ext-diff` and `--reason`.
//   - RC6f-10: `symbolic-ref -qd`/`--del` are writes.
//   - RB-T3: S2-3 and the pin at an exempt location.
// - `RoundSixGProgramsRunnerTests`: real git through the app runner (a recording stand-in git), each test in its own
//   throwaway agent root, data root, trust snapshot, log capture and bound user global file (never the real home or the
//   real data root; the signing program is a stand-in script, no real key, gpg or agent).
//   - decision a1: inside a root, the programs probe never makes git open a file the repository's config includes.
//   - RB6f-1 end to end: the commit is signed with `<the user's address>` and M45 is told.
// Each test names the code it protects and the one-edit revert that makes it fail.

// MARK: - The rule, pure

@Suite("Round 6g: the hardening rule (W2)")
struct RoundSixGRuleTests {
    init() { TestProcessGuards.install() }

    // MARK: RB6f-1: the pin's form, the notice, ssh

    /// With the user's signing on (openpgp or x509), no key named and the user's own address `me@example.invalid`, the
    /// decision and `prepare`'s pin are `<me@example.invalid>` (gpg's and gpgsm's exact-match form), never the bare
    /// address; a caller's identity is wrapped the same way, and one already written `<…>` is kept.
    /// Revert (proof): HostGitHardening.swift `signingPlan`, `let pinned = exactAddressForm(identity)` →
    /// `let pinned = identity`.
    @Test func thePinIsTheExactAddressForm() throws {
        let wrapped = "<me@example.invalid>"
        #expect(g2Plan() == g2Pinned(wrapped))
        #expect(g2Plan(user: g2SigningOn + [("gpg.format", "x509")]) == g2Pinned(wrapped))
        #expect(g2Plan(caller: ["GIT_COMMITTER_EMAIL": "env@example.invalid"]) == g2Pinned("<env@example.invalid>"))
        #expect(g2Plan(email: "<me@example.invalid>") == g2Pinned(wrapped), "an address already in the form is kept")

        var programs = g2Programs()
        programs.userEmail = "me@example.invalid"
        let command = try HostGitHardening.prepare(g2Request(["commit", "-m", "x"], programs: programs)).get()
        let pins = g2LeadingPins(command.arguments).filter { $0.key.lowercased() == "user.signingkey" }
        #expect(pins.map(\.value) == [wrapped])
        #expect(!command.arguments.contains("user.signingKey=me@example.invalid"))
        #expect(HostGitHardening.signingDecision(
            arguments: ["commit", "-m", "x"], callerEnvironment: [:], userPrograms: programs,
            keepsRepositoryPrograms: false, defaultPrograms: g2Defaults) == .signed(key: wrapped))
    }

    /// When the pin is the user's own address and the repository's own committer address (`repositoryCommitterEmail`)
    /// is another one, the plan's notice detail is `pinned-identity` (M45); the key stays the user's. No notice for
    /// the same address (ASCII case and outer `<>` ignored), for no or an empty repository address, for a caller's
    /// identity, or when nothing is pinned (a named key).
    /// Revert (proof): HostGitHardening.swift `signingPlan`, `noticeDetail: told ? "pinned-identity" : nil` →
    /// `noticeDetail: nil`.
    @Test func aDifferentProjectEmailIsTold() {
        let told = g2Plan(repository: "work@example.invalid")
        #expect(told.noticeDetail == "pinned-identity")
        #expect(told.decision == .signed(key: "<me@example.invalid>"), "the repository's address never chooses the key")
        #expect(told.pinnedKeyIdentity == "<me@example.invalid>")
        #expect(g2Plan(repository: "ME@Example.Invalid").noticeDetail == nil)
        #expect(g2Plan(repository: "<me@example.invalid>").noticeDetail == nil)
        #expect(g2Plan(repository: nil).noticeDetail == nil)
        #expect(g2Plan(repository: "").noticeDetail == nil)
        #expect(g2Plan(caller: ["GIT_COMMITTER_EMAIL": "env@example.invalid"], repository: "work@example.invalid")
            .noticeDetail == nil, "a caller's identity is the committer too")
        #expect(g2Plan(user: g2SigningOn + [("user.signingkey", "KEY-A")], repository: "work@example.invalid")
            .noticeDetail == nil)
        #expect(g2Plan(repository: "work@example.invalid", exempt: true).noticeDetail == nil)
    }

    /// `parse` reads the repository's own committer address from its own two files only: the last `committer.email`,
    /// else the last `user.email` (local or worktree scope, origin `<C>/config` or `<G>/config.worktree`); a file the
    /// repository's config includes, the user's files and a valueless entry never set it. It is never a program.
    /// Revert (proof): HostGitUserPrograms.swift `parse`, the line `programs.repositoryCommitterEmail = ownCommitterEmail
    /// ?? ownUserEmail` removed.
    @Test func theProjectsOwnCommitterAddressComesFromItsOwnFiles() {
        let home = "file:/nucleic-tests/w2g/home/.gitconfig"
        let own = "file:" + g2Common + "/config"
        let worktree = "file:" + g2Common + "/config.worktree"
        func parsed(_ records: [String]) -> HostGitUserPrograms {
            HostGitUserProgramCache.parse(zOutput: records.joined(), location: g2Location(), trust: g2Trust())
        }
        #expect(parsed([g2Record("local", own, "user.email", "work@example.invalid")]).repositoryCommitterEmail
            == "work@example.invalid")
        #expect(parsed([g2Record("local", own, "committer.email", "c@example.invalid"),
                        g2Record("worktree", worktree, "user.email", "u@example.invalid")]).repositoryCommitterEmail
            == "c@example.invalid", "committer.email wins over user.email")
        #expect(parsed([g2Record("local", own, "user.email", "a@example.invalid"),
                        g2Record("worktree", worktree, "user.email", "b@example.invalid")]).repositoryCommitterEmail
            == "b@example.invalid", "the last one wins")
        #expect(parsed([g2Record("local", "file:/nucleic-tests/w2g/agent/included", "committer.email", "x@example.invalid")])
            .repositoryCommitterEmail == nil, "an included file is not the repository's own")
        #expect(parsed([g2Record("global", home, "committer.email", "g@example.invalid")]).repositoryCommitterEmail == nil)
        #expect(parsed([g2Record("local", own, "user.email", nil)]).repositoryCommitterEmail == nil)
        let mixed = parsed([g2Record("local", own, "user.email", "work@example.invalid"),
                            g2Record("global", home, "user.email", "me@example.invalid")])
        #expect(mixed.userEmail == "me@example.invalid" && mixed.repositoryCommitterEmail == "work@example.invalid")
        #expect(mixed.credentialHelpers.isEmpty && mixed.signing.isEmpty && mixed.droppedEntries == 0)
    }

    /// ssh is never pinned (an address is no ssh key): the user's own key signs, a `gpg.ssh.defaultKeyCommand` alone
    /// is git's default-key path, a caller's `gpg.format=ssh` over the user's openpgp pins nothing, and no
    /// `user.signingKey` with an address reaches the argv. A pin (passes before and after the round).
    @Test func sshSigningIsNeverPinned() throws {
        let ssh = g2SigningOn + [("gpg.format", "ssh")]
        #expect(g2Plan(user: ssh + [("user.signingkey", "/nucleic-tests/w2g/home/.ssh/id.pub")], repository: "w@example.invalid")
            == .init(decision: .signed(key: "/nucleic-tests/w2g/home/.ssh/id.pub"), fallback: false, noticeDetail: nil))
        #expect(g2Plan(user: ssh + [("gpg.ssh.defaultkeycommand", "/nucleic-tests/w2g/bin/keys")])
            == .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil))
        #expect(g2Plan(user: ssh).pinnedKeyIdentity == nil)
        #expect(g2Plan(["-c", "gpg.format=ssh", "-c", "user.signingkey=/nucleic-tests/k.pub", "commit"])
            .pinnedKeyIdentity == nil)
        #expect(g2Plan(["-c", "gpg.format=ssh", "commit"]).pinnedKeyIdentity == nil)

        var programs = g2Programs(ssh + [("gpg.ssh.defaultkeycommand", "/nucleic-tests/w2g/bin/keys")])
        programs.userEmail = "me@example.invalid"
        let command = try HostGitHardening.prepare(g2Request(["commit", "-m", "x"], programs: programs)).get()
        #expect(!command.arguments.contains { $0.lowercased().hasPrefix("user.signingkey=") })
    }

    // MARK: RB-T3: an exempt location

    /// S2-3 holds at an exempt location too (its signing answer also comes from the probe). A pin.
    @Test func aFailedProbeRefusesCommitsInAnExemptRepositoryToo() {
        var failed = HostGitUserPrograms.none
        failed.probeFailed = true
        let result = HostGitHardening.prepare(g2Request(["commit", "-m", "x"], programs: failed, exempt: true))
        guard case .failure(.profileUnavailable(let failure, _)) = result else {
            Issue.record("expected profileUnavailable, got \(result)")
            return
        }
        #expect(failure == .unreadableConfig)
        #expect((try? HostGitHardening.prepare(g2Request(["status"], programs: failed, exempt: true)).get()) != nil)
    }

    /// An exempt location gets no `user.signingKey` pin (git behaves as plain git there). A pin.
    @Test func anExemptLocationGetsNoPin() throws {
        var programs = g2Programs()
        programs.userEmail = "me@example.invalid"
        let command = try HostGitHardening.prepare(g2Request(["commit", "-m", "x"], programs: programs, exempt: true)).get()
        #expect(!command.arguments.contains { $0.lowercased().hasPrefix("user.signingkey=") })
        #expect(g2Plan(exempt: true).pinnedKeyIdentity == nil)
    }

    // MARK: RB6f-4: abbreviations git accepts

    /// `cat-file --textc` and `--filt` (and the full names, `--ext`, `--filter=…`) make a read form hook-firing, so the
    /// LFS walk runs; `--no-textconv` and an operand after `--` do not.
    /// Revert (proof): HostGitHardening.swift `matchesLongOption` body → `argument == option`.
    @Test func abbreviatedConvertingOptionsWalk() {
        let converting: [[String]] = [
            ["cat-file", "--textc", "HEAD:f"], ["cat-file", "--filt", "HEAD:f"], ["cat-file", "--filters", "HEAD:f"],
            ["cat-file", "--textconv", "HEAD:f"], ["diff-tree", "--ext", "HEAD"], ["cat-file", "--filter=blob:none", "x"],
        ]
        for args in converting {
            #expect(HostGitHardening.verbClass(of: args) == .hookFiring, "\(args)")
            #expect(HostGitLFS.callMayStartGitLFS(args), "\(args)")
        }
        let reads: [[String]] = [
            ["cat-file", "-p", "HEAD:f"], ["log", "--no-textconv", "-1"], ["cat-file", "-p", "--", "--textc"],
            ["diff-tree", "--name-only", "HEAD"],
        ]
        for args in reads { #expect(HostGitHardening.verbClass(of: args) == .read, "\(args)") }
    }

    /// `worktree add --lock --reas r /w/-x`: `--reas` is git's `--reason`, so `r` is its value and `/w/-x` the path,
    /// whose branch name would start with `-`: refused (`worktree add`). `--rea` likewise; `--reason=r` takes no next
    /// argument; a path whose name is plain is allowed.
    /// Round 6h (review Y, Y-T3 = Y6g-4): also `--r`, `--re` (git 2.39 to 2.47 take them as `--reason`) and `--reaso`,
    /// each refused as `worktree add` (`--r`/`--re` were refused before only as `--recurse-submodules`, the wrong reason).
    /// Revert (proof): HostGitHardening.swift `spellsLongOption`, `bytes.count >= 3` → `bytes.count >= 5` (the `--r` and
    /// `--re` rows answer `--recurse-submodules`); or `forwardedBranchName`'s `spellsLongOption(argument, "--reason")` →
    /// `argument == "--reason"` (every abbreviated row).
    @Test func anAbbreviatedReasonTakesItsValue() {
        for args in [["worktree", "add", "--lock", "--reas", "r", "/w/-x"], ["worktree", "add", "--lock", "--rea", "r", "/w/-x"],
                     ["worktree", "add", "--lock", "--reason=r", "/w/-x"], ["worktree", "add", "--lock", "--r", "r", "/w/-x"],
                     ["worktree", "add", "--lock", "--re", "r", "/w/-x"], ["worktree", "add", "--lock", "--reaso", "r", "/w/-x"]] {
            let result = HostGitHardening.prepare(g2Request(args))
            guard case .failure(.verbRefusedInProfile(let argument)) = result else {
                Issue.record("\(args): expected verbRefusedInProfile, got \(result)")
                continue
            }
            #expect(argument == "worktree add", "\(args)")
        }
        #expect((try? HostGitHardening.prepare(
            g2Request(["worktree", "add", "--lock", "--reas", "r", "/w/lane"])).get()) != nil)
    }

    // MARK: RC6f-10: symbolic-ref

    /// `symbolic-ref -qd HEAD` and `--del HEAD` delete HEAD: hook-firing, never `.read`; `-q HEAD` and `--short HEAD`
    /// read; a second operand writes.
    /// Revert (proof): HostGitHardening.swift `isReadForm`, the `symbolic-ref` arm back to the exact
    /// `-d`/`--delete`/`-m` test and `positionals(rest).count <= 1`.
    @Test func symbolicRefDeleteFormsAreWrites() {
        for args in [["symbolic-ref", "-qd", "HEAD"], ["symbolic-ref", "--del", "HEAD"], ["symbolic-ref", "-d", "HEAD"],
                     ["symbolic-ref", "HEAD", "refs/heads/x"], ["symbolic-ref", "--delete", "HEAD"]] {
            #expect(HostGitHardening.verbClass(of: args) == .hookFiring, "\(args)")
        }
        for args in [["symbolic-ref", "-q", "HEAD"], ["symbolic-ref", "--short", "HEAD"], ["symbolic-ref", "HEAD"]] {
            #expect(HostGitHardening.verbClass(of: args) == .read, "\(args)")
        }
    }
}

// MARK: - The programs probe and the signing pin through real git

#if DEBUG && !os(Windows)
@Suite("Round 6g: the programs probe and the signing pin through the runner (W2)", .serialized)
struct RoundSixGProgramsRunnerTests {
    init() { TestProcessGuards.install() }

    /// Inside a root, the repository's own config includes a named pipe (`[include] path = <fifo>`); the user's global
    /// file (bound, never the real home) names `credential.helper = store`. The programs probe through the real runner
    /// (`inertProbe`, DEBUG probe bound 3 s) answers at once with the user's helper: git never opens the pipe (the user's
    /// scopes come from the empty folder and `--global`, the repository's own records from `--no-includes`, all with
    /// `--no-pager`). With the single `--includes` call git waits on the pipe until the 3 s bound and the result is
    /// `probeFailed`.
    /// Round 6h (review Y, Y-T2): the proof is a watcher on the pipe (`RoundSixHFifoWatch`, the listing test's own: its
    /// non-blocking write-open succeeds only while a reader is inside `open`, so it counts git's open and lets git go on)
    /// rather than the elapsed time, which a loaded Mac's process starts made flaky. Probe bound 60 s (the product's).
    /// Revert (proof): HostGitUserPrograms.swift `programs`, `if inside {` → `if false {` (the watcher counts git's open).
    @Test(.timeLimit(.minutes(3))) func aFifoIncludeNeverReachesTheProgramsProbe() async throws {
        let f = try G2Fixture()
        defer { f.cleanup() }
        let fifo = f.scratch + "/include-pipe"
        try f.plain(["config", "include.path", fifo])
        #expect(mkfifo(fifo, 0o600) == 0)
        let global = f.scratch + "/user-gitconfig"
        try "[credential]\n\thelper = store\n".write(toFile: global, atomically: true, encoding: .utf8)
        let watch = RoundSixHFifoWatch(fifo)
        watch.start()
        let programs = try await GitRunner.HostGitTestHooks.$probeTimeout.withValue(60) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                try await f.scope {
                    let probe = await f.runner.inertProbe(trust: f.trust())
                    return await HostGitUserProgramCache().programs(location: f.location, trust: f.trust(), probe: probe)
                }
            }
        }
        watch.stop()
        #expect(watch.opened == 0, "a process opened the pipe the repository's config includes")
        #expect(!programs.probeFailed)
        // `contains`: the machine's system file (read by the listing in the empty folder) may name its own helper.
        #expect(programs.credentialHelpers.contains(HostGitKeyValue(key: "credential.helper", value: "store")))
        // No probe call follows the repository's includes: every config call is `--global`, `--no-includes`, or runs
        // outside the repository (the empty folder).
        for call in f.calls(verb: "config") {
            #expect(call.contains("--no-pager"), "\(call)")
            let followsIncludes = call.contains("--includes") && !call.contains("--global")
            #expect(!followsIncludes || !call.contains("CWD " + f.repo), "\(call)")
        }
    }

    /// The user signs by default key (global `commit.gpgsign=true`, a stand-in `gpg.program`, global `user.email` =
    /// `me@example.invalid`, no key); the repository (inside a root) sets `committer.email = work@example.invalid` (its
    /// `user.email` is the user's own address). A commit through the runner asks the stand-in for `<me@example.invalid>`,
    /// and the `signingSkipped` notice `pinned-identity` (M45) is told. This also proves the probe lists
    /// `committer.email` (`keyPattern`) through the inside-roots `--no-includes` call.
    /// Revert (proof): HostGitHardening.swift `signingPlan`, `noticeDetail: told ? "pinned-identity" : nil` →
    /// `noticeDetail: nil` (also fails with `committer\\.email` dropped from `keyPattern`).
    @Test func theProjectsOtherCommitterAddressIsToldOnCommit() async throws {
        let f = try G2Fixture()
        defer { f.cleanup() }
        try f.plain(["config", "user.email", "me@example.invalid"])
        try f.plain(["config", "committer.email", "work@example.invalid"])
        try f.plain(["config", "--unset", "commit.gpgsign"])
        let userBin = try f.directory("user-bin")
        let signed = f.scratch + "/gpg-calls.log"
        let program = userBin + "/gpg-standin"
        try f.script(program, """
            #!/bin/sh
            for a in "$@"; do printf '%s\\n' "$a" >> '\(signed)'; done
            cat > /dev/null
            printf '\\n[GNUPG:] SIG_CREATED D 1 8 00 1 W2G\\n' >&2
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
        let capture = HostGitLogCapture()
        let result = try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await f.scope(capture: capture) {
                try await f.runner.run(["commit", "--allow-empty", "-m", "signed"], in: f.repo)
            }
        }
        #expect(result.ok, "\(result.stderr)")
        let lines = f.lines(signed)
        let flag = try #require(lines.firstIndex(of: "-bsau"), "the signing program was not asked: \(lines)")
        try #require(flag + 1 < lines.count)
        #expect(lines[flag + 1] == "<me@example.invalid>")
        let told = capture.notices.filter { $0.kind == .signingSkipped }.map(\.detail)
        #expect(told.contains("pinned-identity"), "\(told)")
        // The notice names no address.
        #expect(capture.lines.allSatisfy { !$0.line.contains("example.invalid") })
    }
}
#endif

// MARK: - Helpers (this file only)

private let g2WorkTree = "/nucleic-tests/w2g/agent/project"
private let g2Common = "/nucleic-tests/w2g/agent/project/.git"
private let g2Profile = "/nucleic-tests/w2g/data/host-git/0123456789abcdef/main"
private let g2SigningOn = [("commit.gpgsign", "true"), ("gpg.program", "/nucleic-tests/w2g/user/gpg")]
private let g2Defaults = HostGitHardening.SigningDefaultPrograms(
    gpg: "/nucleic-tests/w2g/bin/gpg", gpgsm: "/nucleic-tests/w2g/bin/gpgsm", sshKeygen: "/nucleic-tests/w2g/bin/ssh-keygen")

private func g2Location() -> HostGitLocation {
    HostGitLocation(workTree: g2WorkTree, gitDirectory: g2Common, commonDirectory: g2Common, isLinkedWorktree: false)
}

private func g2Trust(exempt: Bool = false) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [g2Common], agentWritableRoots: ["/nucleic-tests/w2g/agent"],
                         exemptCommonDirectories: exempt ? [g2Common] : [])
}

private func g2Programs(_ signing: [(String, String)] = g2SigningOn) -> HostGitUserPrograms {
    var programs = HostGitUserPrograms.none
    programs.signing = signing.map { HostGitKeyValue(key: $0.0, value: $0.1) }
    return programs
}

/// `signingPlan` for the fixed project: the user's signing `user`, the user's address `email`, the repository's own
/// committer address `repository`.
private func g2Plan(
    _ arguments: [String] = ["commit", "-m", "x"], caller: [String: String] = [:],
    user: [(String, String)] = g2SigningOn, email: String? = "me@example.invalid", repository: String? = nil,
    exempt: Bool = false
) -> HostGitHardening.SigningPlan {
    var programs = g2Programs(user)
    programs.userEmail = email
    programs.repositoryCommitterEmail = repository
    return HostGitHardening.signingPlan(
        arguments: arguments, callerEnvironment: caller, userPrograms: programs, keepsRepositoryPrograms: exempt,
        defaultPrograms: g2Defaults)
}

private func g2Pinned(_ key: String) -> HostGitHardening.SigningPlan {
    .init(decision: .signed(key: key), fallback: false, noticeDetail: nil, pinnedKeyIdentity: key)
}

/// A request for `prepare` at the fixed project.
private func g2Request(
    _ arguments: [String], programs: HostGitUserPrograms = .none, exempt: Bool = false
) -> HostGitSpawnRequest {
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: true)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: g2Profile, globalConfigPath: g2Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: [:], inheritedEnvironment: [:], cwd: g2WorkTree,
        location: g2Location(), profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/w2g/data/host-git/global", userPrograms: programs, gitLFSPath: nil,
        policy: .standard, trust: g2Trust(exempt: exempt), extraPins: [], keepsRepositoryPrograms: exempt)
}

/// The leading `-c` pairs of a prepared argv (location options skipped), in order.
private func g2LeadingPins(_ arguments: [String]) -> [(key: String, value: String)] {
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

/// One record of the probe's `-z` output: `<scope>\0<origin>\0<key>[\n<value>]\0`.
private func g2Record(_ scope: String, _ origin: String, _ key: String, _ value: String?) -> String {
    "\(scope)\u{0}\(origin)\u{0}\(key)" + (value.map { "\n" + $0 } ?? "") + "\u{0}"
}

#if DEBUG && !os(Windows)
/// A throwaway agent root holding one repository (inside the root, recorded), a data root, and a recording stand-in
/// `git` that answers `version`, logs `CWD <pwd -P>` and its arguments, then runs the real git. Used from one test task.
private final class G2Fixture {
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
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6g-w2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = G2Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin, repo] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = G2Fixture.findRealGit() else {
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

    func scope<T: Sendable>(capture: HostGitLogCapture? = nil, _ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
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
        return text.split(separator: "\n").map(String.init)
    }

    /// The logged calls whose verb is `verb`: each call's lines (`CWD <dir>` first, then its arguments).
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
            } else if line.hasPrefix("CWD ") {
                current?.append(line)
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { call in
            var index = call.first?.hasPrefix("CWD ") == true ? 1 : 0
            while index < call.count {
                guard call[index].utf8.first == 0x2D else { return call[index] == verb }
                index += withValue.contains(call[index]) ? 2 : 1
            }
            return false
        }
    }

    /// Plain git in the repository (never the runner); throws on a non-zero exit. Bounded: killed after 60 s.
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
        let box = G2ProcessBox(process)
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
private final class G2ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
