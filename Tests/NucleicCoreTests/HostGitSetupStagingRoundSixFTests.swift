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

    // MARK: init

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
