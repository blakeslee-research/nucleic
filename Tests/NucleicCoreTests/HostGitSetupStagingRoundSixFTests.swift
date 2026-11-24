// Round 6f (writer W1; review RA S1-1, S2-1, S3-1; H3-D124): an `init` or `clone` the no-location rule governs (its
// folder lies inside an agent-writable root) runs in the app's staging folder `<realpath(data root)>/host-git/staging`,
// outside every root, and what git made is moved into place by one rename that never replaces an entry. A stand-in git
// logs its physical working directory (`pwd -P`) and runs the real git. The DEBUG hook
// `GitRunner.HostGitTestHooks.beforeSetupMove` plants or swaps right before the move; `sameDeviceOverride` stands in for
// a destination on another disk. Each test has its own data root, agent root and staging folder. POSIX only.
#if !os(Windows)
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

@Suite("Round 6f: init and clone staged outside every root", .serialized)
struct HostGitSetupStagingRoundSixFTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: clone

    /// git runs in a call folder below the staging folder, never below the agent root, and the finished clone is at the
    /// destination afterwards, with nothing left in the staging folder. Round 6e cloned in `<parent>/<name>` itself (made
    /// by the app inside the held parent), so the logged folder was the destination. Protects the staged clone branch of
    /// `prepareHardened` and `finishStagedClone`.
    @Test func cloneRunsOutsideEveryRoot() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones é"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["clone", "-q", source, "copy ü"], in: parent) }
        #expect(result.ok, "\(result.stderr)")
        let cwd = try #require(f.workingDirectory(ofCallWith: "clone"))
        #expect(cwd.hasPrefix(f.stagingPath + "/"), "git ran in \(cwd)")
        #expect(!cwd.hasPrefix(f.agent + "/"), "git ran inside the agent root")
        #expect(FileManager.default.fileExists(atPath: parent + "/copy ü/README.md"))
        #expect(try f.plain(["rev-parse", "--show-toplevel"], in: parent + "/copy ü") == f.real(parent + "/copy ü"))
        #expect(try f.plain(["config", "remote.origin.url"], in: parent + "/copy ü") == source)
        #expect(f.stagingEntries().isEmpty)
    }

    /// An entry that appears at the destination's name before the move (here a folder of the agent's, with a file) is
    /// never replaced: the move refuses, M31 is thrown after the call, the staged clone is removed, and the agent's folder
    /// keeps exactly what it held. Without staging the hook never runs and the clone succeeds (no M31).
    ///
    /// Round 6g (class T, review RA, RA6f-1; H3-D124 revised): the destination's name is now reserved by the app's empty
    /// placeholder before git runs, so the agent's entry is a FILE put into that placeholder: the plain rename replaces
    /// only an empty folder, refuses this one (`ENOTEMPTY`/`EEXIST`, "something is at the name"), and the rest is as
    /// before: M31 after the call, the planted file untouched, the staging folder empty, the quarantine.
    @Test func aNameThatAppearsBeforeTheMoveRefuses() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let planted = parent + "/copy"
        let plant: @Sendable (String) -> Void = { finalPath in
            guard finalPath == planted else { return }
            // Integration 6c (class T): since round 6h (X6g-4) the placeholder is mode 0500; the agent makes it writable
            // first, as it can (it is the same user), then puts its file in.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: planted)
            try? "the agent's\n".write(toFile: planted + "/agent.txt", atomically: false, encoding: .utf8)
        }
        let refusal = await f.refusal {
            try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(plant) {
                try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
        }
        guard case .setupDestinationReplaced(.clone, _, false)? = refusal else {
            Issue.record("expected M31 after the call, got \(String(describing: refusal))")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: planted) == ["agent.txt"])
        #expect(try String(contentsOfFile: planted + "/agent.txt", encoding: .utf8) == "the agent's\n")
        #expect(f.stagingEntries().isEmpty)
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: planted + "/.git")))
    }

    /// The destination's parent is renamed away and replaced by a link to a victim holding an empty folder of the
    /// destination's name, right before the move. git never wrote below the root; the move goes into the HELD parent
    /// (the renamed one), the walk finds the path leading elsewhere, the moved clone is removed again, and M31 is thrown.
    /// The victim is untouched and its folder still empty; nothing of the clone is left anywhere, the staging folder
    /// included. Without staging the hook never runs: the call succeeds (no M31), and the path leads to the clone.
    @Test func aParentSwappedBeforeTheMoveLeavesTheVictimAlone() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        let victim = f.scratch + "/victim"
        for folder in [parent, victim + "/copy"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let swap: @Sendable (String) -> Void = { finalPath in
            guard finalPath == parent + "/copy" else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: victim)
        }
        let refusal = await f.refusal {
            try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(swap) {
                try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
        }
        guard case .setupDestinationReplaced(.clone, _, false)? = refusal else {
            Issue.record("expected M31 after the call, got \(String(describing: refusal))")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim) == ["copy"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/copy").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: parent + ".moved/copy"), "the moved clone was left behind")
        #expect(f.stagingEntries().isEmpty)
    }

    /// Integration 6a (T+, proof S3-1): the parent is renamed away and a fresh REAL folder takes its name right before the
    /// move, so the path still opens link-free but leads to another folder than the held one (the case above, a link,
    /// already fails the walk's open). The chain comparison after the move must see it: the moved clone is removed from
    /// the held parent and M31 is thrown; the new folder stays empty. Fails with `intact = true` after the open (the call
    /// succeeds and the clone stays in the renamed folder).
    @Test func aParentReplacedByAFolderBeforeTheMoveIsSeen() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let swap: @Sendable (String) -> Void = { finalPath in
            guard finalPath == parent + "/copy" else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: false)
        }
        let refusal = await f.refusal {
            try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(swap) {
                try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
        }
        guard case .setupDestinationReplaced(.clone, _, false)? = refusal else {
            Issue.record("expected M31 after the call, got \(String(describing: refusal))")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: parent + ".moved/copy"), "the moved clone was left behind")
        #expect(f.stagingEntries().isEmpty)
    }

    /// A clone that fails (no such source) leaves nothing at the destination and nothing in the staging folder; git ran
    /// in the staging folder. Pin.
    @Test func aFailedCloneLeavesNothing() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let result = try await f.scope {
            try await f.runner.run(["clone", "-q", f.scratch + "/no such repository", "gone"], in: parent)
        }
        #expect(!result.ok)
        #expect(!FileManager.default.fileExists(atPath: parent + "/gone"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent).isEmpty)
        #expect(f.workingDirectory(ofCallWith: "clone")?.hasPrefix(f.stagingPath + "/") == true)
        #expect(f.stagingEntries().isEmpty)
    }

    /// A clone killed at its deadline (the stand-in clones, then hangs) leaves nothing at the destination and nothing in
    /// the staging folder. Pin of the killed path's clean-up.
    @Test func aKilledCloneLeavesNothing() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try f.setAction("clone", "'\(f.realGit)' \"$@\" >/dev/null 2>&1; sleep 20; exit 0")
        let started = Date()
        await #expect(throws: GitError.self) {
            _ = try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent, timeout: 3) }
        }
        #expect(Date().timeIntervalSince(started) < 15)
        #expect(!FileManager.default.fileExists(atPath: parent + "/copy"))
        #expect(f.stagingEntries().isEmpty)
    }

    /// A local source given relatively would be read against the staging folder: refused before git runs
    /// (`pointerMismatch`). Without the rule git runs in the staging folder and fails to find the source (no refusal).
    @Test func aRelativeLocalSourceIsRefused() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        _ = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let refusal = await f.refusal {
            try await f.scope { try await f.runner.run(["clone", "-q", "../../source repo", "copy"], in: parent) }
        }
        #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
        #expect(f.workingDirectory(ofCallWith: "clone") == nil, "git ran")
        #expect(!FileManager.default.fileExists(atPath: parent + "/copy"))
        #expect(f.stagingEntries().isEmpty)  // integration 6a (item 6(b)): nothing left in staging on this refusal either
    }

    /// Another device than the staging folder's (stood in for by `sameDeviceOverride`): a clone is refused before git
    /// runs (`cloneAcrossVolumes`, M39, LOG2 `across-volumes`); an `init` runs in place, as round 6e did, with one log
    /// line. Protects the device check of `prepareHardened`.
    @Test func theVolumeRuleRefusesAcrossDevices() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        let folder = f.agent + "/fresh"
        for path in [parent, folder] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let capture = HostGitLogCapture()
        let refusal = await f.refusal {
            try await GitRunner.HostGitTestHooks.$sameDeviceOverride.withValue(false) {
                try await f.scope(capture: capture) {
                    try await f.runner.run(["clone", "-q", source, "copy"], in: parent)
                }
            }
        }
        #expect(refusal == .cloneAcrossVolumes)
        #expect(f.workingDirectory(ofCallWith: "clone") == nil, "git ran")
        #expect(!FileManager.default.fileExists(atPath: parent + "/copy"))
        #expect(capture.lines.contains { $0.line.contains("reason=across-volumes") })

        let initCapture = HostGitLogCapture()
        let initialised = try await GitRunner.HostGitTestHooks.$sameDeviceOverride.withValue(false) {
            try await f.scope(capture: initCapture) { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        }
        #expect(initialised.ok, "\(initialised.stderr)")
        #expect(f.workingDirectory(ofCallWith: "init") == f.real(folder))
        #expect(FileManager.default.fileExists(atPath: folder + "/.git/HEAD"))
        #expect(initCapture.lines.contains { $0.line == "hostgit.setup.inplace verb=init reason=other-volume" })
        #expect(f.stagingEntries().isEmpty)
    }

    // MARK: init

    /// git runs in a call folder below the staging folder, and the `.git` it made is moved into the folder, which is then
    /// an ordinary repository there (its top level, not bare). Round 6e ran git in the folder itself. Protects the staged
    /// init branch of `prepareHardened` and `finishStagedInit`.
    @Test func initRunsOutsideEveryRoot() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let folder = f.agent + "/naïve dir/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        #expect(result.ok, "\(result.stderr)")
        let cwd = try #require(f.workingDirectory(ofCallWith: "init"))
        #expect(cwd.hasPrefix(f.stagingPath + "/"), "git ran in \(cwd)")
        #expect(FileManager.default.fileExists(atPath: folder + "/.git/HEAD"))
        #expect(try f.plain(["rev-parse", "--show-toplevel"], in: folder) == f.real(folder))
        #expect(try f.plain(["rev-parse", "--is-bare-repository"], in: folder) == "false")
        #expect(try f.plain(["symbolic-ref", "HEAD"], in: folder) == "refs/heads/main")
        #expect(f.stagingEntries().isEmpty)
    }

    /// A `.git` that appears in the folder before the move (here a pointer file naming a victim repository) is never
    /// replaced: M31 after the call, the staged repository removed, the pointer exactly as the agent wrote it, the victim
    /// untouched. Without staging the hook never runs and the init succeeds.
    @Test func aGitEntryThatAppearsBeforeTheMoveRefuses() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let victim = try f.sourceRepository()
        let victimConfig = try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config"))
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let pointer = "gitdir: \(victim)/.git\n"
        let plant: @Sendable (String) -> Void = { finalPath in
            guard finalPath == folder + "/.git" else { return }
            try? pointer.write(toFile: finalPath, atomically: false, encoding: .utf8)
        }
        let refusal = await f.refusal {
            try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(plant) {
                try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
        }
        guard case .setupDestinationReplaced(.initialise, _, false)? = refusal else {
            Issue.record("expected M31 after the call, got \(String(describing: refusal))")
            return
        }
        #expect(try String(contentsOfFile: folder + "/.git", encoding: .utf8) == pointer)
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config")) == victimConfig)
        #expect(f.stagingEntries().isEmpty)
    }

    /// Call folders of an app process that no longer runs are removed from the staging folder (once per process and
    /// staging folder); this process's own stay. Pin.
    @Test func aStaleStagingFolderIsSwept() async throws {
        let f = try StagingFixture()
        defer { f.cleanup() }
        let stale = f.stagingPath + "/2147483000-stale"
        let live = f.stagingPath + "/\(getpid())-live"
        for path in [stale + "/inner", live] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        try "left by a crash\n".write(toFile: stale + "/inner/file", atomically: true, encoding: .utf8)
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.stagingEntries() == ["\(getpid())-live"])
        var info = stat()
        #expect(stat(f.stagingPath, &info) == 0 && (info.st_mode & 0o077) == 0, "the staging folder is not private")
    }
}

// MARK: - Fixture

/// A throwaway agent root, a data root (whose staging folder the tests look at), and a stand-in `git` that answers
/// `git version`, logs `<pwd -P>` and its arguments for every other call, runs an optional action, then the real git.
/// Used from one test task only.
private final class StagingFixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String

    var runner: GitRunner { GitRunner(executable: bin + "/git") }
    /// The staging folder in the file system's spelling (the scratch folder is already resolved).
    var stagingPath: String { dataRoot.path + "/host-git/staging" }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6f-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = StagingFixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = StagingFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(capture: HostGitLogCapture? = nil, _ body: () async throws -> T) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// The `HostGitRefusal` `body` threw; nil when it returned or threw anything else (recorded as an issue).
    func refusal(_ body: () async throws -> GitCommandResult) async -> HostGitRefusal? {
        do {
            let result = try await body()
            Issue.record("expected a refusal, the call returned status \(result.status)")
            return nil
        } catch let refusal as HostGitRefusal {
            return refusal
        } catch {
            Issue.record("expected a refusal, got \(error)")
            return nil
        }
    }

    /// `case " $* " in *" <verb> "*) <script> ;; esac` as the stand-in's action.
    func setAction(_ verb: String, _ script: String) throws {
        try "case \" $* \" in *\" \(verb) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The physical working directory of the last logged call whose arguments hold `verb`; nil when none was logged.
    func workingDirectory(ofCallWith verb: String) -> String? {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var found: String?
        var cwd: String?
        var arguments: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                cwd = nil
                arguments = []
            } else if line.hasPrefix("CWD ") {
                cwd = String(line.dropFirst(4))
            } else if line.hasPrefix("ARG ") {
                arguments.append(String(line.dropFirst(4)))
            } else if line == "END", arguments.contains(verb) {
                found = cwd
            }
        }
        return found
    }

    /// The names in the staging folder (none when it does not exist).
    func stagingEntries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []).sorted()
    }

    /// A repository with one commit outside the agent root (plain git): a clone source or a victim.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `realpath`, or the path itself when it does not resolve.
    func real(_ path: String) -> String {
        StagingFixture.realPath(path)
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
#endif
