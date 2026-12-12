// Round 6i (writer 6i-W1; `.orchestra-notes/h3-6i-w1.md`, plan section 6 "6i-W1" (e)): the argv rule, the resolver, the
// profile's journal and the git lookup.
// - Y6h-1: `remote add` with `--fetch` as git abbreviates it (or `f` in a cluster) walks the refs.
// - Y6h-2: an option before a fetch/clone/ls-remote source that is not known exactly for its verb makes it no bundle.
// - Y6h-3: `update-index --force-remove` read in order.  Y6h-4: `worktree add <path> -<x>` with no branch option.
// - X §7c: `clean -x`/`-X` is a staging form.  C-4: `hash-object -w` in a cluster is not a read.
// - Y §7 X1: a contradicted change makes the replay `lost` (the runner and the launch path).
// - Y §7 X2: calls with no location run without advice and trace2.  Y §7 X3: a failed `xcrun --find git` backs off.
// - Y6h-5: the journal's profile folder by path arithmetic.  Y6h-6: oversized loose refs and reflogs.
// - Y-F4: the pinned address keeps a trailing dot, as git does.
// - The supervisor's firmlink item: the resolver's remembered "found inside" set folds `/System/Volumes/Data`.
// Scratch folders `nucleic-tests-6i1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`); fixed request paths
// under `/nucleic-tests-6i1/` that are never created; nothing touches the real home, data root or control base. Each test
// names the one-edit revert that makes it fail (or says it is a pin). POSIX and DEBUG only (task-local seams).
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

@testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

@Suite("Round 6i (6i-W1): the argv rule, the resolver, the journal, the git lookup", .serialized)
struct HostGitHardeningRoundSixITests {
    init() { TestProcessGuards.install() }

    // MARK: Y6h-1

    // MARK: Y6h-2

    /// `ls-remote --t origin <file>`: `--t` is no option `ls-remote` knows exactly (git takes it as `--tags`, a boolean),
    /// so the call is no bundle, whatever the absolute regular file outside every root after it: it keeps
    /// `--upload-pack=git-upload-pack` and gets no `file`. Also `-b` (`--branches` for `ls-remote`), `--he` and `--sym`
    /// (round 6j: `--re` is refused by the profile as `--recurse-submodules`'s prefix, restated below). Pins: the
    /// app's own bundle fetch (`fetch --end-of-options <file> <refspec>`) and `clone --bare <file> <dir>` are still
    /// bundles.
    /// Revert (proof, row i-bundle): HostGitHardening.swift `sourceArgument`, the last `return nil` in its loop →
    /// `index += 2; continue` (an unknown option skips a value, round 6h's over-reading): the first rows read `<file>`
    /// as the source and become bundle calls.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

    // MARK: Y6h-3, X §7c, C-4

    // MARK: Y6h-4

    /// `worktree add <path> -m` (after `--end-of-options` or `--`, git's commit-ish) with no branch option is refused
    /// (`worktree add`): git's remote-branch guess hands `-m` to a child `git branch` (fact Y-F3). A plain commit-ish is
    /// not refused here.
    /// Round 6j (review Y, Y6i-4; H3-D192; class T, INVERTED by H3-D192): a second operand that starts with `-` is refused
    /// whatever options precede it. Measured on Apple git 2.54: `-b nb`, `--detach --no-detach` and `--orphan --no-orphan`
    /// with `-m` as the second operand all let git rename the current branch. The two rows round 6i expected `nil` for
    /// (`--detach` and `-b nb` before `--end-of-options /w/lane -m`) now expect the refusal; rows added: the `-b nb --`,
    /// `--detach --no-detach` and `--orphan --no-orphan` forms.
    /// Revert (proof, row i-wtadd): HostGitHardening.swift `forwardedBranchName`, the after-loop line back to round 6i's
    /// `if !namesBranchOrDetaches, operands.count == 2, operands[1].utf8.first == 0x2D { return "worktree add" }` (with the
    /// variable): the `-b` and `--detach` rows answer nil.
    @Test func aWorktreeAddWithADashSecondOperandIsRefused() {
        #expect(i6Refusal(["worktree", "add", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "/w/lane", "--", "-m"]) == "worktree add")
        // Inverted by H3-D192 (round 6i expected nil for these two):
        #expect(i6Refusal(["worktree", "add", "--detach", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--end-of-options", "/w/lane", "-m"]) == "worktree add")
        // Rows added (Y6i-4):
        #expect(i6Refusal(["worktree", "add", "--detach", "--no-detach", "--end-of-options", "/w/lane", "-m"])
            == "worktree add")
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "--orphan", "--no-orphan", "--", "/w/lane", "-m"]) == "worktree add")
        #expect(i6Refusal(["worktree", "add", "--end-of-options", "/w/lane", "main"]) == nil)
        #expect(i6Refusal(["worktree", "add", "-b", "nb", "--end-of-options", "/w/lane", "main"]) == nil)
    }

    // MARK: Y §7 X1

    // MARK: Y §7 X2

    // MARK: Y §7 X3

    #if os(macOS)
    #endif

    // MARK: Y6h-5

    // MARK: Y6h-6

    /// In a recorded repository inside a root: (a) HEAD's branch `refs/heads/main` made a sparse 8 KiB file: `status`
    /// resolves to `unreadableState` (M37); (b) `refs/heads/main` back to its size and another loose ref
    /// `refs/heads/other` made 8 KiB: `status` resolves, a ref-walking `branch -f x main` is `unreadableState`; (c) the
    /// stash's reflog made a sparse 64 MiB + 1 file: `status` is `unreadableState`.
    /// Revert (proof, row i-looseref, restated by round 6j for Y6i-2): HostGitLocationResolver.swift
    /// `ResolverNames.inspect`, the size block (`for parts in targets + namedTargets + [["refs", "stash"]] where
    /// limitingSizes { … }`, now placed right after the `chainHolds` loops and BEFORE the D2 reads) removed: (a) gets
    /// `linkBelowRoot` (the D2 read of an 8 KiB loose ref fails) and (c) resolves. Step (a) passes as written once the
    /// block runs before the D2 reads (round 6i had it after them: (a) got `linkBelowRoot`).
    /// Revert (proof, row i-looseref-walk): `ResolverRefs.walkDirectory` (POSIX), the `if let sizeLimit { … }` block
    /// removed: (b)'s `branch` row resolves.
    @Test func anOversizedLooseRefIsRefused() throws {
        let f = try I6HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        func refusal(_ args: [String]) -> HostGitLocationRefusal? {
            switch HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust) {
            case .failure(let refusal): return refusal
            case .success: return nil
            }
        }
        let main = f.common + "/refs/heads/main"
        let size = try f.size(main)
        try f.truncate(main, to: 8 << 10)
        #expect(refusal(["status"]) == .unreadableState)
        try f.truncate(main, to: size)
        #expect(refusal(["status"]) == nil)

        let other = f.common + "/refs/heads/other"
        try FileManager.default.copyItem(atPath: main, toPath: other)
        try f.truncate(other, to: 8 << 10)
        #expect(refusal(["status"]) == nil)
        #expect(refusal(["branch", "-f", "x", "main"]) == .unreadableState)
        try FileManager.default.removeItem(atPath: other)

        let stashLog = f.common + "/logs/refs/stash"
        try FileManager.default.createDirectory(atPath: f.common + "/logs/refs", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stashLog, contents: nil)
        try f.truncate(stashLog, to: (64 << 20) + 1)
        #expect(refusal(["status"]) == .unreadableState)
    }

    // MARK: Y-F4

    // MARK: The firmlink fold (the supervisor's item)

}

// MARK: - Requests for `prepare` (fixed paths, never created)

private let i6WorkTree = "/nucleic-tests-6i1/agent/project"
private let i6Common = "/nucleic-tests-6i1/agent/project/.git"
private let i6Profile = "/nucleic-tests-6i1/data/host-git/0123456789abcdef/main"

private func i6Request(
    _ arguments: [String], located: Bool = true, inherited: [String: String] = [:], caller: [String: String] = [:]
) -> HostGitSpawnRequest {
    let profileKind = HostGitHardening.profileKind(of: arguments, hasLocation: located)
    let read = profileKind == .appOwned
        ? HostGitReadLocation(commonDirectory: i6Profile, globalConfigPath: i6Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    let location = located
        ? HostGitLocation(workTree: i6WorkTree, gitDirectory: i6Common, commonDirectory: i6Common, isLinkedWorktree: false)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: i6WorkTree,
        location: location, profileKind: profileKind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests-6i1/data/host-git/global", userPrograms: .none, gitLFSPath: nil,
        policy: .standard,
        trust: HostGitTrustSnapshot(recordedCommonDirectories: [i6Common], agentWritableRoots: ["/nucleic-tests-6i1/agent"],
                                    exemptCommonDirectories: []),
        extraPins: [], keepsRepositoryPrograms: false)
}

/// `verbRefusedInProfile`'s argument for `arguments`, nil when `prepare` succeeds (any other refusal is an issue).
private func i6Refusal(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(i6Request(arguments)) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other):
        Issue.record("\(arguments): unexpected refusal \(other)")
        return "unexpected"
    }
}

// MARK: - A real repository

/// `<scratch>/agent/repo` (a recorded repository inside the agent root `<scratch>/agent`) and a data root
/// `<scratch>/data`, below `<tmp>/nucleic-tests-6i1-<8 hex>` (in the file system's spelling). Plain git, bounded.
private final class I6HFixture: Sendable {
    let scratch: String
    let agent: String
    let repo: String
    let dataRoot: URL
    let realGit: String

    var common: String { repo + "/.git" }
    var location: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }
    /// The builder's probe as the launch path is given it in tests: plain git, its standard output whole.
    var probe: @Sendable ([String], String) async throws -> String {
        let git = realGit
        let home = scratch
        return { arguments, cwd in try I6HFixture.run(git, arguments, in: cwd, home: home) }
    }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = I6HFixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = I6HFixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH")
        }
        realGit = found
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try plain(["commit", "-q", "--allow-empty", "-m", "initial"])
    }

    /// Taken by `lstat`, as step 5a's check would.
    func identity() throws -> HostGitLocationIdentity {
        HostGitLocationIdentity(
            common: try I6HFixture.lstatIdentity(common), admin: nil, commondirContent: nil,
            workTree: try? I6HFixture.lstatIdentity(repo), commonChildren: [:])
    }

    /// Plain git in the repository, its trimmed standard output; throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String]) throws -> String {
        try I6HFixture.run(realGit, args, in: repo, home: scratch).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    func script(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func size(_ path: String) throws -> off_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_size
    }

    /// The file at `path` set to `length` bytes (`truncate(2)`: a longer file is sparse).
    func truncate(_ path: String, to length: off_t) throws {
        guard i6Truncate(path, length) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func lstatIdentity(_ path: String) throws -> SessionFileOpen.Identity {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return SessionFileOpen.Identity(info)
    }

    /// Runs `git` bounded (60 s, then terminated); its standard output whole; throws on a non-zero exit.
    static func run(_ git: String, _ args: [String], in cwd: String, home: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": home, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = I6HProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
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
}

/// `truncate(2)` under a name that does not collide with the fixture's own `truncate(_:to:)`.
private func i6Truncate(_ path: String, _ length: off_t) -> Int32 {
    truncate(path, length)
}

/// The child, for the watchdog's queue block.
private final class I6HProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
