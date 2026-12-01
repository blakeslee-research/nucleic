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

    /// A FIFO an agent planted at the patch's name never blocks the carry: it is removed as an entry and never opened.
    /// The proof is the outcome: the patch applies and the name holds nothing afterwards (the suite's time limit is only
    /// the bound). Pin: the FIFO is removed by the `unlinkat` before the create. Revert: that `unlinkat` removed in
    /// AppStore.swift `writeCarriedPatch`: the exclusive create fails on the FIFO (`EEXIST`), the carry stops, and the
    /// `README.md` expectation fails (nothing opens the FIFO either way).
    @Test(.timeLimit(.minutes(3))) func aFIFOAtThePatchNameDoesNotBlock() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.repo + "/.nucleic", withIntermediateDirectories: false)
        #expect(mkfifo(f.repo + "/" + AppStore.carriedPatchName, 0o644) == 0)
        let patch = try f.carriedPatch(adding: false)

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# carried\n")
        #expect(CarriedPatchFixture.kind(f.repo + "/" + AppStore.carriedPatchName) == nil, "the name still holds an entry")
        withExtendedLifetime(store) {}
    }

    /// An honest repository with no `.nucleic` yet: the folder is made (a real folder), the patch applies (the work tree
    /// has exactly the patch's content) and the clean apply removes the file. Pin of the user-visible success outcome.
    @Test(.timeLimit(.minutes(3))) func anHonestPatchAppliesAndIsRemoved() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        let patch = try f.carriedPatch(adding: true)

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# carried\n")
        #expect(try String(contentsOfFile: f.repo + "/added.txt", encoding: .utf8) == "new\n")
        #expect(CarriedPatchFixture.kind(f.repo + "/.nucleic") == S_IFDIR)
        #expect(CarriedPatchFixture.kind(f.repo + "/" + AppStore.carriedPatchName) == nil, "the patch was kept")
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged repo=\(f.hash) ") },
                "\(capture.lines.map(\.line))")
        withExtendedLifetime(store) {}
    }

    /// A conflicting patch (the pre-image changed since; the base blob is present): `--3way` conflicts as it did with a
    /// file argument, and the patch is KEPT as a regular file holding exactly the diff's bytes (the failure outcome the
    /// user is told about). Pin; with the bytes written to the descriptor, a lost or partial write fails it.
    @Test(.timeLimit(.minutes(3))) func aConflictKeepsTheExactDiff() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        let patch = try f.carriedPatch(adding: false)
        try "# local\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try f.plain(["commit", "-q", "-a", "-m", "local"])

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, to: f.repo, store: store, capture: capture)

        let readme = try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8)
        #expect(readme.contains("<<<<<<<") && readme.contains("# local") && readme.contains("# carried"), "\(readme)")
        let kept = f.repo + "/" + AppStore.carriedPatchName
        #expect(CarriedPatchFixture.kind(kept) == S_IFREG)
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == Data(patch.utf8))
        withExtendedLifetime(store) {}
    }

    /// git is never given the patch's path: at the spawn check of the `apply` call (`GitRunner.HostGitTestHooks.
    /// beforeSpawnCheck`, the runner's seam; it passes the verb only, so the argument list is pinned by its effect) the
    /// test replaces the file at `.nucleic/carried-changes.patch` with another patch that adds `swapped.txt`. git applies
    /// the bytes the app holds (`README.md` carried, no `swapped.txt`), never what the path names.
    /// Revert (proof): AppStore.swift `applyCarriedPatch`, the `runStreamingInput(["apply", "--3way"], …) { … }` call
    /// replaced by `run(["apply", "--3way", worktree + "/" + Self.carriedPatchName], in: worktree, env: …)`: git reads the
    /// swapped file, so `swapped.txt` appears and `README.md` keeps `# repo`.
    @Test(.timeLimit(.minutes(3))) func gitNeverReadsThePatchByPath() async throws {
        let f = try CarriedPatchFixture()
        defer { f.cleanup() }
        let patch = try f.carriedPatch(adding: false)
        let swapped = "diff --git a/swapped.txt b/swapped.txt\n"
            + "new file mode 100644\n"
            + "--- /dev/null\n"
            + "+++ b/swapped.txt\n"
            + "@@ -0,0 +1 @@\n"
            + "+swapped\n"
        let patchPath = f.repo + "/" + AppStore.carriedPatchName
        let record = CarriedPatchSwapRecord()
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "apply" else { return }
            record.add(verb)
            // By path, in the test only: what a reader of the path would now get.
            try? Data(swapped.utf8).write(to: URL(fileURLWithPath: patchPath))
        }

        let store = carriedPatchMakeStore(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
            await f.apply(patch, to: f.repo, store: store, capture: capture)
        }

        // Round 6i (class T, X6h-1/H3-D176): two `apply --numstat -z` listings (forward and `-R`) now precede the apply,
        // each with the held bytes on standard input; the apply is the third call. Still exact.
        #expect(record.verbs == ["apply", "apply", "apply"], "the seam did not see the apply: \(record.verbs)")
        #expect(try String(contentsOfFile: f.repo + "/README.md", encoding: .utf8) == "# carried\n")
        #expect(CarriedPatchFixture.kind(f.repo + "/swapped.txt") == nil, "git read the patch by its path")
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

/// The verbs the spawn-check seam saw.
private final class CarriedPatchSwapRecord: Sendable {
    private let storage = Mutex<[String]>([])
    func add(_ verb: String) { storage.withLock { $0.append(verb) } }
    var verbs: [String] { storage.withLock { $0 } }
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
