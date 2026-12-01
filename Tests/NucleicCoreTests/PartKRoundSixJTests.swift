// Round 6j, writer 6j-W5 (`h3-6j-plan.md` section 4 "6j-W5", findings K1-10, K2-2, K2-5, K2-6, F-2; report
// `.orchestra-notes/h3-6j-w5.md`): the rest of part K's code: the Build/Run detector's offerable names, the `.mcp.json`
// note derived from the typed failure, the attachment's working-folder refusal and its moved fragments, `copy_artifact`'s
// destination cut at the byte 0x2F, and the transfer probe's bounded `.gitattributes` read. Every test works in a
// throwaway scratch folder named `nucleic-tests-6j5-<8 hex>` under `NSTemporaryDirectory()` (resolved with `realpath`,
// removed in `defer`), with an injected trust snapshot; never the real home, the real data root or the real control base
// (the suite also carries `.hostGitTestTrust`). No test opens a device or runs a command: `detect(in:)` only reads. The
// proof of each test is a value, an error case or the entries of a folder, never an elapsed time; the one bounded wait is
// part K's FIFO watchdog form (a writer blocked in `open(O_WRONLY)` is released by anything that opens the pipe for
// reading). Each test names the one edit that makes it fail, or says "Pin".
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

@testable import NucleicCore

@Suite("Round 6j (6j-W5): Build/Run names, .mcp.json note, attachments, destination cut, transfer probe", .serialized, .hostGitTestTrust)
struct PartKRoundSixJTests {
    private static let oneServer = #"{"mcpServers":{"demo-server":{"command":"demo-command"}}}"#

    // MARK: K2-2 (H3-D201): Build/Run names

    /// A `package.json` with the script keys `build; touch x`, `dev<TAB>server` and a key with a backtick or a non-ASCII
    /// letter, and a Makefile with a target `build<U+202E>x` and one `dist;touch` (the `;`), offer none of them; `build`,
    /// `start`, `run-dev` and `all` are still offered, in the detector's order.
    /// Revert (j-detect-names): BuildRunConfig.swift `BuildRunDetector.isOfferableName(_:)` made to return `true`: the odd
    /// names are offered and the list differs.
    @Test func anOddScriptOrTargetNameIsNotOffered() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let makefile = "build:\n\t@true\nbuild\u{202E}x:\n\t@true\nrun-dev:\n\t@true\nall:\n\t@true\ndist;touch:\n\t@true\n"
        try Data(makefile.utf8).write(to: URL(fileURLWithPath: agent + "/Makefile"))
        let scripts: [String: String] = [
            "build; touch x": "echo", "build": "echo", "start": "node .", "dev\tserver": "x", "bundle`id`": "y",
            "deploy-\u{E9}": "z", "lint:fix": "q",
        ]
        let json = try JSONSerialization.data(withJSONObject: ["scripts": scripts])
        try json.write(to: URL(fileURLWithPath: agent + "/package.json"))
        let trust = pk5Trust([agent])
        HostGitTrust.$override.withValue(trust) {
            let found = BuildRunDetector.detect(in: agent).map(\.command)
            #expect(found == ["make build", "make all", "npm run build", "make run-dev", "npm start"], "\(found)")
        }
    }

    /// The offerable-name rule by value: letters, digits and `._:/+@-` pass; empty, space, tab, newline, `;`, `|`, `&`, `$`,
    /// quotes, backslash, backtick, parentheses, `=`, `*`, `~`, a control character, U+202E, a zero-width space and a Unicode
    /// letter do not.
    /// Revert (j-detect-names): `isOfferableName` made to return `true`: the second list fails.
    /// Round 6k (RJ4-6, H3-D224; class T, inverted by H3-D224): a name that STARTS with `-` is not offered (it would be
    /// read as an option of `make` or `npm run`): the row `-x` moved from the offered list to the refused list, and
    /// `-C/elsewhere` joins it; a `-` inside a name (`run-dev`) still passes. Revert (row k-dash-name): BuildRunConfig.swift
    /// `isOfferableName`, the first-byte `guard` removed: the `-x` row of the second list fails.
    @Test func theOfferableNameRuleIsByBytes() {
        for name in ["build", "run-dev", "dist/app", "lint:fix", "a.b_c+d@e", "Build2", "a/b/c", "a-"] {
            #expect(BuildRunDetector.isOfferableName(name), "\(name)")
        }
        for name in [
            "", " ", "a b", "a\tb", "a\nb", "a;b", "a|b", "a&b", "$(x)", "a'b", "a\"b", "a\\b", "a`b", "a(b", "a=b", "*",
            "~", "a\u{1B}b", "a\u{202E}b", "a\u{200B}b", "caf\u{E9}", "e\u{301}", "-x", "-C/elsewhere", "-",
        ] {
            #expect(!BuildRunDetector.isOfferableName(name), "\(name.unicodeScalars.map(\.value))")
        }
        #expect(BuildRunDetector.isOfferableName(Substring("build")))
    }

    // MARK: K2-5: the `.mcp.json` note comes from the typed failure

    /// `R/wt` is a link to `R/real` (inside the agent-writable root R) and `R/real/.mcp.json` is a plain file: `importAll`
    /// for the worktree `R/wt` imports nothing and says M63 (the descriptor read refuses a worktree reached through a
    /// link, and the note is derived from that refusal, not from a second look by path, which follows the link and sees a
    /// plain file). The same file reached as `R/real` is imported without a warning.
    /// Revert (j-mcp-note): MCPConfigImporter.swift `repositoryFileNote(_:)` body replaced by the 6i body (`attributesOfItem`
    /// of the path: a regular file of at most the limit gives nil): the warning list is empty.
    @Test func aLinkedWorktreesMCPJSONSaysWhyItIsNotRead() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let home = try scratch.folder("home")
        let real = try scratch.folder("agent/real")
        try Data(Self.oneServer.utf8).write(to: URL(fileURLWithPath: real + "/.mcp.json"))
        #expect(symlink(real, agent + "/wt") == 0)
        let trust = pk5Trust([agent])
        HostGitTrust.$override.withValue(trust) {
            let linked = MCPConfigImporter.importAll(
                home: URL(fileURLWithPath: home, isDirectory: true), projectPath: agent + "/wt", worktree: agent + "/wt",
                projectID: UUID(), environment: [:])
            #expect(linked.configs.isEmpty, "\(linked.configs.map(\.name))")
            #expect(linked.warnings == [HostWriteTexts.mcpFileNotPlain(folder: agent + "/wt")], "\(linked.warnings)")

            let direct = MCPConfigImporter.importAll(
                home: URL(fileURLWithPath: home, isDirectory: true), projectPath: real, worktree: real,
                projectID: UUID(), environment: [:])
            #expect(direct.configs.map(\.name) == ["demo-server"], "\(direct.configs.map(\.name))")
            #expect(direct.warnings.isEmpty, "\(direct.warnings)")
        }
    }

    /// `readRepositoryFileResult` names why there are no bytes: a plain file gives `.data`; a missing one `.missing`; a link
    /// at the name in an agent folder `.notPlain`; a FIFO `.notRegular` (never opened); a file one byte over the limit
    /// `.tooLarge`.
    /// Revert (j-mcp-result): MCPConfigImporter.swift `readRepositoryFileResult`, `.failure(failure)` mapped to `.failure(
    /// .missing)` for every failure: the last four rows fail.
    @Test func theTypedResultSaysWhyThereAreNoBytes() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = pk5Trust([agent])
        func read(_ folder: String) -> MCPConfigImporter.RepositoryFileRead {
            MCPConfigImporter.readRepositoryFileResult(URL(fileURLWithPath: folder + "/.mcp.json"))
        }
        let plain = try scratch.folder("agent/plain")
        try Data(Self.oneServer.utf8).write(to: URL(fileURLWithPath: plain + "/.mcp.json"))
        let missing = try scratch.folder("agent/missing")
        let linked = try scratch.folder("agent/linked")
        try Data(Self.oneServer.utf8).write(to: URL(fileURLWithPath: agent + "/other.json"))
        #expect(symlink(agent + "/other.json", linked + "/.mcp.json") == 0)
        let pipe = try scratch.folder("agent/pipe")
        #expect(mkfifo(pipe + "/.mcp.json", 0o600) == 0)
        let big = try scratch.folder("agent/big")
        try Data(repeating: 0x20, count: MCPConfigImporter.repositoryFileLimit + 1)
            .write(to: URL(fileURLWithPath: big + "/.mcp.json"))
        HostGitTrust.$override.withValue(trust) {
            #expect(read(plain) == .data(Data(Self.oneServer.utf8)))
            #expect(read(missing) == .failure(.missing))
            #expect(read(linked) == .failure(.notPlain))
            #expect(read(pipe) == .failure(.notRegular))
            #expect(read(big) == .failure(.tooLarge))
        }
    }

    /// The note by failure: `.notPlain`, `.notRegular` and `.tooLarge` say M63 for the folder; bytes, `.missing` and a
    /// failure of the system (permission, I/O) say nothing. Pin (the rule of the decision, by value).
    @Test func theNoteIsDerivedFromTheTypedFailure() {
        let folder = "/scratch/folder"
        let note = HostWriteTexts.mcpFileNotPlain(folder: folder)
        func said(_ read: MCPConfigImporter.RepositoryFileRead) -> String? {
            MCPConfigImporter.repositoryFileNote(for: read, folder: folder)
        }
        #expect(said(.failure(.notPlain)) == note)
        #expect(said(.failure(.notRegular)) == note)
        #expect(said(.failure(.tooLarge)) == note)
        #expect(said(.failure(.missing)) == nil)
        #expect(said(.failure(.failed(EACCES))) == nil)
        #expect(said(.failure(.exists)) == nil)
        #expect(said(.failure(.cancelled)) == nil)
        #expect(said(.data(Data("{}".utf8))) == nil)
    }

    // MARK: K2-6: the attachment's working folder

    /// `R/wt` is a link to `R/real` (inside the agent-writable root R): `materialize` into `R/wt` throws
    /// `.worktreeNotPlain`, whose description is M92 (the chat's working folder) and not M62's (the `.nucleic` or
    /// `attachments` folder); nothing is written behind the link. A relative worktree says the same; a worktree that is
    /// missing says the moved fragment M93a.
    /// Revert (j-attach-worktree): ComposerAttachment.swift `materialize`, the arm `catch HostFileFailure.notPlain { throw
    /// MaterializeError.worktreeNotPlain }` removed: the link is `.folderNotPlain` again (M62).
    @Test func aWorktreeBehindALinkSaysTheWorkingFolder() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let real = try scratch.folder("agent/real")
        #expect(symlink(real, agent + "/wt") == 0)
        let trust = pk5Trust([agent])
        let attachment = PendingAttachment(filename: "a.png", data: Data("one".utf8))
        HostGitTrust.$override.withValue(trust) {
            let linked = pk5MaterializeFailure([attachment], agent + "/wt")
            #expect(linked == .worktreeNotPlain, "\(String(describing: linked))")
            #expect(linked?.errorDescription == HostWriteTexts.attachmentWorktreeNotPlain)
            #expect(HostWriteTexts.attachmentWorktreeNotPlain != HostWriteTexts.attachmentFolderNotPlain)
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: real)) ?? ["x"]).isEmpty, "written behind the link")

            let relative = pk5MaterializeFailure([attachment], "relative/folder")
            #expect(relative == .worktreeNotPlain, "\(String(describing: relative))")

            let missing = pk5MaterializeFailure([attachment], agent + "/gone")
            #expect(missing == .writeFailed(HostWriteTexts.attachmentWorkingFolderMissing), "\(String(describing: missing))")
        }
    }

    // MARK: K1-10: the destination is cut at the byte

    /// `copy_artifact` with the destination `a/<U+0301>b` (a combining mark right after the slash): the kernel sees the
    /// folder `a` and the file `<U+0301>b`, and the copy is cut at the byte 0x2F the same way: `a` is made and holds one
    /// file named by those bytes. (`split(separator: "/")` cuts at the `Character` "/", which `/<U+0301>` is not, kept the
    /// whole as one name and refused it.) Pin for the cut; it fails under the revert below.
    /// Revert (j-destination-bytes): ArtifactCopier.swift `prepare`: `HostPathBytes.components(relative)` back to
    /// `relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)`: the copy throws
    /// `.destinationEscapesWorktree`.
    @Test func aDestinationWithACombiningMarkAfterASlashIsSplitByBytes() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let worktree = try scratch.folder("agent/wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: scratch.path("source.txt")))
        let trust = pk5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let result = try ArtifactCopier.copy(
                source: scratch.path("source.txt"), destination: "a/\u{301}b", worktree: worktree)
            #expect(result.byteCount == 4)
            let folders = try FileManager.default.contentsOfDirectory(atPath: worktree)
            #expect(folders.count == 1 && folders.allSatisfy { HostPathBytes.same($0, "a") }, "\(folders)")
            let inside = try FileManager.default.contentsOfDirectory(atPath: worktree + "/a")
            #expect(inside.count == 1 && inside.allSatisfy { HostPathBytes.same($0, "\u{301}b") }, "\(inside)")
        }
    }

    // MARK: F-2 (H3-D200): the transfer probe

    /// `<root>/.gitattributes` is a FIFO (a writer blocked in `open`): the probe's LFS read answers "no LFS" without opening
    /// it, and the writer stays blocked. A plain `.gitattributes` with `filter=lfs` is true; one without it, a missing one
    /// and a one-byte-over-1-MiB one are false.
    /// Revert (j-transfer-fifo): TransferGit.swift `attributesUseLFS(rootPath:)` body replaced by `if let contents = try?
    /// String(contentsOfFile: attrs, encoding: .utf8) { return contents.contains("filter=lfs") }; return false`: the read
    /// opens the FIFO (released by the blocked writer) and `wasReleased` is true.
    @Test(.timeLimit(.minutes(1))) func theTransferProbeSkipsAFifoGitattributes() throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let fifoRoot = try scratch.folder("fifo")
        let plainRoot = try scratch.folder("plain")
        let otherRoot = try scratch.folder("other")
        let emptyRoot = try scratch.folder("empty")
        let bigRoot = try scratch.folder("big")
        #expect(mkfifo(fifoRoot + "/.gitattributes", 0o600) == 0)
        try Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8)
            .write(to: URL(fileURLWithPath: plainRoot + "/.gitattributes"))
        try Data("*.txt text\n".utf8).write(to: URL(fileURLWithPath: otherRoot + "/.gitattributes"))
        var oversized = Data("filter=lfs".utf8)
        oversized.append(Data(repeating: 0x20, count: (1 << 20) + 1 - oversized.count))
        try oversized.write(to: URL(fileURLWithPath: bigRoot + "/.gitattributes"))

        #expect(TransferGitProbe.attributesUseLFS(rootPath: plainRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: otherRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: emptyRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: bigRoot))

        let writer = PK5BlockedWriter(fifo: fifoRoot + "/.gitattributes")
        defer { writer.release() }
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: fifoRoot))
        #expect(!writer.wasReleased(), "the probe opened the pipe")
    }
}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func pk5Hex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func pk5Trust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The `MaterializeError` the call threw; nil when it returned; `.writeFailed("other: …")` for any other error.
private func pk5MaterializeFailure(
    _ attachments: [PendingAttachment], _ worktree: String
) -> AttachmentMaterializer.MaterializeError? {
    do {
        _ = try AttachmentMaterializer.materialize(attachments, intoWorktree: worktree)
        return nil
    } catch let error as AttachmentMaterializer.MaterializeError {
        return error
    } catch {
        return .writeFailed("other: \(error)")
    }
}

/// A writer blocked in `open(fifo, O_WRONLY)` on a background thread: anything that opens the FIFO for reading (even with
/// `O_NONBLOCK`) releases it. `wasReleased` asks whether it was (waits up to a second); `release` opens the FIFO for
/// reading itself, so the thread always ends.
private final class PK5BlockedWriter: @unchecked Sendable {
    private let fifo: String
    private let opened = DispatchSemaphore(value: 0)
    private let ended = DispatchSemaphore(value: 0)

    init(fifo: String) {
        self.fifo = fifo
        let started = DispatchSemaphore(value: 0)
        let opened = self.opened
        let ended = self.ended
        DispatchQueue.global().async {
            started.signal()
            let descriptor = open(fifo, O_WRONLY)
            if descriptor >= 0 {
                opened.signal()
                _ = close(descriptor)
            }
            ended.signal()
        }
        started.wait()
        // Lets the thread get inside `open`; a thread that has not got there yet can only make a reverted build pass,
        // never a good one fail.
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// True when the writer's `open` returned within `seconds` because something opened the FIFO for reading.
    func wasReleased(within seconds: Double = 1) -> Bool {
        opened.wait(timeout: .now() + seconds) == .success
    }

    /// Opens the FIFO for reading until the writer's thread has ended (bounded), then closes it.
    func release() {
        let reader = open(fifo, O_RDONLY | O_NONBLOCK)
        _ = ended.wait(timeout: .now() + 10)
        if reader >= 0 { _ = close(reader) }
    }
}

private struct PK5SetupFailure: Error {}

/// A scratch folder `nucleic-tests-6j5-<8 hex>` under `NSTemporaryDirectory()`: `root` its `realpath` (on macOS the
/// `/private/var/…` spelling). Removed by `cleanup`, only when its name is ours.
private struct PK5Scratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j5-" + pk5Hex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw PK5SetupFailure() }
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6j5-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
