// Round 6j, writer 6j-W5 (`h3-6j-plan.md` section 4 "6j-W5", findings K1-2, K1-3, K1-4, K1-5, K1-7, F-1; report
// `.orchestra-notes/h3-6j-w5.md`): the clone-first copy and its fallback loop, the stat-first source and manifest reads,
// the verified by-path fallback, the exclusive-rename fallback, `..` in the agent-writable question, and the editor's
// bounded reader. Every test works in a throwaway scratch folder named `nucleic-tests-6j5-<8 hex>` under
// `NSTemporaryDirectory()` (resolved with `realpath`, removed in `defer`), with an injected trust snapshot; never the
// real home, the real data root or the real control base (the suite also carries `.hostGitTestTrust`, which installs the
// process guards and a scratch data root). No test opens a device, and none writes outside its scratch folder, also not
// under a revert. Sparse files are made with `ftruncate` and a few bytes and only for the size tests. The proof of each test
// is a value, an error case or the entries of a folder, never an elapsed time; the one bounded wait is part K's FIFO
// watchdog form: a writer blocked in `open(O_WRONLY)` is released by anything that opens the pipe for reading, and the test
// asks whether it was (one second). Each test names the one edit that makes it fail, or says "Pin".
#if DEBUG && !os(Windows)
import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6j (6j-W5): host-write helpers", .serialized, .hostGitTestTrust)
struct HostWriteSafetyRoundSixJTests {
    // MARK: K1-2 (H3-D198): the clone and the loop

    /// macOS: a source `ftruncate`d to 1 GiB with 4 bytes at its end is copied by ONE clone: the copy has the size and
    /// the bytes of the source, its allocation is below 1 MiB, and the DEBUG clone counter says 1.
    /// Revert (j-clone): HostWriteSafety.swift `HeldFolderFiles.clonesFirst`: `true` → `false`: the loop copies, the
    /// counter is 0 and the first expectation on it fails (the loop skips holes too, so the allocation alone would not
    /// show it).
    @Test func aCopyOfASparseFileStaysSparse() throws {
        #if os(macOS)
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("sparse.bin")
        let size: Int64 = 1 << 30
        try j5MakeSparse(sourcePath, size: size, data: [(offset: size - 4, bytes: Array("tail".utf8))])
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            #expect(source.byteCount == size)
            #expect(j5Allocated(sourcePath) < 1 << 20, "the fixture is not sparse on this volume")
            let clones = HostGitHeldPeak()
            let copied = try HeldFolderFiles.$testClones.withValue(clones) {
                try HeldFolderFiles.createExclusive(named: "copy", in: held, copyingFrom: source, mode: source.mode)
            }
            #expect(clones.peak == 1, "the copy was not made by a clone")
            #expect(copied == size)
            #expect(j5Size(agent + "/copy") == size)
            #expect(j5Allocated(agent + "/copy") < 1 << 20, "the copy was expanded: \(j5Allocated(agent + "/copy")) bytes")
            #expect(j5Read(agent + "/copy", at: size - 4, count: 4) == Array("tail".utf8))
            #expect(j5Read(agent + "/copy", at: 0, count: 4) == [0, 0, 0, 0])
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
        }
        #endif
    }

    /// macOS: the temporary name the clone would use is a DANGLING link to `<scratch>/victim` (planted through the DEBUG
    /// name seam). The clone must not follow it: `victim` is never created, the planted link is left alone, and the copy
    /// lands at its name (the clone answered `EEXIST` and the next random name was used).
    /// Revert (j-clone-nofollow): HostWriteSafety.swift `HeldFolderFiles.cloneNoFollow`: `0x0001` → `0` (measured, facts2
    /// C(2): flags 0 follows the dangling link and creates `victim`): `victim` exists and the create throws.
    @Test func aCloneNeverFollowsALinkAtItsTemporaryName() throws {
        #if os(macOS)
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.txt")
        try Data("payload".utf8).write(to: URL(fileURLWithPath: sourcePath))
        let victim = scratch.path("victim")
        let temporaryName = ".nucleic-new-fixed-" + j5Hex()
        #expect(symlink(victim, agent + "/" + temporaryName) == 0)
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            let clones = HostGitHeldPeak()
            let outcome = HeldFolderFiles.$testFirstTemporaryName.withValue(temporaryName) {
                HeldFolderFiles.$testClones.withValue(clones) {
                    j5Failure { try HeldFolderFiles.createExclusive(named: "copy", in: held, copyingFrom: source, mode: 0o644) }
                }
            }
            #expect(j5Kind(victim) == nil, "the clone was made through the link at its temporary name")
            #expect(outcome == nil, "\(String(describing: outcome))")
            #expect(clones.peak == 1)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/copy")) == Data("payload".utf8))
            #expect(j5Kind(agent + "/" + temporaryName) == S_IFLNK, "the planted link was removed or replaced")
            #expect(j5Temporaries(agent) == [temporaryName], "\(j5Temporaries(agent))")
        }
        #endif
    }

    /// A source that grew after the open (4 bytes appended) is copied up to its size AT the open, by the clone path and by
    /// the loop alike: 5 bytes, no clone counted for the discarded (9-byte) clone, no temporary entry left. A source
    /// replaced by a rename after the open is copied from the OPENED file (the loop reads the held descriptor, never the
    /// path).
    /// Revert (j-clone-grown, macOS): HostWriteSafety.swift `cloneTemporary`, the `if Int64(info.st_size) >
    /// source.byteCount { … return nil }` block removed: the 9-byte clone is installed and the copy has 9 bytes. Revert
    /// (k-once, both platforms): `copyLoop` reads the source by its path (`open(source.realPath, O_RDONLY)`) instead of
    /// `source.descriptor`: the replaced source's copy is `abcdefghi`. (The 6i test of the same name runs the clone path on
    /// macOS; this one runs the loop there too.)
    @Test func aGrownOrReplacedSourceIsCopiedFromTheOpenedFileUpToItsSize() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            for loopOnly in [false, true] {
                let tag = loopOnly ? "loop" : "auto"
                let grown = scratch.path("grown-\(tag).txt")
                try Data("12345".utf8).write(to: URL(fileURLWithPath: grown))
                let grownSource = try OpenedSourceFile.open(grown)
                let appender = open(grown, O_WRONLY | O_APPEND)
                #expect(appender >= 0)
                _ = "6789".withCString { write(appender, $0, 4) }
                _ = close(appender)
                let clones = HostGitHeldPeak()
                let copiedGrown = try HeldFolderFiles.$testClonesDisabled.withValue(loopOnly) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(
                            named: "grown-\(tag)", in: held, copyingFrom: grownSource, mode: grownSource.mode)
                    }
                }
                #expect(copiedGrown == 5, "\(tag)")
                #expect(clones.peak == 0, "\(tag): the clone of a grown source was kept")
                #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/grown-\(tag)")) == Data("12345".utf8), "\(tag)")

                let replaced = scratch.path("replaced-\(tag).txt")
                try Data("12345".utf8).write(to: URL(fileURLWithPath: replaced))
                let replacedSource = try OpenedSourceFile.open(replaced)
                let next = scratch.path("replaced-\(tag).next")
                try Data("abcdefghi".utf8).write(to: URL(fileURLWithPath: next))
                #expect(rename(next, replaced) == 0)
                let copiedReplaced = try HeldFolderFiles.$testClonesDisabled.withValue(loopOnly) {
                    try HeldFolderFiles.createExclusive(
                        named: "replaced-\(tag)", in: held, copyingFrom: replacedSource, mode: replacedSource.mode)
                }
                #expect(copiedReplaced == 5, "\(tag)")
                #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/replaced-\(tag)")) == Data("12345".utf8), "\(tag)")
            }
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
        }
    }

    // MARK: K1-3 (H3-D200): the type before the open

    // MARK: K1-4: the by-path fallback is verified

    // MARK: K1-5 (H3-D199): a volume with no exclusive rename

    // MARK: K1-7: `..`

    // MARK: F-1 (H3-D200): the editor's reader

}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func j5Hex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func j5Trust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The `HostFileFailure` the call threw; nil when it returned; `.failed(Int32.min)` for any other error.
private func j5Failure<T>(_ body: () throws -> T) -> HostFileFailure? {
    do {
        _ = try body()
        return nil
    } catch let failure as HostFileFailure {
        return failure
    } catch {
        return .failed(Int32.min)
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func j5Kind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// `st_size` of `path` (`stat`), or -1.
private func j5Size(_ path: String) -> Int64 {
    var info = stat()
    guard stat(path, &info) == 0 else { return -1 }
    return Int64(info.st_size)
}

/// The bytes allocated to `path` (`st_blocks * 512`), or `Int64.max`.
private func j5Allocated(_ path: String) -> Int64 {
    var info = stat()
    guard stat(path, &info) == 0 else { return Int64.max }
    return Int64(info.st_blocks) * 512
}

/// `count` bytes of `path` at `offset` (`pread`); empty when it cannot be read.
private func j5Read(_ path: String, at offset: Int64, count: Int) -> [UInt8] {
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0 else { return [] }
    defer { _ = close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: count)
    let got = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, off_t(offset)) }
    return got == count ? buffer : []
}

/// A new file of `size` bytes holding only `data` (made with `ftruncate`, so the rest is a hole).
private func j5MakeSparse(_ path: String, size: Int64, data: [(offset: Int64, bytes: [UInt8])]) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw J5SetupFailure() }
    defer { _ = close(descriptor) }
    guard ftruncate(descriptor, off_t(size)) == 0 else { throw J5SetupFailure() }
    for piece in data {
        let written = piece.bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, off_t(piece.offset)) }
        guard written == piece.bytes.count else { throw J5SetupFailure() }
    }
}

/// The temporary entries a create leaves behind in `folder`.
private func j5Temporaries(_ folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(".nucleic-new-") }.sorted()
}

private struct J5SetupFailure: Error {}

/// A scratch folder `nucleic-tests-6j5-<8 hex>` under `NSTemporaryDirectory()`: `root` its `realpath` (on macOS the
/// `/private/var/…` spelling). Removed by `cleanup`, only when its name is ours.
private struct J5Scratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j5-" + j5Hex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw J5SetupFailure() }
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6j5-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
