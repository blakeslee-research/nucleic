// Round 6i, part K, writer K-W3 (`h3-6i-partk-plan.md` section 5 "K-W4", as moved to K-W3 by the main plan's section 6;
// report `.orchestra-notes/h3-6i-partk-w3.md`): the composer's attachments (finding K-6) and the Obsidian vault's
// direct-file tier (finding K-8). The trunk-summary tests of the plan's list belong to writer 6i-W2 and are not here.
// Every test works in a throwaway scratch folder named `nucleic-tests-6ik3-<8 hex>` under `NSTemporaryDirectory()`
// (resolved with `realpath`, removed in `defer`), with an injected trust snapshot whose only agent-writable root is a folder
// of the scratch; never the real home, the real data root, the real control base or a real Obsidian vault (the suite also
// carries `.hostGitTestTrust`, which installs the process guards). The proof of each test is an error value or the entries
// of a folder, never the elapsed time. Each test names the one edit that makes it fail, or says "Pin".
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

@Suite("Round 6i (part K, K-W3): attachments and the vault's direct tier", .serialized, .hostGitTestTrust)
struct HostWritesRoundSixIKTests {
    // MARK: Attachments (K-6)

    /// `W/.nucleic` is a link an agent made to an outside folder O: `materialize` throws `.folderNotPlain` (M62 is its
    /// description) and O stays empty. Then `W/.nucleic` is a real folder and `W/.nucleic/attachments` the link: the same.
    /// Revert (k-attach): ComposerAttachment.swift `AttachmentMaterializer.materialize`: the `#else` body replaced by the
    /// path-based body (`createDirectory(at:withIntermediateDirectories:)` and `data.write(to:options: .atomic)` by path):
    /// nothing throws and the file lands in O.
    @Test func attachmentsNeverFollowALinkedNucleicFolder() throws {
        let scratch = try HWScratch()
        defer { scratch.cleanup() }
        let work = try scratch.folder("work")
        let outside = try scratch.folder("outside")
        let trust = hwTrust([work])
        try HostGitTrust.$override.withValue(trust) {
            try FileManager.default.createSymbolicLink(atPath: work + "/.nucleic", withDestinationPath: outside)
            let first = hwMaterializeFailure([PendingAttachment(filename: "a.png", data: Data("one".utf8))], work)
            #expect(first == .folderNotPlain, "\(String(describing: first))")
            #expect(first?.errorDescription == HostWriteTexts.attachmentFolderNotPlain)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "written through .nucleic")

            try FileManager.default.removeItem(atPath: work + "/.nucleic")
            try FileManager.default.createDirectory(atPath: work + "/.nucleic", withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                atPath: work + "/.nucleic/attachments", withDestinationPath: outside)
            let second = hwMaterializeFailure([PendingAttachment(filename: "b.png", data: Data("two".utf8))], work)
            #expect(second == .folderNotPlain, "\(String(describing: second))")
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "written through attachments")
            #expect(hwKind(work + "/.nucleic/attachments") == S_IFLNK, "the link was replaced")
        }
    }

    /// Real (or missing, then made) folders: two attachments land as `.nucleic/attachments/<8 hex>-<sanitized name>` in the
    /// order given, with their exact bytes and mode 0644; a name with a path in it keeps its last component; a second call
    /// into the existing folders adds files without touching the first; no attachments make no folders. Pin (the names and
    /// the returned paths are what `AttachmentMaterializer.split` and `displayName` read).
    @Test func attachmentsLandWithTheSameNames() throws {
        let scratch = try HWScratch()
        defer { scratch.cleanup() }
        let work = try scratch.folder("work")
        let trust = hwTrust([work])
        try HostGitTrust.$override.withValue(trust) {
            #expect(try AttachmentMaterializer.materialize([], intoWorktree: work).isEmpty)
            #expect(hwKind(work + "/.nucleic") == nil, "an empty call made folders")

            let bytesA = Data([0, 1, 2, 250, 251])
            let bytesB = Data("hello".utf8)
            let paths = try AttachmentMaterializer.materialize(
                [PendingAttachment(filename: "shot one.png", data: bytesA),
                 PendingAttachment(filename: "../../evil/notes.txt", data: bytesB)],
                intoWorktree: work)
            #expect(paths.count == 2)
            let expectedNames = ["shot_one.png", "notes.txt"]
            let expectedBytes = [bytesA, bytesB]
            for (index, path) in paths.enumerated() {
                #expect(path.hasPrefix(AttachmentMaterializer.directory + "/"), "\(path)")
                let stored = (path as NSString).lastPathComponent
                #expect(stored.count == 9 + expectedNames[index].count, "\(stored)")
                #expect(stored.prefix(8).allSatisfy { $0.isHexDigit }, "\(stored)")
                #expect(AttachmentMaterializer.displayName(forStoredPath: path) == expectedNames[index])
                #expect(try Data(contentsOf: URL(fileURLWithPath: work + "/" + path)) == expectedBytes[index])
                #expect(hwKind(work + "/" + path) == S_IFREG)
                #expect(hwPermissions(work + "/" + path) == 0o644)
            }
            #expect(hwKind(work + "/.nucleic") == S_IFDIR)
            #expect(hwKind(work + "/.nucleic/attachments") == S_IFDIR)

            let more = try AttachmentMaterializer.materialize(
                [PendingAttachment(filename: "later.txt", data: Data("later".utf8))], intoWorktree: work)
            #expect(more.count == 1)
            #expect(!paths.contains(more[0]))
            let entries = try FileManager.default.contentsOfDirectory(atPath: work + "/.nucleic/attachments")
            #expect(entries.count == 3, "\(entries)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: work).sorted() == [".nucleic"])
        }
    }

    // MARK: The vault's direct tier (K-8)

    /// A vault inside an agent-writable root R (here `R/vault`): every direct operation throws
    /// `.invalidVaultConfiguration(M64)` and nothing is written, moved or created. Also a vault whose folder is a LINK an
    /// agent made (`R/linked -> O`, O outside): the configured path is inside, so the tier refuses although the resolved
    /// folder O is not, and O is untouched.
    /// Revert (k-vault): ObsidianVaultFiles.swift `requireDirectAccess()`: the guard removed (an empty body): `read` returns
    /// the note, `write` creates the file (in `R/vault` and in O).
    @Test func aVaultInsideAnAgentFolderIsNotUsedDirectly() async throws {
        let scratch = try HWScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let vault = try scratch.folder("agent/vault")
        let outside = try scratch.folder("outside")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: vault + "/note.md"))
        try Data("outer".utf8).write(to: URL(fileURLWithPath: outside + "/x.md"))
        try FileManager.default.createSymbolicLink(atPath: agent + "/linked", withDestinationPath: outside)
        let refused = ObsidianError.invalidVaultConfiguration(HostWriteTexts.obsidianVaultInsideAgentFolder)
        let trust = hwTrust([agent])
        try await HostGitTrust.$override.withValue(trust) {
            for (label, root) in [("inside", vault), ("linked", agent + "/linked")] {
                let files = try ObsidianVaultFiles(rootURL: URL(fileURLWithPath: root, isDirectory: true))
                let list = await hwVaultFailure { try await files.list() }
                let read = await hwVaultFailure { try await files.read(label == "inside" ? "note.md" : "x.md") }
                let write = await hwVaultFailure {
                    try await files.write("new.md", content: "bad", mode: .create, createDirs: true)
                }
                let trash = await hwVaultFailure { try await files.deleteToTrash(label == "inside" ? "note.md" : "x.md") }
                let stat = await hwVaultFailure { try await files.stat(label == "inside" ? "note.md" : "x.md") }
                let search = await hwVaultFailure { try await files.search(query: "hello") }
                #expect(list == refused, "\(label) list \(String(describing: list))")
                #expect(read == refused, "\(label) read \(String(describing: read))")
                #expect(write == refused, "\(label) write \(String(describing: write))")
                #expect(trash == refused, "\(label) deleteToTrash \(String(describing: trash))")
                #expect(stat == refused, "\(label) stat \(String(describing: stat))")
                #expect(search == refused, "\(label) search \(String(describing: search))")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: vault).sorted() == ["note.md"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).sorted() == ["x.md"])
            #expect(try String(contentsOfFile: vault + "/note.md", encoding: .utf8) == "hello")
            #expect(try String(contentsOfFile: outside + "/x.md", encoding: .utf8) == "outer")
        }
    }

    /// A vault outside every agent-writable root is served as before: write, read, list, stat, search and delete-to-trash
    /// all work. Pin.
    @Test func aVaultOutsideIsUnchanged() async throws {
        let scratch = try HWScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let vault = try scratch.folder("exempt/vault")
        let trust = hwTrust([agent])
        try await HostGitTrust.$override.withValue(trust) {
            let files = try ObsidianVaultFiles(rootURL: URL(fileURLWithPath: vault, isDirectory: true))
            let written = try await files.write("Folder/Note.md", content: "hello", mode: .create, createDirs: true)
            #expect(written.etag == ObsidianContentHash.etag(Data("hello".utf8)))
            let read = try await files.read("Folder/Note.md")
            #expect(read.content == "hello")
            #expect(try await files.list().map(\.path).contains("Folder/Note.md"))
            #expect(try await files.stat("Folder/Note.md").etag == written.etag)
            #expect(try await files.search(query: "hello").map { $0.path } == ["Folder/Note.md"])
            let trashed = try await files.deleteToTrash("Folder/Note.md")
            #expect(trashed.hasPrefix(".trash/"), "\(trashed)")
            #expect(hwKind(vault + "/Folder/Note.md") == nil)
        }
    }
}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func hwHex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func hwTrust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The `MaterializeError` the call threw; nil when it returned; `.writeFailed("other: …")` for any other error.
private func hwMaterializeFailure(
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

/// The `ObsidianError` the call threw; nil when it returned; `.unsupported("other: …")` for any other error.
private func hwVaultFailure<T>(_ body: () async throws -> T) async -> ObsidianError? {
    do {
        _ = try await body()
        return nil
    } catch let error as ObsidianError {
        return error
    } catch {
        return .unsupported("other: \(error)")
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func hwKind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The permission bits of the entry at `path` (`lstat`), or nil.
private func hwPermissions(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

private struct HWSetupFailure: Error {}

/// A scratch folder `nucleic-tests-6ik3-<8 hex>` under `NSTemporaryDirectory()`: `root` its `realpath` (on macOS the
/// `/private/var/…` spelling). Removed by `cleanup`, only when its name is ours.
private struct HWScratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik3-" + hwHex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw HWSetupFailure() }
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    /// Makes the real folder `<root>/<name>` (parents too) and returns its path.
    func folder(_ name: String) throws -> String {
        let made = root + "/" + name
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6ik3-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
