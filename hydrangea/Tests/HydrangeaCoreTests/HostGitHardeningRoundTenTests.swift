import Foundation
import Testing

@testable import HydrangeaCore

// h3-sdk-fix-10, writer R10-WA1 (classifiers, bundle source, environment): the package's `worktree add` scan reads
// every argument (P10-1, TW-Y6i-4), `update-index --force-remove` is read in order (P10-2), the source of a fetch,
// pull, clone or ls-remote is found only after options known exactly for the verb (P10-3), a bundle under a firmlink
// spelling of the repository is no bundle on macOS (P10-10), `sparse-checkout` and `bisect` count as staging (R9-6,
// TW-Y6i-7), and a call with no location gets the trace2 lock, every call `GIT_ADVICE=0` (P10-7, P10-9b). Every test is
// pure (argument and environment arithmetic through `prepare`, `isBundleSource` and `stagesOrChecksOut`) over made-up
// values and throwaway folders named `nucleic-tests-r10-<8 hex>`; no git is run, no child is started. The report
// (`h3-sdk-fix-10-wa1.md`) names for each test the one edit that makes it fail.

#if !os(Windows)
@Suite("Host git (SDK): round ten, classifiers, bundle source and environment", .serialized)
struct ClassifiersRoundTenTests {
    // MARK: P10-1, TW-Y6i-4: `worktree add` is read whole

    /// Protects `forwardedBranchName`'s scan of EVERY argument: an explicit `-b`/`-B` name starting with `-` anywhere
    /// refuses (a second `-B -x` after a harmless `-b ok`; a `-b -x` after the operand); `--no-detach` and `--no-orphan`
    /// (exact or abbreviated) clear the exemption `--detach` and `--orphan` give the DERIVED name, so `<dir>/-x` is
    /// refused after them; the honest forms stay prepared: the package's own `--no-checkout --detach <path> <oid>`, a
    /// derived-name-free `<dir>/--x` with `-b nb` after it, and `--detach <dir>/-x`. Fails with the explicit-name block
    /// of `forwardedBranchName` back to `return named.first == UInt8(ascii: "-")` (the first explicit name ends the scan:
    /// the `-b ok … -B -x` row is prepared). Both platforms.
    @Test(.timeLimit(.minutes(1))) func aWorktreeAddReadsEveryArgumentBeforeDeciding() {
        let dir = "/w/lane"
        let oid = String(repeating: "ab", count: 20)
        let refused: [[String]] = [
            ["worktree", "add", "-b", "ok", dir, "-B", "-x"],
            ["worktree", "add", dir, "-b", "-x"],
            ["worktree", "add", "--detach", "--no-detach", dir + "/-x"],
            ["worktree", "add", "--orphan", "--no-orph", dir + "/-x"],
        ]
        for args in refused {
            #expect(r10Prepare(args).r10Failure == .verbRefusedInProfile, "\(args)")
        }
        let prepared: [[String]] = [
            ["worktree", "add", "--no-checkout", "--detach", dir, oid],
            ["worktree", "add", dir + "/--x", "-b", "nb"],
            ["worktree", "add", "--detach", dir + "/-x"],
        ]
        for args in prepared {
            #expect(r10Prepare(args).r10Success != nil, "\(args)")
        }
    }

    /// Protects the line of `forwardedBranchName` after the scan, `operands.count >= 2, operands[1]` starting with `-`:
    /// a second operand (git's commit-ish) that starts with `-` is refused whatever the options say. git's guess of a
    /// remote branch runs a child `git branch` with that word as an option (measured on Apple git 2.54 by the app's
    /// round 6j: `-b nb`, `--detach --no-detach` and `--orphan --no-orphan` with `-m` there let git rename the current
    /// branch). The word comes after `--` or `--end-of-options` (before them `-m` is an option, not an operand). The
    /// honest `-b nb <dir> main` stays prepared. Fails with that line deleted (every refused row is prepared). Both
    /// platforms.
    @Test(.timeLimit(.minutes(1))) func aDashSecondOperandIsRefusedWhateverTheOptions() {
        let dir = "/w/lane"
        let refused: [[String]] = [
            ["worktree", "add", "--end-of-options", dir, "-m"],
            ["worktree", "add", dir, "--", "-m"],
            ["worktree", "add", "-b", "nb", "--", dir, "-m"],
            ["worktree", "add", "--detach", "--no-detach", "--", dir, "-m"],
            ["worktree", "add", "--orphan", "--no-orphan", "--", dir, "-m"],
            ["worktree", "add", "--detach", "--end-of-options", dir, "-m"],
        ]
        for args in refused {
            #expect(r10Prepare(args).r10Failure == .verbRefusedInProfile, "\(args)")
        }
        let prepared: [[String]] = [
            ["worktree", "add", "-b", "nb", dir, "main"],
            ["worktree", "add", "--end-of-options", dir, "main"],
        ]
        for args in prepared {
            #expect(r10Prepare(args).r10Success != nil, "\(args)")
        }
    }

    // MARK: P10-2: `--force-remove` is read in order

    /// Protects `updateIndexStagesAPath`'s in-order rule (the app's round 6i): `--force-remove` holds for the paths AFTER
    /// it, until an argument of at least 6 bytes that is a byte prefix of `--no-force-remove` clears it. A path before it
    /// (`f --force-remove`), after a clearing `--no-force-remove` or `--no-force`, is staging; the package's own
    /// `--force-remove -- <paths>` is not, nor is `-g` or a path while it holds, nor is a 5-byte `--no-` (too short to
    /// clear it). Fails with `guard !rest.contains("--force-remove") else { return false }` back as the first line of
    /// `updateIndexStagesAPath` (the first three staging rows read as not staging). Both platforms.
    @Test(.timeLimit(.minutes(1))) func forceRemoveIsReadInOrder() {
        let staging: [[String]] = [
            ["update-index", "f", "--force-remove"],
            ["update-index", "--force-remove", "--no-force-remove", "f"],
            ["update-index", "--force-remove", "--no-force", "f"],
            ["update-index", "--force-remove", "--no-force-remove", "--", "f"],
            ["update-index", "--force-remove", "--no-f", "--stdin"],
        ]
        for args in staging {
            #expect(HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
        let reading: [[String]] = [
            ["update-index", "--force-remove", "--", "a", "b"],
            ["update-index", "--force-remove", "f"],
            ["update-index", "--force-remove", "-g"],
            ["update-index", "--force-remove", "--no-", "f"],
            ["update-index", "--refresh"],
        ]
        for args in reading {
            #expect(!HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
    }

    // MARK: R9-6, TW-Y6i-7: `sparse-checkout` and `bisect`

    /// Protects `stagingFormsBeyondTheSharedList`'s two new words: `sparse-checkout` (`set`, `add`, `reapply`,
    /// `disable`, `init` re-check out the work tree through the smudge filter) and `bisect` (`start`, `good`, `bad`,
    /// `skip`, `reset` check out) are staging in every form; `status` is not. Fails with the two words dropped from the
    /// list (every staging row reads as not staging). Both platforms.
    @Test(.timeLimit(.minutes(1))) func sparseCheckoutAndBisectAreStaging() {
        let staging: [[String]] = [
            ["sparse-checkout", "set", "a"], ["sparse-checkout", "reapply"], ["sparse-checkout", "disable"],
            ["bisect", "start", "HEAD", "HEAD~1"], ["bisect", "good"], ["bisect", "reset"],
        ]
        for args in staging {
            #expect(HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
        #expect(!HostGitHardening.stagesOrChecksOut(["status"]))
    }

    // MARK: P10-3: a source is decided only after options known exactly for the verb

    /// Protects `sourceArgument(verb:rest:)` as `isBundleSource` and `prepare` use it. A regular file F outside the
    /// repository is a bundle only where it is the source: `ls-remote -b origin F` (`-b` is `--branches` there) and
    /// `fetch -u origin F` (`-u` is `--update-head-ok`) have `origin` as the source, and an option the verb's list does
    /// not know exactly (`--t`, `--ref`) means no bundle, so those rows are false; the package's own `fetch F
    /// refs/heads/b:refs/heads/b`, `--end-of-options F`, `--depth 1 F` and `-q F` are true. Through `prepare`, the `-b`
    /// row keeps its `--upload-pack=git-upload-pack` pin and its `GIT_ALLOW_PROTOCOL` is not `file`, where a bundle
    /// fetch has no pin and gets `file`. Fails with `sourceArgument(verb: verb, rest: rest)` in `isBundleSource` back to
    /// `positionalArguments(rest, valued: sourceOptionsWithValue).first` (the `-b` and `-u` rows read true; the `-b` call
    /// loses its pin). Both platforms.
    @Test(.timeLimit(.minutes(1))) func aBundleIsDecidedOnlyAfterKnownOptions() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r10HandmadeRepository(at: repo)
        let file = root + "/outside/b.bundle"
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        try r10Write("made-up bytes\n", to: file)
        let spec = "refs/heads/b:refs/heads/b"

        let notABundle: [[String]] = [
            ["ls-remote", "-b", "origin", file], ["fetch", "-u", "origin", file], ["ls-remote", "--t", "origin", file],
            ["fetch", "--ref", "x", file],
        ]
        for args in notABundle {
            #expect(!HostGitHardening.isBundleSource(args: args, cwd: repo), "\(args)")
        }
        let bundles: [[String]] = [
            ["fetch", file, spec], ["fetch", "--end-of-options", file], ["fetch", "--depth", "1", file],
            ["fetch", "-q", file],
        ]
        for args in bundles {
            #expect(HostGitHardening.isBundleSource(args: args, cwd: repo), "\(args)")
        }

        let pinned = try #require(r10Prepare(["ls-remote", "-b", "origin", file], cwd: repo).r10Success)
        #expect(pinned.arguments.contains("--upload-pack=git-upload-pack"), "\(pinned.arguments)")
        #expect(pinned.environment["GIT_ALLOW_PROTOCOL"] != "file")
        let bundle = try #require(r10Prepare(["fetch", file, spec], cwd: repo).r10Success)
        #expect(!bundle.arguments.contains("--upload-pack=git-upload-pack"), "\(bundle.arguments)")
        #expect(bundle.environment["GIT_ALLOW_PROTOCOL"] == "file")
    }

    // MARK: P10-10: containment by key

    /// Protects `isBundleSource`'s containment after its rewrite to keys (both platforms): a bundle file inside the work
    /// tree or inside the git directory is no bundle, one outside the repository is. Fails with `containmentKey`
    /// returning `""` for every path (everything is inside every root: the outside row reads false; not one of the
    /// plan's rows, a pin of the shared comparison). Both platforms.
    @Test(.timeLimit(.minutes(1))) func aBundleInsideTheRepositoryIsNoBundle() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r10HandmadeRepository(at: repo)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        let inside = repo + "/b.bundle"
        let inGitDirectory = repo + "/.git/b.bundle"
        let outside = root + "/outside/b.bundle"
        for path in [inside, inGitDirectory, outside] { try r10Write("made-up bytes\n", to: path) }
        let spec = "refs/heads/b:refs/heads/b"
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", inside, spec], cwd: repo))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", inGitDirectory, spec], cwd: repo))
        #expect(HostGitHardening.isBundleSource(args: ["fetch", outside, spec], cwd: repo))
    }

    #if canImport(Darwin)
    /// Darwin only (the firmlink and the volume's letter case exist on macOS alone; on Linux `containmentKey` returns
    /// its input and `aBundleInsideTheRepositoryIsNoBundle` covers the shared comparison). The data volume shows
    /// `/private/var/…` also as `/System/Volumes/Data/private/var/…`, one folder through a firmlink, not a link, so
    /// `realpath` keeps whichever spelling it was given. A bundle file inside the work tree, given under the long
    /// spelling, is no bundle (inside by key); its normal spelling is none either; a file outside the repository under
    /// the long spelling is a bundle. Assumes `realpath` keeps the long spelling it is given (the app measured it).
    /// Fails with `containmentKey` returning `path` on Darwin too: the long-spelling inside row reads true (a bundle: the
    /// source would get `file` and no `--upload-pack` pin). Linux: no bite.
    @Test(.timeLimit(.minutes(1))) func aBundleUnderTheDataVolumeNameOfTheRepositoryIsNoBundle() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r10HandmadeRepository(at: repo)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        let inside = repo + "/b.bundle"
        let outside = root + "/outside/b.bundle"
        for path in [inside, outside] { try r10Write("made-up bytes\n", to: path) }
        let realInside = try #require(HostGitHardening.canonicalPath(inside))
        let realOutside = try #require(HostGitHardening.canonicalPath(outside))
        try #require(realInside.hasPrefix("/private/") || realInside.hasPrefix("/Users/"), "\(realInside)")
        let longInside = "/System/Volumes/Data" + realInside
        let longOutside = "/System/Volumes/Data" + realOutside
        try #require(FileManager.default.fileExists(atPath: longInside), "\(longInside)")
        let spec = "refs/heads/b:refs/heads/b"
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", realInside, spec], cwd: repo))
        #expect(!HostGitHardening.isBundleSource(args: ["fetch", longInside, spec], cwd: repo))
        #expect(HostGitHardening.isBundleSource(args: ["fetch", realOutside, spec], cwd: repo))
        #expect(HostGitHardening.isBundleSource(args: ["fetch", longOutside, spec], cwd: repo))
    }
    #endif

    // MARK: P10-7, P10-9b: trace2 for a call with no location, and the advice lock

    /// Protects the two lines of `prepare`'s environment block. A call with NO location (`commonDirectory` nil) whose
    /// caller and inherited environment hold a trace2 target and `GIT_ADVICE=1` runs with `GIT_TRACE2`,
    /// `GIT_TRACE2_EVENT` and `GIT_TRACE2_PERF` at `0` and `GIT_ADVICE` at `0`; an inert located call gets both; a
    /// located profiled call gets `GIT_ADVICE` at `0` and keeps the caller's trace2 targets (the profiled rule is
    /// unchanged). Fails with `if inert || commonDirectory == nil` back to `if inert` (the location-less trace2 rows read
    /// the caller's values), or with the `locked["GIT_ADVICE"] = "0"` line deleted (every advice row reads the caller's
    /// `1`, or nothing). Both platforms.
    @Test(.timeLimit(.minutes(1))) func aCallWithNoLocationGetsTheTraceAndAdviceLocks() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r10HandmadeRepository(at: root + "/repo")
        let cwd = root + "/repo"
        let target = root + "/trace-target"
        let caller = [
            "GIT_TRACE2": target, "GIT_TRACE2_EVENT": target + "-event", "GIT_TRACE2_PERF": target + "-perf",
            "GIT_ADVICE": "1",
        ]
        let inherited = ["PATH": "/usr/bin:/bin", "GIT_TRACE2": target + "-inherited", "GIT_ADVICE": "1"]
        let off = ["GIT_TRACE2": "0", "GIT_TRACE2_EVENT": "0", "GIT_TRACE2_PERF": "0"]

        let unlocated = try #require(
            r10Prepare(["version"], cwd: cwd, caller: caller, inherited: inherited, common: nil).r10Success
        ).environment
        for (key, value) in off { #expect(unlocated[key] == value, "no location: \(key) = \(String(describing: unlocated[key]))") }
        #expect(unlocated["GIT_ADVICE"] == "0")

        let inert = try #require(
            r10Prepare(["rev-parse", "--show-toplevel"], cwd: cwd, caller: caller, inherited: inherited, common: common)
                .r10Success
        ).environment
        for (key, value) in off { #expect(inert[key] == value, "inert: \(key) = \(String(describing: inert[key]))") }
        #expect(inert["GIT_ADVICE"] == "0")

        let profiled = try #require(
            r10Prepare(
                ["status"], cwd: cwd, caller: caller, inherited: inherited, profile: root + "/S", common: common
            ).r10Success
        ).environment
        #expect(profiled["GIT_TRACE2"] == target)
        #expect(profiled["GIT_TRACE2_EVENT"] == target + "-event")
        #expect(profiled["GIT_TRACE2_PERF"] == target + "-perf")
        #expect(profiled["GIT_ADVICE"] == "0")
    }
}

// MARK: - Helpers (this file only)

/// A fresh folder `nucleic-tests-r10-<8 hex>` under the temporary directory, by its resolved path.
private func r10Temporary() throws -> String {
    let name = "nucleic-tests-r10-" + UUID().uuidString.prefix(8).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r10Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r10HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r10Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// `HostGitHardening.prepare` with the made-up version `2.56.0`: no location (`common` nil), an inert located call
/// (`common` set, `profile` nil) or a profiled one (both set).
private func r10Prepare(
    _ args: [String], cwd: String = FileManager.default.temporaryDirectory.path, caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profile: String? = nil, common: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: "2.56.0",
        profileCommonDirectory: profile, requiredFilters: [], commonDirectory: common)
}

extension Result {
    fileprivate var r10Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r10Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
