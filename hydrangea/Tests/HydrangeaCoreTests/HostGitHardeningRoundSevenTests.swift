import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-7, writer W2 (hardening): the removal of round six's look at a repository's includes, `config` reads with `--includes`, `--no-pager` on every
// `config` call, and the probes on the runner's own spawn. One test (or more) per item; the report
// (`.orchestra-notes/h3-sdk-fix-7-w2.md`) names for each the one-edit revert that makes it fail. Real git runs only in
// throwaway folders with made-up values; no test reads the developer's own git identity or files (every direct run and
// every runner call here gets an empty global file and no system file). Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round seven, hardening", .serialized)
struct HostGitHardeningRoundSevenTests {
    // MARK: C-2 (1): a `config` read asking for `--includes` runs under the profile

    // MARK: C-2 (2): `prepare` refuses an inert `config` read that asks for `--includes`

    // MARK: B-9: every `config` call starts `git --no-pager`

    /// Protects the `--no-pager` `prepare` puts first for every `config` call (inert, profiled, no location), and only
    /// for those, and `userListingArguments` (the listing does not go through `prepare`). The prefix stays within
    /// `maxPrefixCount` with it. Fails with the insertion removed from `prepare` (`var arguments` then starts with `-c`),
    /// or with `--no-pager` removed from `userListingArguments`.
    @Test func everyConfigCallStartsWithNoPager() throws {
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r7HandmadeRepository(at: root + "/handmade")
        let cwd = root + "/handmade"
        let configCalls: [(args: [String], profile: String?, common: String?)] = [
            (["config", "--get", "a.b"], nil, common),   // inert
            (["config", "--get", "a.b"], root + "/S", common),   // profiled
            (["config", "a.b", "v"], root + "/S", common),   // profiled write
            (["-c", "core.quotePath=false", "config", "--get-regexp", "x"], nil, common),   // a caller's leading option
            (["config", "--file", root + "/f", "--list"], nil, nil),   // no location
        ]
        for call in configCalls {
            let prepared = try #require(r7Prepare(
                call.args, cwd: cwd, version: nil, profileCommonDirectory: call.profile, commonDirectory: call.common
            ).r7Success).arguments
            #expect(prepared.first == "--no-pager", "\(call.args)")
            #expect(prepared.filter { $0 == "--no-pager" }.count == 1, "\(call.args)")
            #expect(prepared.count - call.args.count <= HostGitHardening.maxPrefixCount, "\(call.args)")
        }
        let otherCalls: [(args: [String], profile: String?, common: String?)] = [
            (["rev-parse", "--show-toplevel"], nil, common),   // inert
            (["status"], root + "/S", common),   // profiled
            (["version"], nil, nil),   // no location
        ]
        for call in otherCalls {
            let prepared = try #require(r7Prepare(
                call.args, cwd: cwd, profileCommonDirectory: call.profile, commonDirectory: call.common
            ).r7Success).arguments
            #expect(prepared.first != "--no-pager", "\(call.args)")
            #expect(!prepared.contains("--no-pager"), "\(call.args)")
        }
        // A caller still cannot pass it itself (leading options other than -c, -C, --git-dir, --work-tree are refused).
        #expect(r7Prepare(["--no-pager", "config", "--get", "a.b"], cwd: cwd, commonDirectory: common).r7Failure
            == .verbRefusedInProfile)
        #expect(HostGitSDKVersionCache.userListingArguments.first == "--no-pager")
        #expect(Array(HostGitSDKVersionCache.userListingArguments.dropFirst())
            == ["config", "--show-scope", "--show-origin", "--includes", "--null", "--list"])
    }

    // MARK: C-2 (3): a profiled `config` read is not a write

    // MARK: B-9 with real git: a paging `config` read never opens the repository's include

    // MARK: B-2, B-12: no look before a read without the profile

    // MARK: D-2 (W2's part) and B-9: the probes on the runner's spawn, the listing with `--no-pager`

}

// MARK: - Helpers (this file only)

private func r7Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), version: String? = "2.56.0", caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profileCommonDirectory: String? = nil,
    commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: version,
        profileCommonDirectory: profileCommonDirectory, requiredFilters: [], commonDirectory: commonDirectory)
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r7Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r7-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r7Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r7HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r7Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

extension Result {
    fileprivate var r7Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r7Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
