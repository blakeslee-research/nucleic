import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
// h3-sdk-linux-1 (class F): swift-crypto's `Insecure.SHA1` where CryptoKit is absent (Linux), for `craftedIndex`.
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// h3-sdk-fix-2 (the SDK delta review's MF1, MF2 and SF5): where the package's scratch indexes live, what a whole-tree
// `add` may start inside a submodule, and which repository a capture may record. Real git, throwaway repositories, fixture
// git outside the SDK runner (`fixtureGit`) so the fixtures never depend on the rules under test.

#if !os(Windows)

@Suite("Host git scratch indexes and staging (SDK)", .serialized, .localGitTransport)
struct HostGitScratchIndexTests {
    private let projectUUID = UUID(uuidString: "5C2A7E10-0B9D-4E6F-9A31-2F4D8C1B7E55")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 ^ 0x5A) }))

    // MARK: MF1: the scratch index is the package's file, never one under the git directory

    /// Protects `HydrangeaSnapshotter.scratchIndexPath(worktree:purpose:)` (the package file instead of
    /// `<G>/nucleic-hydrangea-index`) and `HostGitSDKProfile.scratchIndexPath`. Without the fix the capture reuses the
    /// crafted index planted in the git directory and its `add -A` hashes the file outside the work tree into the objects.
    @Test func captureNeverUsesAnIndexPlantedInTheGitDirectory() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let worktree = scratch.path("wt")
        try fixtureGit(["worktree", "add", "-q", "-b", "nucleic/s1", worktree, "main"], in: repo)
        let gitDirectory = try fixtureGit(["rev-parse", "--absolute-git-dir"], in: worktree)
        // A secret beside the work tree, and an index naming it as `../secret` where the old scratch index lived.
        let secretText = "SECRET-\(UUID().uuidString)\n"
        try writeText(secretText, to: scratch.path("secret"))
        let secretBlob = try fixtureGit(["hash-object", "--stdin"], in: repo, input: Data(secretText.utf8))
        for name in ["nucleic-hydrangea-index", "nucleic-carbon-index"] {
            try craftedIndex(path: "../secret", blob: secretBlob).write(to: URL(fileURLWithPath: gitDirectory + "/" + name))
        }
        try writeText("dirty\n", to: worktree + "/dirty.txt")
        let planted = try Data(contentsOf: URL(fileURLWithPath: gitDirectory + "/nucleic-hydrangea-index"))
        func scratchNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: gitDirectory).filter { $0.hasPrefix("nucleic-") }.sorted()
        }
        let namesBefore = try scratchNames()

        let snapshotter = HydrangeaSnapshotter(
            store: HydrangeaShardStore(root: URL(fileURLWithPath: scratch.path("store")), keyProvider: { [key] _ in key }),
            keyProvider: { [key] _ in key })
        let context = HydrangeaSnapshotter.SessionContext(
            sessionID: "scratch-1", worktreePath: worktree, branch: "nucleic/s1",
            baseSHA: try fixtureGit(["rev-parse", "main"], in: repo),
            project: .init(uuid: projectUUID, localOnly: false), ownerDeviceID: "host-A", ownerGeneration: 1)
        let outcome = try await snapshotter.snapshotWorktree(context)
        guard case .snapshotted = outcome else {
            Issue.record("expected a snapshot, got \(outcome)")
            return
        }
        // The secret's blob never reached the objects; the planted files are as they were.
        let present = try fixtureGit(["cat-file", "-e", secretBlob], in: repo, allowFailure: true, statusOnly: true)
        #expect(present != "0", "the file outside the work tree was hashed into the objects")
        // The scratch index is the package's file, in the 0700 folder under the profile root.
        let packageFile = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDirectory, purpose: "snapshot"))
        let root = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        #expect(packageFile.hasPrefix(root + "/index/"))
        #expect(FileManager.default.fileExists(atPath: packageFile))
        #expect(modeOf((packageFile as NSString).deletingLastPathComponent) == 0o700)
        // Nothing under the git directory was read, written or removed by a scratch name.
        #expect(try scratchNames() == namesBefore)
        #expect(try Data(contentsOf: URL(fileURLWithPath: gitDirectory + "/nucleic-hydrangea-index")) == planted)
    }

    /// Protects the closed set of purposes and the per-git-directory naming of `HostGitSDKProfile.scratchIndexPath`.
    @Test func scratchIndexPathsArePerGitDirectoryAndPurpose() throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let other = try makeRepository(scratch.path("other"))
        let snapshot = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: "snapshot"))
        #expect(HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: "snapshot") == snapshot)
        let probe = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: "root-probe"))
        #expect(probe != snapshot)
        #expect(HostGitSDKProfile.scratchIndexPath(gitDirectory: other + "/.git", purpose: "snapshot") != snapshot)
        let first = HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: "validation")
        let second = HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: "validation")
        #expect(first != nil && second != nil && first != second)
        for purpose in ["", "x", "../snapshot", "snapshot/..", "convergence-1"] {
            #expect(HostGitSDKProfile.scratchIndexPath(gitDirectory: repo + "/.git", purpose: purpose) == nil, "\(purpose)")
        }
        #expect(HostGitSDKProfile.scratchIndexPath(gitDirectory: "relative/.git", purpose: "snapshot") == nil)
        #expect(!snapshot.hasPrefix(repo + "/"))
    }

    // MARK: SF5: a capture's repository is the one at its working directory

    /// Protects `HydrangeaSnapshotter.requireOwnGitEntry` (in `buildTwoTreeSnapshot` and `scratchIndexPath`). Without it, a
    /// session worktree nested in the main checkout whose `.git` was deleted is captured as the main checkout.
    @Test func captureWithoutItsOwnGitEntryIsNoRepository() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let worktree = repo + "/.nucleic/worktrees/s1"
        try fixtureGit(["worktree", "add", "-q", "-b", "nucleic/s1", worktree, "main"], in: repo)
        try writeText(".nucleic/\n", to: repo + "/.git/info/exclude")
        try writeText("main checkout change\n", to: repo + "/README")
        try FileManager.default.removeItem(atPath: worktree + "/.git")
        try writeText("session change\n", to: worktree + "/session.txt")
        let before = try FileManager.default.contentsOfDirectory(atPath: repo + "/.git").sorted()

        let snapshotter = HydrangeaSnapshotter(
            store: HydrangeaShardStore(root: URL(fileURLWithPath: scratch.path("store")), keyProvider: { [key] _ in key }),
            keyProvider: { [key] _ in key })
        let context = HydrangeaSnapshotter.SessionContext(
            sessionID: "scratch-2", worktreePath: worktree, branch: "nucleic/s1",
            baseSHA: try fixtureGit(["rev-parse", "main"], in: repo),
            project: .init(uuid: projectUUID, localOnly: false), ownerDeviceID: "host-A", ownerGeneration: 1)
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.notGitWorktree)) {
            _ = try await snapshotter.snapshotWorktree(context)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: repo + "/.git").sorted() == before)
        let anchors = try fixtureGit(["for-each-ref", "refs/nucleic/"], in: repo)
        #expect(anchors.isEmpty, "the main checkout was anchored as the session's state: \(anchors)")
    }

    // MARK: MF2: a whole-tree `add` starts no git inside a submodule

    /// Protects `GeneratedOutputGuard.stageAll`'s gitlink excludes (`gitlinkPaths`). Without them the `add -A` starts
    /// `git status` inside the populated, stat-dirty submodule, whose own clean filter (the marker) runs.
    @Test func stagingRunsNoProgramOfAPopulatedSubmodule() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let fixture = try submoduleFixture(scratch)
        let index = scratch.path("staging.index")
        try FileManager.default.copyItem(atPath: fixture.top + "/.git/index", toPath: index)
        let gitlinkBefore = try fixtureGit(["ls-files", "-s", "--", "sub"], in: fixture.top, environment: ["GIT_INDEX_FILE": index])
        try makeStatDirty(fixture.top + "/sub/f")
        try writeText("new\n", to: fixture.top + "/new.txt")

        // Twice, as two snapshot ticks on a persistent index would.
        for _ in 0..<2 {
            let skipped = try await GeneratedOutputGuard.stageAll(
                in: fixture.top, git: GitRunner(), env: ["GIT_INDEX_FILE": index])
            #expect(skipped.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: fixture.marker), "the submodule's clean filter ran")
            try makeStatDirty(fixture.top + "/sub/f")
        }
        let staged = try fixtureGit(["ls-files", "-s"], in: fixture.top, environment: ["GIT_INDEX_FILE": index])
        #expect(staged.contains("\tnew.txt"))
        #expect(try fixtureGit(["ls-files", "-s", "--", "sub"], in: fixture.top, environment: ["GIT_INDEX_FILE": index])
            == gitlinkBefore)

        // The control: plain git's `add -A` on a copy of the same index runs the submodule's filter.
        let control = scratch.path("control.index")
        try FileManager.default.copyItem(atPath: index, toPath: control)
        _ = try fixtureGit(["add", "-A"], in: fixture.top, environment: ["GIT_INDEX_FILE": control], allowFailure: true)
        #expect(FileManager.default.fileExists(atPath: fixture.marker), "the fixture never started the child")

        // The stated loss: the submodule's head moves, and the staging does not record its new id.
        try writeText("moved\n", to: fixture.top + "/sub/moved.txt")
        try fixtureGit(["add", "moved.txt"], in: fixture.top + "/sub")
        try fixtureGit(["commit", "-q", "-m", "moved"], in: fixture.top + "/sub")
        _ = try await GeneratedOutputGuard.stageAll(in: fixture.top, git: GitRunner(), env: ["GIT_INDEX_FILE": index])
        #expect(try fixtureGit(["ls-files", "-s", "--", "sub"], in: fixture.top, environment: ["GIT_INDEX_FILE": index])
            == gitlinkBefore)
    }

    /// Protects `requireIndexOutsideRepository`: the listing and the `add` see the same gitlinks only on an index no
    /// agent can write. Without it every one of these stages.
    @Test func stagingRefusesAnIndexInsideTheRepository() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        try writeText("x\n", to: repo + "/x.txt")
        let outside = scratch.path("outside.index")
        try writeText("not an index\n", to: scratch.path("target"))
        #expect(symlink(scratch.path("target"), outside) == 0)
        for env: [String: String] in [
            [:], ["GIT_INDEX_FILE": repo + "/.git/index"], ["GIT_INDEX_FILE": repo + "/.git/other.index"],
            ["GIT_INDEX_FILE": repo + "/scratch.index"], ["GIT_INDEX_FILE": "relative.index"],
            ["GIT_INDEX_FILE": outside],
        ] {
            await #expect(throws: HostGitSDKRefusal.profileUnavailable, "\(env)") {
                _ = try await GeneratedOutputGuard.stageAll(in: repo, git: GitRunner(), env: env)
            }
        }
        #expect(try fixtureGit(["diff", "--cached", "--name-only"], in: repo).isEmpty)
        #expect(try String(contentsOfFile: scratch.path("target"), encoding: .utf8) == "not an index\n")
    }

    /// Protects the `:(exclude,literal)` form: gitlink names with pathspec magic, a leading dash, a space, a newline or a
    /// glob character are taken literally (with `:(exclude)` alone, `*` would exclude every path).
    @Test func gitlinkExcludesAreLiteral() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let head = try fixtureGit(["rev-parse", "HEAD"], in: repo)
        let index = scratch.path("odd.index")
        try FileManager.default.copyItem(atPath: repo + "/.git/index", toPath: index)
        let names = [":(glob)x", "-n", "a b", "nl\nx", "*"]
        var info = Data()
        for name in names { info += Data("160000 \(head)\t\(name)\0".utf8) }
        try fixtureGit(["update-index", "-z", "--index-info"], in: repo, environment: ["GIT_INDEX_FILE": index], input: info)
        try writeText("kept\n", to: repo + "/keep.txt")
        _ = try await GeneratedOutputGuard.stageAll(in: repo, git: GitRunner(), env: ["GIT_INDEX_FILE": index])
        let listed = try fixtureGit(["ls-files", "-z", "-s"], in: repo, environment: ["GIT_INDEX_FILE": index])
        #expect(listed.contains("\tkeep.txt"))
        for name in names { #expect(listed.contains("160000 \(head) 0\t\(name)"), "\(name)") }
    }

    /// Protects `excludeBytesLimit`: above it the staging is refused, never split into several `add` calls.
    @Test func tooManyGitlinksRefusedNotSplit() async throws {
        let scratch = try TestScratch()
        defer { scratch.remove() }
        let repo = try makeRepository(scratch.path("repo"))
        let head = try fixtureGit(["rev-parse", "HEAD"], in: repo)
        let index = scratch.path("many.index")
        try FileManager.default.copyItem(atPath: repo + "/.git/index", toPath: index)
        let padding = String(repeating: "p", count: 120)
        var info = Data()
        for number in 0..<2400 { info += Data("160000 \(head)\tmods/\(padding)-\(number)\0".utf8) }
        try fixtureGit(["update-index", "-z", "--index-info"], in: repo, environment: ["GIT_INDEX_FILE": index], input: info)
        try writeText("kept\n", to: repo + "/keep.txt")
        await #expect(throws: HostGitSDKRefusal.profileUnavailable) {
            _ = try await GeneratedOutputGuard.stageAll(in: repo, git: GitRunner(), env: ["GIT_INDEX_FILE": index])
        }
        #expect(!(try fixtureGit(["ls-files"], in: repo, environment: ["GIT_INDEX_FILE": index]).contains("keep.txt")))
    }

    // MARK: Fixtures

    private struct SubmoduleFixture {
        let top: String
        let marker: String
    }

    /// `top` with a populated submodule `sub` whose own config defines a clean filter that writes `marker`, assigned to
    /// `sub/f` by the submodule's own `.gitattributes`.
    private func submoduleFixture(_ scratch: TestScratch) throws -> SubmoduleFixture {
        let sub = try makeRepository(scratch.path("sub-origin"))
        try writeText("hi\n", to: sub + "/f")
        try fixtureGit(["add", "f"], in: sub)
        try fixtureGit(["commit", "-q", "-m", "f"], in: sub)
        let top = try makeRepository(scratch.path("top"))
        try fixtureGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", sub, "sub"], in: top)
        try fixtureGit(["commit", "-q", "-m", "sub"], in: top)
        let marker = scratch.path("MARKER")
        let program = scratch.path("mark.sh")
        try writeText("#!/bin/sh\ntouch '\(marker)'\ncat\n", to: program)
        #expect(chmod(program, 0o755) == 0)
        try fixtureGit(["config", "filter.mark.clean", program], in: top + "/sub")
        try writeText("f filter=mark\n", to: top + "/sub/.gitattributes")
        return SubmoduleFixture(top: top, marker: marker)
    }
}

// MARK: - Helpers (this file only)

/// A temporary directory, canonical (`realpath`), so the structural rule's `realpath(C) == C` holds.
private struct TestScratch {
    let base: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-scratch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let resolved = realpath(url.path, nil) else { throw FixtureFailure(what: "realpath") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func path(_ relative: String) -> String { base + "/" + relative }
    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private struct FixtureFailure: Error {
    let what: String
}

private func writeText(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func modeOf(_ path: String) -> mode_t? {
    var status = stat()
    return lstat(path, &status) == 0 ? status.st_mode & 0o777 : nil
}

/// The file's modification time set far in the past: stat-dirty against any index.
private func makeStatDirty(_ path: String) throws {
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 978_307_200 + Double.random(in: 0..<1_000_000))],
        ofItemAtPath: path)
}

/// Plain git outside the SDK runner, with no system or global config. The trimmed standard output; with `statusOnly`,
/// the exit status as text.
@discardableResult
private func fixtureGit(
    _ args: [String], in cwd: String, environment extra: [String: String] = [:], input: Data? = nil,
    allowFailure: Bool = false, statusOnly: Bool = false
) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-c", "user.name=Scratch Test", "-c", "user.email=scratch@example.invalid",
                         "-c", "commit.gpgsign=false"] + args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    for (key, value) in extra { environment[key] = value }
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let stdin = Pipe()
    process.standardInput = input == nil ? FileHandle.nullDevice : stdin
    try process.run()
    if let input {
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if statusOnly { return String(process.terminationStatus) }
    guard process.terminationStatus == 0 || allowFailure else {
        throw FixtureFailure(what: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A throwaway repository on `main` with one commit.
private func makeRepository(_ path: String) throws -> String {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try fixtureGit(["init", "-q", "-b", "main", path], in: path)
    try writeText("first\n", to: path + "/README")
    try fixtureGit(["add", "README"], in: path)
    try fixtureGit(["commit", "-q", "-m", "first"], in: path)
    guard let resolved = realpath(path, nil) else { throw FixtureFailure(what: "realpath") }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A version-2 index holding one entry `path` (mode 100644, `blob`, zero stat data), as an agent could write one: git
/// does not check the paths of an index it reads.
private func craftedIndex(path: String, blob: String) throws -> Data {
    func be32(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
    var bytes: [UInt8] = Array("DIRC".utf8) + be32(2) + be32(1)
    var entry = [UInt8](repeating: 0, count: 24)   // ctime, mtime, dev, ino: zero
    entry += be32(0o100644) + be32(0) + be32(0) + be32(0)   // mode, uid, gid, size
    var hex = Array(blob.utf8)
    guard hex.count == 40 else { throw FixtureFailure(what: "sha1 only") }
    var id: [UInt8] = []
    while !hex.isEmpty {
        guard let byte = UInt8(String(decoding: hex.prefix(2), as: UTF8.self), radix: 16) else {
            throw FixtureFailure(what: "hex")
        }
        id.append(byte)
        hex.removeFirst(2)
    }
    entry += id
    let name = Array(path.utf8)
    entry += [UInt8(name.count >> 8), UInt8(name.count & 0xff)] + name
    let length = 62 + name.count
    entry += [UInt8](repeating: 0, count: 8 - (length % 8))
    bytes += entry
    #if canImport(CryptoKit) || canImport(Crypto)
    bytes += Array(Insecure.SHA1.hash(data: Data(bytes)))
    return Data(bytes)
    #else
    throw FixtureFailure(what: "no SHA-1 here")
    #endif
}

#endif
