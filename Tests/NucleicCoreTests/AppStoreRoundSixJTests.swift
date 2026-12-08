// H3 landing 1, round 6j, writer 6j-W3 (.orchestra-notes/h3-6j-w3.md): the carried patch is refused before git runs when
// one listed path, folded as a default APFS volume folds names, is a leading part of another listed path (review A,
// A6i-2, HIGH by measurement, facts2 §A; H3-D193), and its paths are walked once per SPELLING (A6i-3); the carry's new
// chat holds its input until the carried prompt starts (A6i-1, H3-D194); a move stops the chats of projects inside and
// around the moved folder (A6i-4, H3-D206; CA-5); a session handed away can be placed as a standby again (A6i-5, H3-D207;
// CA-10); a read-only project folder converts (A6i-6, H3-D205), the convert asks the runner's staging root (A6i-7) and
// says when nothing was copied (T6i-9, M69b); the data volume's name (S6i-4, S6i-5); the move's banners hold no Swift dump
// (T6i-8, CA-12); the control clone's twin catch (CA-4), the Remotes card's label (CA-8) and the per-chat promotion's
// list (CA-9).
// Through the store's own entry points where the finding is there, the helpers otherwise. Scratch folders only
// (`nucleic-tests-6j3-<8 hex>` under the temporary folder; the "outside" folder of an attack test is inside it); every test
// that runs git binds its own data root, so the staging folder `<data root>/host-git/staging` is the test's. Never the real
// home, data root or control base. Trust, policy, capture and hooks are task-local. Proof by value (files, texts, log
// lines), never by time. Each test names the one edit that makes it fail; a pin says so.
// POSIX only: links, modes and `realpath`.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaCore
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

private let j3Now = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - A6i-2 (H3-D193), A6i-3: a path below another listed path, under any spelling the disk folds together

@MainActor
@Suite(
    "H3 round 6j (W3): a carried patch that makes a path and writes below it under another spelling is refused",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixJCarryFoldTests {
    /// A6i-2 (row **j-carry-fold**; measured facts2 §A, Apple git 2.54, default APFS volume): the carried patch itself
    /// creates a symbolic link (to `<scratch>/outside`) and a file behind the same name under a spelling git sees as
    /// different and APFS as equal, the LINK block first (the order that writes through, facts2 §A). Built as facts2 built
    /// them, with plumbing in a separate source repository (`core.ignorecase=false`, `core.precomposeunicode=false`):
    /// - A3a: link `café` (precomposed, U+00E9) + file `cafe\u{301}/a.txt` (decomposed), the target repository's DEFAULT
    ///   configuration (measured: `--3way` writes `outside/a.txt`);
    /// - A3b: the other way round (link decomposed, file precomposed), default configuration (measured: writes outside);
    /// - A2: link `OUT` + file `out/a.txt`, `core.ignorecase=false` in the TARGET repository, a line an agent can write
    ///   (measured: writes outside);
    /// - A1: link `OUT` + file `out/a.txt`, default configuration (measured: git refuses itself but LEAVES the link `OUT`
    ///   in the work tree; with the fix git never runs, so no link is left).
    /// Each through `applyCarriedPatch` (the store's carry step, as `aCarriedPatchNeverWritesThroughAnUntrackedLink`):
    /// refused before git runs (`hostgit.carry.paths refused=1 reason=prefix`, no `hostgit.index.staged`), `outside`
    /// stays EMPTY, the patch is kept at `.nucleic/carried-changes.patch` holding exactly the bytes given, and no link
    /// (under either spelling) is left in the work tree.
    /// Round 6k (H3-D214; RJ3-1, measured facts3 §A2: APFS folds case FULLY, and for each of these pairs `git apply
    /// --3way` writes outside, link block first, default configuration):
    /// - F-micro: link `µ` (U+00B5, micro sign) + file `μ/a.txt` (U+03BC, Greek small mu);
    /// - F-sharp: link `ß` (U+00DF) + file `ss/a.txt`;
    /// - F-lig: link `ﬁ` (U+FB01, the fi ligature) + file `fi/a.txt`.
    /// Every name is written as explicit scalars (`\u{…}`) and reaches git as bytes (`update-index -z --index-info`).
    /// The listing is bytes and the fold is computed, so the test needs no special volume; the write OUTSIDE under the
    /// revert is what a default (case-insensitive, normalization-insensitive) APFS volume does (macOS); elsewhere the
    /// revert still fails the `reason=prefix` expectation.
    /// Revert (row j-carry-fold): AppStore.swift `carriedPatchPathsArePlain`, the line
    /// `if CarriedPatchPaths.writesBelowAnotherPath(paths) { return refuse("prefix") }` removed: both paths are missing
    /// when walked, so the walk passes, and `git apply --3way` creates the link and writes `outside/a.txt` through it
    /// (A3a, A3b, A2, and the F cases; facts2 and facts3 measured exactly this) and leaves the link `OUT` (A1).
    /// Revert (row k-fold-full): HostPathBytes.swift `apfsFoldKey`, `let folded = fullCaseFold(lower)` → `let folded =
    /// lower`: F-sharp and F-lig are no longer refused and write `outside/a.txt` on the Mac's default volume (F-micro stays
    /// refused through the explicit table `caseFoldOnly`, U+00B5 → U+03BC).
    @Test(.timeLimit(.minutes(5))) func aPatchThatMakesALinkAndWritesBehindItUnderAnotherSpellingIsRefused() async throws {
        let cases: [(name: String, link: String, file: String, ignoreCaseFalse: Bool)] = [
            ("A3a", "caf\u{E9}", "cafe\u{301}/a.txt", false),
            ("A3b", "cafe\u{301}", "caf\u{E9}/a.txt", false),
            ("A2", "OUT", "out/a.txt", true),
            ("A1", "OUT", "out/a.txt", false),
            ("F-micro", "\u{B5}", "\u{3BC}/a.txt", false),
            ("F-sharp", "\u{DF}", "ss/a.txt", false),
            ("F-lig", "\u{FB01}", "fi/a.txt", false),
        ]
        for item in cases {
            let f = try J3CarryFixture()
            defer { f.cleanup() }
            if item.ignoreCaseFalse { try f.plain(["config", "core.ignorecase", "false"]) }
            let patch = try f.linkAndFilePatch(link: item.link, file: item.file, target: f.outside)
            try #require(patch.count > 0, "\(item.name): no patch was built")

            let store = j3Store(transcripts: f.scratch + "/transcripts")
            let capture = HostGitLogCapture()
            await f.apply(patch, store: store, capture: capture)

            #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside).isEmpty,
                    "\(item.name): git wrote outside the work tree through the patch's own link")
            #expect(capture.lines.contains { $0.line == "hostgit.carry.paths refused=1 reason=prefix" },
                    "\(item.name): \(capture.lines.map(\.line))")
            #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged ") }, "\(item.name): git ran")
            let kept = f.repo + "/" + AppStore.carriedPatchName
            #expect(j3Kind(kept) == S_IFREG, "\(item.name): the patch was not kept")
            #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == patch, "\(item.name)")
            let linkFirst = HostPathBytes.components(item.link).first ?? item.link
            let fileFirst = HostPathBytes.components(item.file).first ?? item.file
            #expect(j3Kind(f.repo + "/" + linkFirst) == nil, "\(item.name): an entry was left at the link's name")
            #expect(j3Kind(f.repo + "/" + fileFirst) == nil, "\(item.name): an entry was left at the file's folder")
            withExtendedLifetime(store) {}
        }
    }

    /// A6i-2 (row j-carry-fold-pure): the rule itself, pure (no volume, no git). True (a path below another listed path
    /// under a spelling a default APFS volume folds together, or the same spelling): `café` NFC + `cafe\u{301}/a.txt`;
    /// the other way round; `OUT` + `out/a.txt`; `OUT` + `OUT/a.txt` (git's own guard catches this one; refused here
    /// too); a deeper part (`a/B` + `a/b/c`); `project\u{17F}` + `PROJECTS/x` (long s); a leading or doubled `/` changes
    /// nothing; the stated loss of H3-D193: a rename `a` → `a/b` (`-R` lists `a`, forward `a/b`) and a file turned into a
    /// folder (`docs` + `docs/readme.md`). False: `dir/a` + `dir/b`; `a` + `ab/c` (whole components only); two spellings
    /// of one whole path (`caf\u{E9}/x` + `cafe\u{301}/x`: never a match with itself; both are walked); one path listed
    /// twice; a single path; nothing.
    /// Round 6k (H3-D214; RJ3-1, measured facts3 §A): TRUE also for each of the twelve pairs APFS calls one name (full
    /// case folding): the link name and the other spelling's `/a.txt`. FALSE for the pairs APFS keeps as two names: the
    /// ignorable code points (zero-width non-joiner, zero-width space, byte-order mark, soft hyphen) and `I`/`İ`.
    /// Round 6l (writer 6l-WB's fold; facts4 A4, A6): TRUE also for U+105C9 / U+105D2 U+0307 and U+105E4 / U+105DA U+0307,
    /// each way round; FALSE for dotless `ı` (U+0131) with `i` and with `I` (two names on disk; no dotless-i row of this
    /// test expected TRUE before, so none changed).
    /// Revert (row j-carry-fold-pure): AppStore.swift `CarriedPatchPaths.writesBelowAnotherPath`, its body replaced by
    /// `return false`: the true rows fail.
    /// Revert (row k-fold-full): HostPathBytes.swift `apfsFoldKey`, `let folded = fullCaseFold(lower)` → `let folded =
    /// lower`: the `ß`, `ẞ`, ligature, `ŉ` and `և` rows fail (the `µ`/`Μ` and U+1C8x rows stay true through the explicit
    /// table `caseFoldOnly`).
    @Test func aListedPathBelowAnotherListedPathIsFound() {
        typealias P = AppStore.CarriedPatchPaths
        for paths in [
            ["caf\u{E9}", "cafe\u{301}/a.txt"],
            ["cafe\u{301}", "caf\u{E9}/a.txt"],
            ["OUT", "out/a.txt"],
            ["OUT", "OUT/a.txt"],
            ["out/a.txt", "OUT"],
            ["a/B", "a/b/c"],
            ["project\u{17F}", "PROJECTS/x"],
            ["OUT", "/out//a.txt"],
            ["a", "a/b"],
            ["docs", "docs/readme.md", "docs"],
            // Round 6k: the twelve measured pairs (facts3 §A), as written there: first spelling, second spelling.
            ["\u{B5}", "\u{3BC}/a.txt"],
            ["\u{39C}", "\u{B5}/a.txt"],
            ["\u{1C80}", "\u{432}/a.txt"],
            ["\u{1C88}", "\u{A64B}/a.txt"],
            ["\u{1C86}", "\u{44A}/a.txt"],
            ["\u{DF}", "ss/a.txt"],
            ["\u{1E9E}", "ss/a.txt"],
            ["\u{FB00}", "ff/a.txt"],
            ["\u{FB01}", "fi/a.txt"],
            ["\u{FB06}", "st/a.txt"],
            ["\u{149}", "\u{2BC}n/a.txt"],
            ["\u{587}", "\u{565}\u{582}/a.txt"],
            // Round 6l (6l-WB's fold, measured facts4 A4): the two Todhri letters the kernel decomposes and Foundation
            // does not, each way round. (H3-D227's `nonascii-link` refusal catches these links too: belt and braces.)
            ["\u{105C9}", "\u{105D2}\u{307}/a.txt"],
            ["\u{105D2}\u{307}", "\u{105C9}/a.txt"],
            ["\u{105E4}", "\u{105DA}\u{307}/a.txt"],
            ["\u{105DA}\u{307}", "\u{105E4}/a.txt"],
        ] {
            #expect(P.writesBelowAnotherPath(paths), "\(paths.map { Array($0.utf8) })")
        }
        for paths in [
            ["dir/a", "dir/b"],
            ["a", "ab/c"],
            ["caf\u{E9}/x", "cafe\u{301}/x"],
            ["a/b", "a/b"],
            ["x/y/z"],
            [],
            // Round 6k: the pairs APFS keeps as two names (facts3 §A), so a patch with both is not refused.
            ["a\u{200C}b", "ab/a.txt"],
            ["a\u{200B}b", "ab/a.txt"],
            ["\u{FEFF}ab", "ab/a.txt"],
            ["a\u{AD}b", "ab/a.txt"],
            ["I", "\u{130}/a.txt"],
            // Round 6l (RK1-1, 6l-WB's fold; measured facts4 A6: APFS keeps dotless i and `i`, `I` as two names).
            ["\u{131}", "i/a.txt"],
            ["\u{131}", "I/a.txt"],
        ] {
            #expect(!P.writesBelowAnotherPath(paths), "\(paths.map { Array($0.utf8) })")
        }
    }

    /// Round 6l (H3-D227): honest carried patches still apply, end to end through `applyCarriedPatch`. Each patch is
    /// what the app itself carries: `git diff HEAD --binary` (plain git) in a clone of the fixture's repository after
    /// the change (`add -N` for a new entry, as the carry does), applied to the fixture's repository:
    /// - ascii-link: a new symbolic link `current` → `v1` and an edit of `docs/readme.md` (all ASCII), run with
    ///   `testFoldLags` OFF (the product's own state) and ON (the seam alone refuses nothing): applied;
    /// - nonascii-file: an edit of `docs/caf\u{E9}.md` (a name that is not ASCII) and NO link, seam off: applied.
    /// Applied = the link is a link to `v1` (ascii-link), the edited file holds the new text, no
    /// `hostgit.carry.paths refused=1` line, and the patch file is gone (removed after a clean apply).
    /// Pin for H3-D227's honest side (it fails if the rule refused every link, or every non-ASCII name: e.g.
    /// `createsSymbolicLink(bytes) || holdsNonASCII(paths)`).
    @Test(.timeLimit(.minutes(5))) func anHonestPatchStillApplies() async throws {
        let cases: [(name: String, link: Bool, edited: String, foldLags: Bool)] = [
            ("ascii-link", true, "docs/readme.md", false),
            ("ascii-link fold-lags", true, "docs/readme.md", true),
            ("nonascii-file", false, "docs/caf\u{E9}.md", false),
        ]
        for item in cases {
            let f = try J3CarryFixture()
            defer { f.cleanup() }
            try FileManager.default.createDirectory(atPath: f.repo + "/docs", withIntermediateDirectories: true)
            try "old\n".write(toFile: f.repo + "/" + item.edited, atomically: false, encoding: .utf8)
            try f.plain(["add", "--", item.edited])
            try f.plain(["commit", "-q", "-m", "docs"])
            let source = f.scratch + "/honest-source"
            try J3PlainGit.run(f.realGit, ["clone", "-q", "--", f.repo, source], in: f.scratch, home: f.scratch)
            try "new\n".write(toFile: source + "/" + item.edited, atomically: false, encoding: .utf8)
            if item.link {
                try FileManager.default.createSymbolicLink(atPath: source + "/current", withDestinationPath: "v1")
                try J3PlainGit.run(f.realGit, ["add", "-N", "--", "current"], in: source, home: f.scratch)
            }
            let patch = try J3PlainGit.run(f.realGit, ["diff", "HEAD", "--binary"], in: source, home: f.scratch)
            try #require(AppStore.CarriedPatchPaths.createsSymbolicLink(patch) == item.link, "\(item.name)")

            let store = j3Store(transcripts: f.scratch + "/transcripts")
            let capture = HostGitLogCapture()
            await AppStore.CarriedPatchPaths.$testFoldLags.withValue(item.foldLags) {
                await f.apply(patch, store: store, capture: capture)
            }

            #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.carry.paths refused=1") },
                    "\(item.name): \(capture.lines.map(\.line))")
            #expect(try String(contentsOfFile: f.repo + "/" + item.edited, encoding: .utf8) == "new\n", "\(item.name)")
            if item.link {
                #expect(j3Kind(f.repo + "/current") == S_IFLNK, "\(item.name): the link was not made")
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.repo + "/current") == "v1")
            }
            #expect(j3Kind(f.repo + "/" + AppStore.carriedPatchName) == nil, "\(item.name): the carry did not apply")
            withExtendedLifetime(store) {}
        }
    }
}

// MARK: - A6i-1 (H3-D194): the carry's chat holds its input until its first turn

@MainActor
@Suite(
    "H3 round 6j (W3): a chat restarted in its project holds input until the carried prompt has started",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixJHoldTests {

    /// A6i-1 (row j-carry-hold-wire): "Restart in ‹Project›" with a carried prompt and carried changes (an untracked file
    /// in the misrouted chat's worktree): while the carry runs (DEBUG `SetUpTestHooks.carryHoldObserved`, called at the
    /// start of `applyCarriedPatch`), the new chat's controller holds its input.
    /// Revert: AppStore.swift `restartInCorrectProject`, the `await controllers[newID]?.holdInputUntilStart()` call removed:
    /// the hook sees `false`.
    @Test(.timeLimit(.minutes(3))) func theCarryHoldsTheNewChatsInput() async throws {
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            func add(_ value: Bool) { lock.withLock { values.append(value) } }
            var all: [Bool] { lock.withLock { values } }
        }
        let seen = Seen()
        let observe: @Sendable (Bool) -> Void = { seen.add($0) }
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let alphaRoot = scratch.path("alpha")
            let betaRoot = scratch.path("beta")
            try await j3MakeRepository(at: alphaRoot)
            try await j3MakeRepository(at: betaRoot)
            let store = j3Store(transcripts: scratch.path("transcripts"))
            let alpha = try #require(await store.addProject(name: "j3 alpha", rootPath: alphaRoot, defaultBranch: "main"))
            _ = try #require(await store.addProject(name: "j3 beta", rootPath: betaRoot, defaultBranch: "main"))
            let id = try await store.createSession(in: alpha, title: "misrouted", prompt: "")
            let source = try #require(await store.sessions(for: alpha.id).first { $0.id == id }?.worktreePath)
            try Data("carried\n".utf8).write(to: URL(fileURLWithPath: source + "/carried.txt"))

            let gate = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaRoot + "/README.md"]) }
            #expect(await j3Eventually { store.projectMisrouteAlert(for: id) != nil })
            let alert = try #require(store.projectMisrouteAlert(for: id))
            try #require(!alert.carriedPrompt.isEmpty, "no carried prompt: the hold is not set and proves nothing")
            await AppStore.SetUpTestHooks.$carryHoldObserved.withValue(observe) {
                await store.restartInCorrectProject(alert, carryChanges: true)
            }
            _ = await gate.value
        }

        #expect(seen.all == [true], "\(seen.all)")
    }
}

// MARK: - A6i-4 (H3-D206), CA-5: a move stops the chats of projects inside and around the moved folder

@MainActor
@Suite(
    "H3 round 6j (W3): a move stops the chats of every project inside or around the moved folder",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixJMoveStopTests {
    /// A6i-4 (row j-move-nested): a second project registered at `<moved>/sub` (its containers mount that folder, which
    /// the copy reads). Its chats' containers are reported not stopped (DEBUG
    /// `SetUpTestHooks.containersNotStoppedForProjects`, counted only for a project the move's stop loop visits): the move
    /// stops before the copy (M70), nothing at the destination, both projects where they were.
    /// Revert: AppStore.swift `runMove`, the second `ProjectControlCache.evaluate(path: other.rootPath, controlBase:
    /// oldRoot, …)` removed from the loop's condition: the nested project is not visited, the move completes (no M70).
    @Test(.timeLimit(.minutes(3))) func aMoveStopsTheChatsOfAProjectInsideIt() async throws {
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let root = scratch.path("j3-outer-\(scratch.tag)")
        try await j3MakeRepository(at: root)
        try await j3MakeRepository(at: root + "/sub")
        let destParent = try scratch.directory("relocated")
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        let store = j3Store(transcripts: scratch.path("transcripts"))
        let outer = try #require(await store.addProject(name: "j3 outer", rootPath: root, defaultBranch: "main"))
        let inner = try #require(await store.addProject(name: "j3 sub", rootPath: root + "/sub", defaultBranch: "main"))

        await AppStore.SetUpTestHooks.$containersNotStoppedForProjects.withValue([inner.id]) {
            await store.moveProject(outer.id, toParent: URL(fileURLWithPath: destParent))
        }

        #expect(store.lastError == AppStore.moveStoppedContainerRunningText(projectName: "j3 outer"))
        #expect(!FileManager.default.fileExists(atPath: newRoot))
        #expect(store.project(outer.id)?.rootPath == root)
        #expect(FileManager.default.fileExists(atPath: root + "/sub/README.md"))
    }

}

// MARK: - A6i-5 (H3-D207), CA-10: the standby registry

@Suite("H3 round 6j (W3): a session handed away can be placed again; a taken-over one is not placed")
struct AppStoreRoundSixJStandbyTests {
    /// A6i-5 (row j-standby-gen): after a takeover (`forget`), a `record` records nothing and `placed` answers false;
    /// once this Mac hands the session away (`release`), a `record` is kept and `placed` answers true again.
    /// Revert: AppStore+Transfer.swift `CodexStandbyRollouts.release(session:)`, its body emptied: the last two
    /// expectations fail.
    @Test func aSessionHandedAwayCanBePlacedAgain() {
        let registry = CodexStandbyRollouts()
        let session = SessionID(rawValue: "j3-handed-away")
        let path = "/tmp/nucleic-tests-6j3/rollout.jsonl"
        registry.forget(session: session)
        registry.record(path: path, session: session)
        #expect(!registry.placed(path: path, session: session))
        #expect(registry.count == 0)

        registry.release(session: session)
        registry.record(path: path, session: session)

        #expect(registry.count == 1)
        #expect(registry.placed(path: path, session: session))
    }

}

// MARK: - A6i-6 (H3-D205), A6i-7, T6i-9: the staged convert

@MainActor
@Suite(
    "H3 round 6j (W3): a read-only project folder converts; the convert asks the runner's staging root and says when nothing was copied",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixJConvertTests {
    /// A6i-6 (row j-convert-0555; measured facts2 E(8): a 0555 folder cannot be renamed into another parent, `EACCES`): a
    /// project folder of mode 0555 (holding a repository) converts into the test's control base: the project is a Nucleic
    /// Control project at `<control base>/<folder>`, its files there, and the moved folder has mode 0555 again (applied
    /// after the rename, by descriptor). (Removing the original afterwards fails in a 0555 folder: M88 may be set; it is
    /// not M69.) As the superuser the mode stops nothing (the revert does not bite there).
    /// Revert: ProjectRelocator.swift `copyContents`, `takingTopMetadata` ignored (the top folder always takes
    /// `COPYFILE_METADATA` and the mode): the staged folder is 0555 before the rename, the rename fails `EACCES` and the
    /// convert says M69 ("Permission denied"); the project is not converted.
    @Test(.timeLimit(.minutes(3))) func aReadOnlyProjectFolderConverts() async throws {
        #if os(macOS)
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let folder = "j3-readonly-\(scratch.tag)"
        let root = scratch.path(folder)
        try await j3MakeRepository(at: root)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let newRoot = ProjectCloner.controlBase + "/" + folder
        defer { try? FileManager.default.removeItem(atPath: newRoot) }
        defer {
            _ = chmod(newRoot, 0o755)
            _ = chmod(root, 0o755)
        }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
        let store = j3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "j3 readonly", rootPath: root, defaultBranch: "main"))
        try #require(chmod(root, 0o555) == 0)

        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await store.moveProject(
                    project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
            }
        }

        #expect(store.lastError != AppStore.convertIntoControlFailedText(
            projectName: "j3 readonly", reason: String(cString: strerror(EACCES))), "\(store.lastError ?? "nil")")
        #expect(store.project(project.id)?.isNucleicControlled == true, "\(store.lastError ?? "nil")")
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
        var info = stat()
        #expect(lstat(newRoot, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o555, "mode \(String(info.st_mode & 0o7777, radix: 8))")
        #endif
    }

    /// Round 6k (RJ3-4 b, H3-D222; row k-move-unlock; macOS, not as the superuser): a project folder that is read-only
    /// (0555) AND locked (`uchg`, `UF_IMMUTABLE`) is converted into the test's control base, and the move then FAILS (the
    /// DEBUG hook before the verify throws). The convert had applied the original's mode and lock to the NEW copy's top
    /// right after its rename; the failed move's removal of the new copy unlocks that top first, so nothing is left at the
    /// new root, the banner is the move's own ("Move failed; the original was left untouched.") with no leftover sentence
    /// (M47), and the original keeps its mode and its flag.
    /// Revert (row k-move-unlock): AppStore.swift, the nested `removeNewCopy` of the move: `clearingTopLocks: true` →
    /// `false`: the locked copy cannot be removed, it stays at the new root and the banner says it was kept.
    @Test(.timeLimit(.minutes(3))) func aFailedConvertOfALockedProjectLeavesNoCopy() async throws {
        #if os(macOS)
        guard geteuid() != 0 else { return }
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let folder = "k2-locked-\(scratch.tag)"
        let root = scratch.path(folder)
        try await j3MakeRepository(at: root)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let newRoot = ProjectCloner.controlBase + "/" + folder
        defer { try? FileManager.default.removeItem(atPath: newRoot) }
        // Declared after the removals above, so it runs BEFORE them on every path: no flag or mode is left on a folder
        // this test made, whatever the product did.
        defer {
            _ = chflags(newRoot, 0)
            _ = chflags(root, 0)
            _ = chmod(newRoot, 0o755)
            _ = chmod(root, 0o755)
        }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
        let store = j3Store(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "k2 locked", rootPath: root, defaultBranch: "main"))
        try #require(chmod(root, 0o555) == 0)
        try #require(chflags(root, 0x0000_0002) == 0, "the fixture could not lock its folder")
        var before = stat()
        try #require(lstat(root, &before) == 0)
        let failVerify: @Sendable () throws -> Void = { throw CocoaError(.fileWriteUnknown) }

        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await AppStore.SetUpTestHooks.$beforeMoveVerify.withValue(failVerify) {
                    await store.moveProject(
                        project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
                }
            }
        }

        let banner = store.lastError ?? "nil"
        #expect(banner.hasPrefix("Move failed; the original was left untouched."), "\(banner)")
        #expect(!banner.contains(HostGitRefusal.setupLeftoverKeptText(path: newRoot)), "the copy was kept: \(banner)")
        var entry = stat()
        #expect(lstat(newRoot, &entry) != 0 && errno == ENOENT, "a copy is left at the new root")
        #expect(store.project(project.id)?.rootPath == root, "\(store.project(project.id)?.rootPath ?? "nil")")
        var after = stat()
        #expect(lstat(root, &after) == 0)
        #expect(after.st_mode & 0o7777 == 0o555, "mode \(String(after.st_mode & 0o7777, radix: 8))")
        #expect(after.st_flags == before.st_flags, "flags \(after.st_flags) (were \(before.st_flags))")
        #endif
    }

}

// MARK: - S6i-4, S6i-5: the data volume's name

@Suite("H3 round 6j (W3): a path under the data volume's name is the folder it names")
struct AppStoreRoundSixJDataNameTests {
    /// S6i-4 (row j-control-fold; macOS): a path given under `/System/Volumes/Data` (where `realpath` keeps that prefix,
    /// facts2 D(M-e)) below a real control base is controlled.
    /// Revert: ProjectCloner.swift `ProjectControlCache.compare`, back to comparing the raw components by bytes: false.
    @Test func aControlCloneUnderTheDataNameIsControl() throws {
        #if os(macOS)
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let base = try scratch.directory("control")
        #expect(ProjectControlCache.evaluate(
            path: "/System/Volumes/Data" + base + "/p", controlBase: base, resolve: ProjectControlCache.defaultResolver))
        #expect(!ProjectControlCache.evaluate(
            path: "/System/Volumes/Data" + base + "x/p", controlBase: base, resolve: ProjectControlCache.defaultResolver))
        #endif
    }

}

// MARK: - T6i-8, CA-12: the move's texts; CA-4, CA-8, CA-9: the remaining catches and lists

@MainActor
@Suite(
    "H3 round 6j (W3): a move's banner holds no Swift dump; a control clone keeps its leftover text; remotes and promotions",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixJTextsTests {

    /// CA-9 (row j-promo-session; T6h-11, H3-D186): a per-chat promotion lists the repository's journal records into the
    /// recovery list as soon as it is over, whatever its outcome (here it finds nothing on the trunk to promote): a
    /// record that kept its set-aside changes (`.retained`) shows at once.
    /// Revert: AppStore.swift `promoteNvrsionSession`, the `await refreshGitRecoveryItems(repositoryRoot:
    /// project.rootPath)` line removed: the list stays empty until the next launch.
    @Test(.timeLimit(.minutes(3))) func aSessionPromotionRefusalIsListedAtOnce() async throws {
        let scratch = try J3Scratch()
        defer { scratch.remove() }
        let base = ProjectCloner.controlBase + "/nucleic-tests-6j3-\(scratch.tag)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let root = base + "/repo"
        try await j3MakeRepository(at: root)
        let store = j3Store(transcripts: scratch.path("transcripts"))
        let created = try #require(await store.addProject(name: "j3 promote", rootPath: root, defaultBranch: "main"))
        var enabling = created
        enabling.nvrsion = ProjectNvrsion(enabled: true)
        await store.updateProject(enabling)
        let project = try #require(store.project(created.id))
        try #require(project.nvrsionActive)
        let idle = try await store.createSession(in: project, title: "j3 idle", prompt: "")
        let common = root + "/.git"
        let record = J3Records.retained(common: common, worktree: root)
        let journal = GitOperationJournal(commonDir: common)
        try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        try GitOperationJournal.encode(record).write(
            to: URL(fileURLWithPath: journal.directory + "/\(record.operationID).json"))
        #expect(!store.gitRecovery.items.contains { $0.id == record.operationID })

        _ = await store.promoteNvrsionSession(idle)

        #expect(store.gitRecovery.items.contains { $0.id == record.operationID && $0.kind == .stashRetained },
                "\(store.gitRecovery.items.map(\.id))")
    }
}

// MARK: - Helpers

/// A journal record of an integration that kept its set-aside changes (`.retained`), as the app writes one.
private enum J3Records {
    static let object = String(repeating: "a", count: 40)

    static func retained(common: String, worktree: String) -> GitOperationRecord {
        let op = GitOperationJournal.newOperationID()
        let place = GitOperationSafety.CheckoutIdentity(worktreePath: worktree, gitDir: "", commonDir: common)
        return GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: op, kind: GitOperationRecord.integrateKind,
            createdAt: j3Now, updatedAt: j3Now, owner: .current, commonDir: common,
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

/// A scratch folder `nucleic-tests-6j3-<8 hex>` under the temporary folder, in `realpath`'s spelling.
private struct J3Scratch {
    let base: String
    let tag: String

    init() throws {
        TestProcessGuards.install()
        tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j3-\(tag)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        base = j3RealPath(made)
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

private func j3RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func j3Kind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// A store over an in-memory database, with an idle backend.
@MainActor
private func j3Store(transcripts: String) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { j3Now }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { j3Now }
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A repository at `path` on `main` with one commit (`README.md`), made through the app's runner.
private func j3MakeRepository(at path: String) async throws {
    let git = NucleicCore.GitRunner()
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await git.checked(["init", "-b", "main"], in: path)
    try await git.checked(["config", "user.name", "Nucleic Test"], in: path)
    try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: path)
    try await git.checked(["config", "commit.gpgsign", "false"], in: path)
    try "# j3\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
    try await git.checked(["add", "-A"], in: path)
    try await git.checked(["commit", "-m", "initial"], in: path)
}

/// Polls `condition` every 10 ms, at most 400 times (a bound, not a proof).
@MainActor
private func j3Eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Whether a plain-git child has finished, for its watchdog.
private final class J3ChildState: Sendable {
    private let done = Mutex<Bool>(false)
    func finish() { done.withLock { $0 = true } }
    var isDone: Bool { done.withLock { $0 } }
}

/// Plain git (never the app's runner), with a temporary `HOME` inside the scratch folder and no system or global
/// configuration; throws on a non-zero exit; returns standard output. Bounded: terminated after 60 s.
private enum J3PlainGit {
    static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return j3RealPath(candidate) }
        }
        return nil
    }

    @discardableResult
    static func run(_ git: String, _ args: [String], in folder: String, home: String, input: Data? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = [
            "HOME": home, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let inputPipe: Pipe?
        if input != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inputPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inputPipe = nil
        }
        try process.run()
        let pid = process.processIdentifier
        let state = J3ChildState()
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            if !state.isDone { _ = kill(pid, SIGTERM) }
        }
        if let input, let inputPipe {
            inputPipe.fileHandleForWriting.write(input)
            try? inputPipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        state.finish()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return data
    }

    static func line(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A throwaway agent root (`<scratch>/agent`) holding one recorded repository (`<agent>/repo`, one commit of `README.md`
/// = `# repo`), a data root `<scratch>/data` and an empty folder `<scratch>/outside`, both outside the root, and plain git
/// (never the app's runner) for the set-up. Used from one test task.
private final class J3CarryFixture {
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
        let made = try J3Scratch()
        scratch = made.base
        agent = scratch + "/agent"
        repo = agent + "/repo"
        outside = scratch + "/outside"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, repo, outside, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = J3PlainGit.findRealGit() else {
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
                    await store.applyCarriedPatch(patch, to: repo, session: SessionID(rawValue: "6j3-carried"))
                }
            }
        }
    }

    /// Plain git in the repository.
    func plain(_ args: [String]) throws {
        try J3PlainGit.run(realGit, args, in: repo, home: scratch)
    }

    /// facts2 §A's patch, built with plumbing in a SEPARATE source repository `<scratch>/source` (`core.ignorecase=false`,
    /// `core.precomposeunicode=false`, so both spellings are two index entries, byte-exact; facts2 used
    /// `update-index --cacheinfo`, here the same entries go in by `--index-info` on standard input): a symbolic link `link` whose
    /// target text is `target`, and a regular file `file` holding `PWNED`; `diff-tree -p --binary <empty tree> <tree>`;
    /// then the LINK block first (the order that writes through; git's sorted order may put the file first).
    func linkAndFilePatch(link: String, file: String, target: String) throws -> Data {
        let source = scratch + "/source-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        func git(_ args: [String], input: Data? = nil) throws -> String {
            J3PlainGit.line(try J3PlainGit.run(realGit, args, in: source, home: scratch, input: input))
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "core.ignorecase", "false"])
        _ = try git(["config", "core.precomposeunicode", "false"])
        let linkBlob = try git(["hash-object", "-w", "--stdin"], input: Data(target.utf8))
        let fileBlob = try git(["hash-object", "-w", "--stdin"], input: Data("PWNED\n".utf8))
        // The two entries on standard input (`-z --index-info`: `<mode> SP <object> TAB <path> NUL`), so the names reach
        // git as the exact bytes given here; no argument conversion can normalise one spelling into the other.
        let entries = "120000 \(linkBlob)\t\(link)\0100644 \(fileBlob)\t\(file)\0"
        _ = try git(["update-index", "-z", "--index-info"], input: Data(entries.utf8))
        let tree = try git(["write-tree"])
        let empty = try git(["mktree"], input: Data())
        let raw = try J3PlainGit.run(
            realGit, ["diff-tree", "-p", "--binary", empty, tree], in: source, home: scratch)
        // The two blocks, each starting `diff --git ` (quoted octal names: the text is ASCII), the link block first.
        let text = String(decoding: raw, as: UTF8.self)
        let marker = "diff --git "
        let blocks = text.components(separatedBy: marker).filter { !$0.isEmpty }.map { marker + $0 }
        let ordered = blocks.filter { $0.contains("new file mode 120000") }
            + blocks.filter { !$0.contains("new file mode 120000") }
        return Data(ordered.joined().utf8)
    }
}
#endif
