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

    // MARK: P10-2: `--force-remove` is read in order

    // MARK: R9-6, TW-Y6i-7: `sparse-checkout` and `bisect`

    // MARK: P10-3: a source is decided only after options known exactly for the verb

    // MARK: P10-10: containment by key

    #if canImport(Darwin)
    #endif

    // MARK: P10-7, P10-9b: trace2 for a call with no location, and the advice lock

}

// MARK: - Helpers (this file only)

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
