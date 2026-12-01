// Round 6h, writer "6h-wiring-A" (`.orchestra-notes/h3-6h-plan.md`; report `.orchestra-notes/h3-6h-wiring-a.md`): the carried
// changes of a misrouted chat (`AppStore.applyCarriedPatch`) are applied with `apply --3way` on the app's checked copy of the
// new worktree's index (`HostGitStaging.withCheckedIndex`, `GIT_INDEX_FILE`), never on the index an agent writes, and the
// runner's staging refusal (M11b/M27) now reads `HostGitHardening.isStagingCall`, which counts `apply --3way`.
// Real git in a throwaway agent-writable root (`nucleic-tests-6hwa-…`) holding one recorded repository, a data root beside
// it (outside the root), an injected trust snapshot and a log capture; never the real home or the real data root. The
// proof of each test is the files, the index and the notices it reads, never the elapsed time. Each test names the one
// edit that makes it fail.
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

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

@MainActor
@Suite(
    "Round 6h (wiring A): the carried changes apply on the checked index", .serialized, .hostGitTestTrust,
    .isolatedContainerSettings)
struct HostGitWiringRoundSixHTests {
    /// An honest repository inside an agent-writable root, as the main checkout and as a linked worktree (the new chat's
    /// worktree is one): a carried patch that changes `README.md` and adds `added.txt` still applies. The work tree ends
    /// with exactly the patch's content, the patch file is removed (the success path), both paths are staged in the REAL
    /// index (`--3way` implies `--index`; the wrapper wrote the copy back), no lock is left, and the call went through the
    /// checked copy (`hostgit.index.staged`).
    /// Revert (proof of the copy): AppStore.swift `applyCarriedPatch`, the `HostGitStaging.withCheckedIndex(…) { … }`
    /// call replaced by its body's `try await GitRunner().runStreamingInput(["apply", "--3way"], in: worktree) { … }`
    /// without the `env:` (6h-wiring-D: git reads the patch on standard input, no path): the `hostgit.index.staged`
    /// expectation fails (the files still apply).
    @Test(.timeLimit(.minutes(3))) func aCarriedPatchStillAppliesInsideAnAgentRoot() async throws {
        for linked in [false, true] {
            let f = try WiringAFixture()
            defer { f.cleanup() }
            let workTree: String
            if linked {
                workTree = f.agent + "/wt"
                _ = try f.plain(["worktree", "add", "-q", "-b", "chat", workTree])
            } else {
                workTree = f.repo
            }
            let patch = try f.carriedPatch(adding: true)
            let store = wiringAMakeStore(transcripts: f.scratch + "/transcripts")
            let capture = HostGitLogCapture()
            await f.apply(patch, to: workTree, store: store, capture: capture)

            #expect(try String(contentsOfFile: workTree + "/README.md", encoding: .utf8) == "# carried\n", "linked \(linked)")
            #expect(try String(contentsOfFile: workTree + "/added.txt", encoding: .utf8) == "new\n", "linked \(linked)")
            #expect(!WiringAFixture.exists(workTree + "/" + AppStore.carriedPatchName), "the patch was kept (linked \(linked))")
            let staged = try f.plain(["diff", "--cached", "--name-only"], in: workTree)
                .split(separator: "\n").map(String.init)
            #expect(Set(staged) == ["README.md", "added.txt"], "real index after the write-back (linked \(linked))")
            #expect(try f.plain(["ls-files", "-u"], in: workTree).isEmpty)
            #expect(!WiringAFixture.exists(f.indexPath(linked: linked) + ".lock"))
            #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged repo=\(f.hash) ") },
                    "the apply did not run on the checked copy (linked \(linked)): \(capture.lines.map(\.line))")
            withExtendedLifetime(store) {}
        }
    }

    /// A carried patch whose pre-image no longer matches (the work tree's `README.md` was committed as `# local` since) but
    /// whose base blob the repository has: `--3way` merges and conflicts, as before. The work tree has the conflict
    /// markers with both sides, the patch is kept on disk (the failure path), and the REAL index holds the conflict's
    /// three stages: the checked copy carries what `apply --3way` writes on a conflict back into the index. Pin (the
    /// user-visible conflict result stays what it was on the real index).
    @Test(.timeLimit(.minutes(3))) func aConflictLeavesItsMarkersAndStages() async throws {
        let f = try WiringAFixture()
        defer { f.cleanup() }
        let patch = try f.carriedPatch(adding: false)
        try "# local\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try f.plain(["commit", "-q", "-a", "-m", "local"])
        let store = wiringAMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        let readme = try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8)
        #expect(readme.contains("<<<<<<<") && readme.contains("# local") && readme.contains("# carried"), "\(readme)")
        #expect(WiringAFixture.exists(f.repo + "/" + AppStore.carriedPatchName), "the patch was not kept")
        let stages = try f.plain(["ls-files", "-u"]).split(separator: "\n").compactMap { line -> String? in
            // `<mode> <id> <stage>\t<path>`
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, fields[1] == "README.md" else { return nil }
            return fields[0].split(separator: " ").last.map(String.init)
        }
        #expect(Set(stages) == ["1", "2", "3"], "unmerged stages in the real index: \(stages)")
        #expect(!WiringAFixture.exists(f.repo + "/.git/index.lock"))
        withExtendedLifetime(store) {}
    }

    /// A planted index entry naming `../secret/id_key` (the fixture of `AppStoreHostGitTests.
    /// carriedChangesNeverReadAFileOutsideTheWorkTree`: a placeholder of the same length that sorts where the planted name
    /// sorts, renamed in the index file, trailer fixed). The checked copy refuses the index (M10, `entry-name`) before git
    /// runs: the work tree and the real index are unchanged, the patch is kept on disk (the function's failure path), and
    /// the refusal's notice is posted.
    /// Revert (proof): AppStore.swift `applyCarriedPatch`, the `HostGitStaging.withCheckedIndex(…) { … }` call replaced by
    /// its body's `try await GitRunner().runStreamingInput(["apply", "--3way"], in: worktree) { … }` without the `env:`
    /// (6h-wiring-D: standard input, no path): git applies the patch on the planted real index, so `README.md` changes,
    /// the patch file is removed and no `indexRefused` notice is posted.
    @Test(.timeLimit(.minutes(3))) func aPlantedIndexIsRefusedBeforeGitRuns() async throws {
        let f = try WiringAFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.agent + "/secret", withIntermediateDirectories: true)
        try "OUTSIDE-MARKER-6HWA\n".write(toFile: f.agent + "/secret/id_key", atomically: true, encoding: .utf8)
        let placeholder = ".aaaaaaaaaaaaaaa"
        let planted = "../secret/id_key"
        #expect(placeholder.utf8.count == planted.utf8.count)
        try "placeholder\n".write(toFile: f.repo + "/" + placeholder, atomically: true, encoding: .utf8)
        _ = try f.plain(["add", "--", placeholder])
        let indexURL = URL(fileURLWithPath: f.repo + "/.git/index")
        var bytes = [UInt8](try Data(contentsOf: indexURL))
        let needle = Array(placeholder.utf8)
        let start = try #require((0...(bytes.count - needle.count)).first {
            bytes[$0..<($0 + needle.count)].elementsEqual(needle)
        })
        bytes.replaceSubrange(start..<(start + needle.count), with: Array(planted.utf8))
        let body = Array(bytes.dropLast(20))
        bytes = body + Array(Insecure.SHA1.hash(data: body))
        try Data(bytes).write(to: indexURL)
        let before = try Data(contentsOf: indexURL)

        let patch = try f.carriedPatch(adding: false)
        let store = wiringAMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(capture.notices.contains { $0.kind == .indexRefused }, "\(capture.notices.map(\.kind))")
        #expect(capture.lines.contains {
            $0.level == "notice" && $0.line == "hostgit.index.refused repo=\(f.hash) reason=entry-name"
        })
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# repo\n")
        #expect(try Data(contentsOf: indexURL) == before)
        #expect(WiringAFixture.exists(f.repo + "/" + AppStore.carriedPatchName), "the patch was not kept")
        #expect(!WiringAFixture.exists(f.repo + "/.git/index.lock"))
        withExtendedLifetime(store) {}
    }

    /// With the profile's staging unavailable (the repository's `core.excludesFile` names a file elsewhere in the agent
    /// root: M11b), the carried `apply --3way` is refused by the runner before git runs, with the existing refusal and its
    /// `excludes-outside` notice; `applyCarriedPatch` reports it as any other failure (the patch kept on disk), and the
    /// work tree and the real index are unchanged.
    /// Revert (proof): GitRunner.swift, the `stagingUnavailable` check, `HostGitHardening.isStagingCall(args)` back to
    /// `HostGitArgs.matchesAny(HostGitHardening.stagingVerbs, args)`: `apply --3way` is not on that list, so git applies
    /// the patch on the checked copy and the wrapper writes it back (`README.md` changes, the patch file is removed).
    @Test(.timeLimit(.minutes(3))) func anApplyIsRefusedWhileStagingIsUnavailable() async throws {
        let f = try WiringAFixture()
        defer { f.cleanup() }
        let elsewhere = f.agent + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try "*.tmp\n".write(toFile: elsewhere + "/excludes", atomically: true, encoding: .utf8)
        _ = try f.plain(["config", "core.excludesFile", elsewhere + "/excludes"])
        let indexURL = URL(fileURLWithPath: f.repo + "/.git/index")
        let before = try Data(contentsOf: indexURL)

        let patch = try f.carriedPatch(adding: false)
        let store = wiringAMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(capture.notices.contains {
            $0.kind == .excludesOutside && $0.detail == HostGitProfileFailure.excludesOutsideRepository.rawValue
        }, "\(capture.notices.map(\.kind))")
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# repo\n")
        #expect(try Data(contentsOf: indexURL) == before)
        #expect(WiringAFixture.exists(f.repo + "/" + AppStore.carriedPatchName), "the patch was not kept")
        #expect(!WiringAFixture.exists(f.repo + "/.git/index.lock"))
        withExtendedLifetime(store) {}
    }
}

// MARK: - Fixture

/// An `AppStore` over an in-memory database and a transcripts folder of the test's own, with an idle backend (the shape
/// of `AppStoreHostGitTests`' store).
@MainActor
private func wiringAMakeStore(transcripts: String) -> AppStore {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    return AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { now }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { now }
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A throwaway agent root (`<scratch>/agent`, scratch named `nucleic-tests-6hwa-…`) holding one repository
/// (`<agent>/repo`, recorded, one commit of `README.md` = `# repo`), a data root `<scratch>/data` outside the root, and
/// plain git (never the app's runner) for the set-up and the reads. Used from one test task.
private final class WiringAFixture {
    let scratch: String
    let agent: String
    let repo: String
    let dataRoot: URL
    let realGit: String

    var common: String { repo + "/.git" }
    var hash: String { HostGitNotices.repositoryHash(commonDirectory: common) }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6hwa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = WiringAFixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, repo, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = WiringAFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the fixture needs a real git)")
        }
        realGit = found
        _ = try plain(["init", "-q", "-b", "main"])
        _ = try plain(["config", "user.name", "Wiring Test"])
        _ = try plain(["config", "user.email", "wiring@test.invalid"])
        _ = try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try plain(["add", "README.md"])
        _ = try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// The index file of the main checkout, or of the linked worktree `wt`.
    func indexPath(linked: Bool) -> String {
        linked ? common + "/worktrees/wt/index" : common + "/index"
    }

    /// The patch `restartInCorrectProject` carries, in `diff --git` form with the blob ids `--3way` needs: `README.md`
    /// from `# repo` to `# carried`, and, when `adding`, a new `added.txt` holding `new`.
    func carriedPatch(adding: Bool) throws -> String {
        try "# repo\n".write(toFile: scratch + "/base.txt", atomically: true, encoding: .utf8)
        try "# carried\n".write(toFile: scratch + "/theirs.txt", atomically: true, encoding: .utf8)
        let base = try plain(["hash-object", scratch + "/base.txt"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let theirs = try plain(["hash-object", scratch + "/theirs.txt"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var patch = "diff --git a/README.md b/README.md\n"
            + "index \(base)..\(theirs) 100644\n"
            + "--- a/README.md\n"
            + "+++ b/README.md\n"
            + "@@ -1 +1 @@\n"
            + "-# repo\n"
            + "+# carried\n"
        if adding {
            patch += "diff --git a/added.txt b/added.txt\n"
                + "new file mode 100644\n"
                + "--- /dev/null\n"
                + "+++ b/added.txt\n"
                + "@@ -0,0 +1 @@\n"
                + "+new\n"
        }
        return patch
    }

    /// `AppStore.applyCarriedPatch` with this fixture's data root, trust snapshot and `capture` bound (task-local).
    @MainActor
    func apply(_ patch: String, to workTree: String, store: AppStore, capture: HostGitLogCapture) async {
        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await HostGitNotices.$testCapture.withValue(capture) {
                    // Round 6i (class T, H3-D176): `applyCarriedPatch` takes the patch's bytes.
                    await store.applyCarriedPatch(
                        Data(patch.utf8), to: workTree, session: SessionID(rawValue: "6hwa-carried"))
                }
            }
        }
    }

    /// Plain git in `directory` (the repository by default), never the runner; its standard output. Throws on a non-zero
    /// exit. Bounded: terminated after 60 s.
    @discardableResult
    func plain(_ args: [String], in directory: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: directory ?? repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let box = WiringAProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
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

/// The child, for the watchdog's queue block.
private final class WiringAProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
