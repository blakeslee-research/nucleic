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
        // An archive beside a live directory may be stale: a read keeps the directory and deletes
        // nothing; the full reconcile (here at the start of compress) moves the unreadable archive
        // to quarantine — never deletes it — and the directory is then packed normally.
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        try Data("stale".utf8).write(to: archive)
        #expect(!SessionStorageArchiver.isArchived(sessionDir: dir))
        try SessionStorageArchiver.$mutationsOverride.withValue(true) { () throws in
            #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: dir))
            #expect(FileManager.default.fileExists(atPath: dir.path))
            #expect(try Data(contentsOf: archive) == Data("stale".utf8))

            // Compress refuses to start beside a copy reconcile could not prove redundant…
            #expect(throws: SessionStorageArchiver.ArchiveError.self) {
                try SessionStorageArchiver.compress(sessionDir: dir)
            }
        }
        let quarantine = try #require(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix(".\(dir.lastPathComponent).quarantine-") })
        #expect(try Data(contentsOf: root.appendingPathComponent(quarantine)
            .appendingPathComponent(archive.lastPathComponent)) == Data("stale".utf8))
        // …and the session is quarantined, so the directory stays where it is.
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: archive.path))
        #expect(SessionStorageQuarantineIndex.contains(
            sessionID: dir.lastPathComponent, sessionsRoot: root))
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

    @Test func anUnreadableEntryFailsTheWalkBeforeAnythingIsWritten() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFiles(["projects/cwd/backend-session.jsonl"], under: dir.appendingPathComponent("claude-home"))
        let before = try SessionStorageArchiver.archiveMemberList(of: dir)
        // The walk's error path, injected (an EACCES/EIO on one subdirectory).
        let hook: SessionStorageArchiver.FaultHook = { point in
            if case .walkEntry("claude-home/projects") = point {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
        }
        let error = #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try withMutations(hook: hook) { try SessionStorageArchiver.compress(sessionDir: dir) }
        }
        guard case .incompleteEnumeration(let detail)? = error else {
            Issue.record("expected incompleteEnumeration, got \(String(describing: error))")
            return
        }
        #expect(detail.contains("claude-home/projects"))
        try expectNoArchiveArtifacts(root, dir)
        #expect(try SessionStorageArchiver.archiveMemberList(of: dir) == before)
    }

    /// The same, for real, where permissions bind (not as root).
    @Test(.enabled(if: getuid() != 0))
    func aSubdirectoryWithoutPermissionFailsTheWalk() throws {
        let (root, dir) = try makeSessionDir()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: dir.appendingPathComponent("claude-home/locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        try writeFiles(["locked/secret.txt"], under: dir.appendingPathComponent("claude-home"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: dir.appendingPathComponent("claude-home/locked").path)
        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try withMutations { try SessionStorageArchiver.compress(sessionDir: dir) }
        }
        try expectNoArchiveArtifacts(root, dir)
    }

    @Test func aMemberRemovedBetweenTheWalkAndTarFailsTheCompress() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let doomed = dir.appendingPathComponent("claude-home/.claude.json")
        let hook: SessionStorageArchiver.FaultHook = { point in
            if point == .afterMemberWalk { try FileManager.default.removeItem(at: doomed) }
        }
        #expect(throws: (any Error).self) {
            try withMutations(hook: hook) { try SessionStorageArchiver.compress(sessionDir: dir) }
        }
        try expectNoArchiveArtifacts(root, dir)
        #expect(try String(contentsOf: dir.appendingPathComponent("transcript.jsonl"), encoding: .utf8)
            == "{\"header\":true}\n{\"seq\":1}\n")
    }

    @Test func aTarThatDropsAMemberFailsVerification() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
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

    @Test func compressRequiresTheTranscriptWhenTheSessionHasEvents() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("transcript.jsonl"))
        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try withMutations {
                try SessionStorageArchiver.compress(sessionDir: dir, requiredMembers: ["transcript.jsonl"])
            }
        }
        try expectNoArchiveArtifacts(root, dir)
    }

    /// The seven September archives: agent home only, no canonical transcript. A slim must not
    /// rewrite them, and the original stays byte-identical.
    @Test func slimOfAnArchiveMissingTheTranscriptKeepsTheOriginal() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFiles(excludedHomePaths, under: dir.appendingPathComponent("claude-home"))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("transcript.jsonl"))
        try packLegacyArchive(dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        let original = try Data(contentsOf: archive)
        #expect(SessionStorageArchiver.containsSlimmableContent(sessionDir: dir))

        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try withMutations {
                try SessionStorageArchiver.slimArchive(sessionDir: dir, requiredMembers: ["transcript.jsonl"])
            }
        }
        #expect(try Data(contentsOf: archive) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [archive.lastPathComponent])
    }

    @Test func aQuarantinedSessionIsLeftAloneByEveryAutomaticPass() throws {
        let (root, dir) = try makeSessionDir()
        defer { try? FileManager.default.removeItem(at: root) }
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

    @Test func integrityScanQuarantinesArchivesWithoutTheirTranscriptAndCachesListings() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-integrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func makeID(_ n: Int) -> String { String(format: "%08X-0000-4000-8000-%012X", n, n) }
        func pack(_ id: String, transcript: Bool) throws {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            try writeFiles(["claude-home/projects/cwd/native.jsonl", "claude-home/.claude.json"], under: dir)
            if transcript { try writeFiles(["transcript.jsonl"], under: dir) }
            try packLegacyArchive(dir)
        }

        // The seven: archived with claude-home only, while the DB counts 35-2,934 events.
        let lost = (1...7).map(makeID)
        let seqs: [UInt64] = [35, 120, 400, 812, 1_500, 2_200, 2_934]
        for id in lost { try pack(id, transcript: false) }
        let healthyArchived = makeID(8)
        try pack(healthyArchived, transcript: true)
        let healthyDir = makeID(9)
        try writeFiles(["\(healthyDir)/transcript.jsonl"], under: root)
        let neverStarted = makeID(10)  // last_seq 0: nothing to lose
        let scratch = makeID(11)  // an ephemeral chat
        let moved = makeID(12)  // moved to another Mac
        let orphan = makeID(13)  // a directory with no row
        try writeFiles(["\(orphan)/transcript.jsonl"], under: root)

        var sessions = zip(lost, seqs).map { session($0, root: root, lastSeq: $1) }
        sessions += [
            session(healthyArchived, root: root, lastSeq: 10),
            session(healthyDir, root: root, lastSeq: 3),
            session(neverStarted, root: root, lastSeq: 0),
            session(scratch, root: root, lastSeq: 5, project: "nucleic.ephemeral"),
            session(moved, root: root, lastSeq: 5, movedTo: "other-mac"),
        ]
        let candidates = SessionStorageIntegrityScanner.candidates(
            from: sessions, ephemeralProjectID: ProjectID(rawValue: "nucleic.ephemeral"))
        #expect(Set(candidates.map(\.id)) == Set(lost + [healthyArchived, healthyDir]))
        let knownIDs = Set(sessions.map(\.id.rawValue))

        let first = SessionStorageIntegrityScanner.run(
            roots: [root], candidates: candidates, knownIDs: knownIDs, scopes: [:], writable: true,
            now: Date())
        #expect(first.quarantined == Set(lost))
        #expect(first.newFindings.count == 7)
        #expect(first.listingsComputed == 8)
        #expect(first.orphans == [orphan])
        let records = SessionStorageQuarantineIndex.load(sessionsRoot: root)
        #expect(Set(records.keys) == Set(lost))
        let record = try #require(records[lost[6]])
        #expect(record.lastSeq == 2_934)
        #expect(record.reason.hasPrefix("missingTranscript"))
        #expect(record.members?.contains("\(lost[6])/claude-home/.claude.json") == true)
        #expect(record.archiveSHA256 == (try SessionStorageArchiver.sha256Hex(ofFileAtPath:
            SessionStorageArchiver.archiveURL(forSessionDir: root.appendingPathComponent(lost[6])).path)))
        #expect(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(SessionStorageIntegrityScanner.cacheName).path))

        // Second launch: the healthy archive's listing comes from the cache (no tar at all), and
        // the seven are already recorded.
        let failingTar = URL(fileURLWithPath: FileManager.default.isExecutableFile(
            atPath: "/usr/bin/false") ? "/usr/bin/false" : "/bin/false")
        let second = SessionStorageArchiver.$tarExecutableOverride.withValue(failingTar) {
            SessionStorageIntegrityScanner.run(
                roots: [root], candidates: candidates, knownIDs: knownIDs, scopes: [:],
                writable: true, now: Date())
        }
        #expect(second.quarantined == Set(lost))
        #expect(second.newFindings.isEmpty)
        #expect(second.listingsComputed == 0)
        #expect(second.cacheHits == 1)

        // A rewritten archive (new size/mtime/inode) is listed again.
        let healthyArchive = SessionStorageArchiver.archiveURL(
            forSessionDir: root.appendingPathComponent(healthyArchived))
        let bytes = try Data(contentsOf: healthyArchive)
        try FileManager.default.removeItem(at: healthyArchive)
        try bytes.write(to: healthyArchive)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: healthyArchive.path)
        let third = SessionStorageIntegrityScanner.run(
            roots: [root], candidates: candidates, knownIDs: knownIDs, scopes: [:], writable: true,
            now: Date())
        #expect(third.listingsComputed == 1)
        #expect(third.quarantined == Set(lost))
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
