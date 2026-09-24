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

    /// Pack `dir` the way builds before `archiveHomeExclusions` did — a plain recursive tar of
    /// the whole directory — and remove the directory, leaving only the archive.
    private func packLegacyArchive(_ dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = [
            "-czf", SessionStorageArchiver.archiveURL(forSessionDir: dir).path,
            "-C", dir.deletingLastPathComponent().path, dir.lastPathComponent,
        ]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        try FileManager.default.removeItem(at: dir)
    }

    /// Write `relativePath`'s own name as its contents under `base`, creating parents.
    private func writeFiles(_ relativePaths: [String], under base: URL) throws {
        for relativePath in relativePaths {
            let url = base.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }
    }

    /// Paths under `claude-home` every archive must drop (a sample of each exclusion family).
    private let excludedHomePaths = [
        "plugins/marketplaces/official/plugin.json", "plugins/cache/official/big.bin",
        "file-history/abc/1.txt", "debug/latest.txt", "paste-cache/p.txt",
        "shell-snapshots/snap.sh", ".rustup/toolchains/stable/bin/rustc",
        ".cargo/registry/index/crate", ".cargo/git/db/repo", ".cache/pip/wheel",
        ".npm/_cacache/blob", ".local/lib/python3/site.py", ".local/share/pnpm/store/blob",
        ".codex/plugins/installed/plugin.json", ".codex/cache/models.json", ".codex/.tmp/bundle",
        "work/app/node_modules/left-pad/index.js",
    ]

    /// Resume state and user config every archive must keep.
    private let keptHomePaths = [
        "projects/cwd/backend-session.jsonl", ".codex/sessions/2026/native-thread.jsonl",
        ".codex/auth.json", ".codex/config.toml", "plugins/installed_plugins.json",
        "settings.json", ".cargo/config.toml", ".local/bin/tool", "work/app/package.json",
    ]

    @Test func compressOmitsRegenerablePathsAndKeepsResumeState() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        try writeFiles(excludedHomePaths + keptHomePaths, under: home)
        try writeFiles(["transcript.render-index.jsonl"], under: dir)

        try SessionStorageArchiver.compress(sessionDir: dir)
        #expect(!SessionStorageArchiver.containsSlimmableContent(sessionDir: dir))
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))

        for relativePath in excludedHomePaths {
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(relativePath).path),
                    "\(relativePath) should be excluded")
        }
        for relativePath in keptHomePaths {
            #expect(try String(contentsOf: home.appendingPathComponent(relativePath), encoding: .utf8)
                    == relativePath)
        }
        #expect(try String(contentsOf: dir.appendingPathComponent("transcript.jsonl"), encoding: .utf8)
                == "{\"header\":true}\n{\"seq\":1}\n")
        #expect(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("transcript.render-index.jsonl").path))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude.json").path))
    }

    @Test func slimArchiveShrinksLegacyArchivePreservingEverythingElse() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        try writeFiles(excludedHomePaths + keptHomePaths, under: home)
        // A payload big enough that shedding it visibly shrinks the archive even after gzip.
        var noise = Data(count: 512 * 1024)
        for index in noise.indices { noise[index] = UInt8.random(in: 0...255) }
        try noise.write(to: home.appendingPathComponent("plugins/cache/official/big.bin"))
        // An executable bit and an old mtime, to prove metadata survives the rewrite.
        let tool = home.appendingPathComponent(".local/bin/tool")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: tool.path)
        // Snapshot every kept file's bytes before packing.
        var expected: [String: Data] = [:]
        for relativePath in keptHomePaths + [".claude.json"] {
            expected["claude-home/" + relativePath] =
                try Data(contentsOf: home.appendingPathComponent(relativePath))
        }
        expected["transcript.jsonl"] = try Data(contentsOf: dir.appendingPathComponent("transcript.jsonl"))
        try packLegacyArchive(dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        let legacySize = try #require(
            try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int)

        #expect(SessionStorageArchiver.containsSlimmableContent(sessionDir: dir))
        #expect(try SessionStorageArchiver.slimArchive(sessionDir: dir))
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        let slimSize = try #require(
            try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int)
        #expect(slimSize < legacySize / 2)
        // No staging, partial, or member-list leftovers beside the archive.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path)
                == [archive.lastPathComponent])

        // Idempotent: a second pass finds nothing to drop and leaves the bytes untouched.
        let slimBytes = try Data(contentsOf: archive)
        #expect(!SessionStorageArchiver.containsSlimmableContent(sessionDir: dir))
        #expect(try SessionStorageArchiver.slimArchive(sessionDir: dir) == false)
        #expect(try Data(contentsOf: archive) == slimBytes)

        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
        for (relativePath, bytes) in expected {
            #expect(try Data(contentsOf: dir.appendingPathComponent(relativePath)) == bytes)
        }
        for relativePath in excludedHomePaths {
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(relativePath).path))
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: tool.path)
        #expect((attributes[.posixPermissions] as? Int).map { $0 & 0o777 } == 0o755)
        #expect(attributes[.modificationDate] as? Date == mtime)
    }

    @Test func slimArchiveSkipsUnpackedAndUnreadableSessions() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFiles(["file-history/abc/1.txt"], under: dir.appendingPathComponent("claude-home"))
        // A live directory is never slimmed (only archives are rewritten).
        #expect(try SessionStorageArchiver.slimArchive(sessionDir: dir) == false)
        #expect(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("claude-home/file-history/abc/1.txt").path))

        // A corrupt archive is skipped and left exactly as found — never deleted.
        try FileManager.default.removeItem(at: dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        try Data("not a gzip stream".utf8).write(to: archive)
        #expect(!SessionStorageArchiver.containsSlimmableContent(sessionDir: dir))
        #expect(try SessionStorageArchiver.slimArchive(sessionDir: dir) == false)
        #expect(try Data(contentsOf: archive) == Data("not a gzip stream".utf8))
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
        // `compress` now drops these paths itself, so build the archive an older build wrote.
        try packLegacyArchive(dir)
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
