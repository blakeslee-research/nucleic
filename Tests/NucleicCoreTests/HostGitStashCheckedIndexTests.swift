import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.12.4 M14 and 3.14), review 5's M2: `stash push` runs
// only against the app's checked copy of the index (`HostGitStaging.withCheckedIndex`, `GIT_INDEX_FILE`), and the runner's
// submodule gate reads the entries from that copy, the very file git reads after the spawn, which only the app writes.
// A recording `git` (a shell script that appends its argv and a few environment keys to a log, then runs the real git) in
// throwaway repositories under a fresh temporary folder; every test runs inside its own data root, trust snapshot and
// log capture. Marker programs only append a word.

#if DEBUG && !os(Windows)

@Suite("Host git runner: stash on the checked copy of the index")
struct HostGitStashCheckedIndexTests {
    /// The app's form through the wrapper: the stash runs, git is given the copy in the app's own index folder, and the
    /// wrapper's write-back leaves the index and work tree as a plain stash does. Protects `stashIndexGate`'s `.allowed`
    /// path (the folder it computes is the wrapper's).
    @Test func stashPushRunsOnTheCheckedCopy() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        try f.dirty()
        let result = try await f.stashOnCopy(["stash", "push", "--include-untracked", "-m", "aside"])
        #expect(result.ok, "\(result.stderr)")
        let call = try #require(f.calls(verb: "stash").first)
        let copy = try #require(call.env["GIT_INDEX_FILE"])
        #expect((copy as NSString).deletingLastPathComponent == StashFixture.realPath(f.dataRoot.path + "/host-git/index"))
        #expect(try f.plain(["stash", "list"]).out.contains("aside"))
        #expect(try f.plain(["status", "--porcelain", "--untracked-files=all"]).out.isEmpty)
        #expect(try f.plain(["diff", "--cached", "--quiet"]).status == 0)
    }

    /// Without the copy there is no `stash push`: no `GIT_INDEX_FILE`, one inside an agent-writable root, a relative one,
    /// one that leaves the app's folder through `..`; nor `stash`, `stash -u` or `stash create` in those forms. Nothing is
    /// spawned. Protects `stashIndexGate`'s `.notTheCheckedCopy` (before the fix each of these ran, reading the index by
    /// path, then git read it again).
    @Test func stashPushWithoutTheCheckedCopyIsRefused() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        try f.dirty()
        let agentCopy = f.agent + "/index-copy"
        try FileManager.default.copyItem(atPath: f.common + "/index", toPath: agentCopy)
        let folder = f.dataRoot.path + "/host-git/index"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let cases: [([String], [String: String])] = [
            (["stash", "push", "-m", "x"], [:]),
            (["stash"], [:]),
            (["stash", "-u"], [:]),
            (["stash", "create"], [:]),
            (["stash", "push", "-m", "x"], ["GIT_INDEX_FILE": agentCopy]),
            (["stash", "push", "-m", "x"], ["GIT_INDEX_FILE": "index-copy"]),
            (["stash", "push", "-m", "x"], ["GIT_INDEX_FILE": StashFixture.realPath(folder) + "/../index-copy"]),
        ]
        let capture = HostGitLogCapture()
        for (args, env) in cases {
            do {
                _ = try await f.scope(capture: capture) { try await f.runner.run(args, in: f.repo, env: env) }
                Issue.record("expected a refusal for \(args) \(env.keys.sorted())")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "stash push"))
            }
        }
        #expect(f.calls(verb: "stash").isEmpty)
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=stash reason=stash-index") })
        #expect(try f.plain(["stash", "list"]).out.isEmpty)
    }

    /// The copy holds a gitlink: M14 refuses, nothing is spawned. Protects `stashIndexGate`'s `.mayHoldGitlink`.
    @Test func gitlinkInTheCheckedCopyIsRefused() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        let head = try f.plain(["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try f.plain(["update-index", "--add", "--cacheinfo", "160000,\(head),link"])
        try f.dirty()
        let capture = HostGitLogCapture()
        do {
            _ = try await f.stashOnCopy(["stash", "push", "-m", "x"], capture: capture)
            Issue.record("expected M14")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .stashWithGitlink(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "stash").isEmpty)
        #expect(capture.notices.contains { $0.kind == .stashGitlink })
    }

    /// Review 5's M2 (its test 2): after the copy was taken, the agent renames an index holding a gitlink into
    /// `<GIT_DIR>/index` (a populated submodule with `ignore = none` whose own config defines a clean filter, and a
    /// stat-dirty file in it). The gate reads the copy and lets the stash run; git reads the copy too, so it never starts
    /// the submodule's `status` and the filter never runs. Protects the gate reading the file `GIT_INDEX_FILE` names, not
    /// `<GIT_DIR>/index` (which would refuse here), and pins git's behaviour the fix relies on.
    @Test func realIndexSwappedForAGitlinkNeverReachesGit() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        let source = try f.makeRepository("subsource")
        try f.plain(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, "sm"])
        try f.plain(["commit", "-qm", "add sm"])
        try f.plain(["config", "-f", ".gitmodules", "submodule.sm.ignore", "none"])
        try f.plain(["commit", "-qam", "ignore none"])
        let gitlinkIndex = f.scratch + "/gitlink-index"
        try FileManager.default.copyItem(atPath: f.common + "/index", toPath: gitlinkIndex)
        try f.plain(["rm", "-q", "--cached", "sm"])
        let sub = f.repo + "/sm"
        _ = try f.plainIn(sub, ["config", "filter.m.clean", "sh -c 'echo ran >> \(f.marker); cat'"])
        try "* filter=m\n".write(toFile: sub + "/.gitattributes", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: sub + "/README.md")
        try "dirty\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: f.marker)

        let index = f.common + "/index"
        let result = try await f.stashOnCopy(["stash", "push", "-m", "x"]) {
            // The agent's swap, between the wrapper's copy and the spawn.
            #expect(rename(gitlinkIndex, index) == 0)
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.calls(verb: "stash").count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.marker), "the submodule's filter ran")
    }

    /// With real git: `stash push --include-untracked -m` on the checked copy, then the wrapper's write-back, leaves the
    /// same stash trees, index and work tree as a plain `stash push` in an identical repository. A guard of the
    /// equivalence the fix note records (it passes with or without the fix).
    @Test func stashOnTheCopyMatchesPlainStash() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        try f.dirty()
        let twin = f.agent + "/twin"
        try FileManager.default.copyItem(atPath: f.repo, toPath: twin)
        let dates = ["GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"]
        _ = try f.plainIn(twin, ["stash", "push", "--include-untracked", "-m", "same"], extra: dates)
        let result = try await f.stashOnCopy(["stash", "push", "--include-untracked", "-m", "same"], env: dates)
        #expect(result.ok, "\(result.stderr)")
        let trees = ["stash^{tree}", "stash^1^{tree}", "stash^2^{tree}", "stash^3^{tree}"]
        for probe in [["rev-parse"] + trees, ["ls-files", "-s"], ["status", "--porcelain", "--untracked-files=all"]] {
            #expect(try f.plain(probe).out == f.plainIn(twin, probe).out, "\(probe)")
        }
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8)
            == String(contentsOfFile: twin + "/README.md", encoding: .utf8))
    }

    /// Round 6d (delta review 7, F3 (c)): the app is killed after `stash push` ran on the copy and before the write-back.
    /// The stash exists and the work tree is reset, while the real index still holds the set-aside changes and the app's
    /// `index.lock` stays. Launch recovery finishes the write-back: index and status as a plain stash leaves them, no lock.
    /// Before this round nothing did, and the index kept the stashed entries.
    @Test func killedStashIsFinishedAtLaunch() async throws {
        let f = try StashFixture()
        defer { f.cleanup() }
        try f.dirty()
        let twin = f.agent + "/twin"
        try FileManager.default.copyItem(atPath: f.repo, toPath: twin)
        let dates = ["GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"]
        _ = try f.plainIn(twin, ["stash", "push", "--include-untracked", "-m", "same"], extra: dates)
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            _ = try await f.stashOnCopy(
                ["stash", "push", "--include-untracked", "-m", "same"], env: dates, kill: .afterBody)
        }
        #expect(FileManager.default.fileExists(atPath: f.common + "/index.lock"))
        #expect(try f.plain(["stash", "list"]).out.contains("same"))
        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(!FileManager.default.fileExists(atPath: f.common + "/index.lock"))
        for probe in [["ls-files", "-s"], ["status", "--porcelain", "--untracked-files=all"], ["rev-parse", "stash^{tree}"]] {
            #expect(try f.plain(probe).out == f.plainIn(twin, probe).out, "\(probe)")
        }
        #expect(capture.notices.contains { $0.kind == .indexRecovered && $0.detail == "completed" })
    }
}

// MARK: - Fixture (private to this file)

private struct StashRecordedCall {
    var cwd = ""
    var args: [String] = []
    var env: [String: String] = [:]

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("-") else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct StashShellResult {
    let status: Int32
    let out: String
    let err: String
}

private final class StashFixture: @unchecked Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let marker: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-stash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = StashFixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        marker = scratch + "/marker"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = StashFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = StashFixture.recordingScript(log: log, realGit: realGit)
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        _ = try makeRepository("repo")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(capture: HostGitLogCapture? = nil, _ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// `args` through the runner inside `HostGitStaging.withCheckedIndex`, with `GIT_INDEX_FILE` naming the copy, as the
    /// app's `stashDirt` runs it; `between` runs in the wrapper's body before the call.
    func stashOnCopy(
        _ args: [String], env: [String: String] = [:], capture: HostGitLogCapture? = nil,
        kill: HostGitStaging.TestKillPoint? = nil, between: @escaping @Sendable () -> Void = {}
    ) async throws -> GitCommandResult {
        let runner = self.runner
        let repo = self.repo
        let trust = self.trust()
        let dataRoot = self.dataRoot
        return try await scope(capture: capture) {
            // Round 6d: `kill` is the DEBUG kill point of the wrapper (nil: none), to leave what a killed app leaves.
            try await HostGitStaging.$testKill.withValue(kill) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: trust, dataRoot: dataRoot,
                    probe: { arguments, cwd in try await runner.checked(arguments, in: cwd) }
                ) { (indexPath, _) -> GitCommandResult in
                    between()
                    return try await runner.run(
                        args, in: repo, env: env.merging(["GIT_INDEX_FILE": indexPath]) { _, new in new })
                }
            }
        }
    }

    /// Round 6d: launch recovery of interrupted index write-backs, as `recoverInterruptedGitOperations` runs it first.
    func launch(capture: HostGitLogCapture? = nil) async {
        let dataRoot = self.dataRoot
        await HostGitTrust.$override.withValue(trust()) {
            await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                await HostGitIndexWriteBack.recoverAtLaunch(dataRoot: dataRoot)
            }
        }
    }

    /// A staged change, an unstaged one on top, a deletion and an untracked file.
    func dirty() throws {
        try "staged\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try "staged and more\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try "second\n".write(toFile: repo + "/second.txt", atomically: true, encoding: .utf8)
        try plain(["add", "second.txt"])
        try plain(["commit", "-qm", "second"])
        try FileManager.default.removeItem(atPath: repo + "/second.txt")
        try "untracked\n".write(toFile: repo + "/untracked.txt", atomically: true, encoding: .utf8)
    }

    func makeRepository(_ name: String) throws -> String {
        let path = agent + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        _ = try plainIn(path, ["init", "-q", "-b", "main"])
        _ = try plainIn(path, ["config", "user.name", "Stash Test"])
        _ = try plainIn(path, ["config", "user.email", "stash@test.invalid"])
        _ = try plainIn(path, ["config", "commit.gpgsign", "false"])
        try "# \(name)\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
        _ = try plainIn(path, ["add", "README.md"])
        _ = try plainIn(path, ["commit", "-q", "-m", "initial"])
        return path
    }

    @discardableResult
    func plain(_ args: [String]) throws -> StashShellResult {
        try plainIn(repo, args)
    }

    @discardableResult
    func plainIn(_ cwd: String, _ args: [String], extra: [String: String] = [:]) throws -> StashShellResult {
        var environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        environment.merge(extra) { _, new in new }
        let result = try StashFixture.shell(realGit, args, cwd: cwd, environment: environment)
        guard result.status == 0 || args.contains("--quiet") else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [StashRecordedCall] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [StashRecordedCall] = []
        var current: StashRecordedCall?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = StashRecordedCall()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("CWD ") {
                current?.cwd = String(line.dropFirst(4))
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            } else if line.hasPrefix("ENV "), let equals = line.firstIndex(of: "=") {
                let key = String(line[line.index(line.startIndex, offsetBy: 4)..<equals])
                let value = String(line[line.index(after: equals)...])
                if value != "UNSET" { current?.env[key] = value }
            }
        }
        return calls.filter { $0.verb == verb }
    }

    private static func recordingScript(log: String, realGit: String) -> String {
        """
        #!/bin/sh
        if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
        {
          echo "CALL"
          echo "CWD $(pwd -P)"
          for a in "$@"; do printf 'ARG %s\\n' "$a"; done
          for k in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE; do
            eval "v=\\${$k-UNSET}"; printf 'ENV %s=%s\\n' "$k" "$v"
          done
          echo "END"
        } >> '\(log)'
        exec '\(realGit)' "$@"

        """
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

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func shell(
        _ executable: String, _ args: [String], cwd: String, environment: [String: String]
    ) throws -> StashShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return StashShellResult(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
    }
}

#endif
