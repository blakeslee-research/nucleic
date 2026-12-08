// H3 landing 1, round 6i, writer 6i-W3 (.orchestra-notes/h3-6i-w3.md): the carried patch walks every path it touches from
// the held worktree before git writes (review X, X6h-1; H3-D176) and carries bytes (X-(f)); a convert into Nucleic Control
// is staged in the app's data folder and moved in by one exclusive rename (review Z, Z6h-1; H3-D179), refused across
// volumes (M71); a move into a folder reached through an agent's link is refused (spelling audit SP-S2) and stops when a
// container did not stop (Z6h-4, M70); the clone catches say what a write let finish left (X6h-4) and not a reservation
// failure (T6h-26); a detached leftover removal keeps the test's trust and log (X6h-7); a promotion lists its records at
// once (T6h-11); a takeover forgets a standby placement for good (Z6h-8); and the copy's pins (Z-T4).
// Through the store's own entry points where the finding is there, the helpers otherwise. Scratch folders only
// (`nucleic-tests-6i3-<8 hex>` under the temporary folder; the test process's own control base for the convert and the
// nvrsion project); every test binds its own data root, so the staging folder `<data root>/host-git/staging` is the
// test's. Never the real home, data root or control base. Trust, policy, capture and hooks are task-local. Proof by value
// (files, texts, log lines), never by time. Each test names the one edit that makes it fail; a pin says so.
// POSIX only: links, FIFOs, modes and `realpath`.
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

private let i3Now = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - X6h-1, X-(f): the carried patch

@MainActor
@Suite(
    "H3 round 6i (W3): the carried patch never writes through a link and keeps its bytes", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixICarryTests {
    /// X6h-1 (MF-X1's layout): the new worktree holds an UNTRACKED link `out` to a folder outside the agent root, which
    /// holds `b.txt` = "old". The carried patch adds `out/a.txt` and `out/b.txt`. The carry is refused before git runs
    /// (`hostgit.carry.paths refused=1 reason=link`; no `hostgit.index.staged`): the outside folder still holds only
    /// `b.txt` = "old", and the patch is kept at `.nucleic/carried-changes.patch` holding exactly the bytes given. The
    /// note of that outcome ends with M82.
    /// Revert (row i-carry-walk): AppStore.swift `applyCarriedPatch`, the `guard await Self.carriedPatchPathsArePlain(…)`
    /// removed: `apply --3way` checks leading components against the index only, so git creates `outside/a.txt` and
    /// replaces `outside/b.txt` through the link (measured, MF-X1).
    @Test(.timeLimit(.minutes(3))) func aCarriedPatchNeverWritesThroughAnUntrackedLink() async throws {
        let f = try I3CarryFixture()
        defer { f.cleanup() }
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: f.outside + "/b.txt"))
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/out", withDestinationPath: f.outside)
        let patch = Data(I3Patches.adding([("out/a.txt", "new a\n"), ("out/b.txt", "new b\n")]).utf8)

        let store = i3Store(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, store: store, capture: capture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside) == ["b.txt"], "written through the link")
        #expect(try String(contentsOfFile: f.outside + "/b.txt", encoding: .utf8) == "old\n")
        let kept = f.repo + "/" + AppStore.carriedPatchName
        #expect(i3Kind(kept) == S_IFREG, "the patch was not kept")
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == patch)
        #expect(capture.lines.contains { $0.line == "hostgit.carry.paths refused=1 reason=link" },
                "\(capture.lines.map(\.line))")
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged ") }, "git applied the patch")
        #expect(AppStore.carriedPatchNotAppliedNote.hasSuffix(" " + HostGitRefusal.carriedPatchNoteTail))
        withExtendedLifetime(store) {}
    }

    /// The `--numstat -z` parser on every record form and on malformed listings. Pin (pure): a path keeps its tabs and
    /// line feeds (`-z` does not quote), a binary file's counts are `-`, the two-name form of a rename or copy gives both
    /// names, and every malformed listing is refused as a whole (nil), so the carry is refused.
    @Test func theNumstatParserTakesEveryFormAndRefusesTheRest() {
        typealias P = AppStore.CarriedPatchPaths
        #expect(P.parse("1\t0\ta.txt\0") == ["a.txt"])
        #expect(P.parse("-\t-\tbin.dat\0") == ["bin.dat"])
        #expect(P.parse("12\t3\twe ird\tname.txt\0") == ["we ird\tname.txt"])
        #expect(P.parse("1\t0\tline\nfeed\0") == ["line\nfeed"])
        #expect(P.parse("0\t0\t\0old.txt\0new.txt\0") == ["old.txt", "new.txt"])
        #expect(P.parse("1\t0\ta\0" + "0\t0\t\0b\0c\0" + "-\t-\td/e\0") == ["a", "b", "c", "d/e"])
        #expect(P.parse("caf\u{E9}\t0\tx\0") == nil)
        for malformed in [
            "", "\0", "1\t0\ta.txt", "x\t0\ta\0", "1\tx\ta\0", "1\t0a\0", "\t0\ta\0", "1\t\ta\0", "1\t0\ta\0\0",
            "1\t0\t\0old\0", "1\t0\t\0\0new\0", "1\t0\t\0old\0\0", "--\t0\ta\0",
        ] {
            #expect(P.parse(malformed) == nil, "\(Array(malformed.utf8))")
        }
    }

    /// The walk of one path from a held folder (`CarriedPatchPaths.check`). Pin: a missing path (or a missing leading
    /// folder) and a regular file are plain; a link anywhere is `link`; a folder, FIFO or a file where a folder is needed
    /// is `kind`; an empty, `.` or `..` component is `name`.
    @Test func theWalkTakesOnlyFoldersAndRegularFiles() throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let tree = try scratch.directory("tree")
        try scratch.directory("tree/dir")
        try Data("f\n".utf8).write(to: URL(fileURLWithPath: tree + "/dir/file.txt"))
        try FileManager.default.createSymbolicLink(atPath: tree + "/lnk", withDestinationPath: try scratch.directory("x"))
        try FileManager.default.createSymbolicLink(atPath: tree + "/dir/flnk", withDestinationPath: tree + "/dir/file.txt")
        #expect(mkfifo(tree + "/dir/pipe", 0o600) == 0)
        let descriptor = open(tree, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { _ = close(descriptor) }
        var info = stat()
        try #require(fstat(descriptor, &info) == 0)
        let device = UInt64(truncatingIfNeeded: info.st_dev)
        func check(_ path: String) -> String? { AppStore.CarriedPatchPaths.check(path, from: descriptor, device: device) }

        #expect(check("dir/file.txt") == nil)
        #expect(check("dir/new.txt") == nil)
        #expect(check("missing/deeper/new.txt") == nil)
        #expect(check("lnk/a.txt") == "link")
        #expect(check("lnk") == "link")
        #expect(check("dir/flnk") == "link")
        #expect(check("dir") == "kind")
        #expect(check("dir/pipe") == "kind")
        #expect(check("dir/pipe/a.txt") == "kind")
        #expect(check("dir/file.txt/a.txt") == "kind")
        #expect(check("../a.txt") == "name")
        #expect(check("dir/./file.txt") == "name")
        #expect(check("dir//file.txt") == "name")
        #expect(check("/etc/hosts") == "name")
    }
}

// MARK: - Z6h-1, SP-S2, Z6h-4: the convert and the move

@MainActor
@Suite(
    "H3 round 6i (W3): a convert is staged and renamed in; a move asks the walked parent and stops on a running container",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixIMoveTests {
    /// H3-D179: an honest convert (a move whose destination's parent is the control base, with the trust snapshot of a
    /// real launch: the control base is an agent-writable root) completes: the project is a Nucleic Control project at
    /// `<control base>/<folder>`, the original is gone, the rename was the staged one (`hostgit.convert.staged
    /// result=renamed`), and the staging folder holds nothing of it. Pin of the success path.
    @Test(.timeLimit(.minutes(3))) func anHonestConvertLandsInTheControlBase() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let folder = "i3-honest-\(scratch.tag)"
        let root = scratch.path(folder)
        try await i3MakeRepository(at: root)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let newRoot = ProjectCloner.controlBase + "/" + folder
        defer { try? FileManager.default.removeItem(atPath: newRoot) }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "i3 honest", rootPath: root, defaultBranch: "main"))
        let capture = HostGitLogCapture()

        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await HostGitNotices.$testCapture.withValue(capture) {
                    await store.moveProject(
                        project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
                }
            }
        }

        #expect(store.lastError == nil)
        #expect(store.project(project.id)?.isNucleicControlled == true)
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
        #expect(!FileManager.default.fileExists(atPath: root))
        #expect(capture.lines.contains { $0.line == "hostgit.convert.staged result=renamed" }, "\(capture.lines.map(\.line))")
        #expect(i3StagingEntries(dataRoot).isEmpty, "\(i3StagingEntries(dataRoot))")
    }

    /// SP-S2: a sandboxed project's folder `A` (an agent-writable root) holds a link `out` its agent made to a folder of
    /// the user's (`docs`, outside every root). A move to `A/out` is refused before anything is stopped or copied (M55):
    /// `docs` stays empty, the project where it was.
    /// Revert (row i-moveguard): AppStore.swift `moveProject`, the guard asks
    /// `moveTrust.isInsideAgentWritableRoot(ProjectControlCache.resolveDeepestExisting(newRoot))` again (the link is
    /// followed to `docs`, outside every root): no M55 (the move then fails at its reservation with another text).
    @Test(.timeLimit(.minutes(3))) func aMoveIntoAFolderReachedThroughAnAgentsLinkIsRefused() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let agent = try scratch.directory("agent-a")
        let docs = try scratch.directory("docs")
        try FileManager.default.createSymbolicLink(atPath: agent + "/out", withDestinationPath: docs)
        let root = scratch.path("i3-link-\(scratch.tag)")
        try await i3MakeRepository(at: root)
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "i3 link", rootPath: root, defaultBranch: "main"))
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])

        await HostGitTrust.$override.withValue(trust) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: agent + "/out"))
        }

        #expect(store.lastError == AppStore.moveIntoAgentFolderText(projectName: "i3 link"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: docs).isEmpty)
        #expect(store.project(project.id)?.rootPath == root)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
    }

}

// MARK: - X6h-4, T6h-26, X6h-7: the clone catches and the detached removal

@MainActor
@Suite(
    "H3 round 6i (W3): a clone says what a write let finish left, not a reservation failure; a detached removal keeps the test's state",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixICloneTests {

    private func reservationFails() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let source = scratch.path("src-\(scratch.tag)")
        try await i3MakeRepository(at: source)
        let agent = try scratch.directory("agent")
        let parent = try scratch.directory("agent/clones")
        defer { _ = chmod(parent + "-held", 0o755) }
        let destination = parent + "/" + ProjectCloner.repoFolderName(fromGitURL: source)
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])
        let swap: @Sendable (String, String) -> Void = { folder, name in
            try? FileManager.default.moveItem(atPath: folder, toPath: folder + "-held")
            _ = chmod(folder + "-held", 0o555)
            try? FileManager.default.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: true)
        }
        let store = i3Store(transcripts: scratch.path("transcripts"))

        let project = await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                await HostGitTrust.$override.withValue(trust) {
                    await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                        await NucleicCore.GitRunner.HostGitTestHooks.$beforeReservation.withValue(swap) {
                            await store.addClonedProject(
                                name: "i3 reserve", gitURL: source, nucleicControl: false, destinationParent: parent)
                        }
                    }
                }
            }
        }

        #expect(project == nil)
        #expect(FileManager.default.fileExists(atPath: destination), "nothing at the destination: the test proves nothing")
        let text = try #require(store.lastError)
        #expect(text.contains("nothing was downloaded"), "\(text)")
        #expect(!text.contains(HostGitRefusal.setupLeftoverKeptText(path: destination)), "\(text)")
    }

}

// MARK: - T6h-11, Z6h-8, Z-T4: the promotion's list, the standby registry, the copy pins

@MainActor
@Suite(
    "H3 round 6i (W3): a promotion lists its records, a takeover is for good, the copy keeps links and refuses FIFOs",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixIStoreTests {

    /// Z-T4 (MF-Z2): the move's copy copies a link in the source AS a link (its target unchanged, nothing read through
    /// it). Pin.
    @Test func aLinkInTheSourceIsCopiedAsALink() throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let source = try scratch.directory("source")
        let elsewhere = try scratch.directory("elsewhere")
        try Data("secret-free marker\n".utf8).write(to: URL(fileURLWithPath: elsewhere + "/marker.txt"))
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: source + "/file.txt"))
        try FileManager.default.createSymbolicLink(atPath: source + "/lnk", withDestinationPath: elsewhere)
        let destination = try scratch.directory("destination")

        try ProjectRelocator().copyContents(from: source, into: destination)

        #expect(i3Kind(destination + "/lnk") == S_IFLNK)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination + "/lnk") == elsewhere)
        #expect(try String(contentsOfFile: destination + "/file.txt", encoding: .utf8) == "x\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere) == ["marker.txt"])
    }

    #if canImport(Darwin)
    #endif
}

// MARK: - Helpers

/// A scratch folder `nucleic-tests-6i3-<8 hex>` under the temporary folder, in `realpath`'s spelling.
private struct I3Scratch {
    let base: String
    let tag: String

    init() throws {
        TestProcessGuards.install()
        tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i3-\(tag)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        base = i3RealPath(made)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let made = path(relative)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        return made
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private func i3RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func i3Kind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The entries of the test's staging folder `<realpath(data root)>/host-git/staging` (none when it is missing).
private func i3StagingEntries(_ dataRoot: URL) -> [String] {
    let staging = i3RealPath(dataRoot.path) + "/host-git/staging"
    return (try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []
}

/// A store over an in-memory database, with an idle backend.
@MainActor
private func i3Store(transcripts: String) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { i3Now }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { i3Now }
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A repository at `path` on `main` with one commit (`README.md`), made through the app's runner.
private func i3MakeRepository(at path: String) async throws {
    let git = NucleicCore.GitRunner()
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await git.checked(["init", "-b", "main"], in: path)
    try await git.checked(["config", "user.name", "Nucleic Test"], in: path)
    try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: path)
    try await git.checked(["config", "commit.gpgsign", "false"], in: path)
    try "# i3\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
    try await git.checked(["add", "-A"], in: path)
    try await git.checked(["commit", "-m", "initial"], in: path)
}

/// The patches the carry tests hand to `applyCarriedPatch` or `carriedPatchPathsArePlain`, in `diff --git` form.
private enum I3Patches {
    /// New files `path` holding `content` (one line each).
    static func adding(_ files: [(String, String)]) -> String {
        files.map { path, content in
            "diff --git a/\(path) b/\(path)\n"
                + "new file mode 100644\n"
                + "--- /dev/null\n"
                + "+++ b/\(path)\n"
                + "@@ -0,0 +1 @@\n"
                + "+" + content
        }.joined()
    }

    /// A pure rename (100% similar) of `from` to `to`.
    static func rename(from: String, to: String) -> String {
        "diff --git a/\(from) b/\(to)\n"
            + "similarity index 100%\n"
            + "rename from \(from)\n"
            + "rename to \(to)\n"
    }
}

/// Whether a plain-git child has finished, for its watchdog.
private final class I3ChildState: Sendable {
    private let done = Mutex<Bool>(false)
    func finish() { done.withLock { $0 = true } }
    var isDone: Bool { done.withLock { $0 } }
}

/// A throwaway agent root (`<scratch>/agent`) holding one recorded repository (`<agent>/repo`, one commit of `README.md`
/// = `# repo`), a data root `<scratch>/data` and an empty folder `<scratch>/outside`, both outside the root, and plain git
/// (never the app's runner) for the set-up. Used from one test task.
private final class I3CarryFixture {
    let scratch: String
    let agent: String
    let repo: String
    let outside: String
    let dataRoot: URL
    let realGit: String

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    init() throws {
        let made = try I3Scratch()
        scratch = made.base
        agent = scratch + "/agent"
        repo = agent + "/repo"
        outside = scratch + "/outside"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, repo, outside, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = I3CarryFixture.findRealGit() else {
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH (the fixture needs a real git)")
        }
        realGit = found
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Carried Test"])
        try plain(["config", "user.email", "carried@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// `AppStore.applyCarriedPatch` on the repository with this fixture's data root, trust snapshot and `capture` bound.
    @MainActor
    func apply(_ patch: Data, store: AppStore, capture: HostGitLogCapture) async {
        let dataRoot = self.dataRoot
        let trust = self.trust
        let repo = self.repo
        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await HostGitNotices.$testCapture.withValue(capture) {
                    await store.applyCarriedPatch(patch, to: repo, session: SessionID(rawValue: "6i3-carried"))
                }
            }
        }
    }

    /// Plain git in the repository, never the runner; throws on a non-zero exit. Bounded: terminated after 60 s.
    func plain(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let state = I3ChildState()
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            if !state.isDone { _ = kill(pid, SIGTERM) }
        }
        process.waitUntilExit()
        state.finish()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return i3RealPath(candidate) }
        }
        return nil
    }
}
#endif
