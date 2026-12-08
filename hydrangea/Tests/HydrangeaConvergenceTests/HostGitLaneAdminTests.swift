import Foundation
import Testing
@testable import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// h3-sdk-fix-2 (the SDK delta review's MF5, S11, SF2, and the lane and follower parts of MF2 and MF3). Fixture git runs
// outside the SDK runner (`plain`), so a fixture never depends on the rules under test.

#if !os(Windows)

@Suite("Host git lane admin and reads (SDK)", .serialized)
struct HostGitLaneAdminTests {
    static let key = HydrangeaLaneKey(projectKey: try! .init(bytes: Data(repeating: 7, count: 32)))

    // MARK: MF5: a lane's removal, lock and move touch only its own entry

    // MARK: SF2: the capturer reads only below the lane, by a descriptor walk

    // MARK: MF2 and MF3: the follower's staging and the lane's index

    /// Protects `ProjectConvergenceFollower.addAll` (the gitlink excludes): recording the lane's marker over a populated,
    /// stat-dirty submodule runs none of the submodule's programs; the scratch index is the package's (nothing under the
    /// git directory). Without the fix the follower's `add -A` runs the submodule's clean filter.
    @Test func followerStagingRunsNoProgramOfAPopulatedSubmodule() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let sub = try makeRepository(base.path("sub-origin"))
        try "hi\n".write(toFile: sub + "/f", atomically: true, encoding: .utf8)
        try plain(["add", "f"], in: sub)
        try plain(["commit", "-q", "-m", "f"], in: sub)
        let top = try makeRepository(base.path("top"))
        try plain(["-c", "protocol.file.allow=always", "submodule", "add", "-q", sub, "sub"], in: top)
        try plain(["commit", "-q", "-m", "sub"], in: top)
        let marker = base.path("MARKER")
        let program = base.path("mark.sh")
        try "#!/bin/sh\ntouch '\(marker)'\ncat\n".write(toFile: program, atomically: true, encoding: .utf8)
        #expect(chmod(program, 0o755) == 0)
        try plain(["config", "filter.mark.clean", program], in: top + "/sub")
        try "f filter=mark\n".write(toFile: top + "/sub/.gitattributes", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 978_307_200)], ofItemAtPath: top + "/sub/f")
        try "local\n".write(toFile: top + "/local.txt", atomically: true, encoding: .utf8)
        let namesBefore = try FileManager.default.contentsOfDirectory(atPath: top + "/.git").sorted()

        let moved = try await ProjectConvergenceFollower().recordLaneApplied(writer: "w", repoPath: top, floor: nil)
        #expect(moved)
        #expect(!FileManager.default.fileExists(atPath: marker), "the submodule's clean filter ran")
        let after = try FileManager.default.contentsOfDirectory(atPath: top + "/.git").sorted()
        #expect(!after.contains { $0.hasPrefix("nucleic-convergence") }, "\(after)")
        // `worktrees`: the profile's own `ensureWorktreesDirectory` (I1), on every profiled call.
        #expect(Set(after).subtracting(namesBefore).isSubset(of: ["logs", "ORIG_HEAD", "worktrees"]), "\(after)")
        // The control: plain git's `add -A` on a scratch index runs it.
        let control = base.path("control.index")
        try plain(["read-tree", "HEAD"], in: top, environment: ["GIT_INDEX_FILE": control])
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 978_400_000)], ofItemAtPath: top + "/sub/f")
        _ = try? plain(["add", "-A"], in: top, environment: ["GIT_INDEX_FILE": control])
        #expect(FileManager.default.fileExists(atPath: marker), "the fixture never started the child")
    }

}

// MARK: - Helpers (this file only)

private struct Scratch {
    let base: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-lane-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let resolved = realpath(url.path, nil) else { throw LaneFixtureFailure(what: "realpath") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func path(_ relative: String) -> String { base + "/" + relative }
    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private struct LaneFixtureFailure: Error {
    let what: String
}

/// Plain git outside the SDK runner, no system or global config; the trimmed standard output.
@discardableResult
private func plain(
    _ args: [String], in cwd: String, environment extra: [String: String] = [:], input: Data? = nil
) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-c", "user.name=Lane Test", "-c", "user.email=lane@example.invalid",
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
    guard process.terminationStatus == 0 else {
        throw LaneFixtureFailure(what: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func makeRepository(_ path: String) throws -> String {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try plain(["init", "-q", "-b", "main", path], in: path)
    // h3-sdk-linux-1 (L2): a local identity, so a commit the package makes here through the runner (the follower's
    // marker) never depends on one git can work out from the machine (a Linux host without a git identity and with a
    // bare host name has none).
    try plain(["config", "user.name", "Lane Test"], in: path)
    try plain(["config", "user.email", "lane@example.invalid"], in: path)
    try "first\n".write(toFile: path + "/README", atomically: true, encoding: .utf8)
    try plain(["add", "README"], in: path)
    try plain(["commit", "-q", "-m", "first"], in: path)
    return path
}

// MARK: - h3-sdk-fix-3: the lane listing's own repository, the installed index's mode

@Suite("Host git lane listing and index mode (SDK, h3-sdk-fix-3)", .serialized)
struct HostGitLaneListingTests {

    /// Protects the mode argument of `LaneWorktree.installOwnIndex` (and, by the same line, the follower's
    /// `installIndex`): the installed `<T>/index` gets 0666 under the process's umask, as git's own lock file does
    /// (measured with git 2.47.3: umask 002 gives 0664, 022 gives 0644, 077 gives 0600). Without the fix it is 0644 under
    /// umask 002. And the lock is exclusive and never followed: a link planted at `index.lock` fails the install and its
    /// target keeps its bytes.
    @Test func installedIndexTakesGitsModeAndNeverFollowsALockLink() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let own = try makeRepository(base.path("own"))
        let first = try plain(["rev-parse", "HEAD"], in: own)
        try "second\n".write(toFile: own + "/second.txt", atomically: true, encoding: .utf8)
        try plain(["add", "second.txt"], in: own)
        try plain(["commit", "-q", "-m", "second"], in: own)
        let second = try plain(["rev-parse", "HEAD"], in: own)
        let lane = URL(fileURLWithPath: base.path("lane"))
        try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
        try "first\n".write(to: lane.appendingPathComponent("README"), atomically: true, encoding: .utf8)
        let worktrees = LaneWorktree()
        #expect(await worktrees.attach(lane, repo: own, base: first, name: "mode"))
        let admin = own + "/.git/worktrees/lane-mode"

        // h3-sdk-fix-4-p2 (the app's rule since int-4a P2): a NEW index is 0666 under the umask, as git creates
        // `index.lock`; one that REPLACES a regular index keeps that file's bits (`fchmod` before the rename). The one
        // place this differs from plain git: git re-applies the umask (or the shared-repository setting) on every write;
        // the app and the package keep the replaced file's bits so that a group-shared repository stays group-writable
        // without reading that setting from an agent-writable config.
        #expect(unlink(admin + "/index") == 0)
        let previous = umask(0o002)
        let moved = await worktrees.moveHead(lane, to: second)
        umask(previous)
        #expect(moved)
        var info = stat()
        #expect(lstat(admin + "/index", &info) == 0)
        #expect(Int(info.st_mode) & 0o777 == 0o664, "new: mode \(String(Int(info.st_mode) & 0o777, radix: 8))")
        // Replaced: a group-shared index (0660) keeps its bits whatever the umask.
        #expect(chmod(admin + "/index", 0o660) == 0)
        #expect(await worktrees.moveHead(lane, to: first))
        #expect(lstat(admin + "/index", &info) == 0)
        #expect(Int(info.st_mode) & 0o777 == 0o660, "replaced: mode \(String(Int(info.st_mode) & 0o777, radix: 8))")
        #expect(await worktrees.moveHead(lane, to: second))

        let outside = base.path("outside")
        try "SENTINEL\n".write(toFile: outside, atomically: true, encoding: .utf8)
        #expect(symlink(outside, admin + "/index.lock") == 0)
        #expect(!(await worktrees.moveHead(lane, to: first)))
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "SENTINEL\n")
        #expect(unlink(admin + "/index.lock") == 0)
        #expect(await worktrees.moveHead(lane, to: first))
    }
}

/// h3-sdk-int-4 (assigned correction two, the supervisor's Q2): an adoption never reads a `worktree list` that gave no
/// answer as "no other worktree holds the branch". `HydrangeaLaneAdoption.checkedOut` runs it WITHOUT the profile: a
/// listing that never answers (bounded by `HostGitHardening.unprofiledReadTimeout`, the runner then refuses), one held
/// by a FIFO the repository's config includes, and one git fails (exit 128) each make `adopt` fail with
/// `Failure.git("worktree list: …")`: the session branch is NOT updated, the lane's cut is undone (its files are the
/// tip's again), nothing is attached or moved. Fails before: `try?` gave nil, the adoption moved the branch to the
/// lane's base and parked the old tip.
/// h3-sdk-fix-7: nothing looks at the repository's includes before the read any more. The FIFO include holds git's `worktree list`, which the runner cuts
/// at its bound for reads without the profile (in DEBUG set to 2 s here through `testUnprofiledReadTimeout`; the real
/// 30 s otherwise) and refuses with `HostGitSDKRefusal.readTimedOut`, which `adopt` must not read as an answer.
@Suite("Lane adoption, a worktree listing without an answer (h3-sdk-int-4)", .serialized)
struct LaneAdoptionUnansweredListingTests {

    enum Listing { case neverAnswers, fifoIncludeHoldsIt, gitFails }

    /// The files of `root` (`.git` left out).
    static func files(_ root: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root.path) else { return result }
        while let next = enumerator.nextObject() as? String {
            if next == ".git" || next.hasPrefix(".git/") {
                enumerator.skipDescendants()
                continue
            }
            var directory: ObjCBool = false
            let full = root.appendingPathComponent(next).path
            guard fm.fileExists(atPath: full, isDirectory: &directory), !directory.boolValue else { continue }
            result[next] = fm.contents(atPath: full)
        }
        return result
    }

    /// The program the default runner resolves for `git` (Apple's shim resolved), for the stand-in to hand over to.
    static func realGit() async -> String? {
        for candidate in ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return await HostGitSDKVersionCache.shared.resolve(
                candidate, inheritedEnvironment: ProcessInfo.processInfo.environment)?.path
        }
        return nil
    }

}

#endif
