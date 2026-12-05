// Round 6j (writer 6j-W1; `.orchestra-notes/h3-6j-w1.md`, plan section 4 "6j-W1" (g)): the resolver's size bounds and the
// argv rule's last corrections.
// - Y6i-1 / H3-D190: the pseudo-refs in `G` and `<G>/logs/HEAD` have size bounds (git reads them whole).
// - Y6i-3 / H3-D191: the refs walk's size limit skips the names git never reads as refs (`.DS_Store`, `x.lock`).
// - Y6i-4 / H3-D192: `--no-detach` and `--no-orphan` clear the derived-name exemption.
// - Y6i-6: `pull -j`/`--jobs` take no separate value.
// Scratch folders `nucleic-tests-6j1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`; the size tests use SPARSE
// files only: nothing writes more than a few KiB); fixed request paths under `/nucleic-tests-6j1/` that are never created;
// nothing touches the real home, data root or control base. Each test names the one-edit revert that makes it fail. POSIX
// and DEBUG only (the argv rows need the seams of the profile's types).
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

@Suite("Round 6j (6j-W1): the resolver's size bounds and the argv rule", .serialized)
struct HostGitHardeningRoundSixJTests {
    init() { TestProcessGuards.install() }

    // MARK: Y6i-1, the pseudo-refs and the HEAD reflog

    /// In a recorded repository inside a root, `status` resolves with every pseudo-ref git reads whole at the bound
    /// (`CHERRY_PICK_HEAD`, `REVERT_HEAD`, `REBASE_HEAD`, `ORIG_HEAD`, `AUTO_MERGE`: 4,096 bytes) and is `unreadableState`
    /// (M37) one byte over it, as are a `FETCH_HEAD` and a `MERGE_HEAD` of 64 MiB + 1 (and not ones of exactly 64 MiB).
    /// The files are sparse.
    /// Round 6k (class T, RJ1-8; INVERTED by H3-D219): `MERGE_HEAD` left the 4096 list (git reads its first line only, and
    /// an octopus merge of a SHA-256 repository is longer than 4096 bytes): a 4097-byte `MERGE_HEAD` now resolves, and the
    /// bound beside `FETCH_HEAD` is 64 MiB (`HostGitHardeningRoundSixKTests.aLongOctopusMergeHeadIsNotRefused` is its
    /// by-value proof).
    /// Revert (proof, row j-pseudoref): HostGitLocationResolver.swift `ResolverNames.inspect`, the block `if limitingSizes {
    /// for name in ResolverNames.pseudoRefsAtLooseRefLimit … }` removed: every over-the-bound row of the first list
    /// resolves.
    @Test func anOversizedPseudoRefIsRefused() throws {
        let f = try J1HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        func refusal(_ args: [String]) -> HostGitLocationRefusal? {
            switch HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust) {
            case .failure(let refusal): return refusal
            case .success: return nil
            }
        }
        #expect(refusal(["status"]) == nil)
        let names = ["CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "ORIG_HEAD", "AUTO_MERGE"]
        for name in names {
            let path = f.common + "/" + name
            try f.sparseFile(path, size: 4096)
            #expect(refusal(["status"]) == nil, "\(name) of 4096 bytes")
            try f.truncate(path, to: 4097)
            #expect(refusal(["status"]) == .unreadableState, "\(name) of 4097 bytes")
            try FileManager.default.removeItem(atPath: path)
            #expect(refusal(["status"]) == nil, "\(name) removed")
        }
        let mergeHead = f.common + "/MERGE_HEAD"
        try f.sparseFile(mergeHead, size: 4097)
        #expect(refusal(["status"]) == nil, "MERGE_HEAD of 4097 bytes (inverted by H3-D219)")
        try FileManager.default.removeItem(atPath: mergeHead)
        for name in ["FETCH_HEAD", "MERGE_HEAD"] {
            let path = f.common + "/" + name
            try f.sparseFile(path, size: 64 << 20)
            #expect(refusal(["status"]) == nil, "\(name) of 64 MiB")
            try f.truncate(path, to: (64 << 20) + 1)
            #expect(refusal(["status"]) == .unreadableState, "\(name) of 64 MiB + 1")
            try FileManager.default.removeItem(atPath: path)
            #expect(refusal(["status"]) == nil, "\(name) removed")
        }
    }

    /// `<G>/logs/HEAD` (git reads it backwards for a detached HEAD: a file with no line break costs quadratic time): the
    /// real reflog resolves; the file made 16 MiB (sparse) still resolves; 16 MiB + 1 is `unreadableState` (M37).
    /// Revert (proof, row j-headlog): HostGitLocationResolver.swift `ResolverNames.inspect`, the block `if limitingSizes,
    /// logHead == .regular, exceedsSize(… "HEAD" …, limit: headReflogLimit) { … }` removed: the 16 MiB + 1 row resolves.
    @Test func anOversizedHeadReflogIsRefused() throws {
        let f = try J1HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        func refusal(_ args: [String]) -> HostGitLocationRefusal? {
            switch HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust) {
            case .failure(let refusal): return refusal
            case .success: return nil
            }
        }
        let log = f.common + "/logs/HEAD"
        #expect(try f.size(log) > 0, "the commit left no HEAD reflog (core.logAllRefUpdates)")
        #expect(refusal(["status"]) == nil)
        try f.truncate(log, to: 16 << 20)
        #expect(refusal(["status"]) == nil, "a HEAD reflog of exactly 16 MiB")
        try f.truncate(log, to: (16 << 20) + 1)
        #expect(refusal(["status"]) == .unreadableState, "a HEAD reflog of 16 MiB + 1")
    }

    // MARK: Y6i-3, the names git never reads as refs

    /// A 6,148-byte `refs/heads/.DS_Store` (what Finder writes) and an 8 KiB `refs/heads/x.lock` do not block a ref-updating
    /// call (`branch -f x main` resolves); an 8 KiB `refs/heads/other` still refuses (`unreadableState`); the KIND check of
    /// a dot-named entry is unchanged (a link named `.link` is `linkBelowRoot`).
    /// Revert (proof, row j-dotname): HostGitLocationResolver.swift `ResolverRefs.walkDirectory` (POSIX), the condition
    /// `!ResolverNames.gitIgnoresRefEntryName(…)` removed from its `if let sizeLimit, … {` block: the first row is
    /// `unreadableState`.
    @Test func aFinderFileInRefsDoesNotBlockRefUpdates() throws {
        let f = try J1HFixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        func refusal(_ args: [String]) -> HostGitLocationRefusal? {
            switch HostGitLocationResolver.resolve(cwd: f.repo, args: args, callerEnvironment: [:], trust: trust) {
            case .failure(let refusal): return refusal
            case .success: return nil
            }
        }
        let update = ["branch", "-f", "x", "main"]
        #expect(refusal(update) == nil)
        let finder = f.common + "/refs/heads/.DS_Store"
        try f.sparseFile(finder, size: 6148)
        #expect(refusal(update) == nil, "a .DS_Store of 6,148 bytes")
        let lock = f.common + "/refs/heads/x.lock"
        try f.sparseFile(lock, size: 8 << 10)
        #expect(refusal(update) == nil, "a .lock file of 8 KiB")
        let other = f.common + "/refs/heads/other"
        try f.sparseFile(other, size: 8 << 10)
        #expect(refusal(update) == .unreadableState, "an 8 KiB loose ref")
        try FileManager.default.removeItem(atPath: other)
        #expect(refusal(update) == nil)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/refs/heads/.link", withDestinationPath: "main")
        #expect(refusal(update) == .linkBelowRoot, "a link named like a dot file")
    }

    // MARK: Y6i-4 and Y6i-6, the argv rule

    /// `worktree add --detach --no-detach -- /w/-m` (the derived branch name `-m`: `--no-detach` ends the `--detach`
    /// exemption) is refused (`worktree add`); so are `--orphan --no-orphan` and an abbreviation (`--no-det`). Without the
    /// negation `--detach -- /w/-m` is not refused (git then makes no branch). A plain path is never refused.
    /// Revert (proof, row j-wtadd-neg): HostGitHardening.swift `forwardedBranchName`, the block `if ["--no-detach",
    /// "--no-orphan"].contains(…) || spellsLongOption(…) { namesNoDerivedBranch = false; continue }` removed: the negated
    /// rows answer nil.
    @Test func aNegatedDetachDoesNotExemptTheDerivedName() {
        #expect(j1Refusal(["worktree", "add", "--detach", "--no-detach", "--", "/w/-m"]) == "worktree add")
        #expect(j1Refusal(["worktree", "add", "--orphan", "--no-orphan", "--", "/w/-m"]) == "worktree add")
        #expect(j1Refusal(["worktree", "add", "--detach", "--no-det", "--", "/w/-m"]) == "worktree add")
        #expect(j1Refusal(["worktree", "add", "--detach", "--no-detach", "--end-of-options", "/w/-m"]) == "worktree add")
        #expect(j1Refusal(["worktree", "add", "--detach", "--", "/w/-m"]) == nil)
        #expect(j1Refusal(["worktree", "add", "--detach", "--no-detach", "--", "/w/lane"]) == nil)
    }

    /// `pull -j origin <file>`: git's `pull` takes `-j` with an optional argument, so `origin` is the repository and `<file>`
    /// (an absolute regular file outside every root) a refspec, no bundle: the call keeps `--upload-pack=git-upload-pack`
    /// and gets no `file` protocol. `pull --jobs=2 origin <file>` (one argument) behaves the same, and `fetch -j 2
    /// --end-of-options <file> x` (`fetch`'s `-j` does take a value: the bundle) as before.
    /// Revert (proof, row j-pulljobs): HostGitHardening.swift `sourceOptions(verb:)`, `case "pull"`, the subtraction
    /// `transferValues.subtracting(jobs)` → `transferValues` (and `jobs` not unioned into the flags): the first row reads
    /// `<file>` as the source and the call is a bundle call.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func pullJobsTakesNoSeparateValue() throws {
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let scratch = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j1-\(tag)")
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let file = scratch + "/plain-file"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        let pull = try j1Prepared(["pull", "-j", "origin", file])
        #expect(pull.arguments.contains("--upload-pack=git-upload-pack"))
        #expect(pull.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http")
        let long = try j1Prepared(["pull", "--jobs=2", "origin", file])
        #expect(long.arguments.contains("--upload-pack=git-upload-pack"))
        let fetch = try j1Prepared(["fetch", "-j", "2", "--end-of-options", file, "refs/heads/b:refs/heads/b"])
        #expect(fetch.environment["GIT_ALLOW_PROTOCOL"] == "https:ssh:http:file")
        #expect(!fetch.arguments.contains("--upload-pack=git-upload-pack"))
    }
}

// MARK: - A real repository

/// `<scratch>/agent/repo` (a recorded repository inside the agent root `<scratch>/agent`) below
/// `<tmp>/nucleic-tests-6j1-<8 hex>` (in the file system's spelling). Plain git, bounded.
private final class J1HFixture: Sendable {
    let scratch: String
    let agent: String
    let repo: String
    let realGit: String

    var common: String { repo + "/.git" }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = J1HFixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        try FileManager.default.createDirectory(atPath: agent, withIntermediateDirectories: true)
        guard let found = J1HFixture.findRealGit() else {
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

    /// Plain git in the repository; throws on a non-zero exit. Bounded: 60 s, then terminated.
    @discardableResult
    func plain(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = J1HProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func size(_ path: String) throws -> off_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_size
    }

    /// The file at `path` set to `length` bytes (`truncate(2)`: a longer file is sparse).
    func truncate(_ path: String, to length: off_t) throws {
        guard j1Truncate(path, length) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A new SPARSE regular file of `size` bytes at `path` (the folder above it is made when missing).
    func sparseFile(_ path: String, size: Int) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: path, contents: nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try truncate(path, to: off_t(size))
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
private func j1Truncate(_ path: String, _ length: off_t) -> Int32 {
    truncate(path, length)
}

/// The child, for the watchdog's queue block.
private final class J1HProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}

// MARK: - Requests for `prepare` (fixed paths, never created)

private let j1WorkTree = "/nucleic-tests-6j1/agent/project"
private let j1Common = "/nucleic-tests-6j1/agent/project/.git"
private let j1Profile = "/nucleic-tests-6j1/data/host-git/0123456789abcdef/main"

private func j1Request(_ arguments: [String]) -> HostGitSpawnRequest {
    let profileKind = HostGitHardening.profileKind(of: arguments, hasLocation: true)
    let read = profileKind == .appOwned
        ? HostGitReadLocation(commonDirectory: j1Profile, globalConfigPath: j1Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: [:], inheritedEnvironment: [:], cwd: j1WorkTree,
        location: HostGitLocation(
            workTree: j1WorkTree, gitDirectory: j1Common, commonDirectory: j1Common, isLinkedWorktree: false),
        profileKind: profileKind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests-6j1/data/host-git/global", userPrograms: .none, gitLFSPath: nil,
        policy: .standard,
        trust: HostGitTrustSnapshot(recordedCommonDirectories: [j1Common], agentWritableRoots: ["/nucleic-tests-6j1/agent"],
                                    exemptCommonDirectories: []),
        extraPins: [], keepsRepositoryPrograms: false)
}

private func j1Prepared(_ arguments: [String]) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(j1Request(arguments)).get()
}

/// `verbRefusedInProfile`'s argument for `arguments`, nil when `prepare` succeeds (any other refusal is an issue).
private func j1Refusal(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(j1Request(arguments)) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other):
        Issue.record("\(arguments): unexpected refusal \(other)")
        return "unexpected"
    }
}
#endif
