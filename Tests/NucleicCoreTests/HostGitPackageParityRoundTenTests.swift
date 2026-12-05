// Round 10 (H3 landing 1, writer R10-WAPP; `.orchestra-notes/h3-sdk-fix-10-wapp.md`, plan section 5.6): the app's git runner
// and the package's PUBLIC `HydrangeaCore.GitRunner` are asked the same rows, with the same argv, in the same kind of
// throwaway repository, and must give the same CLASS of outcome: refused before git was spawned (the call threw and the
// stand-in `git` saw no call carrying the row's token), ran (the call returned and the stand-in saw it), or threw after
// git was spawned (git ran, then the runner threw). The two runners are two copies of one rule; before this suite their
// parity was asserted only by comments and constants. The rows are the twin rows of round 10:
// - P1 `worktree add`: six forms with a dash second operand (`-m` after `--` or `--end-of-options`, as the round-10
//   writer of the package corrected the plan's rows) are refused by both; two honest forms run on both.
// - P2 `update-index <file> --force-remove` (a path BEFORE the flag, and the flag cleared again) while the repository
//   makes staging unavailable (its `core.excludesFile` names a file outside the repository): both refuse it; both
//   still run a read and the package's own `--force-remove -- <path>`; with the key gone, both run it.
// - P3 `ls-remote -b origin <file>` (`-b` is `--branches` there, `origin` is the remote, the file is a real bundle
//   outside the repository): both keep the `--upload-pack=git-upload-pack` pin and give git no `file` transport, and a
//   planted `remote.origin.uploadpack` program never ran. Control: `ls-remote <bundle>` is a bundle for both (no pin,
//   `file` allowed), so the observation can tell the two apart.
// - P4 a state file git reads whole, past both runners' bounds (16 KiB; the app's is 4 KiB, the package's 8 KiB): an
//   oversized `CHERRY_PICK_HEAD` refuses `status`, a sibling worktree's oversized `rebase-merge/onto` refuses
//   `branch -D`, an oversized `rebase-merge/orig-head` refuses `rebase --abort`; each row first runs the same call with
//   the same file made small (both run), so only the size differs. The plan's "sibling `rebase-merge/orig-head`" is
//   not asserted: the app bounds `orig-head` for the call's own worktree only (git was measured to read it there),
//   the package bounds it in every admin folder, so a sibling's is a stated difference, not parity.
// - P5 a write that floods standard error past both runners' lowered DEBUG limits (64 KiB; the flood is 512 KiB):
//   both run git to its end (the index changed) and both throw `output too large` afterwards (the drain of round 10:
//   H3-D178 in the app, H3-D228 in the package).
//
// The package's own DEBUG task-locals are internal, and its public `run` has no `outputLimit`, so the file imports
// `HydrangeaCore` with `@testable` (nine other files of this target already do), for EXACTLY three names, all in the one
// file-private helper `r10SdkScope`: `HostGitSDKProfile.$testUserGlobalConfig` and `$testConfigHome` (the owner's rule:
// no test reads the real user's git files; the package's profile builder lists the user's global config from the
// inherited environment on every profiled call unless these two are set to files and folders of the test's scratch
// folder) and `HostGitHardening.$testDefaultCapturedOutputLimit` (P5's lowered limit). The calls themselves go through
// the public `GitRunner.run`. The app side keeps the real home out with the process guards' empty global file, bound
// again here to the scratch folder (`HostGitTestHooks.$userGlobalConfig`, `HostGitReadRepository.$testUserFileEnvironment`).
//
// Real git only, in throwaway repositories below `nucleic-tests-r10-<8 hex>` (removed in `defer`), with an empty global
// config and no system config, a recording stand-in `git` in `<scratch>/bin` (it logs each call, floods standard error
// for `rm`, and runs the real git), a made-up identity, the app's own data root and trust snapshot per fixture. The
// planted upload-pack program writes only a marker inside the scratch folder. Every child has a bound and every test a
// time limit. Names carry no secret, token or key. POSIX and DEBUG only.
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

@testable import HydrangeaCore
@testable import NucleicCore

@Suite("Host git: package parity, round ten", .serialized)
struct HostGitPackageParityRoundTenTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: P1: `worktree add`

    /// Six forms whose second operand starts with `-` (git's commit-ish: `-m` there let git rename the current branch
    /// through its guess of a remote branch, measured by the app's round 6j) are refused by BOTH runners before git is
    /// spawned: `-m` comes after `--` or `--end-of-options` (before them it is an option, not an operand), under no
    /// option, `-b nb`, `--detach --no-detach` and `--orphan --no-orphan`. Two honest forms run on both, make the
    /// worktree, and exit 0: `-b nb <dir> main` and `--end-of-options <dir> other`.
    /// Revert (proof, row r10-wapp-P1), either side alone, then the refused rows are spawned and the test fails:
    /// app: HostGitHardening.swift, in `forwardedBranchName`, delete the line
    /// `if operands.count >= 2, operands[1].utf8.first == 0x2D { return "worktree add" }`;
    /// package: hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift, in `forwardedBranchName`, delete the line
    /// `if operands.count >= 2, operands[1].utf8.first == 0x2D { return true }`.
    @Test(.timeLimit(.minutes(5))) func p1WorktreeAddWithADashSecondOperandIsRefusedByBoth() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture { try $0.makeRepository() }

        let refused: [(String, @Sendable (String) -> [String])] = [
            ("r10-lane-1", { ["worktree", "add", "--end-of-options", $0, "-m"] }),
            ("r10-lane-2", { ["worktree", "add", $0, "--", "-m"] }),
            ("r10-lane-3", { ["worktree", "add", "-b", "nb", "--", $0, "-m"] }),
            ("r10-lane-4", { ["worktree", "add", "--detach", "--no-detach", "--", $0, "-m"] }),
            ("r10-lane-5", { ["worktree", "add", "--orphan", "--no-orphan", "--", $0, "-m"] }),
            ("r10-lane-6", { ["worktree", "add", "--detach", "--end-of-options", $0, "-m"] }),
        ]
        for (name, form) in refused {
            let results = await pair.drive({ form($0.agent + "/" + name) }, token: name)
            r10Expect(results, .refused, "worktree add form for \(name)")
        }

        let honest: [(String, @Sendable (String) -> [String])] = [
            ("r10-lane-7", { ["worktree", "add", "-b", "nb", $0, "main"] }),
            ("r10-lane-8", { ["worktree", "add", "--end-of-options", $0, "other"] }),
        ]
        for (name, form) in honest {
            let results = await pair.drive({ form($0.agent + "/" + name) }, token: name)
            r10Expect(results, .ran, "honest worktree add form for \(name)")
            #expect(results.app.status == 0, "app: \(results.app.summary)")
            #expect(results.sdk.status == 0, "package: \(results.sdk.summary)")
            for fixture in pair.both {
                #expect(
                    FileManager.default.fileExists(atPath: fixture.agent + "/" + name + "/.git"),
                    "\(fixture.label): no worktree at \(name)")
            }
        }
    }

    // MARK: P2: `update-index --force-remove` while staging is unavailable

    /// The repository's `core.excludesFile` names a file outside it (and outside the agent folder), which makes staging
    /// unavailable in both profiles. Then both refuse `update-index f1.txt --force-remove` and
    /// `update-index --force-remove --no-force-remove f1.txt` (a path before the flag, a path after the flag cleared:
    /// both stage a path) before git is spawned; both still run a read (`status`) and the call both runners make
    /// themselves, `update-index --force-remove -- f2.txt` (it only removes entries). With the key unset the first form
    /// runs on both, so the refusal is the unavailable staging and not the form. Both profiles are put in that state by
    /// the same repository config, through public calls only.
    /// Revert (proof, row r10-wapp-P2), either side alone, then the two refused rows run and the test fails: add as the
    /// first line of `updateIndexStagesAPath` the line `guard !rest.contains("--force-remove") else { return false }`, in
    /// app: Sources/NucleicCore/Git/HostGitHardening.swift (private static func updateIndexStagesAPath);
    /// package: hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift (fileprivate static func updateIndexStagesAPath).
    @Test(.timeLimit(.minutes(5))) func p2UpdateIndexForceRemoveIsStagingForBothWhileStagingIsUnavailable() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture {
            try $0.makeRepository()
            try $0.plain(["config", "core.excludesFile", $0.elsewhere + "/r10-ignore"])
        }

        let read = await pair.drive({ _ in ["status", "--short", "--", "r10-read"] }, token: "r10-read")
        r10Expect(read, .ran, "a read while staging is unavailable")

        let before = await pair.drive({ _ in ["update-index", "f1.txt", "--force-remove"] }, token: "update-index")
        r10Expect(before, .refused, "update-index f1.txt --force-remove while staging is unavailable")
        let cleared = await pair.drive(
            { _ in ["update-index", "--force-remove", "--no-force-remove", "f1.txt"] }, token: "update-index")
        r10Expect(cleared, .refused, "update-index --force-remove --no-force-remove f1.txt while staging is unavailable")

        let removing = await pair.drive(
            { _ in ["update-index", "--force-remove", "--", "f2.txt"] }, token: "update-index")
        r10Expect(removing, .ran, "update-index --force-remove -- f2.txt (only removes) while staging is unavailable")

        try pair.eachFixture { try $0.plain(["config", "--unset", "core.excludesFile"]) }
        let available = await pair.drive({ _ in ["update-index", "f1.txt", "--force-remove"] }, token: "update-index")
        r10Expect(available, .ran, "update-index f1.txt --force-remove with staging available")
    }

    // MARK: P3: `ls-remote -b origin <file>` keeps the upload-pack pin

    /// `-b` is `--branches` for `ls-remote`, so `origin` is the repository and the real bundle file after it is only a
    /// pattern: both runners keep `--upload-pack=git-upload-pack` on the spawned call and give git no `file` transport
    /// (the stand-in logs the call's arguments and its `GIT_ALLOW_PROTOCOL`), and the program planted as
    /// `remote.origin.uploadpack` never ran (its marker file is absent). Control: `ls-remote <bundle>` is a bundle for
    /// both: no pin, and `file` allowed. (The marker alone would not bite: both profiles also drop the repository's
    /// `remote.origin.uploadpack` from the config git sees, so the arguments and the transport are what is compared.)
    /// Revert (proof, row r10-wapp-P3), either side alone, then the `-b` call is read as a bundle (no pin, `file`):
    /// app: HostGitHardening.swift, in `sourceOptions(verb:)`, `case "ls-remote"`: change the returned
    /// `(["-o", "--server-option", "--upload-pack", "--sort"], flags)` to
    /// `(["-o", "--server-option", "--upload-pack", "--sort", "-b"], flags)`;
    /// package: hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift, in `isBundleSource`, replace
    /// `sourceArgument(verb: verb, rest: rest)` by `positionalArguments(rest, valued: sourceOptionsWithValue).first`.
    // Landing 1b, class T: the parity of the shared hardening pins is the subject; the app side runs where the origin pin does
    // not govern (the same as a trust without roots). The declared difference inside a root is the next test.
    @Test(.pinIgnored, .timeLimit(.minutes(5))) func p3LsRemoteBranchesKeepsTheUploadPackPinForBoth() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture {
            try $0.makeRepository()
            try $0.addOrigin()
            try $0.plantUploadPack()
        }

        let pinned = await pair.drive({ ["ls-remote", "-b", "origin", $0.bundle] }, token: "ls-remote")
        r10Expect(pinned, .ran, "ls-remote -b origin <bundle>")
        for (label, result) in [("app", pinned.app), ("package", pinned.sdk)] {
            guard let call = result.spawned.first else {
                Issue.record("\(label): the stand-in saw no ls-remote call: \(result.summary)")
                continue
            }
            #expect(call.args.contains("--upload-pack=git-upload-pack"), "\(label): not pinned: \(call.args)")
            #expect(call.proto != "unset", "\(label): no GIT_ALLOW_PROTOCOL was given (git would allow file): \(call.args)")
            #expect(!call.allowsFile, "\(label): file transport allowed: \(call.proto)")
        }
        for fixture in pair.both {
            #expect(!FileManager.default.fileExists(atPath: fixture.marker), "\(fixture.label): the planted program ran")
        }

        let control = await pair.drive({ ["ls-remote", $0.bundle] }, token: "ls-remote")
        r10Expect(control, .ran, "ls-remote <bundle>")
        for (label, result) in [("app", control.app), ("package", control.sdk)] {
            guard let call = result.spawned.first else {
                Issue.record("\(label): the stand-in saw no ls-remote call: \(result.summary)")
                continue
            }
            #expect(!call.args.contains("--upload-pack="), "\(label): a bundle source was pinned: \(call.args)")
            #expect(call.allowsFile, "\(label): a bundle source got no file transport: \(call.proto)")
        }
    }

    // Landing 1b, class P (the supervisor approved it): a DECLARED DIFFERENCE. The hydrangea package is unchanged by the origin
    // pin and runs `ls-remote` by remote name; the app, for a location inside an agent-writable root that is not exempt (the
    // fixtures of this suite), refuses a by-name `ls-remote` before git starts (the address the pin names is the only
    // destination of the app's own network calls there). Old expectation (the test above, without the pin): both runners
    // run the call; new: the app refuses (`refused`), the package runs it (`ran`).
    @Test(.timeLimit(.minutes(5))) func p3aByNameLsRemoteIsRefusedByTheAppInsideARootNotByThePackage() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture {
            try $0.makeRepository()
            try $0.addOrigin()
        }
        let results = await pair.drive({ ["ls-remote", "-b", "origin", $0.bundle] }, token: "ls-remote")
        #expect(results.app.kind == .refused, "app: \(results.app.summary)")
        #expect(results.sdk.kind == .ran, "package: \(results.sdk.summary)")
    }

    // MARK: P4: state files git reads whole

    /// Past the bounds of both runners (16 KiB against the app's 4 KiB and the package's 8 KiB) three state files refuse
    /// the call that reads them, before git is spawned, on both: `<C>/CHERRY_PICK_HEAD` refuses `status`; a sibling
    /// worktree's `rebase-merge/onto` (`<C>/worktrees/sib/…`) refuses `branch -D` from the main worktree; the main
    /// worktree's `rebase-merge/orig-head` refuses `rebase --abort`. Each row first runs the same call with the same file
    /// at 14 bytes: both run it (so the repository, the call and the file's kind are fine and only the size differs),
    /// then with 16 KiB: both refuse. The file is removed after its row.
    /// Revert (proof, rows r10-wapp-P4a, P4b, P4c: one edit per row and side; that side then runs the 16 KiB call of that
    /// row and the test fails on it):
    /// app, Sources/NucleicCore/Git/HostGitLocationResolver.swift: P4a delete `"CHERRY_PICK_HEAD", ` from
    /// `pseudoRefsAtLooseRefLimit`; P4b delete the line `("rebase-merge", "onto", looseRefLimit),` of
    /// `otherWorktreeRebaseFiles`; P4c delete the line `(["rebase-merge", "orig-head"], looseRefLimit),` of
    /// `boundedGitStateFiles`;
    /// package, hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift, `boundedStateFiles` (the table is read for
    /// `<C>` and for every admin folder): P4a replace `(["CHERRY_PICK_HEAD"], adminFileLimit, false)` by
    /// `(["CHERRY_PICK_HEAD"], Int.max, false)`; P4b the same for `(["rebase-merge", "onto"], adminFileLimit, false)`;
    /// P4c the same for `(["rebase-merge", "orig-head"], adminFileLimit, false)`.
    @Test(.timeLimit(.minutes(5))) func p4OversizedStateFilesRefuseTheCallThatReadsThemOnBoth() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture {
            try $0.makeRepository()
            try $0.addSibling()
        }

        func row(
            _ title: String, _ makeArgs: @escaping @Sendable (R10Fixture) -> [String], token: String,
            plant: (R10Fixture, Int) throws -> Void, unplant: (R10Fixture) throws -> Void
        ) async throws {
            try pair.eachFixture { try plant($0, 14) }
            let small = await pair.drive(makeArgs, token: token)
            r10Expect(small, .ran, "\(title) with a 14-byte file")
            try pair.eachFixture { try plant($0, 16 << 10) }
            let large = await pair.drive(makeArgs, token: token)
            r10Expect(large, .refused, "\(title) with a 16 KiB file")
            try pair.eachFixture { try unplant($0) }
        }

        try await row(
            "status with CHERRY_PICK_HEAD", { _ in ["status", "--short", "--", "r10-a"] }, token: "r10-a",
            plant: { try r10Fill($0.common + "/CHERRY_PICK_HEAD", bytes: $1) },
            unplant: { try r10Remove($0.common + "/CHERRY_PICK_HEAD") })

        try await row(
            "branch -D with a sibling's rebase-merge/onto", { _ in ["branch", "-D", "r10-b"] }, token: "r10-b",
            plant: {
                let folder = $0.common + "/worktrees/sib/rebase-merge"
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try r10Fill(folder + "/onto", bytes: $1)
            },
            unplant: { try r10Remove($0.common + "/worktrees/sib/rebase-merge") })

        try await row(
            "rebase --abort with rebase-merge/orig-head", { _ in ["rebase", "--abort"] }, token: "rebase",
            plant: {
                let folder = $0.common + "/rebase-merge"
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try r10Fill(folder + "/orig-head", bytes: $1)
            },
            unplant: { try r10Remove($0.common + "/rebase-merge") })
    }

    // MARK: P5: a write that floods past the limit runs to its end

    /// `rm -f --cached -- f1.txt` (a write with a location) whose stand-in prints 512 KiB on standard error before it
    /// runs the real git, against a limit of 64 KiB on each side (the app's `HostGitTestHooks.capturedOutputLimit`, the
    /// package's `testDefaultCapturedOutputLimit`; the profile builders' own probes keep small answers): both runners
    /// do NOT kill it at the limit: git runs to its end (`ls-files` no longer lists `f1.txt`, and still lists
    /// `README.md`) and both throw output-too-large afterwards (the app's `HostGitRefusal.outputTooLarge`, the package's
    /// `readOutputTooLarge`), so the call is `threw after spawn`. The stand-in waits five seconds after the flood, so a
    /// runner that kills at the limit has killed the group before git is exec'd.
    /// Revert (proof, rows r10-wapp-P5 and r10-wapp-1), either side alone, then that side kills the flood, `f1.txt` stays
    /// in the index and the test fails on that side only:
    /// package (r10-wapp-1, r10-wb-1): hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift,
    /// `private static func drainsPastLimit(_ call: HostGitCallState?)`: `call?.drains ?? false` → `false`;
    /// app: Sources/NucleicCore/Git/GitRunner.swift, `private static func drainsPastLimit(_ after:target:)`:
    /// `return drains` → `return false`.
    @Test(.timeLimit(.minutes(5))) func p5AWriteThatFloodsRunsToItsEndAndThrowsOnBoth() async throws {
        let pair = try R10Pair()
        defer { pair.cleanup() }
        try pair.eachFixture { try $0.makeRepository() }

        let results = await pair.drive(
            { _ in ["rm", "-f", "--cached", "--", "f1.txt"] }, token: "--cached", limit: 64 << 10)
        r10Expect(results, .threwAfterSpawn, "rm flooding standard error past the limit")
        #expect(r10IsOutputTooLarge(results.app.error, side: .appRunner), "app: \(results.app.summary)")
        #expect(r10IsOutputTooLarge(results.sdk.error, side: .sdkRunner), "package: \(results.sdk.summary)")
        for fixture in pair.both {
            let listed = try fixture.plain(["ls-files"])
            #expect(!listed.contains("f1.txt"), "\(fixture.label): git did not run to its end: \(listed)")
            #expect(listed.contains("README.md"), "\(fixture.label): \(listed)")
        }
    }
}

// MARK: - Outcome classes

/// What a runner did with one row, as seen by the call's result and by the stand-in `git`'s log.
private enum R10Kind: String, Sendable {
    /// The call threw and the stand-in saw no call carrying the row's token.
    case refused
    /// The call returned and the stand-in saw it.
    case ran
    /// The call threw after the stand-in saw it.
    case threwAfterSpawn
    /// The call returned and the stand-in never saw it (not a class of the rows: a test failure).
    case unexplained
}

private enum R10Side: String, Sendable {
    case appRunner
    case sdkRunner
}

/// One call the stand-in `git` logged: the `GIT_ALLOW_PROTOCOL` it was given (`unset` when none) and its arguments joined by spaces.
private struct R10Call: Sendable {
    let proto: String
    let args: String

    var allowsFile: Bool { proto.split(separator: ":").contains("file") }
}

private struct R10Result {
    let kind: R10Kind
    let status: Int32?
    let error: (any Error)?
    let spawned: [R10Call]
    let args: [String]

    var summary: String {
        let outcome: String
        if let error { outcome = "threw \(error)" } else { outcome = "status \(status.map(String.init) ?? "-")" }
        return "\(kind.rawValue) (\(outcome)); spawned \(spawned.count); argv \(args.joined(separator: " "))"
    }
}

/// Both sides must have the class `kind` and so the same one; the messages say what each did.
private func r10Expect(
    _ results: (app: R10Result, sdk: R10Result), _ kind: R10Kind, _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(results.app.kind == kind, "app, \(what): \(results.app.summary)", sourceLocation: sourceLocation)
    #expect(results.sdk.kind == kind, "package, \(what): \(results.sdk.summary)", sourceLocation: sourceLocation)
    #expect(
        results.app.kind == results.sdk.kind,
        "the runners differ, \(what): app \(results.app.kind.rawValue), package \(results.sdk.kind.rawValue)",
        sourceLocation: sourceLocation)
}

/// Whether `error` is the output-too-large refusal of its side. The package's refusal type has `package` access, so it is
/// told by its case name.
private func r10IsOutputTooLarge(_ error: (any Error)?, side: R10Side) -> Bool {
    guard let error else { return false }
    switch side {
    case .appRunner:
        guard let refusal = error as? NucleicCore.HostGitRefusal else { return false }
        return refusal == .outputTooLarge
    case .sdkRunner: return "\(error)".contains("readOutputTooLarge")
    }
}

// MARK: - Scopes (the one place each runner's test seams are named)

/// The app side: its own data root, a trust snapshot with the fixture's repository recorded and its agent folder the one
/// root, a log capture, the user's global config and default files on the fixture's empty ones, and, with `limit`, the
/// forced limit of every captured stream (the runner's own probes spared).
private func r10AppScope<T: Sendable>(
    _ fixture: R10Fixture, limit: Int?, _ body: () async throws -> T
) async throws -> T {
    try await NucleicCore.NucleicPaths.$testDataRoot.withValue(fixture.dataRoot) {
        try await NucleicCore.HostGitTrust.$override.withValue(fixture.trust()) {
            try await NucleicCore.HostGitNotices.$testCapture.withValue(NucleicCore.HostGitLogCapture()) {
                try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(fixture.globalConfig) {
                    try await NucleicCore.HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": fixture.home]) {
                        try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(limit) {
                            try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimitSparesProbes.withValue(true) {
                                try await body()
                            }
                        }
                    }
                }
            }
        }
    }
}

/// The package side, and the ONLY use of `@testable` access to the package (the owner's ruling for round 10): the
/// package's profile builder lists the user's global git config and names the user's default excludes and attributes
/// files from the inherited environment unless `testUserGlobalConfig` and `testConfigHome` are set, which would make
/// the test read the real user's files; `testDefaultCapturedOutputLimit` is P5's lowered limit (nil: the default). If this
/// function does not compile, nothing else in the file needs `@testable`.
private func r10SdkScope<T: Sendable>(
    _ fixture: R10Fixture, limit: Int?, _ body: () async throws -> T
) async throws -> T {
    try await HydrangeaCore.HostGitSDKProfile.$testUserGlobalConfig.withValue(fixture.globalConfig) {
        try await HydrangeaCore.HostGitSDKProfile.$testConfigHome.withValue(fixture.home + "/config-home") {
            try await HydrangeaCore.HostGitHardening.$testDefaultCapturedOutputLimit.withValue(limit) {
                try await body()
            }
        }
    }
}

// MARK: - Fixtures

private struct R10Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func r10RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func r10Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// `bytes` made-up bytes (the letter `x`) in the file, created or cut to that size.
private func r10Fill(_ path: String, bytes: Int) throws {
    try Data(repeating: UInt8(ascii: "x"), count: bytes).write(to: URL(fileURLWithPath: path))
}

/// Removes the file or folder; a path that is already gone is no failure (git may have cleaned up a state folder it ran on).
private func r10Remove(_ path: String) throws {
    try? FileManager.default.removeItem(atPath: path)
}

/// One runner's world: a scratch folder with a repository of the SAME kind on both sides (`<agent>/repo`, a commit on
/// `main`, a branch `other`, tracked `README.md`, `f1.txt` and `f2.txt`), a recording stand-in `git`, its own data root
/// and its empty global config and home. `scratch` is removed by `cleanup`.
private final class R10Fixture: @unchecked Sendable {
    let side: R10Side
    let scratch: String
    let agent: String
    let outside: String
    let elsewhere: String
    let home: String
    let globalConfig: String
    let bin: String
    let log: String
    let marker: String
    let dataRoot: URL
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var bundle: String { outside + "/r10.bundle" }
    var label: String { side == .appRunner ? "app" : "package" }

    init(side: R10Side) throws {
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-\(tag)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let root = r10RealPath(base)
        self.side = side
        scratch = root
        agent = root + "/agent"
        outside = root + "/outside"
        elsewhere = root + "/elsewhere"
        home = root + "/home"
        globalConfig = root + "/empty-global"
        bin = root + "/bin"
        log = root + "/calls.log"
        marker = root + "/marker-uploadpack"
        dataRoot = URL(fileURLWithPath: root + "/data", isDirectory: true)
        repo = root + "/agent/repo"
        do {
        for folder in [agent, outside, elsewhere, home, bin, root + "/data", root + "/planted"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try r10Write("", to: globalConfig)
        guard let found = R10Fixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: root)
            throw R10Failure(message: "git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        // The stand-in: `git version` goes straight to the real git (the probes of both runners); every other call is
        // logged (the protocol it was allowed and its arguments), a call carrying `rm` first floods standard error with
        // 512 KiB and waits five seconds (so a runner that kills at its limit has killed the group before git runs), then
        // the real git runs.
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then exec '\(found)' version; fi
            printf 'CALL proto=%s args=%s\\n' "${GIT_ALLOW_PROTOCOL-unset}" "$*" >> '\(log)'
            for argument in "$@"; do
              if [ "$argument" = "rm" ]; then
                /usr/bin/head -c 524288 /dev/zero >&2
                /bin/sleep 5
                break
              fi
            done
            exec '\(found)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        } catch {
            try? FileManager.default.removeItem(atPath: root)
            throw error
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> NucleicCore.HostGitTrustSnapshot {
        NucleicCore.HostGitTrustSnapshot(
            recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    /// `<agent>/repo` with one commit on `main`, a branch `other`, and three tracked files, made with plain git.
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try r10Write("r10 readme\n", to: repo + "/README.md")
        try r10Write("r10 one\n", to: repo + "/f1.txt")
        try r10Write("r10 two\n", to: repo + "/f2.txt")
        try plain(["add", "README.md", "f1.txt", "f2.txt"], in: repo)
        try plain(["commit", "-q", "-m", "r10 base"], in: repo)
        try plain(["branch", "other"], in: repo)
    }

    /// A linked worktree `<agent>/sib` on a new branch `sib`: `<C>/worktrees/sib` is its admin folder.
    func addSibling() throws {
        try plain(["worktree", "add", "-q", "-b", "sib", agent + "/sib"], in: repo)
    }

    /// A bare `origin` beside the agent folder, as the repository's remote, and a real bundle of `main` in `outside`.
    func addOrigin() throws {
        let origin = scratch + "/origin.git"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        try plain(["init", "-q", "--bare"], in: origin)
        try plain(["remote", "add", "origin", origin], in: repo)
        try plain(["bundle", "create", bundle, "main"], in: repo)
    }

    /// A program writing `marker` as the repository's `remote.origin.uploadpack`.
    func plantUploadPack() throws {
        let program = scratch + "/planted/r10-upload-pack"
        try r10Write("#!/bin/sh\n: > '\(marker)'\nexit 1\n", to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program)
        try plain(["config", "remote.origin.uploadpack", program], in: repo)
    }

    /// Plain git (never a runner) with no system or global config and `HOME` in the scratch folder; its standard output.
    /// Bounded: 60 s, then terminated and thrown.
    @discardableResult
    func plain(_ args: [String], in cwd: String? = nil) throws -> String {
        let outputPath = scratch + "/plain-output-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: outputPath) }
        guard FileManager.default.createFile(atPath: outputPath, contents: nil) else {
            throw R10Failure(message: "cannot create \(outputPath)")
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outputPath))
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd ?? repo)
        process.environment = [
            "HOME": home, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "r10", "GIT_AUTHOR_EMAIL": "r10@test.invalid",
            "GIT_COMMITTER_NAME": "r10", "GIT_COMMITTER_EMAIL": "r10@test.invalid",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + 60) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw R10Failure(message: "git \(args.first ?? "") timed out")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw R10Failure(message: "git \(args.first ?? "") exited \(process.terminationStatus)")
        }
        return String(decoding: FileManager.default.contents(atPath: outputPath) ?? Data(), as: UTF8.self)
    }

    /// The calls the stand-in has logged so far, in order.
    func calls() -> [R10Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [R10Call] = []
        for line in text.split(separator: "\n") where line.hasPrefix("CALL proto=") {
            let rest = line.dropFirst("CALL proto=".count)
            guard let split = rest.range(of: " args=") else { continue }
            calls.append(R10Call(proto: String(rest[..<split.lowerBound]), args: String(rest[split.upperBound...])))
        }
        return calls
    }

    /// One call of this side's runner (`run` of its public entry point, bound 120 s), classified by what the stand-in saw
    /// of it: a call "carries the token" when its logged arguments contain it.
    func drive(_ args: [String], token: String, cwd: String? = nil, limit: Int? = nil) async -> R10Result {
        let started = calls().count
        let runIn = cwd ?? repo
        let executable = bin + "/git"
        var status: Int32?
        var thrown: (any Error)?
        do {
            switch side {
            case .appRunner:
                let runner = NucleicCore.GitRunner(executable: executable)
                status = try await r10AppScope(self, limit: limit) {
                    try await runner.run(args, in: runIn, timeout: 120).status
                }
            case .sdkRunner:
                let runner = HydrangeaCore.GitRunner(executable: executable)
                status = try await r10SdkScope(self, limit: limit) {
                    try await runner.run(args, in: runIn, timeout: 120).status
                }
            }
        } catch {
            thrown = error
        }
        let spawned = calls().dropFirst(started).filter { $0.args.contains(token) }
        let kind: R10Kind
        if thrown != nil {
            kind = spawned.isEmpty ? .refused : .threwAfterSpawn
        } else {
            kind = spawned.isEmpty ? .unexplained : .ran
        }
        return R10Result(kind: kind, status: status, error: thrown, spawned: Array(spawned), args: args)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return r10RealPath(candidate) }
        }
        return nil
    }
}

/// The two fixtures of one row: the app's and the package's, built the same way.
private struct R10Pair {
    let app: R10Fixture
    let sdk: R10Fixture

    var both: [R10Fixture] { [app, sdk] }

    init() throws {
        let first = try R10Fixture(side: .appRunner)
        let second: R10Fixture
        do {
            second = try R10Fixture(side: .sdkRunner)
        } catch {
            first.cleanup()
            throw error
        }
        app = first
        sdk = second
    }

    func cleanup() {
        for fixture in both { fixture.cleanup() }
    }

    /// `body` on each fixture, the app's first.
    func eachFixture(_ body: (R10Fixture) throws -> Void) throws {
        for fixture in both { try body(fixture) }
    }

    /// The same row on both sides (the arguments built per fixture, since each has its own folders), the app's first.
    func drive(
        _ makeArgs: (R10Fixture) -> [String], token: String, limit: Int? = nil
    ) async -> (app: R10Result, sdk: R10Result) {
        let first = await app.drive(makeArgs(app), token: token, limit: limit)
        let second = await sdk.drive(makeArgs(sdk), token: token, limit: limit)
        return (first, second)
    }
}
#endif
