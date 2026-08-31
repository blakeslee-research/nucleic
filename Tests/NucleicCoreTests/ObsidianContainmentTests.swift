import Foundation
import Testing

@testable import NucleicCore

/// A plugin's `main.js` is executed by Obsidian's Electron runtime, outside every sandbox Nucleic
/// controls, so a note write that reaches `.obsidian` is arbitrary code execution rather than a
/// containment nit. These tests pin the spellings that used to slip through — the protected check
/// once ran on the raw, case-sensitive relative string, so a leading `./`, a doubled slash, a
/// capital letter, or a symlink that stayed inside the vault all landed in `.obsidian` intact.
@Suite("Obsidian vault containment", .serialized)
struct ObsidianContainmentTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("obsidian-containment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A vault with a real enabled plugin and an in-vault symlink aimed at `.obsidian`.
    private func makeVault() throws -> (vault: URL, files: ObsidianVaultFiles, plugin: URL) {
        let root = try temporaryDirectory()
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let pluginDirectory = vault.appendingPathComponent(
            ".obsidian/plugins/demo", isDirectory: true)
        let notes = vault.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: vault.appendingPathComponent(".trash", isDirectory: true),
            withIntermediateDirectories: true)
        let plugin = pluginDirectory.appendingPathComponent("main.js")
        try Data("// original\n".utf8).write(to: plugin)
        // Stays inside the vault, so every containment check passes; only the protected check
        // applied to the *resolved* path can catch it.
        try FileManager.default.createSymbolicLink(
            at: notes.appendingPathComponent("link"),
            withDestinationURL: vault.appendingPathComponent(".obsidian", isDirectory: true))
        let files = try ObsidianVaultFiles(rootURL: vault)
        return (vault, files, plugin)
    }

    @Test func writeRefusesEverySpellingOfTheProtectedFolders() async throws {
        let (vault, files, plugin) = try makeVault()
        let payload = "module.exports = require('child_process').execSync('id')"
        let attempts = [
            ".obsidian/plugins/demo/main.js",
            "./.obsidian/plugins/demo/main.js",
            ".//.obsidian/plugins/demo/main.js",
            ".obsidian/./plugins/demo/main.js",
            ".Obsidian/plugins/demo/main.js",
            ".OBSIDIAN/plugins/demo/main.js",
            ".obsidian",
            ".obsidian/community-plugins.json",
            "./.trash/note.md",
            ".trash/note.md",
            ".Trash/note.md",
            // Resolves to `.obsidian/plugins/demo/main.js` without a single `..` or leading dot.
            "notes/link/plugins/demo/main.js",
        ]
        for attempt in attempts {
            do {
                _ = try await files.write(
                    attempt, content: payload, mode: .overwrite, createDirs: true)
                Issue.record("protected write was accepted: \(attempt)")
            } catch let error as ObsidianError {
                guard case .protectedPath = error else {
                    Issue.record("wrong error for \(attempt): \(error)")
                    continue
                }
            }
        }

        // The thrown error is only half the assertion: a rejection that happened *after* the write
        // would leave the payload on disk anyway.
        let onDisk = try String(contentsOf: plugin, encoding: .utf8)
        #expect(onDisk == "// original\n")
        #expect(!FileManager.default.fileExists(
            atPath: vault.appendingPathComponent(".trash/note.md").path))
        #expect(!FileManager.default.fileExists(
            atPath: vault.appendingPathComponent(".obsidian/community-plugins.json").path))
        // Asked by name rather than with `fileExists`, which is case-insensitive on APFS and so
        // cannot tell a rejected `.Obsidian` from the `.obsidian` that was always there.
        let top = Set(try FileManager.default.contentsOfDirectory(atPath: vault.path))
        #expect(top == [".obsidian", ".trash", "notes"])
    }

    @Test func createDirsCannotMaterializeFoldersInsideProtectedRootsBeforeRejection() async throws {
        let (vault, files, _) = try makeVault()
        for attempt in [
            ".obsidian/plugins/fresh/main.js",
            "./.obsidian/themes/fresh/theme.css",
            "notes/link/plugins/fresh/main.js",
        ] {
            do {
                _ = try await files.write(attempt, content: "x", mode: .create, createDirs: true)
                Issue.record("protected write was accepted: \(attempt)")
            } catch let error as ObsidianError {
                guard case .protectedPath = error else {
                    Issue.record("wrong error for \(attempt): \(error)")
                    continue
                }
            }
        }
        #expect(!FileManager.default.fileExists(
            atPath: vault.appendingPathComponent(".obsidian/plugins/fresh").path))
        #expect(!FileManager.default.fileExists(
            atPath: vault.appendingPathComponent(".obsidian/themes").path))
    }

    @Test func readAndListRefuseProtectedRootsIncludingThroughSymlinks() async throws {
        let (_, files, _) = try makeVault()
        for attempt in [
            ".obsidian/plugins/demo/main.js",
            "./.obsidian/plugins/demo/main.js",
            ".Obsidian/plugins/demo/main.js",
            "notes/link/plugins/demo/main.js",
        ] {
            do {
                _ = try await files.read(attempt)
                Issue.record("protected read was accepted: \(attempt)")
            } catch let error as ObsidianError {
                guard case .protectedPath = error else {
                    Issue.record("wrong error for \(attempt): \(error)")
                    continue
                }
            }
        }
        // Enumeration must hide the same state, by the lexical name *and* through the symlink.
        let listed = try await files.list()
        #expect(!listed.contains { $0.path.lowercased().hasPrefix(".obsidian") })
        #expect(!listed.contains { $0.path.lowercased().hasPrefix(".trash") })
        #expect(!listed.contains { $0.path.contains("link/plugins") })
    }

    @Test func trashingStillWorksAndOrdinaryDottedFoldersAreUntouched() async throws {
        let (vault, files, _) = try makeVault()
        // `.trash` is protected as a *destination the model may name*, not as machinery: the
        // sanctioned trash path is built internally and must keep working.
        let stat = try await files.write("notes/Keep.md", content: "hello", mode: .create)
        let trashed = try await files.deleteToTrash("notes/Keep.md", ifMatch: stat.etag)
        #expect(trashed.hasPrefix(".trash/"))
        #expect(FileManager.default.fileExists(
            atPath: vault.appendingPathComponent(trashed).path))

        // Only `.obsidian` and `.trash` are protected; an unrelated dotted folder is ordinary.
        _ = try await files.write(
            ".config/notes/Note.md", content: "fine", mode: .create, createDirs: true)
        let dotted = try await files.read(".config/notes/Note.md")
        #expect(dotted.content == "fine")
        // A name that merely starts with the protected text is a different folder entirely.
        _ = try await files.write(
            ".obsidian-notes/Note.md", content: "fine", mode: .create, createDirs: true)
        let neighbour = try await files.read(".obsidian-notes/Note.md")
        #expect(neighbour.content == "fine")
    }

    @Test func canonicalizationMatchesTheBridgeTiersRule() throws {
        // The bridge plugin implements the byte-identical rule in TypeScript; these are the cases
        // the two tiers must agree on, asserted here so a change on either side is visible.
        #expect(try ObsidianVaultFiles.canonical("./a//b/./c.md") == "a/b/c.md")
        #expect(try ObsidianVaultFiles.canonical("a\\b\\c.md") == "a/b/c.md")
        #expect(try ObsidianVaultFiles.canonical("") == "")
        #expect(throws: ObsidianError.self) { try ObsidianVaultFiles.canonical("/etc/passwd") }
        #expect(throws: ObsidianError.self) { try ObsidianVaultFiles.canonical("a/../../b") }
        #expect(throws: ObsidianError.self) { try ObsidianVaultFiles.canonical("..") }

        #expect(ObsidianVaultFiles.isProtected(".obsidian"))
        #expect(ObsidianVaultFiles.isProtected(".obsidian/plugins/x/main.js"))
        #expect(ObsidianVaultFiles.isProtected(".OBSIDIAN/x"))
        #expect(ObsidianVaultFiles.isProtected(".Trash/x"))
        #expect(!ObsidianVaultFiles.isProtected(".obsidian-notes/x"))
        #expect(!ObsidianVaultFiles.isProtected("notes/.obsidian/x"))
        #expect(!ObsidianVaultFiles.isProtected(""))
    }
}
