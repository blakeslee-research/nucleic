import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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

    @Test func compressThenUnpackRoundTripsContents() throws {
        let (root, dir) = try makeSessionDir()
        defer { removeScratchRoot(root) }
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

    // MARK: - Complete validation (D3)

    private func withMutations<R>(
        hook: SessionStorageArchiver.FaultHook? = nil, _ body: () throws -> R
    ) rethrows -> R {
        try SessionStorageArchiver.$mutationsOverride.withValue(true) {
            try SessionStorageArchiver.$faultHook.withValue(hook) { try body() }
        }
    }

    /// No archive, partial, verification tree or member list beside the session.
    private func expectNoArchiveArtifacts(_ root: URL, _ dir: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(names == [dir.lastPathComponent], "leftovers: \(names)")
    }

    @Test func aTarThatDropsAMemberFailsVerification() throws {
        let (root, dir) = try makeSessionDir()
        defer { removeScratchRoot(root) }
        let scripts = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-fake-tar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scripts) }
        // Passes everything through to the real tar, except that a create drops the transcript
        // from its member list — and still exits 0.
        let fakeTar = scripts.appendingPathComponent("tar")
        try """
        #!/bin/sh
        REAL=/usr/bin/tar; [ -x "$REAL" ] || REAL=/bin/tar
        case " $* " in
          *" -czf "*)
            prev=""; for a in "$@"; do [ "$prev" = "-T" ] && LIST="$a"; prev="$a"; done
            tr '\\000' '\\n' < "$LIST" | grep -v '/transcript.jsonl$' | tr '\\n' '\\000' > "$LIST.x"
            mv "$LIST.x" "$LIST" ;;
        esac
        exec "$REAL" "$@"

        """.write(to: fakeTar, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeTar.path)

        let error = #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try SessionStorageArchiver.$tarExecutableOverride.withValue(fakeTar) {
                try withMutations { try SessionStorageArchiver.compress(sessionDir: dir) }
            }
        }
        guard case .verificationMismatch(let detail)? = error else {
            Issue.record("expected verificationMismatch, got \(String(describing: error))")
            return
        }
        #expect(detail.contains("transcript.jsonl"))
        try expectNoArchiveArtifacts(root, dir)
    }

    @Test func aQuarantinedSessionIsLeftAloneByEveryAutomaticPass() throws {
        let (root, dir) = try makeSessionDir()
        defer { removeScratchRoot(root) }
        try writeFiles(excludedHomePaths, under: dir.appendingPathComponent("claude-home"))
        try packLegacyArchive(dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        let original = try Data(contentsOf: archive)
        try SessionStorageQuarantineIndex.add(
            SessionStorageQuarantineRecord(
                sessionID: dir.lastPathComponent, reason: "missingTranscript", detectedAt: Date()),
            sessionsRoot: root)

        try withMutations { () throws in
            #expect(try SessionStorageArchiver.slimArchive(sessionDir: dir) == false)
            #expect(try Data(contentsOf: archive) == original)
            // A read still unpacks it, but never consumes the archive.
            #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
            #expect(try Data(contentsOf: archive) == original)
            #expect(throws: SessionStorageArchiver.ArchiveError.self) {
                try SessionStorageArchiver.compress(sessionDir: dir)
            }
        }
        #expect(try Data(contentsOf: archive) == original)
    }

    // MARK: - DB-aware integrity scan

    private func session(
        _ id: String, root: URL, lastSeq: UInt64, project: String = "p", movedTo: String? = nil
    ) -> Session {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        return Session(
            id: SessionID(rawValue: id), projectID: ProjectID(rawValue: project), backend: .claudeCode,
            title: id, lastSeq: lastSeq,
            transcriptPath: root.appendingPathComponent("\(id)/transcript.jsonl").path,
            movedToDeviceID: movedTo, createdAt: t0, updatedAt: t0)
    }

    @Test func codexRuntimePruneDoesNotFollowSymlinkedParents() throws {
        let (root, dir) = try makeSessionDir()
        defer { removeScratchRoot(root) }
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
