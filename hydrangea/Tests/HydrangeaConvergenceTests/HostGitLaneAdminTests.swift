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

    /// Protects `HostGitSDKWorktreeAdmin.laneEntry` at `LaneWorktree.unlink`, `remove`, `unlock` and `move` (and so at
    /// `HydrangeaLaneAdoption.detach` and `HydrangeaNodeLanes.removeStagedTree`, which call it the same way). A lane whose
    /// agent-written `.git` names another repository's entry, or another worktree's entry of its own repository: that
    /// entry, its `locked` and its `gitdir` stay. Without the fix `remove` and `unlock` unlock it, `move` rewrites its
    /// `gitdir`, and `unlink` deletes the same repository's other entry.
    @Test func laneCallSitesNeverTouchAnotherEntry() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let own = try makeRepository(base.path("own"))
        let other = try makeRepository(base.path("other"))
        // Each victim: a real, locked worktree entry.
        try plain(["worktree", "add", "-q", "--detach", base.path("other-wt"), "HEAD"], in: other)
        try plain(["worktree", "lock", "--reason", "keep", base.path("other-wt")], in: other)
        try plain(["worktree", "add", "-q", "--detach", base.path("own-wt"), "HEAD"], in: own)
        try plain(["worktree", "lock", "--reason", "keep", base.path("own-wt")], in: own)
        let victims = [other + "/.git/worktrees/other-wt", own + "/.git/worktrees/own-wt"]
        let worktrees = LaneWorktree()
        for victim in victims {
            let gitdirBefore = try String(contentsOfFile: victim + "/gitdir", encoding: .utf8)
            func plantLane() throws -> URL {
                let lane = URL(fileURLWithPath: base.path("lane-\(UUID().uuidString)"))
                try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
                try "gitdir: \(victim)\n".write(to: lane.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
                return lane
            }
            func intact(_ step: String) throws {
                #expect(FileManager.default.fileExists(atPath: victim), "\(step): the entry was deleted")
                #expect((try? String(contentsOfFile: victim + "/locked", encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "keep", "\(step): unlocked")
                #expect(try String(contentsOfFile: victim + "/gitdir", encoding: .utf8) == gitdirBefore,
                        "\(step): gitdir rewritten")
            }
            #expect(HostGitSDKWorktreeAdmin.laneEntry(lane: try plantLane().path, repository: own) == nil)
            await worktrees.unlink(try plantLane(), repo: own)
            try intact("unlink")
            await worktrees.remove(try plantLane(), repo: own)
            try intact("remove")
            _ = await worktrees.unlock(try plantLane(), repo: own)
            try intact("unlock")
            try worktrees.move(try plantLane(), to: URL(fileURLWithPath: base.path("moved-\(UUID().uuidString)")))
            try intact("move")
        }
    }

    /// Protects `laneEntry`'s `realpath` of the common directory's parent (review S11, the first round's missing test):
    /// an honest lane whose `.git` spells its admin directory through a linked parent is still its own entry, and
    /// `unlink` removes it.
    @Test func laneSpelledThroughALinkedParentIsStillItsOwnEntry() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let own = try makeRepository(base.path("own"))
        let head = try plain(["rev-parse", "HEAD"], in: own)
        let lane = URL(fileURLWithPath: base.path("lane"))
        try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
        let worktrees = LaneWorktree()
        #expect(await worktrees.attach(lane, repo: own, base: head, name: "s11"))
        let admin = own + "/.git/worktrees/lane-s11"
        #expect(FileManager.default.fileExists(atPath: admin))
        #expect(symlink(base.base, base.path("alias")) == 0)
        try "gitdir: \(base.path("alias"))/own/.git/worktrees/lane-s11\n"
            .write(to: lane.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let entry = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: own)
        #expect(entry?.name == "lane-s11")
        await worktrees.unlink(lane, repo: own)
        #expect(!FileManager.default.fileExists(atPath: admin), "the lane's own entry was not removed")
    }

    /// The sequence `HydrangeaNodeLanes.setMirrorTreeAside` runs (private to that actor, unreachable from this target; its
    /// honest case runs through the real function in `HydrangeaLaneMirrorPlacementTests`): the lane's own entry taken by
    /// `laneEntry` before a plain rename, repointed with `writeGitdir` after it, then `unlink`. An honest locked mirror
    /// leaves no registered entry; a tree whose `.git` names another repository's locked entry leaves that entry
    /// untouched (no entry of its own, nothing repointed, nothing removed).
    @Test func mirrorTreeSetAsideRemovesOnlyItsOwnEntry() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let own = try makeRepository(base.path("own"))
        let other = try makeRepository(base.path("other"))
        let head = try plain(["rev-parse", "HEAD"], in: own)
        let worktrees = LaneWorktree()
        func setAside(_ tree: URL) async throws -> URL {
            let entry = HostGitSDKWorktreeAdmin.laneEntry(lane: tree.path, repository: own)
            let aside = URL(fileURLWithPath: base.path("aside-\(UUID().uuidString)"))
            #expect(rename(tree.path, aside.path) == 0)
            if let entry {
                #expect(HostGitSDKWorktreeAdmin.writeGitdir(
                    commonDirectory: entry.commonDirectory, named: entry.name,
                    pointingAt: aside.appendingPathComponent(".git").standardizedFileURL.path))
            }
            await worktrees.unlink(aside, repo: own)
            return aside
        }
        let mirror = URL(fileURLWithPath: base.path("mirror"))
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        #expect(await worktrees.attach(mirror, repo: own, base: head, name: "m1"))
        #expect(await worktrees.lock(mirror, repo: own, reason: "nucleic mirror"))
        let aside = try await setAside(mirror)
        #expect(!FileManager.default.fileExists(atPath: own + "/.git/worktrees/lane-m1"))
        #expect(!FileManager.default.fileExists(atPath: aside.appendingPathComponent(".git").path))
        #expect(!(try plain(["worktree", "list", "--porcelain"], in: own)).contains("lane-m1"))

        try plain(["worktree", "add", "-q", "--detach", base.path("other-wt"), "HEAD"], in: other)
        try plain(["worktree", "lock", "--reason", "keep", base.path("other-wt")], in: other)
        let victim = other + "/.git/worktrees/other-wt"
        let gitdirBefore = try String(contentsOfFile: victim + "/gitdir", encoding: .utf8)
        let planted = URL(fileURLWithPath: base.path("planted"))
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        try "gitdir: \(victim)\n".write(to: planted.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        _ = try await setAside(planted)
        #expect(FileManager.default.fileExists(atPath: victim + "/locked"))
        #expect(try String(contentsOfFile: victim + "/gitdir", encoding: .utf8) == gitdirBefore)
    }

    // MARK: SF2: the capturer reads only below the lane, by a descriptor walk

    /// Protects `LaneCapturer.read`'s `isSafeListedPath` and `parentsAreRealDirectories` (and `openListed`): an index entry
    /// `link/x` whose parent is a link to a folder outside the lane is absent; its bytes never enter the stream. Without
    /// the fix the capturer follows the link and seeds the outside file.
    @Test func capturerNeverReadsThroughALinkedParent() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let repo = try makeRepository(base.path("lane"))
        let outside = base.path("outside")
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try "SECRET-SF2\n".write(toFile: outside + "/x", atomically: true, encoding: .utf8)
        #expect(symlink(outside, repo + "/link") == 0)
        let blob = try plain(["hash-object", "-w", "--stdin"], in: repo, input: Data("decoy\n".utf8))
        let tree = try plain(["mktree"], in: repo, input: Data("100644 blob \(blob)\tx\n".utf8))
        try plain(["read-tree", "--prefix=link/", tree], in: repo)
        #expect(try plain(["ls-files", "--cached"], in: repo).contains("link/x"))

        var capturer = LaneCapturer(root: repo, key: Self.key)
        let listing = await LaneCapturer.list(root: repo)
        #expect(listing.paths.contains("link/x"), "the listing names it; only the read decides")
        _ = capturer.seed(listing)
        #expect(capturer.entries["link/x"] == nil)
        #expect(!capturer.entries.values.contains { $0.digest == HydrangeaLaneKey.digest(Data("SECRET-SF2\n".utf8)) })
        try "SECRET-SF2, changed\n".write(toFile: outside + "/x", atomically: true, encoding: .utf8)
        let capture = capturer.capture(await LaneCapturer.list(root: repo))
        #expect(!capture.ops.contains { (op: LaneOp) in op.paths.contains("link/x") }, "\(capture.ops)")
    }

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

    /// Protects `LaneWorktree.moveHead`'s package-owned index (`readOwnIndex`, `installOwnIndex`): an honest lane moves
    /// and keeps a clean status; a link an agent put at `<T>/index` is never written through (the outside file keeps its
    /// bytes; the call refuses). Without the fix the `reset`'s lockfile replaces the outside file with index bytes.
    @Test func laneResetNeverWritesThroughALinkedIndex() async throws {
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
        #expect(await worktrees.attach(lane, repo: own, base: first, name: "mf3"))
        try "second\n".write(to: lane.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        #expect(await worktrees.moveHead(lane, to: second))
        #expect(try plain(["rev-parse", "HEAD"], in: lane.path) == second)
        #expect(try plain(["status", "--porcelain"], in: lane.path).isEmpty)

        let outside = base.path("outside")
        try "SENTINEL\n".write(toFile: outside, atomically: true, encoding: .utf8)
        let admin = own + "/.git/worktrees/lane-mf3"
        try FileManager.default.removeItem(atPath: admin + "/index")
        #expect(symlink(outside, admin + "/index") == 0)
        #expect(!(await worktrees.moveHead(lane, to: first)))
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "SENTINEL\n")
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
    /// Protects `LaneCapturer.classify`'s `ownGitEntry` (the open point of h3-sdk-fix-2): a lane folder inside another
    /// repository whose own `.git` is gone lists nothing (degraded), never that repository's subtree; a `.git` that is a
    /// link is degraded too; a folder with no repository anywhere above is still walked. Without the fix the first listing
    /// is `.complete` with the outer repository's files below the lane.
    @Test func laneListingRequiresTheLanesOwnGitEntry() async throws {
        let base = try Scratch()
        defer { base.remove() }
        let outer = try makeRepository(base.path("outer"))
        try FileManager.default.createDirectory(atPath: outer + "/lane/sub", withIntermediateDirectories: true)
        try "tracked\n".write(toFile: outer + "/lane/sub/tracked.txt", atomically: true, encoding: .utf8)
        try plain(["add", "lane/sub/tracked.txt"], in: outer)
        try plain(["commit", "-q", "-m", "lane"], in: outer)
        try "untracked\n".write(toFile: outer + "/lane/loose.txt", atomically: true, encoding: .utf8)

        let orphan = await LaneCapturer.list(root: outer + "/lane")
        #expect(orphan.paths.isEmpty, "\(orphan.paths)")
        #expect(orphan.degradedReason != nil, "\(orphan.completeness)")
        // The control: plain git, from the same folder, lists the outer repository's files there.
        #expect(try plain(["ls-files", "--cached", "--others", "--exclude-standard"], in: outer + "/lane")
            .contains("loose.txt"))

        // A lane whose `.git` is a link (to the outer repository's own `.git`): degraded, nothing listed.
        let linked = try makeRepository(base.path("linked-lane"))
        try FileManager.default.removeItem(atPath: linked + "/.git")
        #expect(symlink(outer + "/.git", linked + "/.git") == 0)
        let throughLink = await LaneCapturer.list(root: linked)
        #expect(throughLink.paths.isEmpty)
        #expect(throughLink.degradedReason != nil)

        // An honest lane (its own `.git`) is listed by git; a folder outside every repository is walked.
        let honest = await LaneCapturer.list(root: outer)
        #expect(honest.completeness == .complete)
        #expect(honest.paths.contains("lane/sub/tracked.txt"))
        let plainFolder = base.path("plain")
        try FileManager.default.createDirectory(atPath: plainFolder, withIntermediateDirectories: false)
        try "x\n".write(toFile: plainFolder + "/x.txt", atomically: true, encoding: .utf8)
        let walked = await LaneCapturer.list(root: plainFolder)
        if walked.completeness == .notRepository { #expect(walked.paths == ["x.txt"]) }
    }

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
    private typealias Stream = LaneOpStreamTests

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

    @Test(.timeLimit(.minutes(3)), arguments: [Listing.neverAnswers, .fifoIncludeHoldsIt, .gitFails])
    func anAdoptionWhoseListingGivesNoAnswerFailsAndChangesNothing(_ listing: Listing) async throws {
        let base = try await Stream.pair()
        defer { base.repo.cleanup() }
        let laneBase = URL(fileURLWithPath: base.repo.container).appendingPathComponent("journaled")
        let replica = LaneReplica(
            subject: Stream.subject, treeRoot: laneBase.appendingPathComponent("tree"),
            stateRoot: laneBase.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: laneBase.appendingPathComponent("chunks")),
            options: LaneReplicaOptions(journal: true))
        var pair = Stream.Pair(
            repo: base.repo, publisher: base.publisher, replica: replica,
            laneRoot: laneBase.appendingPathComponent("tree"))
        Stream.pump(pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at), &pair)
        let repo = pair.repo
        let head = try await repo.revParse("HEAD")

        // A checkpoint at step 1, then more work: the adoption cuts back to the checkpoint first.
        try repo.write("step-1.txt", "one\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        let frames = pair.publisher.fence(
            stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0, sha256: "",
                stepIndex: 1),
            now: Stream.at)["standby"] ?? []
        Stream.pump(frames, &pair)
        try repo.write("partial.txt", "half\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        let tip = Self.files(pair.laneRoot)
        #expect(tip["partial.txt"] == Data("half\n".utf8))
        // The session branch stands at a stray tip of its own: an adoption would park it and move the branch.
        _ = try await repo.git.checked(["branch", "nucleic/s", head], in: repo.root)
        let stray = try await repo.git.checked(
            ["commit-tree", "-m", "stray", "\(head)^{tree}", "-p", head], in: repo.root)
        _ = try await repo.git.checked(["update-ref", "refs/heads/nucleic/s", stray], in: repo.root)

        var runner = GitRunner()
        let bin = URL(fileURLWithPath: repo.container).appendingPathComponent("stand-in")
        switch listing {
        case .neverAnswers, .gitFails:
            let real = try #require(await Self.realGit())
            let answer = listing == .neverAnswers
                ? "exec sleep 120" : "echo 'fatal: made-up failure' >&2; exit 128"
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let standIn = bin.appendingPathComponent("git").path
            try """
                #!/bin/sh
                for argument in "$@"; do
                  if [ "$argument" = worktree ]; then \(answer); fi
                done
                exec '\(real)' "$@"

                """.write(toFile: standIn, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
            runner = GitRunner(executable: standIn)
        case .fifoIncludeHoldsIt:
            // Planted by writing the file, as an agent does (git itself would open the FIFO). Nothing writes to the
            // FIFO: git's open of it blocks until the runner kills git at the bound.
            let fifo = repo.container + "/fifo"
            #expect(mkfifo(fifo, 0o600) == 0)
            let config = repo.root + "/.git/config"
            let own = try String(contentsOfFile: config, encoding: .utf8)
            try (own + "[include]\n\tpath = \(fifo)\n").write(toFile: config, atomically: false, encoding: .utf8)
        }

        let destination = URL(fileURLWithPath: repo.container).appendingPathComponent("worktrees/s")
        let adoption = HydrangeaLaneAdoption(git: runner)
        let request = HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: repo.root, destination: destination,
            branch: "nucleic/s", ownerDeviceID: "owner", worktreeName: "s")
        // h3-sdk-fix-7: the FIFO case runs with the runner's bound for reads without the profile at 2 s (task-local,
        // read by `GitRunner.run` in this task); the other cases keep the real bound (nil: no override).
        let fifoBound: TimeInterval = 2
        let started = ContinuousClock.now
        do {
            #if DEBUG
            _ = try await HostGitHardening.$testUnprofiledReadTimeout.withValue(
                listing == .fifoIncludeHoldsIt ? fifoBound : nil
            ) {
                try await adoption.adopt(request)
            }
            #else
            _ = try await adoption.adopt(request)
            #endif
            Issue.record("\(listing): adopted although the worktree listing gave no answer")
        } catch let failure as HydrangeaLaneAdoption.Failure {
            guard case .git(let text) = failure, text.hasPrefix("worktree list: ") else {
                Issue.record("\(listing): unexpected \(failure)")
                return
            }
            if listing == .fifoIncludeHoldsIt {
                #expect(text.contains("\(HostGitSDKRefusal.readTimedOut)"), "cut at the bound: \(text)")
            }
        }
        let elapsed = ContinuousClock.now - started
        if listing == .neverAnswers {
            #expect(elapsed >= .seconds(HostGitHardening.unprofiledReadTimeout - 1), "\(elapsed)")
        }
        #if DEBUG
        if listing == .fifoIncludeHoldsIt {
            #expect(elapsed >= .seconds(fifoBound - 1), "held by the FIFO until the bound: \(elapsed)")
        }
        #endif
        #expect(elapsed < .seconds(HostGitHardening.unprofiledReadTimeout + 20), "\(listing): \(elapsed)")

        // Nothing changed: the branch, no parked tip, the lane's files (the cut undone), nothing attached or moved.
        let plain = GitRunner()
        let config = repo.root + "/.git/config"
        if listing == .fifoIncludeHoldsIt, let text = try? String(contentsOfFile: config, encoding: .utf8),
            let cut = text.range(of: "[include]\n")
        {
            try String(text[..<cut.lowerBound]).write(toFile: config, atomically: false, encoding: .utf8)
        }
        #expect(try await plain.checked(["rev-parse", "refs/heads/nucleic/s"], in: repo.root) == stray, "\(listing)")
        let parked = try await plain.run(
            ["rev-parse", "--verify", "-q", "refs/nucleic/convergence/incoming/owner/nucleic/s"], in: repo.root)
        #expect(!parked.ok, "\(listing)")
        #expect(Self.files(pair.laneRoot) == tip, "\(listing)")
        #expect(!LaneWorktree.isAttached(pair.laneRoot), "\(listing)")
        #expect(!FileManager.default.fileExists(atPath: destination.path), "\(listing)")
    }
}

#endif
