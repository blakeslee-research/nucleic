// Round 6g (writer W1): the runner's answers to review RA of round 6f, and its parts of decisions a1 and RB6f-3/-8.
// - RA6f-1 (H3-D124 revised): a staged clone reserves its destination's name with an empty placeholder before git runs;
//   the finished clone replaces it by one plain rename (only an EMPTY folder is replaced).
// - RA6f-2 (H3-D147): `HostGitDescriptorFiles.removeTree(named:in:expected:)` checks the OPENED top folder, removes by
//   descriptor only, and never enters or removes anything on another device.
// - RA6f-3: only "something is at the name" errors of the move are M31; any other is a plain failure.
// - RA6f-4: the staging sweep at launch (`GitRunner.sweepStagingAtLaunch`).
// - RA6f-5: a kill at a caller's own shorter bound stays `GitError.timedOut`.
// - RA6f-7 d: the in-place (other-volume) init with a plant throws M31.
// - RB6f-3: `read-tree -mu` is a work-tree write for the partial-clone gate.
// - Decision a1: every probe runs `git --no-pager`.
// Every test has its own data root (bound with `NucleicPaths.$testDataRoot`), agent root and staging folder below a
// throwaway scratch folder; nothing touches the real home or the real data root. A recording stand-in git answers
// `git version`, logs its working directory and arguments, runs an optional action, then the real git. POSIX only.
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
@_spi(HostSafety) import HydrangeaHostSafety

@Suite("Round 6g: the hardened runner", .serialized)
struct GitRunnerRoundSixGTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: RA6f-1, the destination's name reserved before git runs

    // MARK: RA6f-2, removal by descriptor

    /// Right after the opened top folder passed its identity check (DEBUG `testAfterTopCheck`), the folder is renamed
    /// away and a victim folder holding a file is put at its name. The removal goes on through the descriptor it holds:
    /// the original's content is removed (it is empty at its new name), the victim and its file stay, and the call throws
    /// (the last `unlinkat` meets a folder that is not empty). Before round 6g the top was re-read BY NAME after the check,
    /// so the victim's file and the victim were removed.
    /// Revert (proof): HostGitDescriptorFiles.swift `removeTree(named:in:expected:)`, the open-then-compare and
    /// `removeContents` replaced by `fstatat` + `DescriptorCalls.removeTree(name, …)` (round 6f's body).
    @Test func aRemovalNeverFollowsASwapAfterItsCheck() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let tree = base + "/tree"
        try FileManager.default.createDirectory(atPath: tree + "/sub", withIntermediateDirectories: true)
        try "old\n".write(toFile: tree + "/sub/file", atomically: true, encoding: .utf8)
        try "old\n".write(toFile: tree + "/top.txt", atomically: true, encoding: .utf8)
        let expected = try #require(G6Fixture.identity(tree))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let swap: @Sendable (String) -> Void = { name in
            guard name == "tree" else { return }
            try? FileManager.default.moveItem(atPath: tree, toPath: base + "/tree.away")
            try? FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: false)
            try? "the victim's\n".write(toFile: tree + "/victim.txt", atomically: true, encoding: .utf8)
        }
        var threw = false
        do {
            _ = try HostGitDescriptorFiles.$testAfterTopCheck.withValue(swap) {
                try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected)
            }
        } catch {
            threw = true
        }
        #expect(threw, "the removal reported success with a victim at the name")
        #expect(try String(contentsOfFile: tree + "/victim.txt", encoding: .utf8) == "the victim's\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree) == ["victim.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: base + "/tree.away").isEmpty)
    }

    // MARK: RA6f-3, the move's errno classes

    // MARK: RA6f-4, the staging sweep at launch

    // MARK: RA6f-5, whose bound killed the read

    // MARK: RA6f-7 d, the in-place init

    /// The staging folder counts as on another device (DEBUG `sameDeviceOverride`), so the `init` runs in place, in the
    /// held folder; right before git starts (the LAST check, `afterSetupCheck`) a `.git` holding a `commondir` is planted
    /// there. The after-call check records it (LOG3 `what=commondir`, the quarantine), and the call now throws M31 after
    /// the call, as the staged init does; round 6f recorded and returned git's result.
    /// Revert (proof): GitRunner.swift `finishNoLocationAfterCall`, `.initialise` arm, the added
    /// `throw Self.recordSetupReplaced(target, afterCall: true)` removed.
    @Test func anInPlaceInitWithAPlantThrows() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let folder = f.agent + "/fresh"
        let elsewhere = f.scratch + "/elsewhere"
        for path in [folder, elsewhere] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let checks = G6Counter()
        let plant: @Sendable (String) -> Void = { verb in
            // `run` checks twice before it spawns; the plant goes in at the second (the last).
            guard verb == "init", checks.next() == 2 else { return }
            try? FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: false)
            try? (elsewhere + "\n").write(toFile: folder + "/.git/commondir", atomically: false, encoding: .utf8)
        }
        let capture = HostGitLogCapture()
        do {
            let result = try await GitRunner.HostGitTestHooks.$sameDeviceOverride.withValue(false) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(plant) {
                    try await f.scope(capture: capture) { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
                }
            }
            Issue.record("expected M31 after the call, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.initialise, _, false) = refusal else {
                Issue.record("expected M31 after the call, got \(refusal)")
                return
            }
        }
        #expect(capture.lines.contains { $0.line == "hostgit.setup.inplace verb=init reason=other-volume" })
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=init what=commondir") })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")))
    }

    // MARK: RB6f-3, the partial-clone gate's `read-tree` rule

    // MARK: Decision a1, the probe's `--no-pager`

}

// MARK: - Fixture

/// Counts calls from any task.
private final class G6Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

/// A throwaway agent root, a data root (whose staging folder the tests look at; inside the agent root for the one test
/// that asks), and a stand-in `git` that answers `git version`, logs `<pwd -P>` and its arguments for every other call,
/// runs an optional action, then the real git. Immutable, so a test can hand it to a task.
private final class G6Fixture: Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }
    /// The staging folder in the file system's spelling (the scratch folder is already resolved).
    var stagingPath: String { dataRoot.path + "/host-git/staging" }

    init(dataRootInsideAgent: Bool = false) throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = G6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: (dataRootInsideAgent ? agent : scratch) + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = G6Fixture.findRealGit() else {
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

    func trust(recorded: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The logged calls whose verb (the first argument after the global options) is `verb`, with all their arguments.
    func calls(verb: String) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { args in
            var index = 0
            while index < args.count {
                guard args[index].utf8.first == 0x2D else { return args[index] == verb }
                index += withValue.contains(args[index]) ? 2 : 1
            }
            return false
        }
    }

    /// The names in the staging folder (none when it does not exist).
    func stagingEntries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []).sorted()
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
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

    /// `repo` inside the agent root, with one commit on `main` (plain git).
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try plain(["config", "user.name", "Runner Test"], in: repo)
        try plain(["config", "user.email", "runner@test.invalid"], in: repo)
        try plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: repo)
        try plain(["commit", "-q", "-m", "initial"], in: repo)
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

    /// Device and inode of `path` (`lstat`); nil when it cannot be taken.
    static func identity(_ path: String) -> SessionFileOpen.Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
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
