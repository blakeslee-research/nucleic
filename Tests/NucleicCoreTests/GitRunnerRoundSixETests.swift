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

// Round 6e, worker E1 (`.orchestra-notes/h3-6e-e1.md`): the runner's and the rule's part of the second fix round, from
// review A1 of round 6d (`.orchestra-notes/h3-6d-review-a1.md`), A2-5 and A2-6 (`h3-6d-review-a2.md`) and B5
// (`h3-6d-review-b.md`).
// - `RoundSixERuleTests`: no process (the rule, the texts, the notice key, the user-program parse, the byte helpers).
// - `RoundSixERunnerTests`: the app runner with a recording `git` (logs its argv, runs an optional action, then the real
//   git) in throwaway repositories, each test in its own data root, trust snapshot and log capture.
// Each test names the code it protects and says whether it would fail on the code before this round.

// MARK: - The rule, pure

@Suite("Round 6e: the hardening rule")
struct RoundSixERuleTests {

    private static let found = HostGitHardening.SigningDefaultPrograms(
        gpg: "/nucleic-tests/bin/gpg", gpgsm: "/nucleic-tests/bin/gpgsm", sshKeygen: "/nucleic-tests/bin/ssh-keygen")

    // MARK: Item 1, signing (review A1, S1-1)

    // MARK: Item 2, the once-only notice key (review A1, S3-5)

    // MARK: Item 3, the autostash gate's verbs (review A1, S2-1)

    // MARK: Item 4, the `packed-refs` search (review A1, S3-8)

    #if !os(Windows)
    #endif

    // MARK: Item 4, the texts (review B, B5; review A1, S3-3)

    // MARK: Item 5, `parse` (review A1, S2-2)

    // MARK: Item 7 (review A1, S3-7, S5; review A2, A2-6)

    /// A caller's own `--ref-format` that is not `files`, its valueless form, and `--no-ref-format` (which falls back to
    /// `GIT_DEFAULT_REF_FORMAT` and `init.defaultRefFormat`) are refused for `init` and `clone`; `--ref-format=files`
    /// passes; `GIT_DEFAULT_REF_FORMAT` is absent from the environment whoever sets it. Before this round all of them
    /// passed and the variable reached git. Protects `refFormat` in `undoingOptions` and `absentKeys`.
    @Test func refFormatCannotBeUndoneAndItsVariableNeverReachesGit() throws {
        for (verb, tail) in [("init", ["-q"]), ("clone", ["https://example.invalid/x.git", "/nucleic-tests/e6/dst"])] {
            for option in [["--ref-format=reftable"], ["--ref-format", "reftable"], ["--ref-format=REFTABLE"]] {
                #expect(refusedNoLocation([verb] + option + tail) == "\(verb) --ref-format", "\(verb) \(option)")
            }
            #expect(refusedNoLocation([verb, "--ref-format=files", "--no-ref-format"] + tail) == "\(verb) --no-ref-format")
            #expect(refusedNoLocation([verb, "--ref-format=files"] + tail) == nil)
            let sources: [([String: String], [String: String])] = [
                (["GIT_DEFAULT_REF_FORMAT": "reftable"], [:]), ([:], ["GIT_DEFAULT_REF_FORMAT": "reftable"]),
            ]
            for (caller, inherited) in sources {
                let request = e6Request([verb] + tail, location: nil, cwd: "/nucleic-tests/e6", caller: caller,
                                        inherited: inherited)
                #expect(try prepared(request).environment["GIT_DEFAULT_REF_FORMAT"] == nil, "\(verb)")
            }
        }
        #expect(HostGitHardening.refFormatOptionIntroduced == HostGitVersion(major: 2, minor: 44, patch: 0))
        #expect(HostGitHardening.filesRefFormatFlag == "--ref-format=files")
    }

}

// MARK: - The runner, real git

@Suite("Round 6e: the hardened runner")
struct RoundSixERunnerTests {
    // MARK: Item 3, the autostash gate (review A1, S2-1)

    /// A lone `merge --quit` passes the gate and only stores the autostash; a starting `cherry-pick -e` (which applies it
    /// through a child `git commit`) is refused with M16 before any spawn. Before this round `merge --quit` was refused
    /// and `cherry-pick -e` ran, and git applied the stash. Protects `HostGitArgs.isAutostashGated`.
    @Test func aLoneQuitPassesAndAStartingCherryPickIsRefused() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        try f.prepareSideBranch()
        let stash = try f.plantableStash()
        try "\(stash)\n".write(toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        var thrown: HostGitRefusal?
        do {
            _ = try await f.scope { try await f.runner.run(["cherry-pick", "-e", "side"], in: f.repo) }
            Issue.record("expected M16 for cherry-pick -e")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .autostashPresent(verb: "cherry-pick", repositoryHash: hash, folder: f.repo))
        #expect(f.calls(verb: "cherry-pick").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))

        let quit = try await f.scope { try await f.runner.run(["merge", "--quit"], in: f.repo) }
        #expect(quit.ok, "\(quit.stderr)")
        #expect(f.calls(verb: "merge").count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))
        #expect(!FileManager.default.fileExists(atPath: f.common + "/MERGE_AUTOSTASH"))
        #expect(try f.plain(["stash", "list"]).out.contains("autostash"))
    }

    // MARK: Item 4, what the look cannot read; the folder; the chunk boundary (review A1, S3-2, S3-8; review B, B5)

    // MARK: Item 7, the lock's own failure (review A1, S3-6)

    /// A `P/.lock` that cannot be used (a link) refuses a config-writing call with `buildFailed`, not M26 ("another copy
    /// of Nucleic is working in this repository", untrue here); the notice carries `build-failed`. Before this round the
    /// runner reported every lock failure as `repositoryBusy`. Protects `HostGitHeldRepositoryLock.acquire` and its
    /// caller (and, by the same helper, the pending replay's `lockFailure`).
    @Test func aLockFileThatIsALinkIsNotReportedAsBusy() async throws {
        #if !os(Windows)
        let f = try E6Fixture()
        defer { f.cleanup() }
        let status = try await f.scope { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
        #expect(status.ok, "\(status.stderr)")
        let profile = HostGitProfile.profileDirectory(commonDirectory: f.common, adminDirectoryName: nil, dataRoot: f.dataRoot)
        let folder = try #require(HostPathBytes.parent(profile))
        let lock = folder + "/" + HostGitRepositoryFileLock.fileName
        try? FileManager.default.removeItem(atPath: lock)
        try Data().write(to: URL(fileURLWithPath: f.scratch + "/elsewhere-lock"))
        try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: f.scratch + "/elsewhere-lock")
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: capture) {
                try await f.runner.run(["config", "user.name", "Someone Else"], in: f.repo)
            }
            Issue.record("expected the profile refusal")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .profileUnavailable(.buildFailed, repositoryHash: hash))
        }
        #expect(capture.notices.contains { $0.kind == .profileUnavailable && $0.detail == "build-failed" })
        #expect(!capture.notices.contains { $0.detail == HostGitProfileFailure.repositoryBusy.detailCode })
        #endif
    }

    // MARK: Item 8, new repositories are in the files format (review A2, A2-6)

    // MARK: Item 7, `remote.<name>.proxy` for an exempt repository (review A1, S3-9)

}

// MARK: - Helpers (private to this file)

private let e6WorkTree = "/nucleic-tests/e6/project"
private let e6Profile = "/nucleic-tests/e6/data/host-git/0123456789abcdef/main"

/// A request for `prepare`: located at `location` (the fixed project by default; nil for a call with no location, which
/// then gets the no-location profile), `path` the inherited `PATH` (none when empty).
private func e6Request(
    _ arguments: [String], programs: HostGitUserPrograms = .none, path: String = "",
    location: HostGitLocation? = HostGitLocation(
        workTree: e6WorkTree, gitDirectory: e6WorkTree + "/.git", commonDirectory: e6WorkTree + "/.git",
        isLinkedWorktree: false),
    cwd: String = e6WorkTree, caller: [String: String] = [:], inherited: [String: String] = [:]
) -> HostGitSpawnRequest {
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: location != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: e6Profile, globalConfigPath: e6Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    var environment = inherited
    if !path.isEmpty { environment["PATH"] = path }
    let trust = HostGitTrustSnapshot(
        recordedCommonDirectories: [location?.commonDirectory ?? e6WorkTree + "/.git"],
        agentWritableRoots: ["/nucleic-tests/e6"], exemptCommonDirectories: [])
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: environment, cwd: cwd,
        location: location, profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/e6/data/host-git/global", userPrograms: programs, gitLFSPath: nil,
        policy: .standard, trust: trust, extraPins: [], keepsRepositoryPrograms: false)
}

private func prepared(_ request: HostGitSpawnRequest) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(request).get()
}

/// The `verbRefusedInProfile` argument for a call with no location, nil when prepared.
private func refusedNoLocation(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(e6Request(arguments, location: nil, cwd: "/nucleic-tests/e6")) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other): return "other: \(other)"
    }
}

private func count(_ entries: [(String, String)]) -> [String: String] {
    var environment = ["GIT_CONFIG_COUNT": String(entries.count)]
    for (index, entry) in entries.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = entry.0
        environment["GIT_CONFIG_VALUE_\(index)"] = entry.1
    }
    return environment
}

private struct E6Call {
    var args: [String] = []

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].utf8.first == 0x2D else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct E6Shell {
    let status: Int32
    let out: String
    let err: String
}

/// A throwaway agent root holding one repository, a data root, and a recording `git` that reports `version` (logs its
/// argv, runs an optional action, then the real git), as round 6d's fixture does. Used from one test task only (never
/// captured by a `@Sendable` closure).
private final class E6Fixture {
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

    init(version: String = "2.56.1") throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = E6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = E6Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version \(version)"; exit 0; fi
            {
              echo "CALL"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, dataRoot: URL? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot ?? self.dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// A branch `side` one commit ahead of `main` (a new file), `main` checked out again.
    func prepareSideBranch() throws {
        try plain(["checkout", "-q", "-b", "side"])
        try "side\n".write(toFile: repo + "/side.txt", atomically: true, encoding: .utf8)
        try plain(["add", "side.txt"])
        try plain(["commit", "-q", "-m", "side"])
        try plain(["checkout", "-q", "main"])
    }

    /// A stash-shaped commit (plain `stash create`) whose tree adds `marker.txt`; the work tree is clean afterwards.
    func plantableStash() throws -> String {
        try "planted\n".write(toFile: repo + "/marker.txt", atomically: true, encoding: .utf8)
        try plain(["add", "marker.txt"])
        let stash = try plain(["stash", "create"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try plain(["reset", "-q", "--hard"])
        try? FileManager.default.removeItem(atPath: repo + "/marker.txt")
        return stash
    }

    func setAction(_ verb: String, _ script: String) throws {
        try "case \" $* \" in *\" \(verb) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func plain(_ args: [String]) throws -> E6Shell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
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
        let result = E6Shell(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [E6Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [E6Call] = []
        var current: E6Call?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = E6Call()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { $0.verb == verb }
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
}
