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

    /// macOS: with the clone off, the loop copies a sparse source (data at the end, and data at the start with a trailing
    /// hole) without expanding it: allocation below 1 MiB, the size of the source, the bytes of the source.
    /// Revert (j-holes): HostWriteSafety.swift `HeldFolderFiles.skipsHoles`: `true` → `false`: every byte is read and
    /// written, about 1 GiB is allocated and the allocation expectation fails. (The trailing-hole layout also fails if
    /// the final `ftruncate(descriptor, off_t(end))` is removed: the copy is then 4 bytes long.)
    @Test func theFallbackCopyKeepsHoles() throws {
        #if os(macOS)
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let size: Int64 = 1 << 30
        let layouts: [(name: String, offset: Int64, bytes: [UInt8])] = [
            ("tail", size - 4, Array("tail".utf8)), ("head", 0, Array("head".utf8)),
        ]
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            for layout in layouts {
                let sourcePath = scratch.path(layout.name + ".bin")
                try j5MakeSparse(sourcePath, size: size, data: [(offset: layout.offset, bytes: layout.bytes)])
                let source = try OpenedSourceFile.open(sourcePath)
                let clones = HostGitHeldPeak()
                let copied = try HeldFolderFiles.$testClonesDisabled.withValue(true) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(
                            named: layout.name, in: held, copyingFrom: source, mode: source.mode)
                    }
                }
                let copy = agent + "/" + layout.name
                #expect(clones.peak == 0, "\(layout.name): a clone was made")
                #expect(copied == size, "\(layout.name)")
                #expect(j5Size(copy) == size, "\(layout.name): size \(j5Size(copy))")
                #expect(j5Allocated(copy) < 1 << 20, "\(layout.name): expanded to \(j5Allocated(copy)) bytes")
                #expect(j5Read(copy, at: layout.offset, count: 4) == layout.bytes, "\(layout.name)")
                #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
            }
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

    /// A clone the volume refuses (`ENOTSUP`, `EOPNOTSUPP`, `EXDEV`, `EPERM`, `EINVAL`, `ENOSYS`, injected) falls back to
    /// the loop: the copy lands, no clone is counted, no temporary entry is left; any other errno (`EIO`) is the copy's
    /// failure and leaves nothing (macOS: on Linux no clone is tried, so this part is a pin).
    /// Revert (j-clone-fallback, macOS): HostWriteSafety.swift `cloneTemporary`, the `case ENOTSUP, EOPNOTSUPP, EXDEV, EPERM,
    /// EINVAL, ENOSYS: return nil` arm removed: the injected `ENOTSUP` is `.failed(ENOTSUP)` and the copy throws.
    @Test func aCloneTheVolumeRefusesFallsBackToTheLoop() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.txt")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: sourcePath))
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            // Round 6l (h3-int-6f-linux): the index is in the name, since on Linux `ENOTSUP == EOPNOTSUPP` (95) and a name
            // by the code alone collides on the second pass (`.exists`).
            for (index, code) in [ENOTSUP, EOPNOTSUPP, EXDEV, EPERM, EINVAL, ENOSYS].enumerated() {
                let clones = HostGitHeldPeak()
                let name = "refused-\(index)-\(code)"
                let copied = try HeldFolderFiles.$testCloneFailure.withValue(code) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(named: name, in: held, copyingFrom: source, mode: 0o640)
                    }
                }
                #expect(copied == 5, "errno \(code)")
                #expect(clones.peak == 0, "errno \(code): a clone was counted")
                #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/" + name)) == Data("hello".utf8))
                #expect(j5Permissions(agent + "/" + name) == 0o640)
            }
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
            #if canImport(Darwin)
            let failure = HeldFolderFiles.$testCloneFailure.withValue(EIO) {
                j5Failure { try HeldFolderFiles.createExclusive(named: "eio", in: held, copyingFrom: source, mode: 0o600) }
            }
            #expect(failure == .failed(EIO), "\(String(describing: failure))")
            #expect(j5Kind(agent + "/eio") == nil)
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
            #endif
        }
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

    /// A read-only (0444) and an executable (0755) source are copied with their permission bits, by the clone path and by
    /// the loop (the clone inherits the source's mode, so the clone's temporary entry is opened read-only for `fchmod` and
    /// `fsync`). Pin (it fails if the clone's temporary entry were opened for writing).
    @Test func aReadOnlySourceIsCopiedWithItsMode() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            for (index, mode) in [mode_t(0o444), mode_t(0o755)].enumerated() {
                let path = scratch.path("source-\(index).bin")
                try Data("bytes \(index)".utf8).write(to: URL(fileURLWithPath: path))
                #expect(chmod(path, mode) == 0)
                let source = try OpenedSourceFile.open(path)
                for loopOnly in [false, true] {
                    let name = "copy-\(index)-\(loopOnly)"
                    let copied = try HeldFolderFiles.$testClonesDisabled.withValue(loopOnly) {
                        try HeldFolderFiles.createExclusive(named: name, in: held, copyingFrom: source, mode: source.mode)
                    }
                    #expect(copied == Int64("bytes \(index)".utf8.count), Comment(rawValue: name))
                    #expect(j5Permissions(agent + "/" + name) == mode, Comment(rawValue: name))
                    #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/" + name)) == Data("bytes \(index)".utf8))
                }
            }
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
        }
    }

    /// A copy from a task that is already cancelled throws `.cancelled` and leaves nothing, on the loop (3 MiB, three
    /// chunks) and, on macOS, on the clone path.
    /// Revert (k-cancel for the loop): HostWriteSafety.swift `copyLoop`, the per-chunk line `if Task.isCancelled { throw
    /// HostFileFailure.cancelled }` removed: the loop copy completes and `c-loop` exists. (The 6i test runs the clone path
    /// on macOS, where the one check of `cloneTemporary` answers; this one forces the loop.) Revert (k-cancel for the
    /// clone, macOS): the `if Task.isCancelled` line of `cloneTemporary` removed: `c-clone` exists.
    @Test func aCancelledCopyLeavesNothingOnEveryPath() async throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.bin")
        try Data(repeating: 0x5A, count: 3 << 20).write(to: URL(fileURLWithPath: sourcePath))
        let trust = j5Trust([agent])
        let held = try HeldFolders.open(agent, trust: trust)
        let source = try OpenedSourceFile.open(sourcePath)
        let loop = await Task { () -> HostFileFailure? in
            withUnsafeCurrentTask { $0?.cancel() }
            return HeldFolderFiles.$testClonesDisabled.withValue(true) {
                j5Failure { try HeldFolderFiles.createExclusive(named: "c-loop", in: held, copyingFrom: source, mode: 0o644) }
            }
        }.value
        #expect(loop == .cancelled, "\(String(describing: loop))")
        #expect(j5Kind(agent + "/c-loop") == nil)
        #if os(macOS)
        let clone = await Task { () -> HostFileFailure? in
            withUnsafeCurrentTask { $0?.cancel() }
            return j5Failure { try HeldFolderFiles.createExclusive(named: "c-clone", in: held, copyingFrom: source, mode: 0o644) }
        }.value
        #expect(clone == .cancelled, "\(String(describing: clone))")
        #expect(j5Kind(agent + "/c-clone") == nil)
        #endif
        #expect(try FileManager.default.contentsOfDirectory(atPath: agent).isEmpty)
    }

    // MARK: K1-3 (H3-D200): the type before the open

    /// A FIFO at the source path, with a writer blocked in `open(O_WRONLY)`: `OpenedSourceFile.open` answers `.notRegular`
    /// WITHOUT opening it (a reader's open, even a non-blocking one, would release the writer), and the writer is still
    /// blocked afterwards. Also through a link whose target is the FIFO.
    /// Revert (j-stat-first): HostWriteSafety.swift `OpenedSourceFile.open`, the first `statFollowing` block and its
    /// `S_IFREG` guard removed: the non-blocking open releases the writer (`wasReleased` is true) before the `fstat`
    /// refuses the FIFO.
    @Test(.timeLimit(.minutes(1))) func aFifoSourceIsNotOpened() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let fifo = scratch.path("source.fifo")
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(symlink(fifo, scratch.path("source.link")) == 0)
        let writer = J5BlockedWriter(fifo: fifo)
        defer { writer.release() }
        #expect(j5Failure { try OpenedSourceFile.open(fifo) } == .notRegular)
        #expect(j5Failure { try OpenedSourceFile.open(scratch.path("source.link")) } == .notRegular)
        #expect(!writer.wasReleased(), "the source was opened before its type was known")
    }

    /// A manifest name that is a FIFO (or a link to one), read in follow mode (what the Build/Run detector does): refused
    /// `.notRegular`, never opened.
    /// Revert (j-stat-first, follow mode): HostWriteSafety.swift `SmallFileReads.readRegularFile(named:in:limit:
    /// finalLinkAllowed:)`, the `fstatat(folder.descriptor, name, &before, 0)` block and its `S_IFREG` guard removed: the
    /// non-blocking open releases the writer.
    @Test(.timeLimit(.minutes(1))) func aFifoManifestIsNotOpenedByTheFollowRead() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let fifo = scratch.path("pipe.fifo")
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(mkfifo(agent + "/Makefile", 0o600) == 0)
        #expect(symlink(fifo, agent + "/package.json") == 0)
        let trust = j5Trust([scratch.root])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let direct = J5BlockedWriter(fifo: agent + "/Makefile")
            defer { direct.release() }
            let viaLink = J5BlockedWriter(fifo: fifo)
            defer { viaLink.release() }
            #expect(j5Failure {
                try SmallFileReads.readRegularFile(named: "Makefile", in: held, limit: 4096, finalLinkAllowed: true)
            } == .notRegular)
            #expect(j5Failure {
                try SmallFileReads.readRegularFile(named: "package.json", in: held, limit: 4096, finalLinkAllowed: true)
            } == .notRegular)
            #expect(!direct.wasReleased(), "the manifest was opened before its type was known")
            #expect(!viaLink.wasReleased(), "the linked manifest was opened before its type was known")
        }
    }

    /// The race the non-blocking open is still for: a regular file that an agent replaces by a FIFO between the `stat` and the
    /// open (the DEBUG hook does it) is refused `.notRegular` without waiting for a writer, for the source and for the
    /// follow-mode manifest read: part K's FIFO watchdog (a writer's non-blocking open 5 s later succeeds only while a
    /// reader waits in `open`) finds no reader. With the `stat` first, this is the only proof of `O_NONBLOCK`.
    /// Revert (k-nonblock; restated in round 6j): HostWriteSafety.swift `HostWriteCalls.openFollowingNonBlocking`,
    /// `O_NONBLOCK` dropped from its `open` (source half), or from the follow-mode `openat(folder.descriptor, name,
    /// O_RDONLY | O_NONBLOCK | …)` of `SmallFileReads.readRegularFile` (manifest half): the open waits for the watchdog's
    /// writer (the test still ends) and `fired` is true. The 6i test `aFifoIsRefusedWithoutBlocking` no longer reaches the
    /// open (the `stat` refuses the FIFO first), so it no longer bites on that edit.
    @Test(.timeLimit(.minutes(2))) func aFifoSwappedInAfterTheStatIsNotWaitedFor() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)

            let source = scratch.path("source.bin")
            try Data("x".utf8).write(to: URL(fileURLWithPath: source))
            var sourceResult: HostFileFailure?
            let sourceFired = j5FifoWatchdogFired(source) {
                sourceResult = OpenedSourceFile.$testAfterStat.withValue({
                    _ = unlink(source)
                    _ = mkfifo(source, 0o600)
                }) {
                    j5Failure { try OpenedSourceFile.open(source) }
                }
            }
            #expect(sourceResult == .notRegular, "\(String(describing: sourceResult))")
            #expect(!sourceFired, "the source open waited for a writer")

            let manifest = agent + "/Makefile"
            try Data("build:\n".utf8).write(to: URL(fileURLWithPath: manifest))
            var readResult: HostFileFailure?
            let readFired = j5FifoWatchdogFired(manifest) {
                readResult = SmallFileReads.$testAfterStat.withValue({
                    _ = unlink(manifest)
                    _ = mkfifo(manifest, 0o600)
                }) {
                    j5Failure {
                        try SmallFileReads.readRegularFile(named: "Makefile", in: held, limit: 4096, finalLinkAllowed: true)
                    }
                }
            }
            #expect(readResult == .notRegular, "\(String(describing: readResult))")
            #expect(!readFired, "the follow-mode read waited for a writer")
        }
    }

    // MARK: K1-4: the by-path fallback is verified

    /// With the descriptor's own path unavailable (DEBUG seam), the card's path is the by-path answer only when it names
    /// the file that was opened: `link -> first.txt`, opened, then the link is swapped to `second.txt` before the fallback
    /// resolves it: `.notPlain`. Without the swap the fallback is accepted and is the real path of `first.txt`.
    /// Revert (j-realpath-verify): HostWriteSafety.swift `OpenedSourceFile.open`, `, SessionFileOpen.Identity(named) ==
    /// identity` removed from the fallback's `if`: the swapped path is accepted and the open succeeds.
    @Test func anUnverifiedFallbackPathIsRefused() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let first = scratch.path("first.txt")
        let second = scratch.path("second.txt")
        let link = scratch.path("link")
        try Data("one".utf8).write(to: URL(fileURLWithPath: first))
        try Data("two".utf8).write(to: URL(fileURLWithPath: second))
        #expect(symlink(first, link) == 0)

        let plain = try OpenedSourceFile.$testNoDescriptorPath.withValue(true) { try OpenedSourceFile.open(link) }
        #expect(HostPathBytes.same(plain.realPath, first), "\(plain.realPath)")

        let swapped = OpenedSourceFile.$testNoDescriptorPath.withValue(true) {
            OpenedSourceFile.$testBeforeFallbackRealPath.withValue({
                _ = unlink(link)
                _ = symlink(second, link)
            }) {
                j5Failure { try OpenedSourceFile.open(link) }
            }
        }
        #expect(swapped == .notPlain, "\(String(describing: swapped))")
    }

    // MARK: K1-5 (H3-D199): a volume with no exclusive rename

    /// The exclusive rename answering `ENOTSUP` (DEBUG seam standing in for exFAT, FAT, SMB): both forms of the create still
    /// land the file; and the fallback cannot replace an entry: a file, a dangling link and a FIFO at the name are each
    /// refused `.exists` and stay as they were (the link's target is not created).
    /// Revert (j-rename-fallback): HostWriteSafety.swift `moveIntoPlace`, the `catch let failure as
    /// SessionFileOpen.Failure where failure.code == ENOTSUP || failure.code == EINVAL { … }` arm removed: the first create
    /// throws `.failed(ENOTSUP)`.
    @Test func aVolumeWithoutExclusiveRenameStillGetsTheCopy() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.txt")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: sourcePath))
        try Data("keep".utf8).write(to: URL(fileURLWithPath: agent + "/taken"))
        let victim = scratch.path("victim")
        #expect(symlink(victim, agent + "/linked") == 0)
        #expect(mkfifo(agent + "/pipe", 0o600) == 0)
        let trust = j5Trust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            try HeldFolderFiles.$testExclusiveRenameUnsupported.withValue(true) {
                let copied = try HeldFolderFiles.createExclusive(
                    named: "plain", in: held, copyingFrom: source, mode: 0o644)
                #expect(copied == 5)
                try HeldFolderFiles.createExclusive(named: "contents", in: held, contents: Data("data".utf8))
                for name in ["taken", "linked", "pipe"] {
                    let result = j5Failure {
                        try HeldFolderFiles.createExclusive(named: name, in: held, copyingFrom: source, mode: 0o644)
                    }
                    #expect(result == .exists, "\(name): \(String(describing: result))")
                    let viaContents = j5Failure {
                        try HeldFolderFiles.createExclusive(named: name, in: held, contents: Data("x".utf8))
                    }
                    #expect(viaContents == .exists, "\(name): \(String(describing: viaContents))")
                }
            }
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/plain")) == Data("hello".utf8))
            #expect(j5Permissions(agent + "/plain") == 0o644)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/contents")) == Data("data".utf8))
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/taken")) == Data("keep".utf8))
            #expect(j5Kind(agent + "/linked") == S_IFLNK, "the planted link was replaced")
            #expect(j5Kind(victim) == nil, "written through the link")
            #expect(j5Kind(agent + "/pipe") == S_IFIFO, "the FIFO was replaced")
            #expect(j5Temporaries(agent).isEmpty, "\(j5Temporaries(agent))")
        }
    }

    // MARK: K1-7: `..`

    /// `<scratch>/alias/../x` with `alias -> <root>/sub` and `root` an agent-writable root: the kernel lands on `<root>/x`
    /// (inside), while the lexical path is `<scratch>/x` (outside). A raw path holding a `..` component is asked as inside.
    /// A plain outside path without `..` is still outside.
    /// Revert (j-dotdot): HostWriteSafety.swift `AgentWritableFolders.contains`, the line `if HostPathBytes.components(path)
    /// .contains(where: { HostPathBytes.same($0, "..") }) { return true }` removed: the alias path answers false.
    @Test func aDotDotAfterALinkCountsAsInside() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let root = try scratch.folder("root")
        _ = try scratch.folder("root/sub")
        #expect(symlink(root + "/sub", scratch.path("alias")) == 0)
        let trust = j5Trust([root])
        HostGitTrust.$override.withValue(trust) {
            #expect(AgentWritableFolders.contains(scratch.path("alias") + "/../x", trust: trust))
            #expect(AgentWritableFolders.contains(scratch.path("a/../x"), trust: trust))
            #expect(!AgentWritableFolders.contains(scratch.path("x"), trust: trust))
            #expect(AgentWritableFolders.contains(root + "/sub/y", trust: trust))
        }
    }

    // MARK: F-1 (H3-D200): the editor's reader

    /// `HostFileReads.readRegularFile(atPath:limit:)` on a FIFO named like a file (with a writer blocked in `open`): throws
    /// the not-regular error at once, never opens it, and the writer stays blocked.
    /// Revert (j-editor-fifo): HostWriteSafety.swift `HostFileReads.readRegularFile` body replaced by `return try
    /// Data(contentsOf: URL(fileURLWithPath: path))`: the read opens the FIFO (released by the blocked writer), returns no
    /// bytes and throws nothing.
    @Test(.timeLimit(.minutes(1))) func theEditorsReaderNeverOpensAFifo() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let fifo = scratch.path("README.md")
        #expect(mkfifo(fifo, 0o600) == 0)
        let writer = J5BlockedWriter(fifo: fifo)
        defer { writer.release() }
        let error = j5Error { _ = try HostFileReads.readRegularFile(atPath: fifo, limit: 2 << 20) }
        #expect(error.map { HostFileReads.isNotRegular($0) } == true, "\(String(describing: error))")
        #expect(!writer.wasReleased(), "the reader opened the pipe")
    }

    /// The reader's other answers: a regular file (and a link to one) is read in full up to its limit; one byte over is
    /// `isTooLarge` before a byte is read; an empty file is empty data; a folder is not regular; a missing file is neither.
    /// Pin.
    @Test func theEditorsReaderReadsARegularFileUpToItsLimit() throws {
        let scratch = try J5Scratch()
        defer { scratch.cleanup() }
        let plain = scratch.path("plain.txt")
        try Data("0123456789".utf8).write(to: URL(fileURLWithPath: plain))
        try Data().write(to: URL(fileURLWithPath: scratch.path("empty.txt")))
        #expect(symlink(plain, scratch.path("link.txt")) == 0)
        _ = try scratch.folder("folder")
        #expect(try HostFileReads.readRegularFile(atPath: plain, limit: 10) == Data("0123456789".utf8))
        #expect(try HostFileReads.readRegularFile(atPath: scratch.path("link.txt"), limit: 100) == Data("0123456789".utf8))
        #expect(try HostFileReads.readRegularFile(atPath: scratch.path("empty.txt"), limit: 0) == Data())
        let tooLarge = j5Error { _ = try HostFileReads.readRegularFile(atPath: plain, limit: 9) }
        #expect(tooLarge.map { HostFileReads.isTooLarge($0) } == true, "\(String(describing: tooLarge))")
        let folder = j5Error { _ = try HostFileReads.readRegularFile(atPath: scratch.path("folder"), limit: 100) }
        #expect(folder.map { HostFileReads.isNotRegular($0) } == true, "\(String(describing: folder))")
        let missing = j5Error { _ = try HostFileReads.readRegularFile(atPath: scratch.path("gone"), limit: 100) }
        #expect(missing != nil)
        #expect(missing.map { HostFileReads.isNotRegular($0) || HostFileReads.isTooLarge($0) } == false)
    }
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

/// The error the call threw; nil when it returned.
private func j5Error(_ body: () throws -> Void) -> Error? {
    do {
        try body()
        return nil
    } catch {
        return error
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func j5Kind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The permission bits of the entry at `path` (`lstat`), or nil.
private func j5Permissions(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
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

/// Part K's FIFO watchdog (section 5): 5 s after the start, `open(fifo, O_WRONLY | O_NONBLOCK)`; it succeeds only while a
/// reader holds the FIFO open (or waits in its `open`), and then sets the flag and closes. `body` runs meanwhile; the
/// function then waits (bounded, 60 s) for the watchdog to have run and answers the flag.
private func j5FifoWatchdogFired(_ fifo: String, during body: () -> Void) -> Bool {
    let flag = J5Flag()
    let ran = DispatchSemaphore(value: 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 {
            flag.fire()
            _ = close(descriptor)
        }
        ran.signal()
    }
    body()
    _ = ran.wait(timeout: .now() + 60)
    return flag.value
}

/// A writer blocked in `open(fifo, O_WRONLY)` on a background thread: anything that opens the FIFO for reading (even with
/// `O_NONBLOCK`) releases it. `wasReleased` asks whether it was (waits up to a second); `release` opens the FIFO for
/// reading itself, so the thread always ends.
private final class J5BlockedWriter: @unchecked Sendable {
    private let fifo: String
    private let opened = DispatchSemaphore(value: 0)
    private let ended = DispatchSemaphore(value: 0)

    init(fifo: String) {
        self.fifo = fifo
        let started = DispatchSemaphore(value: 0)
        let opened = self.opened
        let ended = self.ended
        DispatchQueue.global().async {
            started.signal()
            let descriptor = open(fifo, O_WRONLY)
            if descriptor >= 0 {
                opened.signal()
                _ = close(descriptor)
            }
            ended.signal()
        }
        started.wait()
        // The thread is about to be (or already is) inside `open`; the pause lets it get there. A thread that has not got
        // there yet can only make a reverted build pass, never a good one fail.
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// True when the writer's `open` returned within `seconds` because something opened the FIFO for reading.
    func wasReleased(within seconds: Double = 1) -> Bool {
        opened.wait(timeout: .now() + seconds) == .success
    }

    /// Opens the FIFO for reading until the writer's thread has ended (bounded), then closes it.
    func release() {
        let reader = open(fifo, O_RDONLY | O_NONBLOCK)
        _ = ended.wait(timeout: .now() + 10)
        if reader >= 0 { _ = close(reader) }
    }
}

/// The watchdog's flag.
private final class J5Flag: Sendable {
    private let fired = Mutex<Bool>(false)
    func fire() { fired.withLock { $0 = true } }
    var value: Bool { fired.withLock { $0 } }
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
