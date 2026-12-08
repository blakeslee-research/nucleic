import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

// Compress and extract as one storage transaction (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md D1,
// D2). The invariant under test: every state a crash, a kill or a failed syscall can leave holds
// exactly one authoritative complete copy of the session; reconcile settles it without deleting
// anything else; and a second reconcile changes nothing.
//
// Every test pins the archive-mutation switch with `SessionStorageArchiver.$mutationsOverride`
// and installs its fault hook with `$faultHook` (both task-local), so concurrently running suites
// neither see the hook nor flip the switch under each other.

private typealias Archiver = SessionStorageArchiver
private typealias Manifest = SessionStorageArchiver.MemberManifest

private let mainID = "AAAAAAAA-1111-2222-3333-444444444444"
private let siblingID = "BBBBBBBB-1111-2222-3333-444444444444"

/// Thread-safe accumulator for hook observations.
private final class Recorder<Item>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    func append(_ item: Item) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    var all: [Item] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private func withTransaction<R>(
    mutations: Bool = true, hook: Archiver.FaultHook? = nil, _ body: () throws -> R
) rethrows -> R {
    try Archiver.$mutationsOverride.withValue(mutations) {
        try Archiver.$faultHook.withValue(hook) { try body() }
    }
}

private func systemTool(_ candidates: [String]) -> String {
    candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
}

private func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Archiver.ArchiveError.tarFailed(status: process.terminationStatus, stderr: "\(tool) \(arguments)")
    }
}

private let tarPath = systemTool(["/usr/bin/tar", "/bin/tar"])
private let cpPath = systemTool(["/bin/cp", "/usr/bin/cp"])

private func scratchDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("nucleic-txn-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

/// Incompressible bytes (so archive sizes track the input).
private func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var words = [UInt64](repeating: 0, count: (count + 7) / 8)
    for index in words.indices { words[index] = generator.next() }
    return words.withUnsafeBytes { Data($0.prefix(count)) }
}

/// A `sessions/` root holding the session under test, an unrelated sibling session, and an
/// unrelated file — the last two must survive every reconcile untouched.
private struct Fixture {
    let base: URL
    var root: URL { base.appendingPathComponent("sessions", isDirectory: true) }
    var dir: URL { root.appendingPathComponent(mainID, isDirectory: true) }
    var archive: URL { Archiver.archiveURL(forSessionDir: dir) }
    var sibling: URL { root.appendingPathComponent(siblingID, isDirectory: true) }
    var notes: URL { root.appendingPathComponent("notes.txt") }

    func cleanup() { Archiver.removeCopy(base) }
}

private func makeFixture(
    root base: URL? = nil, prunable: Bool = false, excluded: Bool = true, bulk: Int = 0
) throws -> Fixture {
    let fixture = Fixture(base: try base ?? scratchDirectory("fixture"))
    let dir = fixture.dir
    let home = dir.appendingPathComponent("claude-home", isDirectory: true)
    try write("{\"header\":true}\n{\"seq\":1}\n{\"seq\":2}\n", to: dir.appendingPathComponent("transcript.jsonl"))
    try write("render", to: dir.appendingPathComponent("transcript.render-index.jsonl"))
    try write("{\"hasCompletedOnboarding\":true}", to: home.appendingPathComponent(".claude.json"))
    try write("native", to: home.appendingPathComponent("projects/cwd/backend.jsonl"))
    try write("{}", to: home.appendingPathComponent("settings.json"))
    try FileManager.default.createDirectory(
        at: home.appendingPathComponent("empty", isDirectory: true), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: home.appendingPathComponent("link").path, withDestinationPath: "projects/cwd/backend.jsonl")
    if excluded {
        try write("cache", to: home.appendingPathComponent(".cache/pip/blob"))
        try write("debug", to: home.appendingPathComponent("debug/latest.txt"))
    }
    if prunable {
        try write("tmp", to: home.appendingPathComponent(".codex/.tmp/bundle"))
        try write("srv", to: home.appendingPathComponent(".codex/plugins/.plugin-appserver/codex"))
        try write("thread", to: home.appendingPathComponent(".codex/sessions/2026/native.jsonl"))
    }
    if bulk > 0 { try randomData(bulk).write(to: home.appendingPathComponent("bulk.bin")) }
    try write("{\"header\":true}\n", to: fixture.sibling.appendingPathComponent("transcript.jsonl"))
    try write("unrelated", to: fixture.notes)
    return fixture
}

/// Pack the directory the way builds before archive exclusions did (a plain recursive tar) and
/// remove it, leaving only the archive.
private func packLegacy(_ fixture: Fixture) throws {
    try run(tarPath, ["-czf", fixture.archive.path, "-C", fixture.root.path, mainID])
    try FileManager.default.removeItem(at: fixture.dir)
}

/// What the archive (or directory) holds minus the regenerable members archives never keep.
private func kept(_ manifest: Manifest) -> Manifest {
    Manifest(members: manifest.members.filter {
        !Archiver.isExcludedArchiveMember($0.key, sessionName: mainID)
    })
}

/// The kept content of the one authoritative copy under `root`, or nil when there is not exactly
/// one (both or neither).
private func authoritativeKept(_ root: URL) throws -> Manifest? {
    let dir = root.appendingPathComponent(mainID, isDirectory: true)
    let archive = Archiver.archiveURL(forSessionDir: dir)
    let fm = FileManager.default
    let hasDir = fm.fileExists(atPath: dir.path)
    guard hasDir != fm.fileExists(atPath: archive.path) else { return nil }
    if hasDir { return kept(try Archiver.archiveMemberList(of: dir, applyingExclusions: false)) }
    let scratch = try scratchDirectory("extract")
    defer { Archiver.removeCopy(scratch) }
    return kept(try Archiver.manifestOfArchive(
        archive, verifyRoot: scratch.appendingPathComponent("x"), sessionName: mainID))
}

private func fingerprint(_ url: URL) throws -> Manifest {
    try Archiver.archiveMemberList(of: url, applyingExclusions: false)
}

/// Copy the whole sessions root as a crash would leave it.
private func snapshot(_ root: URL) throws -> URL {
    let base = try scratchDirectory("snapshot")
    let copy = base.appendingPathComponent("sessions", isDirectory: true)
    try run(cpPath, ["-a", root.path, copy.path])
    return copy
}

private func entries(_ root: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
}

private struct Bystanders: Equatable {
    let sibling: Manifest
    let notes: Data

    init(_ root: URL) throws {
        sibling = try fingerprint(root.appendingPathComponent(siblingID, isDirectory: true))
        notes = try Data(contentsOf: root.appendingPathComponent("notes.txt"))
    }
}

/// Reconcile `root` alone and require the invariant: exactly one authoritative copy holding
/// `expected`, no transient or quarantined leftovers, the bystanders untouched, and a second
/// reconcile that changes nothing.
private func expectSettled(
    _ root: URL, expected: Manifest, bystanders: Bystanders, _ label: String,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let dir = root.appendingPathComponent(mainID, isDirectory: true)
    let first = withTransaction { Archiver.reconcile(sessionDir: dir) }
    #expect(first.failures.isEmpty, "\(label): \(first.failures)", sourceLocation: sourceLocation)
    #expect(first.quarantined.isEmpty, "\(label): quarantined \(first.quarantined)", sourceLocation: sourceLocation)
    #expect(first.state == .directoryOnly || first.state == .archiveOnly,
            "\(label): \(first.state)", sourceLocation: sourceLocation)
    let left = entries(root).subtracting([mainID, "\(mainID).tar.gz", siblingID, "notes.txt"])
    #expect(left.isEmpty, "\(label): leftovers \(left.sorted())", sourceLocation: sourceLocation)
    #expect(try authoritativeKept(root) == expected, "\(label): content", sourceLocation: sourceLocation)
    #expect(try Bystanders(root) == bystanders, "\(label): bystanders", sourceLocation: sourceLocation)

    let settled = try fingerprint(root)
    let second = withTransaction { Archiver.reconcile(sessionDir: dir) }
    #expect(second.isClean, "\(label): second reconcile \(second)", sourceLocation: sourceLocation)
    #expect(try fingerprint(root) == settled, "\(label): second reconcile changed the tree",
            sourceLocation: sourceLocation)
}

/// The fault points a crash matrix snapshots at (the per-entry walk and tar's pid are seams for
/// other tests, not transaction states).
private func isMatrixPoint(_ point: Archiver.FaultPoint) -> Bool {
    switch point {
    case .walkEntry, .tarStarted: return false
    default: return true
    }
}

/// The four transactions, each from its own starting state.
private enum Operation: String, CaseIterable, CustomStringConvertible {
    case compress, unpack, prune, slim

    var description: String { rawValue }

    func prepare() throws -> Fixture {
        switch self {
        case .compress:
            return try makeFixture()
        case .unpack:
            let fixture = try makeFixture()
            try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
            return fixture
        case .prune:
            let fixture = try makeFixture(prunable: true)
            try packLegacy(fixture)
            return fixture
        case .slim:
            let fixture = try makeFixture()
            try packLegacy(fixture)
            return fixture
        }
    }

    func perform(_ fixture: Fixture) throws {
        switch self {
        case .compress:
            try Archiver.compress(sessionDir: fixture.dir, requiredMembers: ["transcript.jsonl"])
        case .unpack:
            _ = Archiver.ensureUnpacked(sessionDir: fixture.dir)
        case .prune:
            _ = try Archiver.pruneHistoricCodexRuntime(sessionDir: fixture.dir)
        case .slim:
            _ = try Archiver.slimArchive(sessionDir: fixture.dir, requiredMembers: ["transcript.jsonl"])
        }
    }
}

@Suite("Session storage transaction — crash matrix")
struct SessionStorageCrashMatrixTests {
    @Test(arguments: Operation.allCases)
    fileprivate func everyCrashPointReconcilesToOneCompleteCopy(_ operation: Operation) throws {
        let fixture = try operation.prepare()
        defer { fixture.cleanup() }
        let expected = try #require(try authoritativeKept(fixture.root))
        let bystanders = try Bystanders(fixture.root)
        let snapshots = Recorder<(String, URL)>()
        let hook: Archiver.FaultHook = { point in
            guard isMatrixPoint(point) else { return }
            snapshots.append((point.description, try snapshot(fixture.root)))
        }
        try withTransaction(hook: hook) { try operation.perform(fixture) }

        let points = snapshots.all.map(\.0)
        switch operation {
        case .compress:
            for point in ["afterMemberWalk", "afterPartialWrite", "afterVerify", "afterPublishArchive",
                          "afterRetireRename", "deletingEntry(0)"]
            { #expect(points.contains(point), "\(operation) never reached \(point)") }
            #expect(Archiver.isArchived(sessionDir: fixture.dir))
        case .unpack:
            for point in ["afterStageExtract", "afterStagedValidate", "afterPublishDir", "beforeConsumeArchive"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(FileManager.default.fileExists(atPath: fixture.dir.path))
            #expect(!FileManager.default.fileExists(atPath: fixture.archive.path))
        case .prune:
            for point in ["afterPublishDir", "afterPartialWrite", "afterPublishArchive", "afterRetireRename"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(!Archiver.containsPrunableCodexRuntime(sessionDir: fixture.dir))
        case .slim:
            for point in ["afterStagedValidate", "afterPartialWrite", "afterVerify", "afterPublishArchive"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(!Archiver.containsSlimmableContent(sessionDir: fixture.dir))
        }

        try expectSettled(fixture.root, expected: expected, bystanders: bystanders, "\(operation) finished")
        for (label, copy) in snapshots.all {
            defer { Archiver.removeCopy(copy.deletingLastPathComponent()) }
            try expectSettled(copy, expected: expected, bystanders: bystanders, "\(operation) crash at \(label)")
        }
    }

}

@Suite("Session storage transaction — error matrix")
struct SessionStorageErrorMatrixTests {
    private static let codes: [(String, Int32)] = [
        ("ENOSPC", ENOSPC), ("EBUSY", EBUSY), ("EIO", EIO), ("EACCES", EACCES),
    ]

}

@Suite("Session storage transaction — legacy and leftover states")
struct SessionStorageLegacyStateTests {
    private func quarantineDirectories(_ root: URL) -> [URL] {
        entries(root).filter { $0.hasPrefix(".\(mainID).quarantine-") }.sorted()
            .map { root.appendingPathComponent($0, isDirectory: true) }
    }

    /// D1's old ending: the archive was published, the recursive delete died midway.
    @Test func partialDirectoryBesideACompleteArchiveIsQuarantinedNotDeleted() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        let archived = try Data(contentsOf: fixture.archive)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path])
        try FileManager.default.removeItem(at: fixture.dir.appendingPathComponent("transcript.jsonl"))

        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.quarantineDirInsideArchive])
        #expect(report.state == .archiveOnly)
        #expect(try Data(contentsOf: fixture.archive) == archived)
        let quarantine = try #require(quarantineDirectories(fixture.root).first)
        #expect(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent("\(mainID)/claude-home/.claude.json").path))
        #expect(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent("reason.json").path))
        #expect(Archiver.isQuarantined(Archiver.TransactionNames(sessionDir: fixture.dir)))
        #expect(withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }.isClean)
    }

}

