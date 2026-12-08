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

    // MARK: Item 2, rerere off (delta review 6, R6-2)

    // MARK: Item 5, `init` and `clone` walked by identity (delta review 7, F2 and F4)

    // MARK: Item 3, `http.*` for an exempt repository (honest-use review H2-6)

    // MARK: Item 4, the unsigned fallback (honest-use review H1-2)

    // MARK: Item 6, the notices' detail codes and the `git:` remote

}

// MARK: - The signing entry point (wave 1b: `.orchestra-notes/h3-6d-w1b.md`)

// MARK: - The wiring: the named unknown extension and the `lfs/` walk around git-lfs (`.orchestra-notes/h3-6d-wiring.md`)

@Suite("Round 6d: the unknown extension's name and the LFS folder walk in the runner")
struct RoundSixDWiringTests {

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
