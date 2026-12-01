import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// D4/D5/D13, owner side: absence must be proven before it becomes a `delete`. A listing git
/// warned on, failed or timed out on is degraded and changes nothing; inside a repository the disk
/// walk (which lists ignored files) never answers; a path that cannot be read (EACCES, EMFILE, a
/// dataless file) keeps its shadow entry and is uncertain until a read succeeds; and a file over
/// the cap is hashed as a stream, never loaded whole. The faults go through `LaneFileSystem`:
/// a scratch container runs as root, where `chmod` proves nothing.
@Suite("Lane capturer degraded", .serialized)
struct LaneCapturerDegradedTests {
    static let key = HydrangeaLaneKey(projectKey: try! .init(bytes: Data(repeating: 9, count: 32)))
    static let subject = LaneSubject.session(sessionID: SessionID(rawValue: "lane-degraded"))
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    /// A repo with tracked and untracked files, an ignored file the walk would list, and a
    /// subdirectory.
    static func repo() async throws -> GitTestRepo {
        let repo = try await GitTestRepo()
        try repo.write(".gitignore", "ignored.log\n")
        try repo.write("ignored.log", "noise")
        try repo.write("a.txt", "alpha")
        try repo.write("b.txt", "bravo")
        try repo.write("dir/c.txt", "charlie")
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "--allow-empty", "-q", "-m", "files"], in: repo.root)
        try repo.write("untracked.txt", "uniform")
        return repo
    }

    /// A `git` that runs `lsFiles` for `ls-files` and `revParse` for `rev-parse --show-toplevel`
    /// (each must exit), and is git otherwise.
    static func fakeGit(
        in directory: String, lsFiles: String? = nil, revParse: String? = nil
    ) throws -> GitRunner {
        var cases = ""
        if let revParse { cases += "  \"rev-parse --show-toplevel\") \(revParse) ;;\n" }
        if let lsFiles { cases += "  ls-files*) \(lsFiles) ;;\n" }
        let script = (directory as NSString).appendingPathComponent("fake-git-\(UUID().uuidString)")
        let body = "#!/bin/sh\ncase \"$1 $2\" in\n\(cases)esac\nexec git \"$@\"\n"
        try body.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return GitRunner(executable: script)
    }

    static func seeded(
        _ repo: GitTestRepo, fileSystem: any LaneFileSystem = LiveLaneFileSystem.live,
        maxFileBytes: UInt64 = LaneCapturer.defaultMaxFileBytes
    ) async -> LaneCapturer {
        var capturer = LaneCapturer(
            root: repo.root, key: key, maxFileBytes: maxFileBytes, fileSystem: fileSystem)
        let outcome = capturer.seed(await LaneCapturer.list(root: repo.root))
        #expect(outcome == .seeded(partial: []))
        return capturer
    }

    static func full(_ repo: GitTestRepo, _ path: String) -> String { repo.root + "/" + path }

    static func remove(_ repo: GitTestRepo, _ path: String) throws {
        try FileManager.default.removeItem(atPath: full(repo, path))
    }

    static func deletes(_ capture: LaneCapture) -> [String] {
        capture.ops.compactMap { if case .delete(let path) = $0 { return path } else { return nil } }
    }

    static func written(_ capture: LaneCapture) -> [String: String] {
        var out: [String: String] = [:]
        for op in capture.ops {
            if case .write(let path, _, _, let digest, _) = op { out[path] = digest }
        }
        return out
    }

    // MARK: - Listing: a degraded listing changes nothing

    /// The scripted failures, each with the listing git would give a capture.
    static let gitFailures: [(name: String, lsFiles: String?, revParse: String?)] = [
        ("exit 0 with a stderr warning",
         #"printf 'README.md\0'; echo "warning: could not open directory 'dir/': Permission denied" >&2; exit 0"#,
         nil),
        ("exit 128 inside a repository", #"echo "fatal: index file corrupt" >&2; exit 128"#, nil),
        ("ls-files past its timeout", "sleep 20; exit 0", nil),
        ("rev-parse past its timeout", nil, "sleep 20; exit 0"),
        ("dubious ownership", nil,
         #"echo "fatal: detected dubious ownership in repository" >&2; exit 128"#),
    ]

    @Test("A listing git warned on, failed or timed out on is degraded: no paths, no walk, no ops, the shadow untouched")
    func gitFailuresAreDegraded() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        var capturer = await Self.seeded(repo)
        let shadow = capturer.shadow
        let base = capturer.base
        #expect(capturer.entries.keys.contains("a.txt"))
        // Real removals on disk: a capture of a trusted listing would delete them.
        try Self.remove(repo, "a.txt")
        try Self.remove(repo, "untracked.txt")

        for failure in Self.gitFailures {
            let git = try Self.fakeGit(
                in: repo.container, lsFiles: failure.lsFiles, revParse: failure.revParse)
            for scope: Set<String>? in [nil, ["a.txt", "dir", "ignored.log"]] {
                let listing = await LaneCapturer.list(
                    root: repo.root, scope: scope, git: git, timeout: 2)
                #expect(listing.degradedReason != nil, "\(failure.name): \(listing.completeness)")
                // Never the walk: it would list the ignored file and every untracked one.
                #expect(listing.paths.isEmpty, "\(failure.name)")
                #expect(capturer.changedPaths(listing).isEmpty, "\(failure.name)")
                let capture = capturer.capture(listing)
                #expect(capture.ops.isEmpty, "\(failure.name)")
                #expect(capturer.shadow == shadow, "\(failure.name)")
                #expect(capturer.base == base, "\(failure.name)")
                #expect(capturer.degradedReason != nil)
                #expect(capturer.seed(listing) == .refused(listing.degradedReason!))
                #expect(capturer.shadow == shadow, "\(failure.name): a refused seed changed the shadow")
            }
        }

        // A trusted listing again: the removals stream, and the degraded mark clears.
        let capture = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(Set(Self.deletes(capture)) == ["a.txt", "untracked.txt"])
        #expect(capturer.degradedReason == nil)
    }

    @Test("An empty listing that git gave cleanly deletes nothing still on disk: those paths are uncertain")
    func emptyListingDeletesNothingPresent() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        var capturer = await Self.seeded(repo)
        let shadow = capturer.shadow
        let git = try Self.fakeGit(in: repo.container, lsFiles: "exit 0")
        let listing = await LaneCapturer.list(root: repo.root, git: git)
        #expect(listing.completeness == .complete)
        #expect(listing.paths.isEmpty)
        #expect(capturer.changedPaths(listing).isEmpty)
        let capture = capturer.capture(listing)
        #expect(capture.ops.isEmpty)
        #expect(capturer.shadow == shadow)
        #expect(capturer.uncertain == Set(shadow.keys))

        // A path that really is gone is proven gone by lstat, listed or not.
        try Self.remove(repo, "b.txt")
        #expect(capturer.changedPaths(listing) == ["b.txt"])
        #expect(Self.deletes(capturer.capture(listing)) == ["b.txt"])
        #expect(capturer.uncertain.contains("b.txt") == false)

        // The real listing reads every path again and clears them.
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root)).ops.isEmpty)
        #expect(capturer.uncertain.isEmpty)
    }

    @Test("A root git says is no repository is still walked, and its removals stream")
    func notARepositoryWalks() async throws {
        let root = try LaneCapturerScopeTests.tempDirectory()
        let scripts = try LaneCapturerScopeTests.tempDirectory()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: scripts)
        }
        for path in ["a/1", "a/2", "b", "ignored.log"] { try LaneCapturerScopeTests.touch(root, path) }
        try LaneCapturerScopeTests.touch(root, ".gitignore", "ignored.log\n")
        let git = try Self.fakeGit(
            in: scripts,
            revParse: #"echo "fatal: not a git repository (or any of the parent directories): .git" >&2; exit 128"#)
        let listing = await LaneCapturer.list(root: root, git: git)
        #expect(listing.completeness == .notRepository)
        // Outside a repository there is no ignore file to honour.
        #expect(listing.paths == ["a/1", "a/2", "b", "ignored.log", ".gitignore"])
        #expect(listing.base == nil)

        var capturer = LaneCapturer(root: root, key: Self.key)
        #expect(capturer.seed(listing) == .seeded(partial: []))
        try FileManager.default.removeItem(atPath: root + "/b")
        let capture = capturer.capture(await LaneCapturer.list(root: root, git: git))
        #expect(Self.deletes(capture) == ["b"])
    }

    @Test("A walk that cannot open a directory it descends into, or its root, fails")
    func walkErrorsFail() throws {
        let root = try LaneCapturerScopeTests.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in ["open/a", "locked/b", "toward/locked/c", "toward/d"] {
            try LaneCapturerScopeTests.touch(root, path)
        }
        let locked: (String) -> Int32? = { path in
            path.hasSuffix("/locked") ? EACCES : LaneCapturer.openDirectory(path)
        }
        let whole = LaneCapturer.walkListing(root, scope: nil, openDirectory: locked)
        guard case .failure(let reason) = whole else {
            Issue.record("a locked directory did not fail the walk: \(whole)")
            return
        }
        #expect(reason.text.contains("locked"))
        // A scope that descends through the locked directory fails too; one that never enters
        // it does not.
        if case .success = LaneCapturer.walkListing(
            root, scope: ["toward/locked/c"], openDirectory: locked)
        {
            Issue.record("a scoped walk through a locked ancestor succeeded")
        }
        #expect(
            (try? LaneCapturer.walkListing(root, scope: ["open"], openDirectory: locked).get())
                == ["open/a"])
        // Gone since it was enumerated is no failure.
        #expect(
            (try? LaneCapturer.walkListing(
                root, scope: nil,
                openDirectory: { $0.hasSuffix("/open") ? ENOENT : LaneCapturer.openDirectory($0) }
            ).get()) != nil)
        // A root that cannot be opened fails; so does the listing of one.
        if case .success = LaneCapturer.walkListing(root + "/missing", scope: nil) {
            Issue.record("a missing root walked")
        }
    }

    @Test("A root that does not exist lists as degraded")
    func missingRootIsDegraded() async throws {
        let root = try LaneCapturerScopeTests.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let listing = await LaneCapturer.list(root: root + "/missing")
        #expect(listing.degradedReason != nil)
        #expect(listing.paths.isEmpty)
    }

    // MARK: - Reads: unreadable is not gone

    @Test("EACCES on a shadow path keeps its entry and makes it uncertain; the next good read streams the change")
    func unreadableShadowPathIsKept() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        var capturer = await Self.seeded(repo, fileSystem: fs)
        let shadow = capturer.shadow
        try repo.write("a.txt", "alpha, edited")
        try repo.write("dir/c.txt", "charlie, edited")
        fs.fail(Self.full(repo, "a.txt"), with: .eacces, on: [.open])
        fs.fail(Self.full(repo, "dir/c.txt"), with: .eacces, on: [.lstat])

        for scope: Set<String>? in [nil, ["a.txt", "dir/c.txt"]] {
            let listing = await LaneCapturer.list(root: repo.root, scope: scope)
            #expect(capturer.changedPaths(listing).isEmpty)
            #expect(capturer.capture(listing).ops.isEmpty)
            // An unedited file read again in the racy window takes a new `seenAt`; the
            // unreadable ones are left exactly as they were.
            #expect(capturer.entries == shadow.mapValues(\.entry))
            #expect(capturer.shadow["a.txt"] == shadow["a.txt"])
            #expect(capturer.shadow["dir/c.txt"] == shadow["dir/c.txt"])
            #expect(capturer.uncertain == ["a.txt", "dir/c.txt"])
        }
        // Not listed any more, but lstat cannot say it is gone: no delete either.
        let unlisted = LaneListing(paths: [], base: capturer.base, scope: ["dir/c.txt"])
        #expect(capturer.capture(unlisted).ops.isEmpty)
        #expect(capturer.entries["dir/c.txt"] == shadow["dir/c.txt"]?.entry)

        fs.heal()
        let capture = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(Self.deletes(capture).isEmpty)
        #expect(Self.written(capture) == [
            "a.txt": HydrangeaLaneKey.digest(Data("alpha, edited".utf8)),
            "dir/c.txt": HydrangeaLaneKey.digest(Data("charlie, edited".utf8)),
        ])
        #expect(capturer.uncertain.isEmpty)
    }

    @Test("A new path that cannot be read gets no entry and no op until it reads")
    func unreadableNewPath() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        var capturer = await Self.seeded(repo, fileSystem: fs)
        try repo.write("new.txt", "november")
        fs.fail(Self.full(repo, "new.txt"), with: .eio, on: [.read])
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root)).ops.isEmpty)
        #expect(capturer.entries["new.txt"] == nil)
        #expect(capturer.uncertain == ["new.txt"])
        fs.heal()
        let capture = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(Self.written(capture) == ["new.txt": HydrangeaLaneKey.digest(Data("november".utf8))])
        #expect(capturer.uncertain.isEmpty)

        // Unreadable and then gone: dropped from `uncertain`, no op.
        try repo.write("brief.txt", "x")
        fs.fail(Self.full(repo, "brief.txt"), with: .eacces, on: [.open])
        _ = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(capturer.uncertain == ["brief.txt"])
        try Self.remove(repo, "brief.txt")
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root)).ops.isEmpty)
        #expect(capturer.uncertain.isEmpty)
    }

    @Test("An EMFILE storm deletes nothing; a seed under it holds unavailable markers; recovery streams the real files")
    func emfileStorm() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        var capturer = await Self.seeded(repo, fileSystem: fs)
        let shadow = capturer.shadow
        for path in ["a.txt", "b.txt", "dir/c.txt"] { try repo.write(path, path + " edited") }
        fs.fail(where: { operation, _, _ in operation == .open ? .emfile : nil })
        let listing = await LaneCapturer.list(root: repo.root)
        #expect(capturer.capture(listing).ops.isEmpty)
        #expect(capturer.shadow == shadow)
        // The edited files must be read; an unedited one may be reused by size and mtime.
        #expect(capturer.uncertain.isSuperset(of: ["a.txt", "b.txt", "dir/c.txt"]))

        // A fresh owner seeding under the storm: every path is there, none can be sent.
        var fresh = LaneCapturer(root: repo.root, key: Self.key, fileSystem: fs)
        #expect(fresh.seed(listing) == .seeded(partial: listing.paths))
        #expect(fresh.entries.count == listing.paths.count)
        for entry in fresh.entries.values {
            #expect(entry == .unavailable)
            #expect(entry.chunks == nil)
        }
        #expect(fresh.uncertain == listing.paths)

        fs.heal()
        let recovered = fresh.capture(await LaneCapturer.list(root: repo.root))
        #expect(Self.deletes(recovered).isEmpty)
        #expect(Set(Self.written(recovered).keys) == listing.paths)
        #expect(Self.written(recovered)["a.txt"] == HydrangeaLaneKey.digest(Data("a.txt edited".utf8)))
        #expect(fresh.uncertain.isEmpty)
        let caughtUp = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(Self.deletes(caughtUp).isEmpty)
        #expect(capturer.uncertain.isEmpty)
        #expect(fresh.treeID == capturer.treeID)
    }

    @Test("A dataless file is never opened: unavailable at seed, unchanged at capture")
    func datalessIsNeverRead() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        let cloud = Self.full(repo, "b.txt")
        fs.fail(cloud, with: .dataless, on: [.lstat])
        var capturer = LaneCapturer(root: repo.root, key: Self.key, fileSystem: fs)
        #expect(capturer.seed(await LaneCapturer.list(root: repo.root)) == .seeded(partial: ["b.txt"]))
        #expect(capturer.entries["b.txt"] == .unavailable)
        #expect(capturer.uncertain == ["b.txt"])
        try repo.write("b.txt", "bravo, edited in the cloud")
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root)).ops.isEmpty)
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root, scope: ["b.txt"])).ops.isEmpty)
        #expect(fs.opened.contains(cloud) == false)
        #expect(capturer.entries["b.txt"] == .unavailable)

        // Downloaded: the next read streams it.
        fs.heal()
        let capture = capturer.capture(await LaneCapturer.list(root: repo.root))
        #expect(Self.written(capture) == [
            "b.txt": HydrangeaLaneKey.digest(Data("bravo, edited in the cloud".utf8)),
        ])
        #expect(capturer.uncertain.isEmpty)
    }

    @Test("An unreadable symlink target is uncertain, not gone")
    func unreadableSymlink() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        try FileManager.default.createSymbolicLink(
            atPath: Self.full(repo, "link"), withDestinationPath: "a.txt")
        let fs = FaultyLaneFileSystem()
        var capturer = await Self.seeded(repo, fileSystem: fs)
        #expect(capturer.entries["link"]?.target == "a.txt")
        fs.fail(Self.full(repo, "link"), with: .eio, on: [.readlink])
        #expect(capturer.capture(await LaneCapturer.list(root: repo.root, scope: ["link"])).ops.isEmpty)
        #expect(capturer.uncertain == ["link"])
        #expect(capturer.entries["link"]?.target == "a.txt")
    }

    // MARK: - Oversized: never loaded whole

    @Test("A file over the cap is hashed in pieces of at most 1 MiB, never held, and travels digest-only")
    func oversizedIsStreamed() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let big = LaneOpStreamTests.noise(3 * 1024 * 1024 + 17, seed: 41)
        try big.write(to: URL(fileURLWithPath: Self.full(repo, "big.bin")))
        let fs = FaultyLaneFileSystem()
        var capturer = await Self.seeded(repo, fileSystem: fs, maxFileBytes: 1024)
        let entry = try #require(capturer.entries["big.bin"])
        #expect(entry.chunks == nil)
        #expect(entry.size == UInt64(big.count))
        #expect(entry.digest == HydrangeaLaneKey.digest(big))
        #expect(fs.maxReadBytes <= 1 << 20)
        #expect(fs.bytesRead[Self.full(repo, "big.bin")] == big.count)

        // An edit streams a digest-only write.
        var edited = big
        edited[edited.count / 2] ^= 0xFF
        try edited.write(to: URL(fileURLWithPath: Self.full(repo, "big.bin")))
        let capture = capturer.capture(await LaneCapturer.list(root: repo.root, scope: ["big.bin"]))
        #expect(capture.ops == [.write(
            path: "big.bin", executable: false, size: UInt64(edited.count),
            digest: HydrangeaLaneKey.digest(edited), chunks: nil)])
        #expect(capture.chunks.isEmpty)
        #expect(fs.maxReadBytes <= 1 << 20)
    }

    /// The live file system, but `lstat` reports one path smaller than it is: a file that grew
    /// between the `lstat` and the read.
    struct GrowingFileSystem: LaneFileSystem {
        let base = LiveLaneFileSystem()
        let path: String
        let reportedSize: UInt64

        func lstat(_ path: String) throws -> LaneFileStatus {
            var status = try base.lstat(path)
            if path == self.path { status.size = reportedSize }
            return status
        }
        func open(_ path: String) throws -> any LaneFileReader { try base.open(path) }
        func readlink(_ path: String) throws -> String { try base.readlink(path) }
        func rename(_ from: String, to: String) throws { try base.rename(from, to: to) }
        func remove(_ path: String) throws { try base.remove(path) }
        func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws {
            try base.createFile(path, contents: contents, permissions: permissions, exclusive: exclusive)
        }
        func createSymbolicLink(_ path: String, target: String) throws {
            try base.createSymbolicLink(path, target: target)
        }
        func createDirectory(_ path: String) throws { try base.createDirectory(path) }
    }

    @Test("A file that grows past the cap while it is read is reclassified oversized")
    func growsPastTheCap() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let grown = LaneOpStreamTests.noise(5_000, seed: 3)
        try grown.write(to: URL(fileURLWithPath: Self.full(repo, "grow.bin")))
        var capturer = LaneCapturer(
            root: repo.root, key: Self.key, maxFileBytes: 1024,
            fileSystem: GrowingFileSystem(path: Self.full(repo, "grow.bin"), reportedSize: 10))
        _ = capturer.seed(await LaneCapturer.list(root: repo.root))
        let entry = try #require(capturer.entries["grow.bin"])
        #expect(entry.chunks == nil)
        #expect(entry.size == 5_000)
        #expect(entry.digest == HydrangeaLaneKey.digest(grown))
        // A file shorter than `lstat` said is a short read: unreadable, kept.
        var shrunk = LaneCapturer(
            root: repo.root, key: Self.key,
            fileSystem: GrowingFileSystem(path: Self.full(repo, "a.txt"), reportedSize: 99))
        #expect(shrunk.seed(await LaneCapturer.list(root: repo.root)) == .seeded(partial: ["a.txt"]))
    }

    @Test("chunkBytes refuses a file now over the cap without loading it")
    func chunkBytesRefusesOversized() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        let capturer = await Self.seeded(repo, fileSystem: fs, maxFileBytes: 4096)
        let id = try #require(capturer.entries["a.txt"]?.chunks?.first)
        #expect(capturer.chunkBytes(id) == Data("alpha".utf8))
        let before = fs.bytesRead[Self.full(repo, "a.txt")] ?? 0
        try LaneOpStreamTests.noise(2 * 1024 * 1024, seed: 5)
            .write(to: URL(fileURLWithPath: Self.full(repo, "a.txt")))
        #expect(capturer.chunkBytes(id) == nil)
        #expect((fs.bytesRead[Self.full(repo, "a.txt")] ?? 0) - before == 0)
    }

    @Test("The streaming digest equals the one-shot digest however the bytes are cut")
    func streamingDigestIsByteIdentical() {
        let data = LaneOpStreamTests.noise(300_001, seed: 11)
        for cuts in [[Int](), [0], [1], [65_536], [7, 1_000, 99_999, 299_999], Array(stride(from: 0, to: 300_001, by: 4_099))] {
            var digest = HydrangeaLaneKey.StreamingDigest()
            var start = 0
            for cut in cuts + [data.count] where cut >= start {
                digest.update(data.subdata(in: start..<cut))
                start = cut
            }
            #expect(digest.finalize() == HydrangeaLaneKey.digest(data), "cuts \(cuts.prefix(4))")
        }
        #expect(HydrangeaLaneKey.StreamingDigest().finalize() == HydrangeaLaneKey.digest(Data()))
    }

    // MARK: - Publisher

    static func request() -> LaneFollowRequest {
        LaneFollowRequest(subject: subject, role: .follower, ownerGeneration: 1)
    }

    static func snapshot(_ frames: [LaneFrame], _ sealer: LaneSealer) throws -> [String: LaneEntry] {
        var entries: [String: LaneEntry] = [:]
        for frame in frames {
            guard let sealed = frame.sealedOps else { continue }
            let batch = try sealer.open(sealed, keyGeneration: frame.keyGeneration)
            for (path, entry) in batch.snapshot?.entries ?? [:] { entries[path] = entry }
        }
        return entries
    }

    @Test("A publisher resets uncertain paths digest-only, and a missing chunk of one sends nothing rather than a reset")
    func publisherKeepsUncertainPaths() async throws {
        let repo = try await Self.repo()
        defer { repo.cleanup() }
        let fs = FaultyLaneFileSystem()
        let sealer = LaneSealer(key: Self.key)
        var publisher = LanePublisher(
            subject: Self.subject, writerDeviceID: "owner", ownerGeneration: 1, sealer: sealer,
            capturer: LaneCapturer(root: repo.root, key: Self.key, fileSystem: fs),
            log: LaneOpLog(epoch: 7, maxOps: LaneOpLog.defaultMaxOps))
        #expect(publisher.seed(await LaneCapturer.list(root: repo.root)) == .seeded(partial: []))
        #expect(publisher.isDegraded == false)
        let chunk = try #require(publisher.capturer.entries["a.txt"]?.chunks?.first)
        _ = publisher.attach(peer: "f", request: Self.request(), now: Self.at)

        try repo.write("a.txt", "alpha, edited")
        fs.fail(Self.full(repo, "a.txt"), with: .eacces, on: [.open])
        #expect(publisher.publish(await LaneCapturer.list(root: repo.root), now: Self.at).isEmpty)
        #expect(publisher.isDegraded)
        #expect(publisher.degradedReason?.contains("a.txt") == true)

        let treeID = publisher.treeID
        let reset = try Self.snapshot(publisher.reset(peer: "f", now: Self.at), sealer)
        #expect(reset["a.txt"]?.chunks == nil)
        #expect(reset["a.txt"]?.digest == HydrangeaLaneKey.digest(Data("alpha".utf8)))
        #expect(reset["b.txt"]?.chunks != nil)
        #expect(LaneEntry.treeID(reset) == treeID)

        let resets = publisher.stats.resets
        let ack = LaneAck(
            subject: Self.subject, epoch: 7, frameSeq: 1, appliedOpSeq: 0, missingChunks: [chunk])
        #expect(publisher.receive(ack, from: "f", now: Self.at).isEmpty)
        #expect(publisher.stats.resets == resets)
        // A chunk no path names still resets the follower.
        let lost = LaneAck(
            subject: Self.subject, epoch: 7, frameSeq: 2, appliedOpSeq: 0, missingChunks: ["nowhere"])
        #expect(publisher.receive(lost, from: "f", now: Self.at).isEmpty == false)
        #expect(publisher.stats.resets == resets + 1)

        // A degraded listing: no frames, the tree as it was, the reason surfaced.
        let git = try Self.fakeGit(in: repo.container, lsFiles: #"echo "warning: boom" >&2; exit 0"#)
        let degraded = await LaneCapturer.list(root: repo.root, git: git)
        #expect(publisher.publish(degraded, now: Self.at).isEmpty)
        #expect(publisher.seed(degraded) == .refused(degraded.degradedReason!))
        #expect(publisher.treeID == treeID)
        #expect(publisher.degradedReason?.contains("boom") == true)

        fs.heal()
        let frames = publisher.publish(await LaneCapturer.list(root: repo.root), now: Self.at)
        #expect(frames["f"]?.isEmpty == false)
        #expect(publisher.isDegraded == false)
    }

    // MARK: - The seam itself

    @Test("The faulty file system fails per call number and per path, and crashes after N mutations")
    func faultySeam() throws {
        let root = try LaneCapturerScopeTests.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fs = FaultyLaneFileSystem()
        try fs.createFile(root + "/one", contents: Data("1".utf8), permissions: 0o644, exclusive: true)
        #expect(throws: LaneFileError.self) {
            try fs.createFile(root + "/one", contents: Data(), permissions: 0o644, exclusive: true)
        }
        fs.fail(call: fs.calls + 1, with: .eio)
        #expect((try? fs.lstat(root + "/one")) == nil)
        #expect((try? fs.lstat(root + "/one"))?.size == 1)
        fs.fail(root + "/one", with: .emfile, on: [.open], times: 1)
        #expect((try? fs.open(root + "/one")) == nil)
        let reader = try fs.open(root + "/one")
        #expect(try reader.read(upTo: 10) == Data("1".utf8))
        reader.close()
        #expect((try? fs.lstat(root + "/missing")) == nil)
        do {
            _ = try fs.lstat(root + "/missing")
        } catch let error as LaneFileError {
            #expect(error.code == ENOENT)
        }

        struct Crash: Error {}
        fs.crash(afterMutations: fs.mutations + 1) { throw Crash() }
        try fs.rename(root + "/one", to: root + "/two")
        #expect(throws: Crash.self) { try fs.remove(root + "/two") }
        #expect(FileManager.default.fileExists(atPath: root + "/two"))
        #expect(throws: Crash.self) { try fs.createSymbolicLink(root + "/never", target: "two") }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: root + "/never")) == nil)
    }
}
