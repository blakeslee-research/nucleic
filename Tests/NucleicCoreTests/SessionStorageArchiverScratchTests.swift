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

    @Test func theListingJudgeAcceptsWhatTheArchiverWritesAndNothingElse() throws {
        let id = "AAAAAAAA-1111-2222-3333-444444444444"
        func judge(_ listing: [String], _ details: [String]) throws {
            try Archiver.judgeListing(listing, details: details, sessionName: id)
        }
        // GNU-style and bsdtar-style detail lines, a symlink with an absolute target (allowed:
        // only extraction THROUGH a link is refused), and a hard link inside the session.
        try judge(
            ["\(id)/", "\(id)/transcript.jsonl", "\(id)/l", "\(id)/a", "\(id)/b"],
            ["drwx------ u/g 0 2026-01-01 00:00 \(id)/",
             "-rw------- u/g 12 2026-01-01 00:00 \(id)/transcript.jsonl",
             "lrwxr-xr-x  0 u  g  0 Jan  1 00:00 \(id)/l -> /usr/share",
             "-rw-------  0 u  g  3 Jan  1 00:00 \(id)/a",
             "hrw-------  0 u  g  0 Jan  1 00:00 \(id)/b link to \(id)/a"])
        let refused: [([String], [String])] = [
            (["/etc/passwd"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 /etc/passwd"]),
            (["\(id)/../x"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/../x"]),
            (["\(id)/./x"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/./x"]),
            (["\(id)//x"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)//x"]),
            (["x"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 x"]),
            (["\(id)/\\056\\056/x"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/\\056\\056/x"]),
            (["\(id)/fifo"], ["prw-r--r-- u/g 0 2026-01-01 00:00 \(id)/fifo"]),
            (["\(id)/dev"], ["crw-r--r-- u/g 0 2026-01-01 00:00 \(id)/dev"]),
            (["\(id)/l", "\(id)/l/x"],
             ["lrwxr-xr-x u/g 0 2026-01-01 00:00 \(id)/l -> sub",
              "-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/l/x"]),
            (["\(id)/l", "\(id)/l"],
             ["lrwxr-xr-x u/g 0 2026-01-01 00:00 \(id)/l -> sub",
              "-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/l"]),
            (["\(id)/h"], ["hrw-r--r-- u/g 0 2026-01-01 00:00 \(id)/h link to ../outside"]),
            (["\(id)/a", "\(id)/b"], ["-rw-r--r-- u/g 1 2026-01-01 00:00 \(id)/a"]),
        ]
        for (listing, details) in refused {
            #expect(throws: Archiver.ArchiveError.self, "\(listing)") { try judge(listing, details) }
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

    @Test func aFIFOAtTheArchiveNameReturnsWithinABound() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        #expect(mkfifo(fixture.archive.path, 0o600) == 0)

        let results = Box<[Bool]>([])
        let done = DispatchSemaphore(value: 0)
        let dir = fixture.dir
        Thread.detachNewThread {
            Archiver.$mutationsOverride.withValue(false) {
                var seen: [Bool] = []
                seen.append(Archiver.restoreForHydration(sessionDir: dir, mutationsEnabled: false))
                seen.append((try? Archiver.withStagedSession(sessionDir: dir) { _ in true }) ?? false)
                seen.append(Archiver.containsSlimmableContent(sessionDir: dir))
                seen.append(Archiver.containsPrunableCodexRuntime(sessionDir: dir))
                results.set(seen)
            }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 30) == .success
        if !finished {
            // Unblock whatever is stuck on the FIFO so the process can go on.
            let writer = open(fixture.archive.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            _ = done.wait(timeout: .now() + 5)
        }
        #expect(finished, "an archiver call blocked on a FIFO at the archive's name")
        #expect(results.value == [false, false, false, false])
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(tree(fixture.work).isEmpty)
    }

    @Test func linksPlantedAtTheOldScratchNamesAreNeitherUsedNorFollowed() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        let before = try Archiver.archiveMemberList(of: fixture.dir)

        let targetDir = fixture.home.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: false)
        let targetFile = fixture.home.appendingPathComponent("target.txt")
        try write("keep", to: targetFile)
        let names = Archiver.TransactionNames(sessionDir: fixture.dir)
        let plantedDirs = [names.restore, names.read, names.unpack, names.verify]
        let plantedFiles = [names.memberList, names.partial]
        for link in plantedDirs {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetDir)
        }
        for link in plantedFiles {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetFile)
        }

        // Switch off: reconcile only reports, so the planted links stay where they are and an
        // operation that used one of those names would meet it.
        try Archiver.$mutationsOverride.withValue(false) { () throws in
            try Archiver.compress(sessionDir: fixture.dir)
            #expect(Archiver.isArchived(sessionDir: fixture.dir))
            #expect(Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false))
            let staged = try Archiver.withStagedSession(sessionDir: fixture.dir) { staged in
                try Data(contentsOf: staged.appendingPathComponent("transcript.jsonl"))
            }
            #expect(staged == Data("{\"header\":true}\n{\"seq\":1}\n".utf8))
        }
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        #expect(tree(targetDir).isEmpty)
        #expect(try String(contentsOf: targetFile, encoding: .utf8) == "keep")
        #expect(entries(fixture.home) == ["target", "target.txt"])
        for link in plantedDirs + plantedFiles {
            #expect(isSymlink(link), "\(link.lastPathComponent) was replaced")
        }
        #expect(tree(fixture.work).isEmpty)
    }

    @Test func anUnusableWorkDirectoryRefusesTheOperationAndStagesNothingInTheRoot() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // B is archived (normally, before anything is planted); A is a live directory.
        let packed = fixture.session(UUID().uuidString)
        try populate(packed)
        try Archiver.$mutationsOverride.withValue(false) { try Archiver.compress(sessionDir: packed) }
        try populate(fixture.dir)
        let liveBefore = try Archiver.archiveMemberList(of: fixture.dir)
        let elsewhere = fixture.home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)

        let plants: [(String, () throws -> Void)] = [
            ("link", { try FileManager.default.createSymbolicLink(at: fixture.work, withDestinationURL: elsewhere) }),
            ("file", { try write("not a directory", to: fixture.work) }),
        ]
        for (label, plant) in plants {
            // The compress of B left the (empty) work directory in place: it is never removed.
            _ = rmdir(fixture.work.path)
            try plant()
            defer { try? FileManager.default.removeItem(at: fixture.work) }
            let rootBefore = entries(fixture.root)
            try Archiver.$mutationsOverride.withValue(false) { () throws in
                let error = #expect(throws: Archiver.ArchiveError.self, "\(label)") {
                    try Archiver.compress(sessionDir: fixture.dir)
                }
                if case .workDirectoryUnavailable? = error {} else {
                    Issue.record("\(label): expected workDirectoryUnavailable, got \(String(describing: error))")
                }
                #expect(!Archiver.restoreForHydration(sessionDir: packed, mutationsEnabled: false), "\(label)")
                #expect(throws: Archiver.ArchiveError.self, "\(label)") {
                    try Archiver.withStagedSession(sessionDir: packed) { _ in () }
                }
            }
            #expect(!Archiver.$mutationsOverride.withValue(true) {
                Archiver.ensureUnpacked(sessionDir: packed)
            }, "\(label)")
            #expect(entries(fixture.root) == rootBefore, "\(label): root \(entries(fixture.root).sorted())")
            #expect(try Archiver.archiveMemberList(of: fixture.dir) == liveBefore, "\(label)")
            #expect(tree(elsewhere).isEmpty, "\(label): staged through the link")
            let planted: Archiver.MemberManifest.Kind = label == "link" ? .symlink : .regular
            #expect(Archiver.memberKind(atPath: fixture.work.path) == planted,
                    "\(label): the planted entry was replaced")
        }
    }

    @Test func anOrdinaryCompressAndRestoreLeaveNothingInTheWorkDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        try Archiver.$mutationsOverride.withValue(false) { () throws in
            try Archiver.compress(sessionDir: fixture.dir)
            #expect(tree(fixture.work).isEmpty)
            _ = try Archiver.withStagedSession(sessionDir: fixture.dir, members: ["transcript.jsonl"]) { _ in () }
            #expect(tree(fixture.work).isEmpty)
            #expect(Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false))
            #expect(tree(fixture.work).isEmpty)
        }
        try FileManager.default.removeItem(at: fixture.dir)
        #expect(Archiver.$mutationsOverride.withValue(true) { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(tree(fixture.work).isEmpty)
        #expect(fixture.besideRoot == ["home", "sessions"])
        #expect(entries(fixture.root) == [fixture.id])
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

    @Test func theRoundTripOfAnOrdinarySessionKeepsItsTree() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        let before = try Archiver.archiveMemberList(of: fixture.dir)
        let tool = fixture.dir.appendingPathComponent("claude-home/.local/bin/tool")

        // Staged restore (switch off).
        try Archiver.$mutationsOverride.withValue(false) { () throws in
            try Archiver.compress(sessionDir: fixture.dir, requiredMembers: ["transcript.jsonl"])
            #expect(Archiver.isArchived(sessionDir: fixture.dir))
            #expect(Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false))
        }
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        let mode = try FileManager.default.attributesOfItem(atPath: tool.path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o777 } == 0o755)

        // Transactional unpack (switch on): the archive is consumed.
        try FileManager.default.removeItem(at: fixture.dir)
        #expect(Archiver.$mutationsOverride.withValue(true) { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.archive.path))

        // Compress again and read one member through the staged read.
        try Archiver.$mutationsOverride.withValue(true) {
            try Archiver.compress(sessionDir: fixture.dir)
        }
        let staged = try Archiver.withStagedSession(sessionDir: fixture.dir) { staged in
            try Archiver.archiveMemberList(of: staged)
        }
        #expect(staged == before)
        #expect(fixture.besideRoot == ["home", "sessions"])
    }

    // MARK: - Two work-directory instances (two app processes on one sessions root)

    @Test func aSweepBySecondInstanceSkipsAnOperationTheFirstHoldsAndThatOperationPublishesACompleteTree() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        let before = try Archiver.archiveMemberList(of: fixture.dir)
        try Archiver.$mutationsOverride.withValue(false) { try Archiver.compress(sessionDir: fixture.dir) }
        #expect(Archiver.isArchived(sessionDir: fixture.dir))

        // Between the validation of the staged tree and its publication, a second instance
        // (standing in for a second app process) sweeps the work directory.
        let root = fixture.root
        let work = fixture.work
        let heldBefore = Box<[String]>([])
        let heldAfter = Box<[String]>([])
        let swept = Flag()
        let hook: Archiver.FaultHook = { point in
            guard case .afterStagedValidate = point else { return }
            heldBefore.set(tree(work))
            try SessionStorageWorkDirectory().sweep(sessionsRoot: root)
            heldAfter.set(tree(work))
            swept.raise()
        }
        let restored = Archiver.$mutationsOverride.withValue(false) {
            Archiver.$faultHook.withValue(hook) {
                Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false)
            }
        }
        #expect(swept.value)
        #expect(!heldBefore.value.isEmpty)
        #expect(heldAfter.value == heldBefore.value, "the sweep removed a held operation's files")
        #expect(restored)
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        #expect(tree(fixture.work).isEmpty)
    }

    @Test func aSweepBySecondInstanceRemovesAnUnlockedLeftover() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let first = SessionStorageWorkDirectory()
        let operation = try first.begin(sessionsRoot: fixture.root)
        try write("in use", to: operation.appendingPathComponent("staged/file.txt"))
        // A crashed process's leftover nobody holds: a read-only directory and a link out inside.
        let leftover = fixture.work.appendingPathComponent(
            SessionStorageWorkDirectory.randomName(), isDirectory: true)
        try write("old", to: leftover.appendingPathComponent("restore/sub/file.txt"))
        let keep = fixture.home.appendingPathComponent("keep.txt")
        try write("keep", to: keep)
        try FileManager.default.createSymbolicLink(
            at: leftover.appendingPathComponent("restore/out"), withDestinationURL: fixture.home)
        #expect(chmod(leftover.appendingPathComponent("restore/sub").path, 0o500) == 0)

        try SessionStorageWorkDirectory().sweep(sessionsRoot: fixture.root)

        #expect(entries(fixture.work) == [operation.lastPathComponent])
        #expect(try String(contentsOf: operation.appendingPathComponent("staged/file.txt"), encoding: .utf8)
            == "in use")
        #expect(entries(fixture.home) == ["keep.txt"])
        #expect(try String(contentsOf: keep, encoding: .utf8) == "keep")
        first.end(operation)
        #expect(entries(fixture.work).isEmpty)
        #expect(Archiver.memberKind(atPath: fixture.work.path) == .directory)
    }

    @Test func aLinkAFileOrAFIFOAtAnOperationNameIsRemovedWithoutFollowingOrBlocking() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        #expect(mkdir(fixture.work.path, 0o700) == 0)
        let keep = fixture.home.appendingPathComponent("keep.txt")
        try write("keep", to: keep)
        func name() -> URL { fixture.work.appendingPathComponent(SessionStorageWorkDirectory.randomName()) }
        let directoryLink = name(), fileLink = name(), file = name(), fifo = name(), nested = name()
        try fm.createSymbolicLink(at: directoryLink, withDestinationURL: fixture.home)
        try fm.createSymbolicLink(at: fileLink, withDestinationURL: keep)
        try write("stray", to: file)
        #expect(mkfifo(fifo.path, 0o600) == 0)
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        let nestedFIFO = nested.appendingPathComponent("pipe")
        #expect(mkfifo(nestedFIFO.path, 0o600) == 0)
        try fm.createSymbolicLink(
            at: nested.appendingPathComponent("home"), withDestinationURL: fixture.home)

        let root = fixture.root
        let failure = Box<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            do {
                try SessionStorageWorkDirectory().sweep(sessionsRoot: root)
            } catch {
                failure.set("\(error)")
            }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 30) == .success
        if !finished {
            // Unblock whatever is stuck on a FIFO so the process can go on.
            for pipe in [fifo, nestedFIFO] {
                let writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
                if writer >= 0 { close(writer) }
            }
            _ = done.wait(timeout: .now() + 5)
        }
        #expect(finished, "the sweep blocked on a FIFO")
        #expect(failure.value == nil)
        #expect(entries(fixture.work).isEmpty, "\(entries(fixture.work).sorted())")
        #expect(entries(fixture.home) == ["keep.txt"])
        #expect(try String(contentsOf: keep, encoding: .utf8) == "keep")
    }

    @Test func theWorkDirectoryIsNeverRemovedAndAVanishedOneIsRecreated() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try populate(fixture.dir)
        let before = try Archiver.archiveMemberList(of: fixture.dir)
        try Archiver.$mutationsOverride.withValue(false) { try Archiver.compress(sessionDir: fixture.dir) }
        // Kept, empty, after the operation ended.
        #expect(Archiver.memberKind(atPath: fixture.work.path) == .directory)
        #expect(tree(fixture.work).isEmpty)

        // Gone between two operations: the next one re-creates it.
        #expect(rmdir(fixture.work.path) == 0)
        #expect(Archiver.$mutationsOverride.withValue(false) {
            Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false)
        })
        #expect(try Archiver.archiveMemberList(of: fixture.dir) == before)
        #expect(Archiver.memberKind(atPath: fixture.work.path) == .directory)
        #expect(tree(fixture.work).isEmpty)

        // The same through an instance's own begin and end.
        let instance = SessionStorageWorkDirectory()
        #expect(rmdir(fixture.work.path) == 0)
        let operation = try instance.begin(sessionsRoot: fixture.root)
        #expect(Archiver.memberKind(atPath: operation.path) == .directory)
        #expect(operation.deletingLastPathComponent().lastPathComponent == Fixture.workName)
        instance.end(operation)
        #expect(Archiver.memberKind(atPath: operation.path) == nil)
        #expect(Archiver.memberKind(atPath: fixture.work.path) == .directory)
        #expect(entries(fixture.work).isEmpty)
    }

    // MARK: - Placement

    @Test func thePlacementIsBesideTheResolvedRootOnItsVolumeOrUnavailable() throws {
        typealias Work = SessionStorageWorkDirectory
        let root = URL(fileURLWithPath: "/Volumes/Chats/sessions", isDirectory: true)
        let beside = Work.placement(resolvedRoot: root, rootDevice: 7, siblingDevice: 7)
        if case .sibling(let directory) = beside {
            #expect(directory.path == "/Volumes/Chats/.sessions.nucleic-work")
        } else {
            Issue.record("expected the sibling, got \(beside)")
        }
        // The root is a mount point: the sibling is on another device. There is no placement
        // inside the root.
        let mounted = Work.placement(resolvedRoot: root, rootDevice: 7, siblingDevice: 8)
        #expect(mounted == .unavailable(.otherVolume))
        // The sibling cannot be created (a parent the user cannot write).
        let unwritable = Work.placement(resolvedRoot: root, rootDevice: 7, siblingDevice: nil)
        #expect(unwritable == .unavailable(.cannotCreate))
        // No usable sibling name at all.
        let top = Work.placement(
            resolvedRoot: URL(fileURLWithPath: "/", isDirectory: true), rootDevice: 1, siblingDevice: 1)
        #expect(top == .unavailable(.noUsableName))

        // The default sibling is derived from the RESOLVED root: through a link at the root's
        // own name, it lands beside the link's target.
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let real = fixture.base.appendingPathComponent("volume/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let linked = fixture.base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        let resolved = Work.resolvedRoot(linked)
        #expect(resolved.path == Work.resolvedRoot(real).path)
        #expect(Work.url(forSessionsRoot: linked)?.path
            == resolved.deletingLastPathComponent().appendingPathComponent(".sessions.nucleic-work").path)
    }

    @Test func aRootReachedThroughALinkRestoresAnArchivedChatEndToEnd() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let real = fixture.base.appendingPathComponent("volume/sessions", isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let linked = fixture.base.appendingPathComponent("linked", isDirectory: true)
        try fm.createSymbolicLink(at: linked, withDestinationURL: real)
        let dir = linked.appendingPathComponent(fixture.id, isDirectory: true)
        try populate(dir)
        let before = try Archiver.archiveMemberList(of: dir)

        try Archiver.$mutationsOverride.withValue(false) { () throws in
            try Archiver.compress(sessionDir: dir)
            #expect(Archiver.isArchived(sessionDir: dir))
            #expect(Archiver.restoreForHydration(sessionDir: dir, mutationsEnabled: false))
        }
        #expect(try Archiver.archiveMemberList(of: dir) == before)
        // The work directory is beside the link's target, and nothing is beside the link.
        let work = SessionStorageWorkDirectory.resolvedRoot(real).deletingLastPathComponent()
            .appendingPathComponent(".sessions" + SessionStorageWorkDirectory.nameSuffix, isDirectory: true)
        #expect(Archiver.memberKind(atPath: work.path) == .directory)
        #expect(tree(work).isEmpty)
        #expect(!entries(fixture.base).contains(".linked" + SessionStorageWorkDirectory.nameSuffix))
        #expect(entries(real) == [fixture.id, fixture.id + ".tar.gz"])
    }

    // MARK: - No usable sibling: refused, nothing inside the root

    /// A root whose sibling name (`.` + 250 bytes + `.nucleic-work`) is longer than a file name
    /// may be, so the sibling cannot be created (`ENAMETOOLONG`) on any volume, as root too.
    private func rootWithoutUsableSibling(_ fixture: Fixture) throws -> URL {
        let root = fixture.base.appendingPathComponent(String(repeating: "s", count: 250), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func withNoUsableSiblingBeginRefusesCreatesNothingAndASweepDoesNothing() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let root = try rootWithoutUsableSibling(fixture)
        let baseBefore = entries(fixture.base)
        let instance = SessionStorageWorkDirectory()

        let begun = #expect(throws: Archiver.ArchiveError.self) {
            _ = try instance.begin(sessionsRoot: root)
        }
        if case .workDirectoryUnavailable? = begun {} else {
            Issue.record("begin: expected workDirectoryUnavailable, got \(String(describing: begun))")
        }
        let swept = #expect(throws: Archiver.ArchiveError.self) {
            try instance.sweep(sessionsRoot: root)
        }
        if case .workDirectoryUnavailable? = swept {} else {
            Issue.record("sweep: expected workDirectoryUnavailable, got \(String(describing: swept))")
        }
        // Nothing in the root (no `.nucleic-work`) and nothing beside it.
        #expect(entries(root).isEmpty, "\(entries(root).sorted())")
        #expect(entries(fixture.base) == baseBefore, "\(entries(fixture.base).sorted())")

        // A `.nucleic-work` an earlier build left in the root is neither used nor swept.
        let old = root.appendingPathComponent(".nucleic-work", isDirectory: true)
        let leftover = old.appendingPathComponent(SessionStorageWorkDirectory.randomName(), isDirectory: true)
        try write("old", to: leftover.appendingPathComponent("staged/file.txt"))
        try write("stray", to: old.appendingPathComponent("stray"))
        let plantedBefore = tree(old)
        #expect(throws: Archiver.ArchiveError.self) {
            try SessionStorageWorkDirectory().sweep(sessionsRoot: root)
        }
        #expect(throws: Archiver.ArchiveError.self) {
            _ = try SessionStorageWorkDirectory().begin(sessionsRoot: root)
        }
        #expect(tree(old) == plantedBefore)
        #expect(try String(contentsOf: leftover.appendingPathComponent("staged/file.txt"), encoding: .utf8) == "old")
        #expect(entries(root) == [".nucleic-work"])
        #expect(entries(fixture.base) == baseBefore)
    }

    @Test func aRestoreWithNoUsableSiblingFailsWithThatErrorAndLeavesTheArchiveByteIdentical() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let root = try rootWithoutUsableSibling(fixture)
        let dir = root.appendingPathComponent(fixture.id, isDirectory: true)
        try populate(dir)
        let archive = Archiver.archiveURL(forSessionDir: dir)
        // The system tar, so no archiver operation has run on this root.
        try run(tarPath, ["-czf", archive.path, "-C", root.path, fixture.id])
        try FileManager.default.removeItem(at: dir)
        let archived = try Data(contentsOf: archive)
        // A live session beside it is not archived either.
        let live = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try populate(live)
        let liveBefore = try Archiver.archiveMemberList(of: live)
        let rootBefore = entries(root)
        let baseBefore = entries(fixture.base)
        let reached = Flag()
        let seam: Archiver.StagingExtractor = { _, _, _ in reached.raise() }

        try Archiver.$mutationsOverride.withValue(false) { () throws in
            let staged = #expect(throws: Archiver.ArchiveError.self) {
                try Archiver.withStagedSession(sessionDir: dir, extract: seam) { _ in () }
            }
            if case .workDirectoryUnavailable? = staged {} else {
                Issue.record("staged read: expected workDirectoryUnavailable, got \(String(describing: staged))")
            }
            #expect(!Archiver.restoreForHydration(sessionDir: dir, mutationsEnabled: false, extract: seam))
            #expect(!Archiver.restoreForHydration(sessionDir: dir, mutationsEnabled: false))
            let compressed = #expect(throws: Archiver.ArchiveError.self) {
                try Archiver.compress(sessionDir: live)
            }
            if case .workDirectoryUnavailable? = compressed {} else {
                Issue.record("compress: expected workDirectoryUnavailable, got \(String(describing: compressed))")
            }
        }
        #expect(!Archiver.$mutationsOverride.withValue(true) { Archiver.ensureUnpacked(sessionDir: dir) })
        #expect(!reached.value, "the extractor ran")
        #expect(try Data(contentsOf: archive) == archived, "the archive changed")
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(try Archiver.archiveMemberList(of: live) == liveBefore)
        #expect(entries(root) == rootBefore, "\(entries(root).sorted())")
        #expect(entries(fixture.base) == baseBefore, "\(entries(fixture.base).sorted())")
    }

    // MARK: - The creation race and the sweeper's identity checks (per-instance test hook)

    /// Whether another open file description holds the `flock` of the directory at `url`.
    private func isLockedElsewhere(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            flock(descriptor, LOCK_UN)
            return false
        }
        // EWOULDBLOCK is EAGAIN on Darwin and Linux.
        return errno == EAGAIN
    }

    private func inode(of url: URL) -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        return UInt64(truncatingIfNeeded: info.st_ino)
    }

    @Test func aCreatorWhoseNewDirectoryIsSweptAndReplacedRetriesUnderANewNameAndHoldsWhatItReturns() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let root = fixture.root
        // Made before the race, so it cannot reuse the inode of the directory the sweep frees.
        let replacement = fixture.base.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        let lost = Box<URL?>(nil)
        let calls = Box(0)
        let failure = Box<String?>(nil)
        let creator = SessionStorageWorkDirectory()
        creator.setTestHook { point in
            guard case .beforeOperationLock(let operation) = point else { return }
            calls.set(calls.value + 1)
            guard lost.value == nil else { return }
            lost.set(operation)
            do {
                // In the creator's window a second instance (a second app process) locks and
                // removes the new, still unlocked directory...
                try SessionStorageWorkDirectory().sweep(sessionsRoot: root)
                if FileManager.default.fileExists(atPath: operation.path) {
                    failure.set("the second instance did not remove the new directory")
                }
                // ...and another directory takes its name.
                try FileManager.default.moveItem(at: replacement, to: operation)
            } catch {
                failure.set("\(error)")
            }
        }

        let operation = try creator.begin(sessionsRoot: root)
        let lostOperation = try #require(lost.value)
        #expect(failure.value == nil, "\(failure.value ?? "")")
        #expect(calls.value >= 2, "the creator did not retry")
        #expect(operation.lastPathComponent != lostOperation.lastPathComponent,
                "the creator returned the name it lost")
        #expect(isLockedElsewhere(operation), "the creator returned a directory it does not hold")
        #expect(!isLockedElsewhere(lostOperation))
        creator.end(operation)
        #expect(Archiver.memberKind(atPath: operation.path) == nil)
        #expect(Archiver.memberKind(atPath: lostOperation.path) == .directory,
                "the creator removed a directory it never held")
    }

    @Test func aCreatorWhoseNewDirectoryIsLockedByAnotherRetriesUnderANewName() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let lost = Box<URL?>(nil)
        let calls = Box(0)
        let failure = Box<String?>(nil)
        let heldElsewhere = Box<Int32>(-1)
        defer {
            let descriptor = heldElsewhere.value
            if descriptor >= 0 { close(descriptor) }
        }
        let creator = SessionStorageWorkDirectory()
        creator.setTestHook { point in
            guard case .beforeOperationLock(let operation) = point else { return }
            calls.set(calls.value + 1)
            guard lost.value == nil else { return }
            lost.set(operation)
            // Another process's sweeper takes the lock first (and has not removed it yet).
            let descriptor = open(operation.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard descriptor >= 0 else {
                failure.set("the new directory cannot be opened")
                return
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                failure.set("the new directory cannot be locked")
                return
            }
            heldElsewhere.set(descriptor)
        }

        let operation = try creator.begin(sessionsRoot: fixture.root)
        let lostOperation = try #require(lost.value)
        #expect(failure.value == nil, "\(failure.value ?? "")")
        #expect(calls.value >= 2, "the creator did not retry")
        #expect(operation.lastPathComponent != lostOperation.lastPathComponent,
                "the creator returned a directory another holds")
        #expect(isLockedElsewhere(operation), "the creator returned a directory it does not hold")
        creator.end(operation)
        #expect(Archiver.memberKind(atPath: operation.path) == nil)
        // Left to the one holding it.
        #expect(Archiver.memberKind(atPath: lostOperation.path) == .directory)
    }

    @Test func aSweeperDoesNotRemoveADirectoryThatReplacedTheOneItLocked() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        #expect(mkdir(fixture.work.path, 0o700) == 0)
        let leftover = fixture.work.appendingPathComponent(
            SessionStorageWorkDirectory.randomName(), isDirectory: true)
        try write("old", to: leftover.appendingPathComponent("staged/file.txt"))
        let aside = fixture.base.appendingPathComponent("aside", isDirectory: true)
        // Made before the sweep, so it cannot reuse a freed inode; EMPTY, so an `rmdir` of it
        // would succeed if the sweeper did not check the name again.
        let replacement = fixture.base.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        let replacementInode = inode(of: replacement)
        let name = leftover.lastPathComponent
        let swapped = Flag()
        let failure = Box<String?>(nil)
        let sweeper = SessionStorageWorkDirectory()
        sweeper.setTestHook { point in
            guard case .beforeSweepRemoval(let entry) = point, entry.lastPathComponent == name else { return }
            do {
                try FileManager.default.moveItem(at: entry, to: aside)
                try FileManager.default.moveItem(at: replacement, to: entry)
                swapped.raise()
            } catch {
                failure.set("\(error)")
            }
        }

        try sweeper.sweep(sessionsRoot: fixture.root)
        #expect(failure.value == nil, "\(failure.value ?? "")")
        #expect(swapped.value, "the sweep never reached the leftover")
        #expect(Archiver.memberKind(atPath: leftover.path) == .directory, "the sweeper removed the replacement")
        #expect(inode(of: leftover) == replacementInode)
        // The directory it locked was emptied through its descriptor, wherever its name went.
        #expect(Archiver.memberKind(atPath: aside.path) == .directory)
        #expect(tree(aside).isEmpty, "\(tree(aside))")
    }

    // MARK: - Removal deeper than the descriptor bound

    @Test func aTreeDeeperThanTheDescriptorBoundIsRemovedCompletely() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let keep = fixture.home.appendingPathComponent("keep.txt")
        try write("keep", to: keep)
        let bound = SessionStorageWorkDirectory.descriptorDepthLimit
        func nested(_ top: URL, _ levels: Int) -> URL {
            (0..<levels).reduce(top) { url, _ in url.appendingPathComponent("d", isDirectory: true) }
        }
        let home = fixture.home
        /// `bound + 20` nested directories with a file and a link out at the bottom, and a
        /// read-only directory (with a file) above the bound and another below it.
        func plantDeepTree(in top: URL) throws {
            let bottom = nested(top, bound + 20)
            try fm.createDirectory(at: bottom, withIntermediateDirectories: true)
            try write("bottom", to: bottom.appendingPathComponent("file.txt"))
            try fm.createSymbolicLink(at: bottom.appendingPathComponent("out"), withDestinationURL: home)
            for depth in [10, bound + 10] {
                let level = nested(top, depth)
                try write("level", to: level.appendingPathComponent("file-\(depth).txt"))
                #expect(chmod(level.path, 0o500) == 0)
            }
        }

        // Inside an operation, through its end.
        let instance = SessionStorageWorkDirectory()
        let operation = try instance.begin(sessionsRoot: fixture.root)
        try plantDeepTree(in: operation)
        instance.end(operation)
        #expect(Archiver.memberKind(atPath: operation.path) == nil, "the operation's tree was left")
        #expect(entries(fixture.work).isEmpty, "\(entries(fixture.work).sorted())")

        // An unlocked leftover of the same shape, through a second instance's sweep.
        let leftover = fixture.work.appendingPathComponent(
            SessionStorageWorkDirectory.randomName(), isDirectory: true)
        try fm.createDirectory(at: leftover, withIntermediateDirectories: false)
        try plantDeepTree(in: leftover)
        try SessionStorageWorkDirectory().sweep(sessionsRoot: fixture.root)
        #expect(entries(fixture.work).isEmpty, "\(entries(fixture.work).sorted())")

        // Directly: the removal reports itself complete.
        let direct = fixture.base.appendingPathComponent("direct", isDirectory: true)
        try fm.createDirectory(at: direct, withIntermediateDirectories: false)
        try plantDeepTree(in: direct)
        let descriptor = open(direct.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(descriptor >= 0)
        if descriptor >= 0 {
            #expect(SessionStorageWorkDirectory.removeContents(ofDirectory: descriptor, atPath: direct.path))
            close(descriptor)
        }
        #expect(entries(direct).isEmpty, "\(entries(direct).sorted())")

        #expect(entries(fixture.home) == ["keep.txt"])
        #expect(try String(contentsOf: keep, encoding: .utf8) == "keep")
    }

    @Test func aFortyLevelRemovalNeverHoldsMoreDescriptorsThanTheBound() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let bound = SessionStorageWorkDirectory.descriptorDepthLimit
        let levels = 40
        // Deep enough that a walk without the bound would hold one descriptor per level.
        #expect(levels > bound + 1)
        let top = fixture.base.appendingPathComponent("forty", isDirectory: true)
        let bottom = (0..<levels).reduce(top) { url, _ in url.appendingPathComponent("d", isDirectory: true) }
        try fm.createDirectory(at: bottom, withIntermediateDirectories: true)
        try write("bottom", to: bottom.appendingPathComponent("file.txt"))
        // A file at every level, so every level has something to remove besides the next one.
        var level = top
        for index in 0..<levels {
            level.appendPathComponent("d", isDirectory: true)
            try write("level", to: level.appendingPathComponent("file-\(index).txt"))
        }

        let descriptor = open(top.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(descriptor >= 0)
        guard descriptor >= 0 else { return }
        let removal = SessionStorageWorkDirectory.removeContentsReporting(ofDirectory: descriptor, atPath: top.path)
        close(descriptor)

        #expect(removal.complete)
        #expect(entries(top).isEmpty, "\(tree(top).prefix(5))")
        #expect(removal.maxDescriptorsHeld <= bound, "held \(removal.maxDescriptorsHeld) > \(bound)")
        // The walk did go through descriptors down to the bound (and only then by path).
        #expect(removal.maxDescriptorsHeld == bound)
    }

    // MARK: - Metadata from the archive

    #if canImport(Darwin)
    @Test func onMacOSARestoreDropsExtendedAttributesAndFileFlagsButKeepsModes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = fixture.base.appendingPathComponent("source", isDirectory: true)
        let probe = fixture.base.appendingPathComponent("probe", isDirectory: true)
        let names = ["transcript.jsonl", "attr.txt", "flagged.txt", "tool"]
        let id = fixture.id
        let root = fixture.root
        // Immutable files would make the temporary directory impossible to delete.
        func clearFlags() {
            for directory in [source, probe, root] {
                for name in names { _ = chflags(directory.appendingPathComponent("\(id)/\(name)").path, 0) }
            }
        }
        defer { clearFlags() }
        func flags(_ url: URL) -> UInt32 {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return 0 }
            return info.st_flags
        }
        func mode(_ url: URL) -> Int {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return -1 }
            return Int(info.st_mode & 0o7777)
        }
        let attribute = "com.nucleic.test.planted"
        func hasAttribute(_ url: URL) -> Bool {
            getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        }
        let immutable = UInt32(UF_IMMUTABLE)

        let session = source.appendingPathComponent(id, isDirectory: true)
        try write("{\"header\":true}\n", to: session.appendingPathComponent("transcript.jsonl"))
        try write("attr", to: session.appendingPathComponent("attr.txt"))
        try write("flagged", to: session.appendingPathComponent("flagged.txt"))
        try write("#!/bin/sh\n", to: session.appendingPathComponent("tool"))
        #expect(chmod(session.appendingPathComponent("tool").path, 0o755) == 0)
        let value = Array("planted".utf8)
        #expect(setxattr(
            session.appendingPathComponent("attr.txt").path, attribute, value, value.count, 0, 0) == 0)
        #expect(chflags(session.appendingPathComponent("flagged.txt").path, immutable) == 0)
        try run(tarPath, ["-czf", fixture.archive.path, "-C", source.path, id])

        // Precondition: the archive carries both (the old `-xpzf` restores them).
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", probe.path])
        #expect(hasAttribute(probe.appendingPathComponent("\(id)/attr.txt")))
        #expect(flags(probe.appendingPathComponent("\(id)/flagged.txt")) & immutable != 0)
        clearFlags()

        #expect(Archiver.$mutationsOverride.withValue(false) {
            Archiver.restoreForHydration(sessionDir: fixture.dir, mutationsEnabled: false)
        })
        for name in names {
            let restored = fixture.dir.appendingPathComponent(name)
            #expect(Archiver.memberKind(atPath: restored.path) == .regular, "\(name)")
            #expect(mode(restored) == mode(session.appendingPathComponent(name)), "\(name)")
            #expect(flags(restored) & immutable == 0, "\(name)")
            #expect(!hasAttribute(restored), "\(name)")
        }
        #expect(mode(fixture.dir.appendingPathComponent("tool")) == 0o755)
        #expect(tree(fixture.work).isEmpty)
    }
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
