import Foundation
import Testing

@testable import NucleicCore

/// The tar-backed session-storage compressor in isolation: round-trip fidelity, the
/// "directory wins over any archive beside it" invariant, and the degraded endings
/// (nothing to restore, double-compress) callers rely on being quiet no-ops.
@Suite("SessionStorageArchiver")
struct SessionStorageArchiverTests {
    /// A scratch `sessions/`-shaped root holding one populated session directory —
    /// a transcript plus a dotfile-bearing agent home, the shapes tar must preserve.
    private func makeSessionDir() throws -> (root: URL, dir: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-archiver-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("11111111-2222-3333-4444-555555555555", isDirectory: true)
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try "{\"header\":true}\n{\"seq\":1}\n".write(
            to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        try "{\"hasCompletedOnboarding\":true}".write(
            to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        return (root, dir)
    }

    @Test func compressThenUnpackRoundTripsContents() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)

        try SessionStorageArchiver.compress(sessionDir: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(FileManager.default.fileExists(atPath: archive.path))
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))

        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: archive.path))  // consumed by the restore
        #expect(try String(
            contentsOf: dir.appendingPathComponent("transcript.jsonl"), encoding: .utf8)
            == "{\"header\":true}\n{\"seq\":1}\n")
        #expect(try String(
            contentsOf: dir.appendingPathComponent("claude-home/.claude.json"), encoding: .utf8)
            == "{\"hasCompletedOnboarding\":true}")
    }

    @Test func directoryWinsOverAStaleArchive() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // An archive beside a live directory is an interrupted compress's leftover — the
        // directory is authoritative, so ensureUnpacked keeps it and clears the archive
        // (never letting stale bytes shadow newer writes).
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        try Data("stale".utf8).write(to: archive)
        #expect(!SessionStorageArchiver.isArchived(sessionDir: dir))
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func unpackWithNothingToRestoreReportsFalse() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: dir)
        // Neither a directory nor an archive: the same "transcript gone" state readers
        // already tolerate, reported rather than thrown.
        #expect(!SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
    }

    @Test func compressIsANoOpWhenAlreadyCompressed() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try SessionStorageArchiver.compress(sessionDir: dir)
        // A second pass over the same state (the sweep racing itself across passes)
        // observes the archive and settles without error or data movement.
        try SessionStorageArchiver.compress(sessionDir: dir)
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
        #expect(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("transcript.jsonl").path))
    }

    @Test func codexRuntimePrunePreservesNativeAndCanonicalTranscripts() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        let files = [
            ".codex/.tmp/bundle", ".codex/tmp/download", ".codex/computer-use/app",
            ".codex/plugins/.remote-plugin-install-staging/plugin",
            ".codex/plugins/.plugin-appserver/codex",
            ".codex/sessions/2026/native-thread.jsonl", ".codex/auth.json",
            ".codex/config.toml", ".codex/plugins/installed/plugin.json",
            "projects/cwd/backend-session.jsonl",
        ]
        for relativePath in files {
            let url = home.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }
        try Data("render".utf8).write(
            to: dir.appendingPathComponent("transcript.render-index.jsonl"))

        #expect(SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: dir))
        #expect(try SessionStorageArchiver.pruneHistoricCodexRuntime(sessionDir: dir))
        #expect(!SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: dir))

        for relativePath in SessionStorageArchiver.codexRuntimePrunePaths {
            #expect(!FileManager.default.fileExists(
                atPath: home.appendingPathComponent(".codex/\(relativePath)").path))
        }
        for relativePath in [
            ".codex/sessions/2026/native-thread.jsonl", ".codex/auth.json", ".codex/config.toml",
            ".codex/plugins/installed/plugin.json", "projects/cwd/backend-session.jsonl",
        ] {
            #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(relativePath).path))
        }
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.jsonl").path))
        #expect(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("transcript.render-index.jsonl").path))
    }

    @Test func historicPruneRewritesCompressedSessionAndKeepsItPacked() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        for relativePath in [
            ".codex/.tmp/bundle", ".codex/plugins/.plugin-appserver/codex",
            ".codex/sessions/2026/native-thread.jsonl", "projects/cwd/backend-session.jsonl",
        ] {
            let url = home.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }
        try SessionStorageArchiver.compress(sessionDir: dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        #expect(SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: dir))

        #expect(try SessionStorageArchiver.pruneHistoricCodexRuntime(sessionDir: dir))

        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        #expect(!SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: dir))
        let migratedArchive = try Data(contentsOf: archive)
        #expect(try SessionStorageArchiver.pruneHistoricCodexRuntime(sessionDir: dir) == false)
        #expect(try Data(contentsOf: archive) == migratedArchive)

        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
        #expect(!FileManager.default.fileExists(
            atPath: home.appendingPathComponent(".codex/.tmp").path))
        #expect(!FileManager.default.fileExists(
            atPath: home.appendingPathComponent(".codex/plugins/.plugin-appserver").path))
        #expect(FileManager.default.fileExists(
            atPath: home.appendingPathComponent(".codex/sessions/2026/native-thread.jsonl").path))
        #expect(FileManager.default.fileExists(
            atPath: home.appendingPathComponent("projects/cwd/backend-session.jsonl").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.jsonl").path))
    }

    @Test func codexRuntimePruneDoesNotFollowSymlinkedParents() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        let codex = home.appendingPathComponent(".codex", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside.appendingPathComponent(".plugin-appserver", isDirectory: true),
            withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent(".plugin-appserver/sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: codex.appendingPathComponent("plugins"), withDestinationURL: outside)

        SessionStorageArchiver.pruneCodexRuntime(sessionDir: dir)

        #expect(FileManager.default.fileExists(atPath: sentinel.path))
        #expect(FileManager.default.fileExists(atPath: codex.appendingPathComponent("plugins").path))
    }
}
