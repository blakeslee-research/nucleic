import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

// The archiver's scratch entries live in a private work directory beside the sessions root
// (`SessionStorageWorkDirectory`), and every archive is judged from its listing BEFORE tar
// extracts anything. The sessions root is mounted read-write by a container that is assumed
// hostile: it can plant links, FIFOs and files at any name in the root and replace any archive.
//
// Every test pins the archive-mutation switch with `SessionStorageArchiver.$mutationsOverride`
// (task-local) or the explicit `mutationsEnabled:` parameter, and every wait is bounded.

private typealias Archiver = SessionStorageArchiver

private func systemTool(_ candidates: [String]) -> String {
    candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
}

private let tarPath = systemTool(["/usr/bin/tar", "/bin/tar"])
private let gzipPath = systemTool(["/usr/bin/gzip", "/bin/gzip"])

private func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Archiver.ArchiveError.tarFailed(status: process.terminationStatus, stderr: "\(tool)")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() {
        lock.lock()
        raised = true
        lock.unlock()
    }
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    func set(_ value: Value) {
        lock.lock()
        stored = value
        lock.unlock()
    }
    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// `<base>/sessions/` (the root a container would mount), `<base>/home/` (a sentinel standing in
/// for the user's home: nothing may ever appear in it), and the root's private work directory
/// `<base>/.sessions.nucleic-work/` (beside the root's resolved path; it stays once created).
private struct Fixture {
    let base: URL
    let id = UUID().uuidString

    var root: URL { base.appendingPathComponent("sessions", isDirectory: true) }
    var home: URL { base.appendingPathComponent("home", isDirectory: true) }
    var dir: URL { root.appendingPathComponent(id, isDirectory: true) }
    var archive: URL { Archiver.archiveURL(forSessionDir: dir) }
    var work: URL { SessionStorageWorkDirectory.url(forSessionsRoot: root)! }
    /// The work directory's own name beside the root (it is never removed once created).
    static let workName = ".sessions" + SessionStorageWorkDirectory.nameSuffix
    /// What is beside the root other than its work directory.
    var besideRoot: Set<String> { entries(base).subtracting([Fixture.workName]) }

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-scratch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func session(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }

    func cleanup() { Archiver.removeCopy(base) }
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func entries(_ url: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
}

/// Everything under `url`, recursively (empty when absent).
private func tree(_ url: URL) -> [String] {
    ((try? FileManager.default.subpathsOfDirectory(atPath: url.path)) ?? []).sorted()
}

private func isSymlink(_ url: URL) -> Bool {
    Archiver.memberKind(atPath: url.path) == .symlink
}

/// A session directory with the shapes tar must carry: a transcript, dotfiles, nesting, an empty
/// directory, a relative symlink, an executable, a name with a space, and a hard link.
private func populate(_ dir: URL) throws {
    let home = dir.appendingPathComponent("claude-home", isDirectory: true)
    try write("{\"header\":true}\n{\"seq\":1}\n", to: dir.appendingPathComponent("transcript.jsonl"))
    try write("render", to: dir.appendingPathComponent("transcript.render-index.jsonl"))
    try write("{\"hasCompletedOnboarding\":true}", to: home.appendingPathComponent(".claude.json"))
    try write("native", to: home.appendingPathComponent("projects/cwd/backend.jsonl"))
    try write("spaced", to: home.appendingPathComponent("work/a spaced file.txt"))
    try FileManager.default.createDirectory(
        at: home.appendingPathComponent("empty", isDirectory: true), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: home.appendingPathComponent("link").path, withDestinationPath: "projects/cwd/backend.jsonl")
    let tool = home.appendingPathComponent(".local/bin/tool")
    try write("#!/bin/sh\n", to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    let original = home.appendingPathComponent("work/shared.txt")
    try write("shared", to: original)
    #expect(link(original.path, home.appendingPathComponent("work/shared-hardlink.txt").path) == 0)
}

// MARK: - A hand-built tar stream (so hostile names are exactly what the test says)

private struct TarEntry {
    enum Kind: UInt8 {
        case file = 0x30  // "0"
        case hardLink = 0x31  // "1"
        case symlink = 0x32  // "2"
        case directory = 0x35  // "5"
    }

    var name: String
    var kind: Kind
    var link = ""
    var contents = Data()
}

/// ustar: a 512-byte header per entry, contents padded to 512, two zero blocks at the end. A name
/// longer than 100 bytes is split at a `/` into the 155-byte prefix field.
private func ustar(_ entries: [TarEntry]) -> Data {
    var out = Data()
    for entry in entries {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int, length: Int) {
            for (index, byte) in Array(text.utf8).prefix(length).enumerated() {
                header[offset + index] = byte
            }
        }
        func octal(_ value: Int, at offset: Int, length: Int) {
            let digits = String(value, radix: 8)
            put(String(repeating: "0", count: max(0, length - 1 - digits.count)) + digits,
                at: offset, length: length - 1)
        }
        var prefix = ""
        var name = entry.name
        if name.utf8.count > 100 {
            let bytes = Array(name.utf8)
            let cut = bytes.indices.first { index in
                bytes[index] == UInt8(ascii: "/") && bytes.count - index - 1 <= 100 && index <= 155
            }!
            prefix = String(decoding: bytes[..<cut], as: UTF8.self)
            name = String(decoding: bytes[(cut + 1)...], as: UTF8.self)
        }
        put(name, at: 0, length: 100)
        octal(entry.kind == .directory ? 0o755 : 0o644, at: 100, length: 8)
        octal(0, at: 108, length: 8)
        octal(0, at: 116, length: 8)
        octal(entry.kind == .file ? entry.contents.count : 0, at: 124, length: 12)
        octal(1_700_000_000, at: 136, length: 12)
        for index in 148..<156 { header[index] = 0x20 }
        header[156] = entry.kind.rawValue
        put(entry.link, at: 157, length: 100)
        put("ustar", at: 257, length: 6)
        put("00", at: 263, length: 2)
        put(prefix, at: 345, length: 155)
        let sum = header.reduce(0) { $0 + Int($1) }
        let digits = String(sum, radix: 8)
        put(String(repeating: "0", count: max(0, 6 - digits.count)) + digits, at: 148, length: 6)
        header[154] = 0
        header[155] = 0x20
        out.append(contentsOf: header)
        if entry.kind == .file {
            out.append(entry.contents)
            out.append(Data(count: (512 - entry.contents.count % 512) % 512))
        }
    }
    out.append(Data(count: 1024))
    return out
}

/// Write `entries` as a gzip tarball at `archive`.
private func writeArchive(_ entries: [TarEntry], to archive: URL, scratch: URL) throws {
    let plain = scratch.appendingPathComponent("stream-\(UUID().uuidString).tar")
    try ustar(entries).write(to: plain)
    try run(gzipPath, ["-n", "-f", plain.path])
    try FileManager.default.moveItem(at: URL(fileURLWithPath: plain.path + ".gz"), to: archive)
}

/// The legitimate part every hostile archive also carries.
private func legitimate(_ id: String) -> [TarEntry] {
    [
        TarEntry(name: id + "/", kind: .directory),
        TarEntry(name: id + "/transcript.jsonl", kind: .file, contents: Data("{\"header\":true}\n".utf8)),
    ]
}

@Suite("Session storage archiver — private scratch and pre-extraction judging")
struct SessionStorageArchiverScratchTests {

    /// Every restore path refuses `fixture.archive`, the seam extractor is never reached (the
    /// refusal is BEFORE extraction), and nothing appears in the sentinel home, in the root, beside
    /// the root, or in the work directory.
    private func expectEveryRestoreRefused(_ fixture: Fixture, _ label: String) throws {
        let archived = try? Data(contentsOf: fixture.archive)
        let rootBefore = entries(fixture.root)
        let reached = Flag()
        let seam: Archiver.StagingExtractor = { _, _, _ in reached.raise() }

        try Archiver.$mutationsOverride.withValue(false) { () throws in
            #expect(!Archiver.restoreForHydration(
                sessionDir: fixture.dir, mutationsEnabled: false, extract: seam), "\(label)")
            #expect(throws: Archiver.ArchiveError.self, "\(label)") {
                try Archiver.withStagedSession(sessionDir: fixture.dir, extract: seam) { _ in () }
            }
            // The production extractor too.
            #expect(!Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false),
                    "\(label)")
            #expect(throws: Archiver.ArchiveError.self, "\(label)") {
                try Archiver.withStagedSession(sessionDir: fixture.dir) { _ in () }
            }
        }
        let unpacked = Archiver.$mutationsOverride.withValue(true) {
            Archiver.ensureUnpacked(sessionDir: fixture.dir)
        }
        #expect(!unpacked, "\(label)")
        #expect(!reached.value, "\(label): the extractor ran")
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path), "\(label)")
        #expect(tree(fixture.home).isEmpty, "\(label): home \(tree(fixture.home))")
        #expect(entries(fixture.root) == rootBefore, "\(label): root \(entries(fixture.root).sorted())")
        #expect(fixture.besideRoot == ["home", "sessions"],
                "\(label): beside the root \(entries(fixture.base).sorted())")
        #expect(tree(fixture.work).isEmpty, "\(label): work \(tree(fixture.work))")
        if let archived {
            #expect(try Data(contentsOf: fixture.archive) == archived, "\(label): archive changed")
        }
    }

    @Test func aListingWithAMemberOutsideTheSessionIsRefusedBeforeExtraction() throws {
        let hostile: [(String, (Fixture) -> [TarEntry])] = [
            ("top-level file", { f in
                legitimate(f.id) + [TarEntry(name: ".zshrc", kind: .file, contents: Data("evil".utf8))]
            }),
            ("absolute name", { f in
                legitimate(f.id) + [TarEntry(
                    name: f.home.appendingPathComponent("abs.txt").path, kind: .file,
                    contents: Data("evil".utf8))]
            }),
            ("dot-dot name", { f in
                legitimate(f.id) + [TarEntry(
                    name: f.id + "/../escape.txt", kind: .file, contents: Data("evil".utf8))]
            }),
            ("dot-dot to the home", { f in
                legitimate(f.id) + [TarEntry(
                    name: f.id + "/../../home/escape.txt", kind: .file, contents: Data("evil".utf8))]
            }),
            ("member beneath a symlink member", { f in
                legitimate(f.id) + [
                    TarEntry(name: f.id + "/link", kind: .symlink, link: f.home.path),
                    TarEntry(name: f.id + "/link/pwned.txt", kind: .file, contents: Data("evil".utf8)),
                ]
            }),
            ("hard link out of the session", { f in
                legitimate(f.id) + [TarEntry(name: f.id + "/hard", kind: .hardLink, link: "/etc/hosts")]
            }),
            ("another session's prefix", { f in
                legitimate(f.id) + [TarEntry(
                    name: UUID().uuidString + "/transcript.jsonl", kind: .file, contents: Data("x".utf8))]
            }),
        ]
        for (label, entriesOf) in hostile {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let scratch = fixture.base.appendingPathComponent("scratch", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            try writeArchive(entriesOf(fixture), to: fixture.archive, scratch: scratch)
            try FileManager.default.removeItem(at: scratch)
            try expectEveryRestoreRefused(fixture, label)
        }
    }

    @Test func aLinkAtTheArchiveNameToASentinelIsRefusedAndTheSentinelIsUntouched() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // The sentinel is a VALID archive of this very session: following the link would succeed.
        try populate(fixture.dir)
        try Archiver.$mutationsOverride.withValue(false) {
            try Archiver.compress(sessionDir: fixture.dir)
        }
        let sentinel = fixture.base.appendingPathComponent("sentinel.tar.gz")
        try FileManager.default.moveItem(at: fixture.archive, to: sentinel)
        let sentinelBytes = try Data(contentsOf: sentinel)
        try FileManager.default.createSymbolicLink(at: fixture.archive, withDestinationURL: sentinel)

        let reached = Flag()
        let seam: Archiver.StagingExtractor = { _, _, _ in reached.raise() }
        Archiver.$mutationsOverride.withValue(false) {
            #expect(!Archiver.restoreForHydration(
                sessionDir: fixture.dir, mutationsEnabled: false, extract: seam))
            #expect(!Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false))
            #expect(!Archiver.containsSlimmableContent(sessionDir: fixture.dir))
        }
        #expect(!Archiver.$mutationsOverride.withValue(true) {
            Archiver.ensureUnpacked(sessionDir: fixture.dir)
        })
        #expect(!reached.value)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: sentinel) == sentinelBytes)
        #expect(isSymlink(fixture.archive))
        #expect(tree(fixture.home).isEmpty)
        #expect(tree(fixture.work).isEmpty)
    }

    @Test func leftoversOfACrashAreSweptButAPossiblyOnlyCopyIsKept() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // The archive comes from the system tar, so no archiver operation (and so no sweep) has
        // run on this root before the leftovers are planted.
        try populate(fixture.dir)
        try run(tarPath, ["-czf", fixture.archive.path, "-C", fixture.root.path, fixture.id])
        try FileManager.default.removeItem(at: fixture.dir)

        let fm = FileManager.default
        #expect(mkdir(fixture.work.path, 0o700) == 0)
        let orphanID = UUID().uuidString
        let members = fixture.work.appendingPathComponent(SessionStorageWorkDirectory.randomName())
        let restore = fixture.work.appendingPathComponent(SessionStorageWorkDirectory.randomName())
        let onlyCopy = fixture.work.appendingPathComponent(SessionStorageWorkDirectory.randomName())
        let redundant = fixture.work.appendingPathComponent(SessionStorageWorkDirectory.randomName())
        try write("names", to: members.appendingPathComponent("members"))
        try write("x", to: restore.appendingPathComponent(".\(fixture.id).restore/\(fixture.id)/transcript.jsonl"))
        try write("only", to: onlyCopy.appendingPathComponent("unpack/\(orphanID)/transcript.jsonl"))
        try write("copy", to: redundant.appendingPathComponent("unpack/\(fixture.id)/transcript.jsonl"))
        try write("stray", to: fixture.work.appendingPathComponent("stray"))
        try fm.createSymbolicLink(
            at: fixture.work.appendingPathComponent("planted-link"), withDestinationURL: fixture.home)
        try write("keep", to: fixture.home.appendingPathComponent("keep.txt"))

        #expect(Archiver.$mutationsOverride.withValue(false) {
            Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false)
        })
        #expect(entries(fixture.work) == [onlyCopy.lastPathComponent])
        #expect(try String(
            contentsOf: onlyCopy.appendingPathComponent("unpack/\(orphanID)/transcript.jsonl"),
            encoding: .utf8) == "only")
        #expect(entries(fixture.home) == ["keep.txt"])
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == Data("{\"header\":true}\n{\"seq\":1}\n".utf8))
    }

    // MARK: - Two work-directory instances (two app processes on one sessions root)

    // MARK: - Placement

    // MARK: - No usable sibling: refused, nothing inside the root

    // MARK: - The creation race and the sweeper's identity checks (per-instance test hook)

    private func inode(of url: URL) -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        return UInt64(truncatingIfNeeded: info.st_ino)
    }

    // MARK: - Removal deeper than the descriptor bound

    // MARK: - Metadata from the archive

    #if canImport(Darwin)
    #endif

    @Test func theRoundTripOfAHardLinkedPairAndNonASCIIAndSpacedNamesRestoresIdenticalContent() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        let home = fixture.dir.appendingPathComponent("claude-home", isDirectory: true)
        #if canImport(Darwin)
        // Pinned on macOS, where the listing judge was seen to handle them.
        let first = home.appendingPathComponent("wörk dir/naïve café ☕ a.txt")
        let second = home.appendingPathComponent("wörk dir/日本語 ファイル b.txt")
        #else
        let first = home.appendingPathComponent("work  dir/spaced a.txt")
        let second = home.appendingPathComponent("work  dir/spaced b.txt")
        #endif
        try write("one file, two names", to: first)
        #expect(link(first.path, second.path) == 0)
        func inode(_ url: URL) -> UInt64 {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return 0 }
            return UInt64(truncatingIfNeeded: info.st_ino)
        }
        let before = try Archiver.archiveMemberList(of: fixture.dir)

        try Archiver.$mutationsOverride.withValue(false) { () throws in
            try Archiver.compress(sessionDir: fixture.dir)
            #expect(Archiver.isArchived(sessionDir: fixture.dir))
            #expect(Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false))
        }
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        #expect(inode(first) != 0)
        #expect(inode(first) == inode(second), "the hard-linked pair came back as two files")
        #expect(try String(contentsOf: second, encoding: .utf8) == "one file, two names")
        // And through the staged read of the archive that is still beside the directory.
        let staged = try Archiver.$mutationsOverride.withValue(false) {
            try Archiver.withStagedSession(sessionDir: fixture.dir) { staged in
                try Archiver.archiveMemberList(of: staged)
            }
        }
        #expect(staged == before)
        #expect(tree(fixture.work).isEmpty)
    }
}
