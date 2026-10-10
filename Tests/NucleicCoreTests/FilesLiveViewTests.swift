import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing
import HydrangeaTransfer

@testable import NucleicCore

/// The files live view's host half: paths stay inside the worktree, reads describe what a viewer
/// may do, and a save never lands over a version it didn't start from
/// (docs/REMOTE_LIVE_VIEWS.md §8).
@Suite struct FilesLiveViewTests {
    /// A scratch worktree with a file, a folder, a `.git`, and a sibling outside it.
    private struct Scratch {
        let base: URL
        var root: String { base.appendingPathComponent("wt").path }
        var outside: String { base.appendingPathComponent("outside").path }

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("files-lv-\(UUID().uuidString)")
            let fm = FileManager.default
            try fm.createDirectory(atPath: base.appendingPathComponent("wt/src").path, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: base.appendingPathComponent("wt/.git").path, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: base.appendingPathComponent("outside").path, withIntermediateDirectories: true)
            try Data("hello\n".utf8).write(to: base.appendingPathComponent("wt/src/a.txt"))
            try Data("[core]\n".utf8).write(to: base.appendingPathComponent("wt/.git/config"))
            try Data("secret".utf8).write(to: base.appendingPathComponent("outside/s.txt"))
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    @Test("paths resolve inside the worktree and nowhere else")
    func confinement() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let root = try #require(WorktreeConfinement.realPath(scratch.root))

        #expect(WorktreeConfinement.resolve("", in: scratch.root) == root)
        #expect(WorktreeConfinement.resolve("src/a.txt", in: scratch.root) == root + "/src/a.txt")
        #expect(WorktreeConfinement.resolve("./src/./a.txt", in: scratch.root) == root + "/src/a.txt")
        // A file that doesn't exist yet, in a folder that does.
        #expect(WorktreeConfinement.resolve("src/new.txt", in: scratch.root) == root + "/src/new.txt")

        #expect(WorktreeConfinement.resolve("../outside/s.txt", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("src/../../outside", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("/etc/hosts", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve(".git/config", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("missing/dir/file", in: scratch.root) == nil)
    }

    @Test("symlinks leading out of the worktree, or into .git, are refused")
    func symlinkEscape() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: scratch.root + "/out", withDestinationPath: scratch.outside)
        try fm.createSymbolicLink(
            atPath: scratch.root + "/leak.txt", withDestinationPath: scratch.outside + "/s.txt")
        try fm.createSymbolicLink(atPath: scratch.root + "/g", withDestinationPath: scratch.root + "/.git")
        try fm.createSymbolicLink(atPath: scratch.root + "/inner", withDestinationPath: scratch.root + "/src")

        #expect(WorktreeConfinement.resolve("out/s.txt", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("out/new.txt", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("leak.txt", in: scratch.root) == nil)
        #expect(WorktreeConfinement.resolve("g/config", in: scratch.root) == nil)
        let root = try #require(WorktreeConfinement.realPath(scratch.root))
        #expect(WorktreeConfinement.resolve("inner/a.txt", in: scratch.root) == root + "/src/a.txt")
    }

    @Test("listings leave .git out and put folders first")
    func listing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Data().write(to: URL(fileURLWithPath: scratch.root + "/README.md"))
        let listing = try FilesDisk.list(scratch.root)
        #expect(listing.entries.map(\.name) == ["src", "README.md"])
        #expect(listing.entries[0].isDir)
    }

    @Test("reads carry a hash when whole, and are read-only when cut, binary, or not permitted")
    func reads() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let path = scratch.root + "/src/a.txt"

        let whole = try FilesDisk.read(path, maxBytes: 1024, canWrite: true)
        #expect(whole.bytes == Data("hello\n".utf8))
        #expect(whole.header.sha256 == TransferHash.sha256Hex(Data("hello\n".utf8)))
        #expect(whole.header.writable)
        #expect(!whole.header.truncated)

        let viewer = try FilesDisk.read(path, maxBytes: 1024, canWrite: false)
        #expect(!viewer.header.writable)

        let cut = try FilesDisk.read(path, maxBytes: 3, canWrite: true)
        #expect(cut.bytes == Data("hel".utf8))
        #expect(cut.header.truncated)
        #expect(cut.header.sha256 == nil)
        #expect(!cut.header.writable)

        let binaryPath = scratch.root + "/src/b.bin"
        try Data([0x89, 0x50, 0x00, 0x01]).write(to: URL(fileURLWithPath: binaryPath))
        let binary = try FilesDisk.read(binaryPath, maxBytes: 1024, canWrite: true)
        #expect(binary.header.isBinary)
        #expect(!binary.header.writable)

        let missing = try FilesDisk.read(scratch.root + "/src/none.txt", maxBytes: 1024, canWrite: true)
        #expect(missing.header.missing == true)
        #expect(missing.stamp == .missing)

        #expect(throws: (any Error).self) {
            try FilesDisk.read(scratch.root + "/src", maxBytes: 1024, canWrite: true)
        }
    }

    @Test("a save lands only on the version it started from, unless forced")
    func saves() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let url = URL(fileURLWithPath: scratch.root + "/src/a.txt")
        let base = TransferHash.sha256Hex(Data("hello\n".utf8))

        let first = FilesDisk.save(
            FileSaveRequest(baseSHA256: base, content: Data("one\n".utf8)),
            relative: "src/a.txt", root: scratch.root, inputSeq: 1)
        #expect(first.result.result == .ok)
        #expect(first.result.inputSeq == 1)
        #expect(first.result.sha256 == TransferHash.sha256Hex(Data("one\n".utf8)))
        #expect(first.stamp?.exists == true)
        #expect(try Data(contentsOf: url) == Data("one\n".utf8))

        // Still naming the old base: the agent's (here, our own) newer write wins.
        let stale = FilesDisk.save(
            FileSaveRequest(baseSHA256: base, content: Data("two\n".utf8)),
            relative: "src/a.txt", root: scratch.root, inputSeq: 2)
        #expect(stale.result.result == .conflict)
        #expect(stale.result.sha256 == first.result.sha256)
        #expect(stale.stamp == nil)
        #expect(try Data(contentsOf: url) == Data("one\n".utf8))

        let forced = FilesDisk.save(
            FileSaveRequest(baseSHA256: base, force: true, content: Data("two\n".utf8)),
            relative: "src/a.txt", root: scratch.root, inputSeq: 3)
        #expect(forced.result.result == .ok)
        #expect(try Data(contentsOf: url) == Data("two\n".utf8))

        // A new file names no base; one that appeared meanwhile conflicts.
        let created = FilesDisk.save(
            FileSaveRequest(baseSHA256: nil, content: Data("new".utf8)),
            relative: "src/new.txt", root: scratch.root, inputSeq: 4)
        #expect(created.result.result == .ok)
        let again = FilesDisk.save(
            FileSaveRequest(baseSHA256: nil, content: Data("newer".utf8)),
            relative: "src/new.txt", root: scratch.root, inputSeq: 5)
        #expect(again.result.result == .conflict)

        let escaped = FilesDisk.save(
            FileSaveRequest(baseSHA256: nil, force: true, content: Data("x".utf8)),
            relative: "../outside/s.txt", root: scratch.root, inputSeq: 6)
        #expect(escaped.result.result == .failed)
        #expect(try Data(contentsOf: URL(fileURLWithPath: scratch.outside + "/s.txt")) == Data("secret".utf8))
    }
}
