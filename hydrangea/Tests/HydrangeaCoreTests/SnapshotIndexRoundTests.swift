import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
// swift-crypto's `Insecure.SHA1` where CryptoKit is absent (Linux), for the recomputed trailers of the damaged-copy table.
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

// The index round (part A): the snapshot step computes the staged tree with `write-tree` on a checked COPY of the real
// index, never on the index itself; an index that cannot be read whole and intact records nothing; an empty or missing
// index beside a non-empty HEAD (and work tree) is "unavailable", never "empty"; the restores never write an empty
// staged tree beside a full work tree. Real git in throwaway repositories (`nucleic-tests-idx-<8 hex>`), fixture git
// started directly with no system or global config (`idxRun`), every child bounded at 60 s.

#if !os(Windows)

@Suite("Hydrangea snapshot (SDK): the index round, staged copy", .serialized, .localGitTransport)
struct SnapshotIndexRoundTests {
    private let projectUUID = UUID(uuidString: "6A1D2E3F-4B5C-4D6E-8F70-81920A1B2C3D")!
    // A made-up test key (a fixed byte pattern), as the neighbouring snapshot suites use.
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 ^ 0x6B) }))

    // MARK: P1, P1b: no capture writes the real index

    /// P1 and P1b. The real index is left exactly as it was (sha256, size, inode, mtime in ns) by a session capture and
    /// by a root capture, both starting from a STALE cache-tree (a changed file and a new file in a new folder added
    /// through plain git: a state in which `write-tree` on the real index replaces it on Linux and on the Mac), and the
    /// recorded staged tree is the one git computes from a copy of that index.
    /// Fails with `HydrangeaSnapshotter.stagedTreeFromCopy`: `env: ["GIT_INDEX_FILE": copy]` dropped from the
    /// `write-tree` call (Linux: bytes, size, inode and mtime change; Mac: inode and mtime, and bytes).
    @Test(.timeLimit(.minutes(2))) func aCaptureLeavesTheRealIndexUntouchedFromAStaleCacheTree() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())

        // P1: the session stream.
        let session = try await idxSession(base + "/s", git: git)
        try idxWrite("changed\n", to: session.worktree + "/README.md")
        try idxWrite("new in a new folder\n", to: session.worktree + "/fresh/new.txt")
        try await idxRun(git, ["add", "README.md", "fresh/new.txt"], in: session.worktree)
        let expected = try await idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let before = try #require(idxIdentity(session.realIndex))
        let store = await makeStore(base + "/s-store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(idxIdentity(session.realIndex) == before)
        #expect(manifest.indexTreeSHA == expected)
        #expect(manifest.indexUnavailable == false)

        // P1b: the root lane, the same stale state in a root checkout.
        let root = try await idxRootRepository(base + "/r", git: git)
        try idxWrite("changed at the root\n", to: root + "/README.md")
        try idxWrite("new in a new folder\n", to: root + "/fresh/new.txt")
        try await idxRun(git, ["add", "README.md", "fresh/new.txt"], in: root)
        let rootIndex = root + "/.git/index"
        let rootExpected = try await idxStagedTreeOfCopy(git, index: rootIndex, in: root, base: base)
        let rootBefore = try #require(idxIdentity(rootIndex))
        let rootStore = await makeStore(base + "/r-store")
        let captured = try await snapshotter(rootStore).captureStableRootCheckout(
            project: projectRef(), rootPath: root, ownerDeviceID: "host-A", ownerGeneration: 1, exact: true)
        guard case .captured(let checkout) = captured else {
            Issue.record("expected a captured root checkout, got \(captured)")
            return
        }
        #expect(idxIdentity(rootIndex) == rootBefore)
        let rootManifest = try #require(try await rootStore.manifest(id: checkout.manifestID, projectUUID: projectUUID))
        #expect(rootManifest.indexTreeSHA == rootExpected)
    }

    // MARK: P2: the capture never takes index.lock

    // MARK: P3, P3a, P3b, P3c, P3d: an empty or missing index is never "empty" beside a full HEAD

    // MARK: P4, P4b: the real empty staged state is kept; the predicate

    // MARK: P5: an agent's add during the capture

    /// P5. An agent's `git add` on the REAL index while the capture runs (after the copy is written, before `write-tree`
    /// reads it: the copy seam runs it synchronously through plain git) is kept, and is not recorded halfway: the staged
    /// tree is the pre-add tree, the real index lists the added file afterwards, and the next capture records the
    /// post-add tree. Also checks where the copy lives (P12): the package's scratch folder, purpose `staged`, never the
    /// work tree, the repository or the git directory.
    /// Fails with P1's revert (the staged tree is the post-add tree).
    @Test(.timeLimit(.minutes(2))) func anAgentAddDuringTheCaptureIsKeptAndNotRecordedHalfway() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try await idxSession(base + "/s", git: git)
        try idxWrite("changed, unstaged\n", to: session.worktree + "/README.md")
        try idxWrite("added by the agent mid-capture\n", to: session.worktree + "/extra.txt")
        let preAdd = try await idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        let seen = IdxBox()
        let worktree = session.worktree
        let outcome = try await HydrangeaSnapshotter.$testAfterStagedCopy.withValue({ _, copy in
            seen.append(copy)
            try? await idxRun(git, ["add", "extra.txt"], in: worktree)
        }) {
            try await snap.snapshotWorktree(ctx)
        }
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == preAdd)
        #expect(try await idxOutput(git, ["ls-files", "--", "extra.txt"], in: worktree, base: base) == "extra.txt")
        let postAdd = try await idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        #expect(postAdd != preAdd)
        let second = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
        #expect(second.indexTreeSHA == postAdd)

        let copies = seen.values
        #expect(copies.count == 1)
        let profileRoot = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        for copy in copies {
            #expect(copy.hasPrefix(profileRoot + "/index/"))
            #expect((copy as NSString).lastPathComponent.contains("-staged-"))
            #expect(!copy.hasPrefix(session.repo + "/"))
            #expect(!copy.hasPrefix(session.worktree + "/"))
            #expect(!copy.hasPrefix(session.gitDirectory + "/"))
            #expect(!FileManager.default.fileExists(atPath: copy))
        }
    }

    // MARK: P6, P7: the restores of an older empty staged snapshot

    // MARK: P9, P9b, P11: an index that cannot be read records nothing; no copy outlives its capture

    // MARK: P12: the scratch purpose

    // MARK: P13, P13b: the validator and the reader

    /// P13. The damaged-copy table, against the validator alone: a good 9-entry SHA-1 index made by git, its damaged
    /// variants (the measured ones), git's own empty index, and a good SHA-256 index read with both trailer lengths.
    /// Fails with each one-edit revert of `HydrangeaStagedTree.checkIndexBytes`, each run alone: the trailer comparison
    /// made always equal (the rows "650 B", "last trailer byte", "byte 415", "7 zero bytes appended" fail); the entry
    /// bound removed ("300 B, last 20 zeroed" fails); the signature test removed ("byte 0" fails); the version test removed
    /// ("version 5" fails); the zero-trailer acceptance removed ("trailer zeroed" fails); the digest fixed to SHA-1 (the
    /// SHA-256 row with 32 fails).
    @Test(.timeLimit(.minutes(2))) func theDamagedCopyTable() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let good = try await idxNineEntryIndex(git, at: base + "/sha1", objectFormat: nil)
        #expect(good.count > 670)
        #expect(HydrangeaStagedTree.checkIndexBytes(good, hashLength: 20) == .intact)

        func check(_ bytes: [UInt8]) -> HydrangeaStagedTree.IndexBytesCheck {
            HydrangeaStagedTree.checkIndexBytes(bytes, hashLength: 20)
        }
        func zeroingTail(_ bytes: [UInt8], _ count: Int) -> [UInt8] {
            var copy = bytes
            for offset in (copy.count - count)..<copy.count { copy[offset] = 0 }
            return copy
        }
        func flipping(_ bytes: [UInt8], at offset: Int) -> [UInt8] {
            var copy = bytes
            copy[offset] ^= 0xFF
            return copy
        }

        #expect(check([]) == .damaged("short"))
        #expect(check(Array(good.prefix(12))) == .damaged("short"))
        let emptyIndexPath = base + "/empty-index"
        try await idxRun(git, ["read-tree", "--empty"], in: base + "/sha1", environment: ["GIT_INDEX_FILE": emptyIndexPath])
        let emptyIndex = [UInt8](try Data(contentsOf: URL(fileURLWithPath: emptyIndexPath)))
        #expect(check(emptyIndex) == .intact)
        #expect(check(Array(good.prefix(40))) == .damaged("entries"))
        #expect(check(Array(good.prefix(300))) == .damaged("entries"))
        #expect(check(zeroingTail(Array(good.prefix(300)), 20)) == .damaged("entries"))
        #expect(check(Array(good.prefix(650))) == .damaged("checksum"))
        #expect(check(flipping(good, at: good.count - 1)) == .damaged("checksum"))
        #expect(check(flipping(good, at: 415)) == .damaged("checksum"))
        #expect(check(zeroingTail(good, 20)) == .intact)
        #expect(check(good + [UInt8](repeating: 0, count: 7)) == .damaged("checksum"))

        let body = Array(good.dropLast(20))
        var badSignature = body
        badSignature[0] ^= 0xFF
        #expect(check(idxWithSHA1Trailer(badSignature)) == .damaged("signature"))
        var badVersion = body
        badVersion[4] = 0
        badVersion[5] = 0
        badVersion[6] = 0
        badVersion[7] = 5
        #expect(check(idxWithSHA1Trailer(badVersion)) == .damaged("version"))

        let sha256 = try await idxNineEntryIndex(git, at: base + "/sha256", objectFormat: "sha256")
        #expect(HydrangeaStagedTree.checkIndexBytes(sha256, hashLength: 32) == .intact)
        #expect(HydrangeaStagedTree.checkIndexBytes(sha256, hashLength: 20) == .damaged("checksum"))
        #expect(HydrangeaStagedTree.checkIndexBytes(good, hashLength: 21) == .damaged("format"))
    }

    // MARK: P14, P14b: a git trace variable cannot make a capture throw

    /// P14b. The value wins, in a real child, without touching this process's environment (a trace variable set for the
    /// process would leak into every other suite's git children). Three steps in a throwaway repository, `write-tree` on
    /// a copy of its index. (1) The runner's own merge, `HostGitHardening.prepare` for a located, profiled call, given an
    /// inherited environment holding `GIT_TRACE=1`, `GIT_TRACE2=1` and the helper's environment as the caller's: every
    /// trace variable of the child's environment is `"0"` (control: with only `GIT_INDEX_FILE` as the caller's, the
    /// inherited `1` reaches the child). (2) Real git with `GIT_TRACE=1` or `GIT_TRACE2=1` alone prints on standard error
    /// with exit 0 (control: the test would notice if git stopped honouring the variables). (3) Real git with the helper's
    /// environment merged over the one that sets both: exit 0, an empty standard error, and the tree the call gives with
    /// no trace variable at all.
    /// Fails with `HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy:)` returning only `GIT_INDEX_FILE`: step 1 finds
    /// the inherited `1` in the child's environment and step 3 finds trace lines on standard error.
    @Test(.timeLimit(.minutes(2))) func aTraceVariableInTheInheritedEnvironmentCannotReachTheWriteTreeCall() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let root = try await idxRootRepository(base + "/r", git: git)
        let copy = base + "/copy-index"
        try FileManager.default.copyItem(atPath: root + "/.git/index", toPath: copy)
        let names = [
            "GIT_TRACE", "GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF", "GIT_TRACE_PERFORMANCE", "GIT_TRACE_SETUP",
            "GIT_TRACE_PACK_ACCESS", "GIT_TRACE_PACKET", "GIT_TRACE_REFS", "GIT_TRACE_SHALLOW", "GIT_TRACE_FSMONITOR",
            "GIT_TRACE_CURL",
        ]
        let inheriting = ["PATH": "/usr/bin:/bin", "GIT_TRACE": "1", "GIT_TRACE2": "1"]
        let helper = HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy: copy)

        // (1) The runner's merge for a located, profiled call: the caller's value beats the inherited one.
        guard case .success(let found?) = HostGitHardening.location(cwd: root, args: ["write-tree"]) else {
            Issue.record("the throwaway repository was not located")
            return
        }
        func childEnvironment(caller: [String: String]) -> [String: String]? {
            guard case .success(let prepared) = HostGitHardening.prepare(
                args: ["write-tree"], callerEnvironment: caller, inheritedEnvironment: inheriting, cwd: root,
                gitVersion: "2.56.0", profileCommonDirectory: base + "/S", requiredFilters: [],
                commonDirectory: found.commonDirectory)
            else { return nil }
            return prepared.environment
        }
        let merged = try #require(childEnvironment(caller: helper))
        for name in names { #expect(merged[name] == "0", "merged \(name) = \(String(describing: merged[name]))") }
        #expect(merged["GIT_INDEX_FILE"] == copy)
        let control = try #require(childEnvironment(caller: ["GIT_INDEX_FILE": copy]))
        #expect(control["GIT_TRACE"] == "1")
        #expect(control["GIT_TRACE2"] == "1")

        // (2) Real git: the variables alone print on standard error with exit 0.
        let quiet = try await idxWriteTree(git, in: root, base: base, environment: ["GIT_INDEX_FILE": copy])
        #expect(quiet.status == 0)
        #expect(quiet.stderr.isEmpty)
        #expect(!quiet.stdout.isEmpty)
        for name in ["GIT_TRACE", "GIT_TRACE2"] {
            let traced = try await idxWriteTree(git, in: root, base: base, environment: ["GIT_INDEX_FILE": copy, name: "1"])
            #expect(traced.status == 0, "\(name)")
            #expect(!traced.stderr.isEmpty, "\(name) printed nothing on standard error")
            #expect(traced.stdout == quiet.stdout, "\(name)")
        }

        // (3) The helper's environment merged over the one that sets both: the same tree, nothing on standard error.
        var overInherited = ["GIT_TRACE": "1", "GIT_TRACE2": "1"]
        for (name, value) in helper { overInherited[name] = value }
        let result = try await idxWriteTree(git, in: root, base: base, environment: overInherited)
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty, "standard error: \(result.stderr)")
        #expect(result.stdout == quiet.stdout)
    }

    /// `git write-tree` started directly (no system or global config, `HOME` the working folder) with the caller's extra
    /// variables, bounded at 60 s; what it printed on both streams (through files under `base`) and its exit status.
    private func idxWriteTree(
        _ git: String, in cwd: String, base: String, environment extra: [String: String]
    ) async throws -> (status: Int32, stdout: String, stderr: String) {
        let outPath = base + "/wt-out-\(UUID().uuidString)"
        let errPath = base + "/wt-err-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: outPath, contents: nil),
            FileManager.default.createFile(atPath: errPath, contents: nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let err = try FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
        defer {
            try? out.close()
            try? err.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["write-tree"]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
        ]
        for (name, value) in extra { environment[name] = value }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
        guard try await AsyncTestLatch.runProcess(process, within: 60) else {
            throw IdxFailure(what: "git write-tree ran past its bound")
        }
        let text = { (path: String) in
            String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (process.terminationStatus, text(outPath), text(errPath))
    }

    // MARK: - Fixture (this suite)

    private func projectRef() -> HydrangeaManifest.ProjectRef {
        .init(uuid: projectUUID, localOnly: false)
    }

    private func makeStore(_ path: String) async -> HydrangeaShardStore {
        let store = HydrangeaShardStore(root: URL(fileURLWithPath: path), keyProvider: { [key] _ in key })
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
    }

    private func snapshotter(_ store: HydrangeaShardStore) -> HydrangeaSnapshotter {
        HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
    }

    private func context(_ session: IdxSession) -> HydrangeaSnapshotter.SessionContext {
        .init(
            sessionID: "idx-1", worktreePath: session.worktree, branch: "idx/s1", baseSHA: session.baseSHA,
            project: projectRef(), ownerDeviceID: "host-A", ownerGeneration: 1)
    }

    /// The manifest a `.snapshotted` outcome names; throws for any other outcome.
    private func manifestOf(
        _ outcome: HydrangeaSnapshotter.Outcome, _ store: HydrangeaShardStore
    ) async throws -> HydrangeaManifest {
        guard case .snapshotted(let id) = outcome else {
            throw IdxFailure(what: "expected a snapshot, got \(outcome)")
        }
        guard let manifest = try await store.manifest(id: id, projectUUID: projectUUID) else {
            throw IdxFailure(what: "no manifest \(id)")
        }
        return manifest
    }
}

// MARK: - Helpers (this file only)

/// A throwaway repository `repo` on `main` and a linked session worktree `worktree` on `idx/s1`.
private struct IdxSession {
    let repo: String
    let worktree: String
    let gitDirectory: String
    let baseSHA: String
    var realIndex: String { gitDirectory + "/index" }
}

private struct IdxFailure: Error {
    let what: String
}

/// Strings set from a `@Sendable` closure and read by the test.
private final class IdxBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// An index file's identity: sha256 of its bytes, size, inode and modification time in ns (`lstat`); nil when absent.
private struct IdxIdentity: Equatable {
    let digest: String
    let size: Int64
    let inode: UInt64
    let modifiedNanoseconds: Int64
}

private func idxIdentity(_ path: String) -> IdxIdentity? {
    var info = stat()
    guard lstat(path, &info) == 0, let data = FileManager.default.contents(atPath: path) else { return nil }
    #if canImport(Darwin)
    let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    #else
    let modified = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
    #endif
    return IdxIdentity(
        digest: HydrangeaCrypto.blobID(data), size: Int64(info.st_size), inode: UInt64(info.st_ino),
        modifiedNanoseconds: modified)
}

/// A fresh folder under the temporary directory (`nucleic-tests-idx-<8 hex>`), canonical; the caller removes it.
private func idxTemporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-idx-\(suffix)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func idxWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func idxGit() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config, `HOME` the working folder, a
/// made-up identity and the caller's extra variables; standard output to `stdoutPath` (else discarded); bounded at 60 s
/// (then terminated). Throws on a non-zero exit or the bound.
private func idxRun(
    _ git: String, _ args: [String], in cwd: String, environment extra: [String: String] = [:],
    stdoutPath: String? = nil
) async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    for (name, value) in extra { environment[name] = value }
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    var output: FileHandle?
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        output = try FileHandle(forWritingTo: URL(fileURLWithPath: stdoutPath))
        process.standardOutput = output
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer { try? output?.close() }
    process.standardError = FileHandle.nullDevice
    // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
    guard try await AsyncTestLatch.runProcess(process, within: 60) else {
        throw IdxFailure(what: "git \(args.joined(separator: " ")) ran past its bound")
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw IdxFailure(what: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
    }
}

/// `idxRun` returning what git printed on standard output, trimmed (through a file under `base`, so no pipe can fill).
private func idxOutput(
    _ git: String, _ args: [String], in cwd: String, base: String, environment: [String: String] = [:]
) async throws -> String {
    let path = base + "/output-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try await idxRun(git, args, in: cwd, environment: environment, stdoutPath: path)
    return String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A repository on `main` at `path` with `README.md`, `doomed.txt` and `notes/a.txt` committed (or one empty commit).
private func idxRepository(_ git: String, at path: String, committedFiles: Bool = true) async throws -> String {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await idxRun(git, ["init", "-q", "-b", "main", path], in: path)
    if committedFiles {
        try idxWrite("hello index round\n", to: path + "/README.md")
        try idxWrite("this file will be deleted\n", to: path + "/doomed.txt")
        try idxWrite("a note\n", to: path + "/notes/a.txt")
        try await idxRun(git, ["add", "-A"], in: path)
        try await idxRun(git, ["commit", "-q", "-m", "first"], in: path)
    } else {
        try await idxRun(git, ["commit", "-q", "--allow-empty", "-m", "first"], in: path)
    }
    return HostGitHardening.canonicalPath(path) ?? path
}

/// A root checkout (the repository itself on `main`), canonical.
private func idxRootRepository(_ base: String, git: String) async throws -> String {
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    return try await idxRepository(git, at: base + "/repo")
}

/// A repository and a linked worktree on `idx/s1` forked from `main`.
private func idxSession(_ base: String, git: String, committedFiles: Bool = true) async throws -> IdxSession {
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let repo = try await idxRepository(git, at: base + "/repo", committedFiles: committedFiles)
    let worktree = base + "/wt"
    try await idxRun(git, ["worktree", "add", "-q", "-b", "idx/s1", worktree, "main"], in: repo)
    let gitDirectory = try await idxOutput(git, ["rev-parse", "--absolute-git-dir"], in: worktree, base: base)
    let baseSHA = try await idxOutput(git, ["rev-parse", "main"], in: repo, base: base)
    return IdxSession(
        repo: repo, worktree: HostGitHardening.canonicalPath(worktree) ?? worktree, gitDirectory: gitDirectory,
        baseSHA: baseSHA)
}

/// The staged tree git computes from a COPY of the index at `index` (the real index is only read).
private func idxStagedTreeOfCopy(_ git: String, index: String, in cwd: String, base: String) async throws -> String {
    let copy = base + "/expected-index-\(UUID().uuidString)"
    defer {
        try? FileManager.default.removeItem(atPath: copy)
        try? FileManager.default.removeItem(atPath: copy + ".lock")
    }
    try FileManager.default.copyItem(atPath: index, toPath: copy)
    return try await idxOutput(git, ["write-tree"], in: cwd, base: base, environment: ["GIT_INDEX_FILE": copy])
}

/// A good index of 9 entries made by git (`add -A` of 9 files with long names, so it is larger than 670 bytes), in a
/// throwaway repository at `path` of the given object format (nil: SHA-1).
private func idxNineEntryIndex(_ git: String, at path: String, objectFormat: String?) async throws -> [UInt8] {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    var initArgs = ["init", "-q", "-b", "main"]
    if let objectFormat { initArgs.append("--object-format=\(objectFormat)") }
    try await idxRun(git, initArgs + [path], in: path)
    for number in 1...9 {
        try idxWrite(
            "entry \(number) of the table\n", to: path + "/table-entry-number-\(number)-of-nine-with-a-long-name.txt")
    }
    try await idxRun(git, ["add", "-A"], in: path)
    return [UInt8](try Data(contentsOf: URL(fileURLWithPath: path + "/.git/index")))
}

/// `body` followed by its SHA-1 (a version-2 index's trailer).
private func idxWithSHA1Trailer(_ body: [UInt8]) -> [UInt8] {
    #if canImport(CryptoKit) || canImport(Crypto)
    return body + Array(Insecure.SHA1.hash(data: Data(body)))
    #else
    return body
    #endif
}

#endif
