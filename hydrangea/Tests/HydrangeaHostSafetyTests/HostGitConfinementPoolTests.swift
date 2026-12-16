import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The scratch-area pool on a real file system (a temporary data root; POSIX, so Linux and macOS).
@Suite("HostGitConfinement pool", .serialized)
struct HostGitConfinementPoolTests {
    /// A temporary data root, a repository folder, and a pool over them; removed by `remove()`.
    struct Fixture {
        let folder: ConfinementTemporaryFolder
        let dataRoot: String
        let repository: String
        let roots: [String]

        init(roots: [String]? = nil) throws {
            folder = try ConfinementTemporaryFolder()
            dataRoot = folder.path + "/data"
            repository = folder.path + "/P/.git"
            try FileManager.default.createDirectory(atPath: dataRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: repository, withIntermediateDirectories: true)
            self.roots = roots ?? [folder.path + "/P"]
        }

        func pool(launch: String = "aaaaaaaaaaaaaaaa") -> HostGitConfinementPool {
            let roots = self.roots
            return HostGitConfinementPool(
                dataRoot: URL(fileURLWithPath: dataRoot), launchID: launch, rootSource: { roots })!
        }

        var keyFolder: String {
            dataRoot + "/host-git/confine/" + HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: repository)
        }

        func entries(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        }

        func remove() {
            folder.remove()
        }
    }

    @Test func sha256MatchesTheStandardVectors() {
        #expect(HostGitConfinementDigest.hex(HostGitConfinementDigest.sha256([]))
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(HostGitConfinementDigest.hex(HostGitConfinementDigest.sha256(Array("abc".utf8)))
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(HostGitConfinementDigest.hex(HostGitConfinementDigest.sha256(Array(
            "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)))
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(HostGitConfinementDigest.hex(HostGitConfinementDigest.sha256(Array(repeating: 0x61, count: 1_000_000)))
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
        #expect(HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: "/p/.git").utf8.count == 32)
    }

    @Test func theLowestFreeAreaIsLeasedWithItsFolders() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let area = try #require(pool.lease(repository: fixture.repository))
        #expect(area.path == fixture.keyFolder + "/aaaaaaaaaaaaaaaa-0")
        #expect(fixture.entries(area.path) == ["tmp"])
        #expect(area.freshPath.hasPrefix(fixture.keyFolder + "/aaaaaaaaaaaaaaaa-f"))
        #expect(fixture.entries(area.freshPath) == ["args", "tmp"])
        #expect(area.argumentsFolder == area.freshPath + "/args")
        #expect(area.repositoryKey == HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: fixture.repository))
        var info = stat()
        #expect(lstat(fixture.dataRoot + "/host-git/confine", &info) == 0 && info.st_mode & 0o777 == 0o700)
        area.release()
        // Released: the same slot comes back, emptied; the fresh folder is gone and never reused.
        let again = try #require(pool.lease(repository: fixture.repository))
        #expect(again.path == area.path)
        #expect(again.freshPath != area.freshPath)
        #expect(!FileManager.default.fileExists(atPath: area.freshPath))
        again.release()
    }

    @Test func fourLeasesThenAOneOffArea() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let areas = (0..<4).compactMap { _ in pool.lease(repository: fixture.repository) }
        #expect(areas.map { HostGitConfinementPaths.lastComponent($0.path) }
            == (0..<4).map { "aaaaaaaaaaaaaaaa-\($0)" })
        #expect(Set(areas.map(\.path)).count == 4)
        let lines = LockedLines()
        let oneOff = try #require(HostGitConfinementLog.$testSink.withValue(lines.append) {
            pool.lease(repository: fixture.repository)
        })
        #expect(HostGitConfinementPaths.lastComponent(oneOff.path) == "aaaaaaaaaaaaaaaa-x1")
        #expect(lines.all == ["hostgit.confine.pool oneoff=1"])
        #expect(pool.counts.oneOffs == 1)
        oneOff.release()
        #expect(!FileManager.default.fileExists(atPath: oneOff.path))
        #expect(!FileManager.default.fileExists(atPath: oneOff.path + ".lock"))
        // A released slot is the next one handed out.
        areas[2].release()
        let next = try #require(pool.lease(repository: fixture.repository))
        #expect(next.path == areas[2].path)
        next.release()
        for area in areas { area.release() }
    }

    @Test func areasOfTwoRepositoriesNeverMix() throws {
        let fixture = try Fixture(roots: [])
        defer { fixture.remove() }
        let other = fixture.folder.path + "/Q/.git"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        let pool = fixture.pool()
        let first = try #require(pool.lease(repository: fixture.repository))
        let second = try #require(pool.lease(repository: other))
        #expect(first.repositoryKey != second.repositoryKey)
        #expect(HostGitConfinementPaths.parent(first.path) != HostGitConfinementPaths.parent(second.path))
        // Both are slot 0 of their own repository.
        #expect(HostGitConfinementPaths.lastComponent(second.path) == "aaaaaaaaaaaaaaaa-0")
        first.release()
        second.release()
    }

    @Test func releaseDoesNotFollowALinkPlantedInTheArea() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let area = try #require(pool.lease(repository: fixture.repository))
        // Outside: a folder with a file; inside the area: links to both, a nested folder, a FIFO, a file.
        let outside = fixture.folder.path + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: outside + "/keep", contents: Data("keep".utf8)))
        try FileManager.default.createSymbolicLink(atPath: area.path + "/tmp/dirlink", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(
            atPath: area.path + "/tmp/filelink", withDestinationPath: outside + "/keep")
        try FileManager.default.createDirectory(atPath: area.path + "/tmp/a/b/c", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: area.path + "/tmp/a/b/c/f", contents: Data("x".utf8)))
        #expect(mkfifo(area.path + "/tmp/fifo", 0o600) == 0)
        #expect(FileManager.default.createFile(atPath: area.path + "/stray", contents: Data("x".utf8)))
        area.release()
        // The area is empty again (a fresh tmp/), the link targets survive untouched.
        #expect(fixture.entries(area.path) == ["tmp"])
        #expect(fixture.entries(area.path + "/tmp") == [])
        #expect(fixture.entries(outside) == ["keep"])
        #expect(FileManager.default.contents(atPath: outside + "/keep") == Data("keep".utf8))
        #expect(pool.counts.retired == 0)
    }

    @Test func anAreaThatCannotBeEmptiedIsRetired() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let area = try #require(pool.lease(repository: fixture.repository))
        // Deeper than the emptying descends: it cannot be emptied, so the area is retired.
        let deep = area.path + "/tmp" + String(repeating: "/d", count: HostGitConfinementPool.maximumDepth + 2)
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        area.release()
        #expect(pool.counts.retired == 1)
        let next = try #require(pool.lease(repository: fixture.repository))
        #expect(HostGitConfinementPaths.lastComponent(next.path) == "aaaaaaaaaaaaaaaa-0r1")
        #expect(next.path != area.path)
        next.release()
    }

    #if canImport(Darwin)
    /// Fix round 1 (review R1-L3): a leftover sets the user's immutable or append-only flag (it may: `file-write-flags`
    /// is part of `file-write*` in the area) on files and folders of its area. The area is still emptied, by descriptor,
    /// and reused: not retired, and nothing stays on disk. The same for an ended launch's area at the sweep.
    @Test func anAreaWithLockedFilesIsStillEmptiedAndReused() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // On every path (also when the code under test failed to clear them): no locked file is left behind.
        defer {
            if let walker = FileManager.default.enumerator(atPath: fixture.folder.path) {
                for case let relative as String in walker { lchflags(fixture.folder.path + "/" + relative, 0) }
            }
        }
        let pool = fixture.pool()
        let area = try #require(pool.lease(repository: fixture.repository))
        func lock(_ path: String, _ flags: Int32) { #expect(chflags(path, UInt32(flags)) == 0, "\(path)") }
        try FileManager.default.createDirectory(atPath: area.path + "/tmp/d", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: area.path + "/tmp/d/f", contents: Data("x".utf8)))
        #expect(FileManager.default.createFile(atPath: area.path + "/tmp/a", contents: Data("x".utf8)))
        try FileManager.default.createSymbolicLink(atPath: area.path + "/tmp/l", withDestinationPath: "/nonexistent")
        lock(area.path + "/tmp/d/f", UF_IMMUTABLE)
        lock(area.path + "/tmp/a", UF_APPEND)
        #expect(lchflags(area.path + "/tmp/l", UInt32(UF_IMMUTABLE)) == 0)
        lock(area.path + "/tmp/d", UF_IMMUTABLE)
        lock(area.path + "/tmp", UF_IMMUTABLE)
        area.release()
        #expect(pool.counts.retired == 0)
        #expect(fixture.entries(area.path) == ["tmp"])
        #expect(fixture.entries(area.path + "/tmp") == [])
        let again = try #require(pool.lease(repository: fixture.repository))
        #expect(again.path == area.path)
        again.release()
        // An ended launch's area holding a locked file: the next launch's sweep removes it and counts nothing left.
        do {
            let ended = fixture.pool(launch: "1111111111111111")
            let endedArea = try #require(ended.lease(repository: fixture.repository))
            #expect(FileManager.default.createFile(atPath: endedArea.path + "/tmp/k", contents: Data("x".utf8)))
            lock(endedArea.path + "/tmp/k", UF_IMMUTABLE)
            // The lease ends without its emptying (a crash): its lock is free once the pool is gone.
            close(endedArea.lease!.lockDescriptor)
            endedArea.released.store(true, ordering: .releasing)
        }
        let lines = LockedLines()
        let removed = HostGitConfinementLog.$testSink.withValue(lines.append) {
            fixture.pool(launch: "3333333333333333").sweep()
        }
        #expect(removed >= 1)
        #expect(lines.all.last?.hasSuffix(" left=0") == true, "\(lines.all)")
        #expect(!fixture.entries(fixture.keyFolder).contains("1111111111111111-0"))
    }
    #endif

    /// Fix round 1 (R1-L1, the supervisor's ruling): `init` and `clone` lease with their stage (which may not exist
    /// yet); the area is a one-off in a key folder of its own, keyed as `decide` keys the stage, and both are gone after
    /// release. A crash's leftover of such a lease is removed by the next launch's sweep. Nothing accumulates.
    @Test func aStagesAreaServesOneCallAndLeavesNothing() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(
            atPath: fixture.dataRoot + "/host-git/staging", withIntermediateDirectories: true)
        let pool = fixture.pool()
        let stage = fixture.dataRoot + "/host-git/staging/call-1"       // not made yet: init and clone make it
        let area = try #require(pool.lease(repository: stage))
        let key = HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: stage)
        #expect(area.repositoryKey == key)
        #expect(HostGitConfinementPaths.lastComponent(area.path).hasPrefix("aaaaaaaaaaaaaaaa-x"))
        let keyFolder = fixture.dataRoot + "/host-git/confine/" + key
        #expect(FileManager.default.fileExists(atPath: keyFolder))
        area.release()
        #expect(!FileManager.default.fileExists(atPath: keyFolder), "the stage's key folder is removed at release")
        #expect(pool.counts.oneOffs == 0, "a stage's area is no pool overflow")
        // A repository's lease is pooled as before.
        let pooled = try #require(pool.lease(repository: fixture.repository))
        #expect(HostGitConfinementPaths.lastComponent(pooled.path) == "aaaaaaaaaaaaaaaa-0")
        pooled.release()
        // A crash: a stage lease of an ended launch never released; the next launch's sweep removes all of it.
        do {
            let ended = fixture.pool(launch: "1111111111111111")
            let crashed = try #require(ended.lease(repository: fixture.dataRoot + "/host-git/staging/call-2"))
            close(crashed.lease!.lockDescriptor)
            crashed.released.store(true, ordering: .releasing)
        }
        let crashedKey = HostGitConfinementPool.repositoryKey(
            resolvedCommonDirectory: fixture.dataRoot + "/host-git/staging/call-2")
        #expect(FileManager.default.fileExists(atPath: fixture.dataRoot + "/host-git/confine/" + crashedKey))
        fixture.pool(launch: "3333333333333333").sweep()
        #expect(!FileManager.default.fileExists(atPath: fixture.dataRoot + "/host-git/confine/" + crashedKey))
    }

    @Test func aLockHeldByAnotherOpenFileBlocksReuse() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let area = try #require(pool.lease(repository: fixture.repository))
        area.release()
        // Another process (here: another open file description, which `flock` treats alike) holds slot 0's lock.
        let holder = open(area.path + ".lock", O_RDWR | O_CLOEXEC)
        #expect(holder >= 0)
        defer { close(holder) }
        #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
        let next = try #require(pool.lease(repository: fixture.repository))
        #expect(next.path != area.path)
        // While a lease holds its lock, nobody else can take it.
        let probe = open(next.path + ".lock", O_RDWR | O_CLOEXEC)
        #expect(probe >= 0)
        #expect(flock(probe, LOCK_EX | LOCK_NB) != 0)
        close(probe)
        next.release()
    }

    @Test func theSweepRemovesOnlyFreeAreasOfEndedLaunches() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // An ended launch: its pool (and every area holding it) is gone, its areas and a fresh folder are left.
        var endedPath = ""
        var endedHeldPath = ""
        var holder: Int32 = -1
        do {
            let ended = fixture.pool(launch: "1111111111111111")
            let endedArea = try #require(ended.lease(repository: fixture.repository))
            let endedHeld = try #require(ended.lease(repository: fixture.repository))
            endedPath = endedArea.path
            endedHeldPath = endedHeld.path
            // Simulate a crash: the held area's lock stays held by an open file of "another process".
            holder = open(endedHeld.path + ".lock", O_RDWR | O_CLOEXEC)
            endedArea.release()
            endedHeld.release()
        }
        #expect(holder >= 0)
        defer { close(holder) }
        #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
        try FileManager.default.createDirectory(atPath: fixture.keyFolder + "/1111111111111111-f99/tmp",
                                                withIntermediateDirectories: true)
        // A running launch: its liveness lock is held, so even its idle areas stay.
        let running = fixture.pool(launch: "2222222222222222")
        let runningArea = try #require(running.lease(repository: fixture.repository))
        runningArea.release()

        let pool = fixture.pool(launch: "3333333333333333")
        let removed = pool.sweep()
        #expect(removed == 2)
        let left = fixture.entries(fixture.keyFolder)
        #expect(!left.contains(HostGitConfinementPaths.lastComponent(endedPath)))
        #expect(!left.contains("1111111111111111-f99"))
        #expect(left.contains(HostGitConfinementPaths.lastComponent(endedHeldPath)))
        #expect(left.contains(HostGitConfinementPaths.lastComponent(runningArea.path)))
        #expect(!fixture.entries(fixture.dataRoot + "/host-git/confine").contains("1111111111111111.live"))
        #expect(fixture.entries(fixture.dataRoot + "/host-git/confine").contains("2222222222222222.live"))
        _ = running
    }

    @Test func anEmptyRepositoryFolderIsRemovedBySweep() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        do {
            let ended = fixture.pool(launch: "1111111111111111")
            ended.lease(repository: fixture.repository)?.release()
        }
        #expect(FileManager.default.fileExists(atPath: fixture.keyFolder))
        fixture.pool(launch: "3333333333333333").sweep()
        #expect(!FileManager.default.fileExists(atPath: fixture.keyFolder))
    }

    @Test func theDataRootInsideARootGivesNoArea() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = HostGitConfinementPool(
            dataRoot: URL(fileURLWithPath: fixture.dataRoot), launchID: "aaaaaaaaaaaaaaaa",
            rootSource: { [fixture] in [fixture.folder.path] })!
        #expect(pool.lease(repository: fixture.repository) == nil)
        #expect(pool.leaseSelfTestFolder() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.dataRoot + "/host-git"))
        // A root inside the host-git folder is refused too.
        try FileManager.default.createDirectory(atPath: fixture.dataRoot + "/host-git/x", withIntermediateDirectories: true)
        let inner = HostGitConfinementPool(
            dataRoot: URL(fileURLWithPath: fixture.dataRoot), launchID: "aaaaaaaaaaaaaaaa",
            rootSource: { [fixture] in [fixture.dataRoot + "/host-git/x"] })!
        #expect(inner.lease(repository: fixture.repository) == nil)
    }

    @Test func aFolderWithTheWrongOwnerModeIsNotUsed() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(atPath: fixture.dataRoot + "/host-git/confine",
                                                withIntermediateDirectories: true)
        #expect(chmod(fixture.dataRoot + "/host-git/confine", 0o777) == 0)
        #expect(fixture.pool().lease(repository: fixture.repository) == nil)
        // A link in place of the folder is not followed.
        try FileManager.default.removeItem(atPath: fixture.dataRoot + "/host-git/confine")
        let elsewhere = fixture.folder.path + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fixture.dataRoot + "/host-git/confine",
                                                   withDestinationPath: elsewhere)
        #expect(fixture.pool().lease(repository: fixture.repository) == nil)
        #expect(fixture.entries(elsewhere) == [])
    }

    @Test func anAreaDroppedWithoutReleaseGoesBack() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        var path = ""
        do {
            let area = try #require(pool.lease(repository: fixture.repository))
            path = area.path
        }
        let again = try #require(pool.lease(repository: fixture.repository))
        #expect(again.path == path)
        again.release()
    }

    /// `start` installs the root source ONCE: a second call with another source and another data root changes nothing.
    /// (A state of its own over a temporary data root; the process-wide `shared` instance is never started.)
    @Test func startInstallsTheRootSourceOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let state = HostGitConfinementState(settings: HostGitConfinementState.Settings())
        #expect(state.roots() == HostGitConfinementRoots(policyPaths: []))
        let first = fixture.folder.path + "/P"
        await state.start(dataRoot: URL(fileURLWithPath: fixture.dataRoot), helperPath: nil, agentWritableRoots: { [first] })
        let lines = LockedLines()
        let otherData = fixture.folder.path + "/other-data"
        try FileManager.default.createDirectory(atPath: otherData, withIntermediateDirectories: true)
        await HostGitConfinementLog.$testSink.withValue(lines.append) {
            await state.start(
                dataRoot: URL(fileURLWithPath: otherData), helperPath: "/bin/sh", agentWritableRoots: { ["/"] })
        }
        #expect(lines.all == ["hostgit.confine.start again=1"])
        #expect(state.roots() == HostGitConfinementRoots(policyPaths: [first]))
        let area = try #require(state.leaseArea(repository: fixture.repository))
        #expect(area.path.hasPrefix(fixture.dataRoot + "/host-git/confine/"))
        area.release()
        #expect(!FileManager.default.fileExists(atPath: otherData + "/host-git"))
        // With no helper the self-test answers at once: unavailable, never "available".
        #expect(await state.status() == .unavailable(.helperMissing))
        #expect(await state.selfTestCount == 1)
    }

    @Test func theSelfTestFolderIsAOneOffServingNoRepository() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let pool = fixture.pool()
        let folder = try #require(pool.leaseSelfTestFolder())
        #expect(folder.repositoryKey == nil)
        #expect(folder.path.contains("/confine/selftest/aaaaaaaaaaaaaaaa-x"))
        folder.release()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var append: @Sendable (String) -> Void {
        { [self] line in
            lock.lock()
            lines.append(line)
            lock.unlock()
        }
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
