import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode
import HydrangeaTransfer
import HydrangeaTestSupport

@testable import NucleicCore

// The containment for docs/INCIDENT_2026-10-23_CANARY_JETSAM.md D1-D3: with
// `nucleic.sessionStorage.archiveMutations` off (the default) nothing rewrites, consumes or
// replaces a session archive, and archived chats stay readable through staged extraction.
//
// Every test pins the switch through `SessionStorageSettings.withDefaults` (task-local) or the
// archiver's explicit `mutationsEnabled:` parameter rather than `UserDefaults.standard`, so a
// concurrently running suite that opts the process-wide setting on (the AppStore mutation tests
// do) can't flip it under these.

private func offDefaults() -> UserDefaults { EphemeralDefaults() }

private func onDefaults() -> UserDefaults {
    let defaults = EphemeralDefaults()
    defaults.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
    return defaults
}

private func runSystemTar(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(
        atPath: "/usr/bin/tar") ? "/usr/bin/tar" : "/bin/tar")
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw SessionStorageArchiver.ArchiveError.tarFailed(
            status: process.terminationStatus, stderr: "")
    }
}

/// Removes a scratch `sessions/` root and the private work directory the archiver keeps
/// beside it (the work directory is never removed by the archiver itself).
func removeScratchRoot(_ root: URL) {
    let work = SessionStorageWorkDirectory.url(forSessionsRoot: root)
    try? FileManager.default.removeItem(at: root)
    if let work { try? FileManager.default.removeItem(at: work) }
}

/// The archiver's own read path, with the settings switch out of the picture.
@Suite("Session storage containment — archiver reads")
struct SessionStorageContainmentArchiverTests {
    private struct Boom: Error {}

    /// A scratch `sessions/` root holding one packed session: transcript, a render sidecar and
    /// an agent home with a dotfile.
    private func makePackedSession() throws -> (root: URL, dir: URL, archive: URL, transcript: Data) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-containment-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("AAAAAAAA-2222-3333-4444-555555555555", isDirectory: true)
        let home = dir.appendingPathComponent("claude-home/projects/cwd", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let transcript = Data("{\"header\":true}\n{\"seq\":1}\n{\"seq\":2}\n".utf8)
        try transcript.write(to: dir.appendingPathComponent("transcript.jsonl"))
        try Data("render".utf8).write(to: dir.appendingPathComponent("transcript.render"))
        try Data("native".utf8).write(to: home.appendingPathComponent("backend.jsonl"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("claude-home/.claude.json"))
        // Packed by the unmodified mutation code: only the archive and the read path are under test.
        try SessionStorageArchiver.compress(sessionDir: dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        return (root, dir, archive, transcript)
    }

    private func stagingLeftovers(in root: URL) -> [String] {
        let inRoot = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(".") && ($0.hasSuffix(".read") || $0.hasSuffix(".restore")) }
        // Scratch and staging now live in the private work directory beside the root: whatever it
        // still holds after an operation is a leftover too.
        let inWork = SessionStorageWorkDirectory.url(forSessionsRoot: root).map {
            ((try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [])
                .map { ".work/" + $0 }
        } ?? []
        return inRoot + inWork
    }

    @Test func stagedReadExtractsWholeSessionAndLeavesArchiveByteIdentical() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        let seen = try SessionStorageArchiver.withStagedSession(sessionDir: fixture.dir) { staged in
            #expect(staged.deletingLastPathComponent().lastPathComponent
                == ".\(fixture.dir.lastPathComponent).read")
            #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
            return (
                try Data(contentsOf: staged.appendingPathComponent("transcript.jsonl")),
                try Data(contentsOf: staged.appendingPathComponent("claude-home/.claude.json")),
                try Data(contentsOf: staged.appendingPathComponent(
                    "claude-home/projects/cwd/backend.jsonl")))
        }
        #expect(seen.0 == fixture.transcript)
        #expect(seen.1 == Data("{}".utf8))
        #expect(seen.2 == Data("native".utf8))
        // Neither copy was touched: the canonical directory never appeared, the archive is the
        // same bytes, and the staging directory was cleaned up.
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)
    }

    @Test func crashMidExtractionLeavesTheArchiveIntactAndNoCanonicalDirectory() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        // Extract for real, then die before anything is validated or handed out — the shape of a
        // kill or ENOSPC between tar and the caller.
        let dying: SessionStorageArchiver.StagingExtractor = { archive, staging, members in
            try runSystemTar(["-xpzf", archive.path, "-C", staging.path] + members)
            throw Boom()
        }
        #expect(throws: Boom.self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, extract: dying
            ) { _ in () }
        }
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(stagingLeftovers(in: fixture.root).isEmpty)

        // The hydration restore survives the same crash: nothing appears, the archive stays,
        // and a later healthy attempt restores.
        let restored = SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false, extract: dying)
        #expect(!restored)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)

        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == fixture.transcript)
    }

}

/// The switch itself and its once-an-hour log line.
@Suite("Session storage containment — settings")
struct SessionStorageContainmentSettingsTests {
}

/// The two `AppStore` funnels, end to end.
@MainActor
@Suite("Session storage containment — AppStore", .serialized, .isolatedContainerSettings)
struct SessionStorageContainmentAppStoreTests {
    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }
}
