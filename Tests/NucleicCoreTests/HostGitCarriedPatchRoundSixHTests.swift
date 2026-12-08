// Round 6h, writer "6h-wiring-D" (`.orchestra-notes/h3-6h-plan.md`; report `.orchestra-notes/h3-6h-wiring-d.md`): the carried
// changes of a misrouted chat (`AppStore.applyCarriedPatch`) are written, read and removed with nothing below the new
// worktree reached by path. The worktree is opened link-free, `.nucleic` is used only as a real folder, the patch file is
// created exclusively without following a link, git reads the patch on its standard input from the app's bytes, and a
// clean apply removes the file relative to the held `.nucleic`.
// Real git in a throwaway agent-writable root (`nucleic-tests-6hwd-…`) holding one recorded repository, a data root and an
// "outside" folder beside it (outside the root), an injected trust snapshot and a log capture; never the real home or the
// real data root. The proof of each test is the files, the log lines and the work tree it reads, never the elapsed time.
// Each test names the edit that makes it fail.
#if DEBUG && !os(Windows)
import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@MainActor
@Suite(
    "Round 6h (wiring D): the carried patch is handled through descriptors", .serialized, .hostGitTestTrust,
    .isolatedContainerSettings)
struct HostGitCarriedPatchRoundSixHTests {
    /// `<worktree>/.nucleic` is a link an agent planted to a folder outside the root. The carry fails before anything is
    /// written (the existing "Couldn't carry the changes" outcome; `hostgit.carry.refused reason=folder`): the outside
    /// folder stays empty, the link stays a link, git never runs (the work tree and the real index are unchanged).
    /// The patch would conflict here (`README.md` was committed as `# local`), so an apply that ran would keep its file.
    /// Revert (proof): AppStore.swift `writeCarriedPatch`, `| O_NOFOLLOW` dropped from the `openat` of `.nucleic`
    /// (`O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`): the link is followed, the patch file is created in the outside
    /// folder and kept there after the conflicting apply, and `README.md` gets the conflict markers.
    @Test(.timeLimit(.minutes(3))) func aLinkedNucleicFolderIsNeverWrittenThrough() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        let patch = try f.carriedPatch(adding: false)
        try "# local\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try f.plain(["commit", "-q", "-a", "-m", "local"])
        let indexURL = URL(fileURLWithPath: f.repo + "/.git/index")
        let indexBefore = try Data(contentsOf: indexURL)
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/.nucleic", withDestinationPath: f.outside)

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside).isEmpty, "written through the link")
        #expect(CarriedPatchFixture.kind(f.repo + "/.nucleic") == S_IFLNK, "the planted link was changed")
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# local\n")
        #expect(try Data(contentsOf: indexURL) == indexBefore)
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.carry.refused reason=folder ") },
                "\(capture.lines.map(\.line))")
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged ") }, "git ran")
        withExtendedLifetime(store) {}
    }

    /// `<worktree>/.nucleic/carried-changes.patch` is a link an agent planted to a file outside the root with known
    /// content. Chosen behaviour: the carry PROCEEDS. The link is removed as an entry (`unlinkat`, never followed) and a
    /// real file is created in its place (`O_EXCL | O_NOFOLLOW`), because the name is the app's own in a folder the agent
    /// writes anyway: refusing would hand the agent a switch to drop the user's changes, and it protects nothing more. The
    /// outside file's bytes are unchanged, the patch applies, and the clean apply removes the app's file.
    /// Revert (proof, two tokens in one place): AppStore.swift `writeCarriedPatch`, the `unlinkat` before the create
    /// removed and the create's `O_EXCL | O_NOFOLLOW` replaced by `O_TRUNC`: the open follows the link and the patch is
    /// written into the outside file. With only the `unlinkat` removed, the exclusive create fails and the carry stops
    /// (the `README.md` expectation fails), which pins the chosen behaviour.
    @Test(.timeLimit(.minutes(3))) func aLinkAtThePatchNameIsReplacedNotFollowed() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        let victim = f.outside + "/victim.txt"
        let victimBytes = Data("VICTIM-CONTENT-6HWD\n".utf8)
        try victimBytes.write(to: URL(fileURLWithPath: victim))
        try FileManager.default.createDirectory(atPath: f.repo + "/.nucleic", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: f.repo + "/" + AppStore.carriedPatchName, withDestinationPath: victim)
        let patch = try f.carriedPatch(adding: false)

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(try Data(contentsOf: URL(fileURLWithPath: victim)) == victimBytes, "the outside file was written")
        #expect(CarriedPatchFixture.kind(victim) == S_IFREG)
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# carried\n")
        #expect(CarriedPatchFixture.kind(f.repo + "/" + AppStore.carriedPatchName) == nil, "the patch was kept")
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.carry.refused ") }, "\(capture.lines.map(\.line))")
        withExtendedLifetime(store) {}
    }

}

// MARK: - Fixture

/// An `AppStore` over an in-memory database and a transcripts folder of the test's own, with an idle backend (the shape
/// of `AppStoreHostGitTests`' store).
@MainActor
private func carriedPatchMakeStore(transcripts: String) -> AppStore {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    return AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { now }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { now }
    ) { _ in ScriptedBackend { _, _ in } }
}

/// Whether a plain-git child has finished, for its watchdog.
private final class CarriedPatchChildState: Sendable {
    private let done = Mutex<Bool>(false)
    func finish() { done.withLock { $0 = true } }
    var isDone: Bool { done.withLock { $0 } }
}

/// A throwaway agent root (`<scratch>/agent`, scratch named `nucleic-tests-6hwd-…`) holding one repository
/// (`<agent>/repo`, recorded, one commit of `README.md` = `# repo`), a data root `<scratch>/data` and an empty folder
/// `<scratch>/outside`, both outside the root, and plain git (never the app's runner) for the set-up and the reads. Used
/// from one test task.
private final class CarriedPatchFixture {
    let scratch: String
    let agent: String
    let repo: String
    let outside: String
    let dataRoot: URL
    let realGit: String

    var common: String { repo + "/.git" }
    var hash: String { HostGitNotices.repositoryHash(commonDirectory: common) }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6hwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = CarriedPatchFixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        outside = scratch + "/outside"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, repo, outside, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = CarriedPatchFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the fixture needs a real git)")
        }
        realGit = found
        _ = try plain(["init", "-q", "-b", "main"])
        _ = try plain(["config", "user.name", "Carried Test"])
        _ = try plain(["config", "user.email", "carried@test.invalid"])
        _ = try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try plain(["add", "README.md"])
        _ = try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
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
        let dataRoot = self.dataRoot
        let trust = self.trust
        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await HostGitNotices.$testCapture.withValue(capture) {
                    // Round 6i (class T, H3-D176): `applyCarriedPatch` takes the patch's bytes.
                    await store.applyCarriedPatch(
                        Data(patch.utf8), to: workTree, session: SessionID(rawValue: "6hwd-carried"))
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
        let pid = process.processIdentifier
        let state = CarriedPatchChildState()
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            if !state.isDone { _ = kill(pid, SIGTERM) }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        state.finish()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
    static func kind(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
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
#endif
