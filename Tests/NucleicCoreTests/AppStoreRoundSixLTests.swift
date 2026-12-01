// H3 landing 1, round 6l, writer 6l-WC (.orchestra-notes/h3-6l-wc.md): decision H3-D227. A carried patch that CREATES a
// symbolic link, or changes an entry INTO one, is refused when any listed path holds a byte that is not ASCII, so the
// dangerous case no longer depends on any Unicode table (facts4 A4: two Unicode 16 letters the kernel decomposes and
// Foundation does not). The two pure halves of the rule are here; the end-to-end runs (the four Todhri cases, dotless i,
// honest patches) are in `AppStoreRoundSixJCarryFoldTests` (AppStoreRoundSixJTests.swift), beside the fixture they share.
// Pure: no file, no process, no git. Every name is written as explicit scalars (`\u{…}`). Each test names the one edit
// that makes it fail.
// Correction of round 6l (.orchestra-notes/h3-6l-fix.md; review RL-1, RL-5): the scan's third pattern, git's `index
// <old>..<new> 120000` line (hardening: git 2.54.0 was measured not to make a link from it alone, facts5), pure rows and
// two end-to-end runs in `AppStoreRoundSixLIndexLineTests` (end of the file); and the move banner's capital letter.
#if DEBUG
import Foundation
import HydrangeaCore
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
@Suite("H3 round 6l (WC): a carried patch that makes a link is found by git's header line, by bytes")
struct AppStoreRoundSixLCarryLinkTests {
    typealias P = AppStore.CarriedPatchPaths

    /// `createsSymbolicLink` on hand-built patch bytes. TRUE: a new link (`new file mode 120000`); a type change into a
    /// link (`old mode 100644` / `new mode 120000`); the header at offset 0; the header as the whole data (the end of the
    /// data ends the line); with CR LF line ends; the patch as a slice of larger data (offset 0 of the slice). FALSE: a
    /// deleted link only (`deleted file mode 120000`); the words as a content line inside a hunk (`+new file mode 120000`)
    /// or as a context line (leading space); the words in the middle of a line; a trailing space after the mode;
    /// `new file mode 100644`; `new file mode 1200000`; empty data.
    /// Revert (row l-link-scan): AppStore.swift `CarriedPatchPaths.createsSymbolicLink`, its body replaced by
    /// `return false`: every TRUE row fails (and the end-to-end Todhri runs fail their `#require`).
    @Test func aPatchThatMakesALinkIsFoundByItsHeaderLine() {
        let newLink = "diff --git a/current b/current\n"
            + "new file mode 120000\n"
            + "index 0000000..2b4f1a7\n"
            + "--- /dev/null\n"
            + "+++ b/current\n"
            + "@@ -0,0 +1 @@\n"
            + "+v1\n"
            + "\\ No newline at end of file\n"
        let typeChange = "diff --git a/x b/x\n"
            + "old mode 100644\n"
            + "new mode 120000\n"
            + "index 3b18e51..2b4f1a7\n"
        let crlf = "diff --git a/l b/l\r\nnew file mode 120000\r\nindex 0000000..2b4f1a7\r\n"
        let larger = Data("xx\nnew file mode 120000\n".utf8)
        for (name, bytes) in [
            ("new link", Data(newLink.utf8)),
            ("type change", Data(typeChange.utf8)),
            ("offset 0", Data("new file mode 120000\nindex 0000000..2b4f1a7\n".utf8)),
            ("whole data, new file", Data("new file mode 120000".utf8)),
            ("whole data, new mode", Data("new mode 120000".utf8)),
            ("CR LF", Data(crlf.utf8)),
            ("slice", larger[larger.index(larger.startIndex, offsetBy: 3)...]),
        ] {
            #expect(P.createsSymbolicLink(bytes), "\(name)")
        }

        let deletedLink = "diff --git a/l b/l\n"
            + "deleted file mode 120000\n"
            + "index 2b4f1a7..0000000\n"
            + "--- a/l\n"
            + "+++ /dev/null\n"
            + "@@ -1 +0,0 @@\n"
            + "-v1\n"
            + "\\ No newline at end of file\n"
        let contentLine = "diff --git a/notes.txt b/notes.txt\n"
            + "new file mode 100644\n"
            + "index 0000000..5c1b14a\n"
            + "--- /dev/null\n"
            + "+++ b/notes.txt\n"
            + "@@ -0,0 +1,2 @@\n"
            + "+new file mode 120000\n"
            + "+new mode 120000\n"
        let contextLine = "@@ -1,2 +1,2 @@\n new file mode 120000\n-a\n+b\n"
        for (name, bytes) in [
            ("deleted link only", Data(deletedLink.utf8)),
            ("content line", Data(contentLine.utf8)),
            ("context line", Data(contextLine.utf8)),
            ("middle of a line", Data("diff --git a/x b/x\nsee new file mode 120000\nxnew mode 120000\n".utf8)),
            ("trailing space", Data("new file mode 120000 \n".utf8)),
            ("a regular file", Data("diff --git a/a b/a\nnew file mode 100644\n".utf8)),
            ("seven digits", Data("diff --git a/a b/a\nnew file mode 1200000\n".utf8)),
            ("empty", Data()),
        ] {
            #expect(!P.createsSymbolicLink(bytes), "\(name)")
        }
    }

    /// `holdsNonASCII`: true exactly when a path's UTF-8 holds a byte of 0x80 or more. TRUE: `docs/caf\u{E9}.md`; a
    /// list where only the second path is not ASCII (`\u{131}`); U+0080; U+105C9. FALSE: no paths; all-ASCII paths;
    /// U+007F (the last ASCII code point).
    /// Revert (row l-link-ascii-pure): AppStore.swift `CarriedPatchPaths.holdsNonASCII`, its body replaced by
    /// `return false`: the TRUE rows fail (and so do the end-to-end `nonascii-link` runs).
    @Test func aNameThatIsNotASCIIIsFoundByItsBytes() {
        for paths in [
            ["docs/caf\u{E9}.md"],
            ["a", "\u{131}"],
            ["\u{80}"],
            ["\u{105C9}/a.txt"],
        ] {
            #expect(P.holdsNonASCII(paths), "\(paths.map { Array($0.utf8) })")
        }
        for paths in [
            [String](),
            ["a/b", "README.md", "docs/readme.md", "current"],
            ["\u{7F}x"],
        ] {
            #expect(!P.holdsNonASCII(paths), "\(paths.map { Array($0.utf8) })")
        }
    }

    /// Round 6l correction (RL-1; measured, facts5): `createsSymbolicLink`'s third pattern, git's `index <old>..<new>
    /// 120000` line, as hardening against a later git (git 2.54.0 does not make a link from that line alone). TRUE: the
    /// line followed by LF (in a block as the app's own diff prints it: abbreviated ids, `@@ -0,0 +1 @@`, content);
    /// followed by CR LF; as the very end of the data (no line end); with full 40-digit ids; at offset 0. FALSE: the
    /// same line with the mode `100644`; the words as a content line (`+index a..b 120000`), a context line (leading
    /// space) and a removed line (`-`); `120000x` (more bytes after the mode); `1200000` (seven digits); leading text
    /// before `index` (`xindex a..b 120000`, `see index a..b 120000`); no space after `index`. The rows of the test
    /// above (the two header-line patterns) are unchanged.
    /// Revert (row l2-index-scan): AppStore.swift `CarriedPatchPaths.createsSymbolicLink`, in the line loop
    /// `|| isIndexLine(at: start)` removed (the third pattern off): every TRUE row of this test fails (the false rows and
    /// the test above still pass).
    @Test func anIndexLineThatCarriesALinkModeIsFound() {
        let block = "diff --git a/lnk b/lnk\n"
            + "index e69de29..39e9aa0 120000\n"
            + "--- a/lnk\n"
            + "+++ b/lnk\n"
            + "@@ -0,0 +1 @@\n"
            + "+/somewhere/else\n"
            + "\\ No newline at end of file\n"
        let full = "diff --git a/lnk b/lnk\n"
            + "index e69de29bb2d1d6434b8b29ae775ad8c2e48c5391..39e9aa01f9fe1c74b95048e9d283d12f476aec92 120000\n"
        for (name, text) in [
            ("LF, a whole block", block),
            ("CR LF", "diff --git a/l b/l\r\nindex e69de29..39e9aa0 120000\r\n--- a/l\r\n"),
            ("end of data", "diff --git a/l b/l\nindex e69de29..39e9aa0 120000"),
            ("offset 0", "index e69de29..39e9aa0 120000\n--- a/l\n"),
            ("only the line", "index e69de29..39e9aa0 120000"),
            ("full ids", full),
        ] {
            #expect(P.createsSymbolicLink(Data(text.utf8)), "\(name)")
        }
        for (name, text) in [
            ("a regular mode", "diff --git a/f b/f\nindex e69de29..39e9aa0 100644\n--- a/f\n"),
            ("content line", "@@ -0,0 +1 @@\n+index a..b 120000\n"),
            ("context line", "@@ -1 +1 @@\n index a..b 120000\n"),
            ("removed line", "@@ -1 +0,0 @@\n-index a..b 120000\n"),
            ("bytes after the mode", "index a..b 120000x\n"),
            ("seven digits", "index a..b 1200000\n"),
            ("leading letter", "xindex a..b 120000\n"),
            ("leading words", "see index a..b 120000\n"),
            ("no space after index", "indexa..b 120000\n"),
        ] {
            #expect(!P.createsSymbolicLink(Data(text.utf8)), "\(name)")
        }
    }

    /// Round 6l correction (RL-5; row l2-cancel-text): the move's banner for a cancelled move starts its reason with a
    /// capital letter, because the reason follows a full stop: "Move failed; the original was left untouched. The
    /// operation was cancelled" (before: "… untouched. the operation was cancelled"). The reason itself
    /// (`moveFailureReason`) stays lowercase, as it stands inside M69b's parentheses, and End Rebase's banner is
    /// unchanged ("Nucleic couldn't end the rebase: the operation was cancelled", after a colon). Every other reason is
    /// composed as before: "base branch main does not exist" stays lowercase after the full stop.
    /// Revert (row l2-cancel-text): AppStore.swift `moveFailedText`, the line `let words = error is CancellationError ?
    /// … : reason` replaced by `let words = reason`: the first expectation fails (lowercase after the full stop).
    @Test func aCancelledMoveSaysItsReasonAsASentence() {
        #expect(AppStore.moveFailedText(CancellationError())
                == "Move failed; the original was left untouched. The operation was cancelled")
        #expect(AppStore.moveFailureReason(CancellationError()) == "the operation was cancelled")
        let cocoa = CocoaError(.fileWriteNoPermission)
        #expect(AppStore.moveFailedText(cocoa)
                == "Move failed; the original was left untouched. " + AppStore.moveFailureReason(cocoa))
        #expect(AppStore.moveFailedText(GitPromotionError.baseMissing("main"))
                .hasSuffix("left untouched. base branch main does not exist"))
        let rebase = GitRecoveryText.endRebaseFailureText(CancellationError())
        #expect(rebase.hasPrefix("Nucleic couldn't end the rebase: ") && rebase.hasSuffix("the operation was cancelled"),
                "\(rebase)")
    }

    /// The DEBUG seam the end-to-end runs use (`testFoldLags`) turns off `writesBelowAnotherPath` only, and only while it
    /// is bound: `OUT` + `out/a.txt` is found without it and not with it; `createsSymbolicLink` and `holdsNonASCII` answer
    /// the same either way. Pin (it guards the seam's meaning; no product path reads the seam).
    @Test func theFoldSeamTurnsOffOnlyThePrefixCheck() {
        let paths = ["OUT", "out/a.txt", "caf\u{E9}"]
        let link = Data("new file mode 120000\n".utf8)
        #expect(P.writesBelowAnotherPath(paths))
        P.$testFoldLags.withValue(true) {
            #expect(!P.writesBelowAnotherPath(paths))
            #expect(P.createsSymbolicLink(link))
            #expect(P.holdsNonASCII(paths))
        }
        #expect(P.writesBelowAnotherPath(paths))
    }
}

#if !os(Windows)

// MARK: - Round 6l correction (RL-1): a block whose only mode is git's `index <old>..<new> 120000` line

private let l2Now = Date(timeIntervalSince1970: 1_700_000_000)

/// End to end through `applyCarriedPatch`, in throwaway repositories under the test's own scratch folder
/// (`nucleic-tests-6l2-<8 hex>`; the "outside" folder is inside it). The patch is the one the app itself makes: `git diff
/// HEAD --binary` (with the runner's flags) in a source repository where a symbolic link was COMMITTED with an EMPTY
/// target (plumbing: the empty blob, `update-index --index-info`, commit) and then re-pointed on disk at `outside`, so
/// git prints the link block with `index e69de29..<id> 120000` and with NO `new file mode` line (measured, facts5 F3).
@MainActor
@Suite(
    "H3 round 6l (correction): a carried block whose only mode is git's index line",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixLIndexLineTests {
    /// Row l2-index-nonascii. The app's patch holds two blocks: the link U+105C9 in the index-line form (above), then a
    /// new file `U+105D2 U+0307/a.txt` (`new file mode 100644`; the kernel treats the two names as one, a Unicode table
    /// that lags does not: facts4 A4). Run with the DEBUG seam `testFoldLags` ON (the fold's `prefix` check answers
    /// false, standing for a fold that lags): refused with `reason=nonascii-link`, `outside` EMPTY, no `hostgit.index
    /// .staged` line (git did not run), the patch kept byte for byte, no entry at either name. First asserted: the patch
    /// really has an `index … 120000` line and NO line `new file mode 120000` / `new mode 120000`, so the older two
    /// patterns cannot be what refuses it.
    /// Revert (row l2-index-nonascii): AppStore.swift `CarriedPatchPaths.createsSymbolicLink`, in the line loop
    /// `|| isIndexLine(at: start)` removed: the scan says false, the refusal does not run, the walk passes (neither path
    /// exists), and git itself refuses the block ("does not exist in index"; measured, git applies a patch all or
    /// nothing, so the second block is not applied either): the test then fails on the scan expectation and on the
    /// missing `reason=nonascii-link` line (what is seen instead: no `hostgit.carry.paths refused=1` line at all, the
    /// patch kept, `outside` still empty on git 2.54.0).
    @Test(.timeLimit(.minutes(5))) func aLinkMadeFromTheIndexLineWithANonASCIINameIsRefusedWhateverTheFold() async throws {
        let f = try L2Fixture()
        defer { f.cleanup() }
        let link = "\u{105C9}"
        let file = "\u{105D2}\u{307}/a.txt"
        let patch = try f.indexLinePatch(link: link, target: f.outside, file: file)

        let lines = String(decoding: patch, as: UTF8.self).components(separatedBy: "\n")
        try #require(lines.contains { $0.hasPrefix("index ") && $0.hasSuffix(" 120000") },
                     "the app's patch has no index line ending in 120000")
        try #require(!lines.contains { $0 == "new file mode 120000" || $0 == "new mode 120000" },
                     "the patch has a mode line of the older patterns")
        #expect(AppStore.CarriedPatchPaths.createsSymbolicLink(patch), "the scan misses the index-line form")

        let store = l2Store(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await AppStore.CarriedPatchPaths.$testFoldLags.withValue(true) {
            await f.apply(patch, store: store, capture: capture)
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside).isEmpty,
                "git wrote outside the work tree through the patch's own link")
        #expect(capture.lines.contains { $0.line == "hostgit.carry.paths refused=1 reason=nonascii-link" },
                "\(capture.lines.map(\.line))")
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged ") }, "git ran")
        let kept = f.repo + "/" + AppStore.carriedPatchName
        #expect(l2Kind(kept) == S_IFREG, "the patch was not kept")
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == patch)
        #expect(l2Kind(f.repo + "/" + link) == nil, "an entry was left at the link's name")
        #expect(l2Kind(f.repo + "/" + (file.components(separatedBy: "/").first ?? file)) == nil,
                "an entry was left at the file's folder")
        withExtendedLifetime(store) {}
    }

    /// Row l2-index-pin (a PIN of git's behaviour, not a proof of a rule of the app). The same construction with ASCII
    /// names only (a link `lnk`, no second file) and no seam: the app does not refuse it (no `hostgit.carry.paths
    /// refused=1` line: the names are ASCII and nothing is below another), and git refuses the block by itself (git
    /// 2.54.0: "lnk: does not exist in index"; facts5 F3). After the carry: NO symbolic link `lnk` exists in the target
    /// (and no entry of any kind), `outside` is empty, and the patch is kept byte for byte (the existing failure path of
    /// `applyCarriedPatch`: the apply did not succeed, so the file is not removed).
    /// This test fails if a later git starts to create a link from the index line alone: then the scan's third pattern
    /// stops being hardening and becomes the only guard, and the decision H3-D227 must be looked at again.
    @Test(.timeLimit(.minutes(5))) func gitRefusesALinkBlockThatHasOnlyTheIndexLine() async throws {
        let f = try L2Fixture()
        defer { f.cleanup() }
        let patch = try f.indexLinePatch(link: "lnk", target: f.outside, file: nil)
        let lines = String(decoding: patch, as: UTF8.self).components(separatedBy: "\n")
        try #require(lines.contains { $0.hasPrefix("index ") && $0.hasSuffix(" 120000") },
                     "the app's patch has no index line ending in 120000")
        try #require(!lines.contains { $0 == "new file mode 120000" || $0 == "new mode 120000" },
                     "the patch has a mode line of the older patterns")

        let store = l2Store(transcripts: f.scratch + "/transcripts")
        let capture = HostGitLogCapture()
        await f.apply(patch, store: store, capture: capture)

        #expect(l2Kind(f.repo + "/lnk") != S_IFLNK, "git made a link from the index line alone")
        #expect(l2Kind(f.repo + "/lnk") == nil, "git left an entry at lnk")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside).isEmpty, "outside is not empty")
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.carry.paths refused=1") },
                "the app refused it, not git: \(capture.lines.map(\.line))")
        let kept = f.repo + "/" + AppStore.carriedPatchName
        #expect(l2Kind(kept) == S_IFREG, "the failed apply did not keep the patch")
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == patch)
        withExtendedLifetime(store) {}
    }
}

private func l2RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func l2Kind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// A store over an in-memory database, with an idle backend.
@MainActor
private func l2Store(transcripts: String) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { l2Now }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { l2Now }
    ) { _ in ScriptedBackend { _, _ in } }
}

private struct L2SetupFailure: Error, CustomStringConvertible {
    let description: String
}

/// Whether a plain-git child has finished, for its watchdog.
private final class L2ChildState: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func finish() { lock.withLock { done = true } }
    var isDone: Bool { lock.withLock { done } }
}

/// Plain git (never the app's runner), with a temporary `HOME` inside the scratch folder and no system or global
/// configuration; throws on a non-zero exit; returns standard output. Bounded: terminated after 60 s.
private enum L2PlainGit {
    static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return l2RealPath(candidate) }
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
        let state = L2ChildState()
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
/// (never the app's runner) for the set-up. Used from one test task. Same shape as `J3CarryFixture`
/// (AppStoreRoundSixJTests.swift, private to that file).
private final class L2Fixture {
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
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6l2-\(tag)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        scratch = l2RealPath(made)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        outside = scratch + "/outside"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        for folder in [agent, repo, outside, dataRoot.path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = L2PlainGit.findRealGit() else {
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH (the fixture needs a real git)")
        }
        realGit = found
        // The TARGET keeps git's default configuration (as the J3 fixture's does); only the two source repositories get
        // `setUp`'s `core.precomposeunicode=false` and `core.ignorecase=false`.
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Carried Test"], in: repo)
        try git(["config", "user.email", "carried@test.invalid"], in: repo)
        try git(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try git(["add", "README.md"], in: repo)
        try git(["commit", "-q", "-m", "initial"], in: repo)
    }

    func cleanup() {
        guard (scratch as NSString).lastPathComponent.hasPrefix("nucleic-tests-6l2-") else { return }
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
                    await store.applyCarriedPatch(patch, to: repo, session: SessionID(rawValue: "6l2-carried"))
                }
            }
        }
    }

    @discardableResult
    func git(_ args: [String], in folder: String, input: Data? = nil) throws -> Data {
        try L2PlainGit.run(realGit, args, in: folder, home: scratch, input: input)
    }

    /// `git init` on `main` in `folder`, with an identity, no signing, and `core.precomposeunicode=false` and
    /// `core.ignorecase=false`, so no name is changed on its way in or out of git.
    func setUp(_ folder: String) throws {
        try git(["init", "-q", "-b", "main"], in: folder)
        try git(["config", "user.name", "Carried Test"], in: folder)
        try git(["config", "user.email", "carried@test.invalid"], in: folder)
        try git(["config", "commit.gpgsign", "false"], in: folder)
        try git(["config", "core.precomposeunicode", "false"], in: folder)
        try git(["config", "core.ignorecase", "false"], in: folder)
    }

    /// The app's own `git diff HEAD --binary` (with the runner's flags) of two source repositories, link block first:
    /// - `<scratch>/source-link`: the symbolic link `link` COMMITTED as mode 120000 with the EMPTY blob (plumbing: `hash-
    ///   object -w` of nothing, `update-index -z --index-info` on standard input so the name reaches git as the exact
    ///   bytes given, commit), then made on disk (`symlink(2)`, raw bytes) with the text `target`: git prints `index
    ///   e69de29..<id> 120000`, `@@ -0,0 +1 @@`, and no `new file mode` line;
    /// - when `file` is given, `<scratch>/source-file`: a repository with `README.md` committed and the NEW file `file`
    ///   (`<folder>/<name>`, holding `PWNED`) made by raw `mkdir`/`open` calls and `add -N`, as the carry does. (A
    ///   second repository, because on a default APFS volume the link and the folder of `file` are one name: they cannot
    ///   both exist on disk.)
    func indexLinePatch(link: String, target: String, file: String?) throws -> Data {
        let linkSource = scratch + "/source-link"
        try FileManager.default.createDirectory(atPath: linkSource, withIntermediateDirectories: true)
        try setUp(linkSource)
        let empty = L2PlainGit.line(try git(["hash-object", "-w", "--stdin"], in: linkSource, input: Data()))
        let entry = "120000 \(empty)\t\(link)\0"
        try git(["update-index", "-z", "--index-info"], in: linkSource, input: Data(entry.utf8))
        try git(["commit", "-q", "-m", "a link with an empty target"], in: linkSource)
        guard symlink(target, linkSource + "/" + link) == 0 else {
            throw L2SetupFailure(description: "symlink failed: errno \(errno)")
        }
        let diff = ["diff", "HEAD", "--binary", "--no-ext-diff", "--no-textconv", "--no-color",
                    "--ignore-submodules=dirty"]
        var patch = try git(diff, in: linkSource)
        guard let file else { return patch }

        let fileSource = scratch + "/source-file"
        try FileManager.default.createDirectory(atPath: fileSource, withIntermediateDirectories: true)
        try setUp(fileSource)
        try "# repo\n".write(toFile: fileSource + "/README.md", atomically: true, encoding: .utf8)
        try git(["add", "README.md"], in: fileSource)
        try git(["commit", "-q", "-m", "initial"], in: fileSource)
        let parts = file.components(separatedBy: "/")
        var folder = fileSource
        for part in parts.dropLast() {
            folder += "/" + part
            guard mkdir(folder, 0o755) == 0 else { throw L2SetupFailure(description: "mkdir failed: errno \(errno)") }
        }
        let path = folder + "/" + (parts.last ?? file)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw L2SetupFailure(description: "open failed: errno \(errno)") }
        let content = Array("PWNED\n".utf8)
        let written = content.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == content.count else { throw L2SetupFailure(description: "write failed: errno \(errno)") }
        try git(["add", "-N", "--", "."], in: fileSource)
        let fileBlock = try git(diff, in: fileSource)
        patch.append(fileBlock)
        return patch
    }
}
#endif
#endif
