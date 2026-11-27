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

    /// X6h-1, one level deeper: `dir` is a TRACKED folder and `dir/out` an untracked link to the outside folder; the patch
    /// adds `dir/out/a.txt` and `dir/out/b.txt`. The walk opens `dir` and refuses at `out`: nothing outside changes.
    /// Revert: as `aCarriedPatchNeverWritesThroughAnUntrackedLink` (measured one level deeper too, MF-X1).
    @Test(.timeLimit(.minutes(3))) func aLinkOneLevelDeeperIsRefusedToo() async throws {
        let f = try I3CarryFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.repo + "/dir", withIntermediateDirectories: false)
        try Data("kept\n".utf8).write(to: URL(fileURLWithPath: f.repo + "/dir/keep.txt"))
        try f.plain(["add", "dir/keep.txt"])
        try f.plain(["commit", "-q", "-m", "dir"])
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: f.outside + "/b.txt"))
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/dir/out", withDestinationPath: f.outside)
        let patch = Data(I3Patches.adding([("dir/out/a.txt", "new a\n"), ("dir/out/b.txt", "new b\n")]).utf8)

        let store = i3Store(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, store: store, capture: capture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside) == ["b.txt"], "written through the link")
        #expect(try String(contentsOfFile: f.outside + "/b.txt", encoding: .utf8) == "old\n")
        #expect(i3Kind(f.repo + "/" + AppStore.carriedPatchName) == S_IFREG, "the patch was not kept")
        #expect(capture.lines.contains { $0.line == "hostgit.carry.paths refused=1 reason=link" },
                "\(capture.lines.map(\.line))")
        withExtendedLifetime(store) {}
    }

    /// The listing names both names of a rename (`carriedPatchPathsArePlain`, called directly):
    /// (a) a rename whose NEW name lies under an untracked link is refused (forward listing; pin);
    /// (b) a rename whose OLD name lies under an untracked link is refused: `git apply --numstat -z` names one path per
    ///     file, the new name of a rename (measured, git 2.47.3), so only the reversed listing (`-R`) names the old one;
    /// (c) an honest rename into a folder that does not exist yet is plain (pin).
    /// Revert (proof of (b), the writer's deviation D-1): AppStore.swift `carriedPatchPathsArePlain`, the listing loop
    /// `for reversed in [false, true]` → `for reversed in [false]`: (b) answers true.
    @Test(.timeLimit(.minutes(3))) func aRenamedPathIsCheckedOnBothNames() async throws {
        let f = try I3CarryFixture()
        defer { f.cleanup() }
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: f.outside + "/x.txt"))
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/out", withDestinationPath: f.outside)
        let capture = HostGitLogCapture()

        let intoLink = await f.pathsArePlain(Data(I3Patches.rename(from: "README.md", to: "out/README.md").utf8), capture)
        let outOfLink = await f.pathsArePlain(Data(I3Patches.rename(from: "out/x.txt", to: "y.txt").utf8), capture)
        let honest = await f.pathsArePlain(Data(I3Patches.rename(from: "README.md", to: "docs/README.md").utf8), capture)

        #expect(!intoLink, "a new name under a link was let through")
        #expect(!outOfLink, "an old name under a link was let through: the reversed listing is missing")
        #expect(honest, "\(capture.lines.map(\.line))")
        #expect(capture.lines.filter { $0.line == "hostgit.carry.paths refused=1 reason=link" }.count == 2,
                "\(capture.lines.map(\.line))")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside) == ["x.txt"])
    }

    /// X-(f): a chat's untracked Latin-1 text file (`caf` + 0xE9 + LF, not UTF-8) is carried by "Restart in ‹Project›"
    /// into the new chat's worktree byte for byte, through the store's own entry point (the misroute card's restart).
    /// Revert (row i-carry-bytes): AppStore.swift `restartInCorrectProject`, the diff read through `run` again
    /// (`git.run(["diff", "HEAD", "--binary"], …)` and `Data(result.stdout.utf8)`): the byte 0xE9 is decoded to U+FFFD
    /// and the new file holds `EF BF BD` in its place.
    @Test(.timeLimit(.minutes(3))) func aCarriedFileKeepsItsBytes() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let alphaRoot = scratch.path("alpha")
            let betaRoot = scratch.path("beta")
            try await i3MakeRepository(at: alphaRoot)
            try await i3MakeRepository(at: betaRoot)
            let store = i3Store(transcripts: scratch.path("transcripts"))
            let alpha = try #require(await store.addProject(name: "i3 alpha", rootPath: alphaRoot, defaultBranch: "main"))
            let beta = try #require(await store.addProject(name: "i3 beta", rootPath: betaRoot, defaultBranch: "main"))
            let id = try await store.createSession(in: alpha, title: "misrouted", prompt: "")
            let source = try #require(await store.sessions(for: alpha.id).first { $0.id == id }?.worktreePath)
            let latin = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])
            try latin.write(to: URL(fileURLWithPath: source + "/latin1.txt"))

            let gate = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaRoot + "/README.md"]) }
            #expect(await i3Eventually { store.projectMisrouteAlert(for: id) != nil })
            let alert = try #require(store.projectMisrouteAlert(for: id))
            await store.restartInCorrectProject(alert, carryChanges: true)
            _ = await gate.value

            let next = try #require(await store.sessions(for: beta.id).first)
            let worktree = try #require(next.worktreePath)
            #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/latin1.txt")) == latin)
            #expect(!FileManager.default.fileExists(atPath: worktree + "/" + AppStore.carriedPatchName),
                    "the carry did not apply cleanly")
        }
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

    /// H3-D179: a staging folder on another volume than the control base (DEBUG `GitRunner.HostGitTestHooks
    /// .sameDeviceOverride` false) refuses the convert before anything is copied (M71): nothing at the destination,
    /// nothing in the staging folder, the project where it was, the original intact.
    /// Revert (row i-volumes): ProjectRelocator.swift `stageConvertCopy`, the `guard Self.onOneDevice(stagingRoot, base)
    /// else { …; throw StagedConvertFailure.acrossVolumes }` removed: the convert completes (no text).
    @Test(.timeLimit(.minutes(3))) func aConvertAcrossVolumesIsRefused() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let folder = "i3-across-\(scratch.tag)"
        let root = scratch.path(folder)
        try await i3MakeRepository(at: root)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let newRoot = ProjectCloner.controlBase + "/" + folder
        defer { try? FileManager.default.removeItem(atPath: newRoot) }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "i3 across", rootPath: root, defaultBranch: "main"))

        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await NucleicCore.GitRunner.HostGitTestHooks.$sameDeviceOverride.withValue(false) {
                    await store.moveProject(
                        project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
                }
            }
        }

        #expect(store.lastError == AppStore.convertStagingAcrossVolumesText(projectName: "i3 across"))
        #expect(!FileManager.default.fileExists(atPath: newRoot))
        #expect(i3StagingEntries(dataRoot).isEmpty, "\(i3StagingEntries(dataRoot))")
        #expect(store.project(project.id)?.rootPath == root)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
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

    /// Z6h-4: the teardown reports a sandbox container that did not stop (DEBUG `SetUpTestHooks.containersNotStopped`):
    /// the move stops before the copy (M70): nothing at the destination, the project where it was, the original intact.
    /// Revert (row i-teardown): AppStore.swift `runMove`, the `guard notStopped.isEmpty else { … }` removed: the move
    /// completes.
    @Test(.timeLimit(.minutes(3))) func aMoveStopsWhenAContainerDidNotStop() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let root = scratch.path("i3-stop-\(scratch.tag)")
        try await i3MakeRepository(at: root)
        let destParent = try scratch.directory("relocated")
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "i3 stop", rootPath: root, defaultBranch: "main"))

        await AppStore.SetUpTestHooks.$containersNotStopped.withValue(["nucleic-6i3-still-running"]) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
        }

        #expect(store.lastError == AppStore.moveStoppedContainerRunningText(projectName: "i3 stop"))
        #expect(!FileManager.default.fileExists(atPath: newRoot))
        #expect(store.project(project.id)?.rootPath == root)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
    }

    /// Z-T4 (M47 after a failed copy): right before the copy (DEBUG `SetUpTestHooks.beforeMoveCopy`) someone puts another
    /// folder at the reserved destination, already holding a `README.md`: the copy fails on that name, the clean-up finds
    /// another folder than the one the move made (its identity) and keeps it, and the text says so (M47). The other
    /// folder and its file stay. Pin.
    @Test(.timeLimit(.minutes(3))) func aCopyFailureKeepsItsText() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let root = scratch.path("i3-copy-\(scratch.tag)")
        try await i3MakeRepository(at: root)
        let destParent = try scratch.directory("relocated")
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "i3 copy", rootPath: root, defaultBranch: "main"))
        let swap: @Sendable (String) -> Void = { path in
            try? FileManager.default.moveItem(atPath: path, toPath: path + "-reserved")
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            try? Data("theirs\n".utf8).write(to: URL(fileURLWithPath: path + "/README.md"))
        }

        await AppStore.SetUpTestHooks.$beforeMoveCopy.withValue(swap) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
        }

        let text = try #require(store.lastError)
        #expect(text.hasPrefix("Move failed; the original was left untouched."), "\(text)")
        #expect(text.contains(HostGitRefusal.setupLeftoverKeptText(path: newRoot)), "\(text)")
        #expect(try String(contentsOfFile: newRoot + "/README.md", encoding: .utf8) == "theirs\n")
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
    /// X6h-4 (H3-D178): a clone (into a folder that is an agent-writable root: see the trust below) whose standard error passes its capture limit (DEBUG
    /// `GitRunner.HostGitTestHooks.capturedOutputLimit` = 8 bytes; git prints "Cloning into '…'…") is a write: the runner
    /// lets it finish and then throws `outputTooLarge`, so the clone's folder IS there, and the text says it was kept
    /// (M47). DEPENDS on 6i-W1's drain of a non-read call past its limit (H3-D178); the first expectation says so when
    /// it is missing.
    /// Revert (row i-clonecatch): AppStore.swift `addClonedProject`, the catch's condition back to
    /// `if !(error is HostGitRefusal), …`: no M47.
    @Test(.timeLimit(.minutes(3))) func aRefusalAfterGitWroteKeepsItsLeftoverText() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let source = scratch.path("src-\(scratch.tag)")
        try await i3MakeRepository(at: source)
        let parent = try scratch.directory("plain")
        let destination = parent + "/" + ProjectCloner.repoFolderName(fromGitURL: source)
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        // Round 6j (integration 6e, class T): the destination's folder is an agent-writable root (as the control base is in
        // the app). The runner lets a clone drain past its limit only when it has a set-up target, which it has only inside a
        // root (`drainsPastLimit`; outside every root a clone is killed at its limit and git removes what it made); the
        // expectations below are about the drained clone and are unchanged.
        let noRoots = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [parent], exemptCommonDirectories: [])
        let store = i3Store(transcripts: scratch.path("transcripts"))

        let project = await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                await HostGitTrust.$override.withValue(noRoots) {
                    // Round 6j (class T, addendum P6 / plan P-4): the 8-byte limit spares the runner's config-listing
                    // probes (`capturedOutputLimitSparesProbes`, 6j-W1), so it bounds the clone itself and git runs;
                    // every expectation below is unchanged.
                    await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimitSparesProbes.withValue(true) {
                        await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(8) {
                            await store.addClonedProject(
                                name: "i3 flood", gitURL: source, nucleicControl: false, destinationParent: parent)
                        }
                    }
                }
            }
        }

        #expect(project == nil)
        #expect(FileManager.default.fileExists(atPath: destination), "the clone left nothing: the runner killed the write")
        let text = try #require(store.lastError)
        #expect(text.contains(HostGitRefusal.setupLeftoverKeptText(path: destination)), "\(text)")
    }

    /// T6h-26: a staged clone (into a folder inside an agent-writable root) whose reservation fails: right before it
    /// (DEBUG `GitRunner.HostGitTestHooks.beforeReservation`) the held parent is moved aside and made read-only, and a new
    /// folder takes the parent's path with an entry at the destination's name. The reservation (`mkdirat` in the held,
    /// now read-only parent) fails `EACCES`: M54 ("…nothing was downloaded"). Something is at the destination's PATH, but
    /// it is not the clone's: the text does not also call it a leftover (no M47). As the superuser the mode stops nothing
    /// (known issue).
    /// Revert (row i-m54): AppStore.swift `addClonedProject`, `!reservationFailed,` removed from the catch's condition:
    /// M47 is appended.
    @Test(.timeLimit(.minutes(3))) func aReservationFailureIsNotAlsoALeftover() async throws {
        if geteuid() == 0 {
            await withKnownIssue("root writes into a mode 0555 folder") { try await reservationFails() }
        } else {
            try await reservationFails()
        }
    }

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

    /// X6h-7: the detached removal of a set-up's leftover (`removeSetupLeftoverOffMainActor`) runs with the test's trust
    /// snapshot and log capture bound again inside its detached task. Here the leftover's path goes through a link `lnk`
    /// below the agent-writable root `agent` (bound) to a folder elsewhere holding the folder of that identity: under the
    /// bound trust the walk refuses the parent, so nothing is removed and one line says so (`hostgit.setup.leftover
    /// kept=yes reason=parent`) into the bound capture.
    /// Revert (two rows, one edit each): AppStore.swift `removeSetupLeftoverOffMainActor`, the
    /// `HostGitTrust.$override.withValue(trust)` re-bind removed (the detached walk runs under the process's trust, follows
    /// the link and removes the folder elsewhere); or the `HostGitNotices.$testCapture.withValue(capture)` re-bind removed
    /// (the line goes to the real log).
    @Test func aDetachedRemovalKeepsTheTestsTrustAndLog() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let agent = try scratch.directory("agent")
        let elsewhere = try scratch.directory("elsewhere")
        let victim = try scratch.directory("elsewhere/victim")
        try Data("keep\n".utf8).write(to: URL(fileURLWithPath: victim + "/keep.txt"))
        try FileManager.default.createSymbolicLink(atPath: agent + "/lnk", withDestinationPath: elsewhere)
        let identity = try #require(AppStore.setupFolderIdentity(victim))
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])
        let capture = HostGitLogCapture()

        let removed = await HostGitTrust.$override.withValue(trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await AppStore.removeSetupLeftoverOffMainActor(agent + "/lnk/victim", expected: identity)
            }
        }

        #expect(!removed)
        #expect(FileManager.default.fileExists(atPath: victim + "/keep.txt"), "removed through the link")
        #expect(capture.lines.contains { $0.line == "hostgit.setup.leftover kept=yes reason=parent" },
                "\(capture.lines.map(\.line))")
    }
}

// MARK: - T6h-11, Z6h-8, Z-T4: the promotion's list, the standby registry, the copy pins

@MainActor
@Suite(
    "H3 round 6i (W3): a promotion lists its records, a takeover is for good, the copy keeps links and refuses FIFOs",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixIStoreTests {
    /// T6h-11 (H3-D186): a promotion of an nvrsion project's trunk lists the repository's journal records into the
    /// recovery list as soon as it is over, whatever its outcome: a record that kept its set-aside changes (`.retained`)
    /// shows at once (here the promotion itself fails or finds nothing: the project has no trunk yet).
    /// Revert (row i-promo): AppStore.swift `promoteNvrsionTrunk`, the `await refreshGitRecoveryItems(repositoryRoot:
    /// project.rootPath)` line removed: the list stays empty until the next launch.
    @Test(.timeLimit(.minutes(3))) func aPromotionRefusalIsListedAtOnce() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let base = ProjectCloner.controlBase + "/nucleic-tests-6i3-\(scratch.tag)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let root = base + "/repo"
        try await i3MakeRepository(at: root)
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let created = try #require(await store.addProject(name: "i3 promote", rootPath: root, defaultBranch: "main"))
        var enabling = created
        enabling.nvrsion = ProjectNvrsion(enabled: true)
        await store.updateProject(enabling)
        let project = try #require(store.project(created.id))
        try #require(project.nvrsionActive)
        let common = root + "/.git"
        let record = I3Records.retained(common: common, worktree: root)
        let journal = GitOperationJournal(commonDir: common)
        try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        try GitOperationJournal.encode(record).write(
            to: URL(fileURLWithPath: journal.directory + "/\(record.operationID).json"))
        #expect(!store.gitRecovery.items.contains { $0.id == record.operationID })

        _ = await store.promoteNvrsionTrunk(project.id)

        #expect(store.gitRecovery.items.contains { $0.id == record.operationID && $0.kind == .stashRetained },
                "\(store.gitRecovery.items.map(\.id))")
    }

    /// Z6h-8: a standby placement asks `placed`, prepares its destination and then calls `record`, in three lock
    /// sections; a takeover (`forget`) between them must not be undone by the `record` that follows. After `forget`, a
    /// late `record` of that session records nothing and `placed` answers false; another session is untouched.
    /// Revert (row i-standby): AppStore+Transfer.swift `CodexStandbyRollouts.record`, the `guard !takenOver.contains(session)
    /// else { return }` removed: the late record makes `placed` true again.
    @Test func theStandbyRegistryForgetsForGood() {
        let registry = CodexStandbyRollouts()
        let taken = SessionID(rawValue: "i3-taken"), other = SessionID(rawValue: "i3-other")
        let path = "/tmp/nucleic-tests-6i3/rollout.jsonl"
        registry.record(path: path, session: taken)
        #expect(registry.placed(path: path, session: taken))

        registry.forget(session: taken)
        registry.record(path: path, session: taken)

        #expect(!registry.placed(path: path, session: taken), "the late record undid the takeover")
        #expect(registry.count == 0)
        registry.record(path: path + ".other", session: other)
        #expect(registry.placed(path: path + ".other", session: other))
    }

    /// T6h-7 (H3-D181): a branch git refuses to delete (it is checked out in another worktree) is reported with git's own
    /// words behind their label, escaped and bounded (M83a), never as the bare stderr or the command line.
    /// Revert: AppStore.swift `deleteLocalBranch`, `HostGitRefusal.gitWordsLabel(stderr)` → `stderr`: no label.
    @Test(.timeLimit(.minutes(2))) func aBranchGitWontDeleteIsSaidInGitsLabelledWords() async throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let root = scratch.path("branch")
        try await i3MakeRepository(at: root)
        let git = NucleicCore.GitRunner()
        try await git.checked(["branch", "side"], in: root)
        try await git.checked(["worktree", "add", scratch.path("wt"), "side"], in: root)
        let store = i3Store(transcripts: scratch.path("transcripts"))
        let project = Project(name: "i3 branch", rootPath: root, defaultBranch: "main")

        let outcome = await store.deleteLocalBranch("side", in: project, force: true)

        guard case .failed(let message) = outcome else {
            Issue.record("expected a refusal, got \(outcome)")
            return
        }
        #expect(message.hasPrefix("git reported: \u{201C}"), "\(message)")
        #expect(!message.contains("branch -D"), "\(message)")
    }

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
    /// Z-T4 (MF-Z3, measured on macOS): a FIFO in the source fails the copy, and the copy does not wait on it (the
    /// suite's time limit is only the bound; the proof is the thrown error). Pin.
    @Test(.timeLimit(.minutes(1))) func aFifoInTheSourceFailsTheCopy() throws {
        let scratch = try I3Scratch()
        defer { scratch.remove() }
        let source = try scratch.directory("source")
        #expect(mkfifo(source + "/pipe", 0o600) == 0)
        let destination = try scratch.directory("destination")

        #expect(throws: (any Error).self) {
            try ProjectRelocator().copyContents(from: source, into: destination)
        }
    }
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

/// Polls `condition` every 10 ms, at most 400 times (a bound, not a proof).
@MainActor
private func i3Eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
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

/// A journal record of an integration that kept its set-aside changes (`.retained`), as the app writes one.
private enum I3Records {
    static let object = String(repeating: "a", count: 40)

    static func retained(common: String, worktree: String) -> GitOperationRecord {
        let op = GitOperationJournal.newOperationID()
        let place = GitOperationSafety.CheckoutIdentity(worktreePath: worktree, gitDir: "", commonDir: common)
        return GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: op, kind: GitOperationRecord.integrateKind,
            createdAt: i3Now, updatedAt: i3Now, owner: .current, commonDir: common,
            target: .init(checkout: place, ref: "main", oidBefore: object, originalBranch: nil, originalHeadOID: nil),
            source: .init(checkout: place, branch: "feature", oid: object),
            strategy: "merge", commitMessage: "",
            stash: GitOperationRecord.StashState(
                label: "nucleic-autoship \(op): set aside", baseOID: object, oid: object, recoveryRef: nil,
                expectedTree: nil, applyHeadOID: nil, retainedReason: "it could not be restored automatically"),
            resultOID: nil, resync: nil, phase: .retained, outcome: nil, attention: nil,
            acknowledgedAt: nil, history: [])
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

    /// `AppStore.carriedPatchPathsArePlain` on the repository with the same bindings.
    @MainActor
    func pathsArePlain(_ patch: Data, _ capture: HostGitLogCapture) async -> Bool {
        let dataRoot = self.dataRoot
        let trust = self.trust
        let repo = self.repo
        return await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await HostGitNotices.$testCapture.withValue(capture) {
                    await AppStore.carriedPatchPathsArePlain(patch, worktree: repo)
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
