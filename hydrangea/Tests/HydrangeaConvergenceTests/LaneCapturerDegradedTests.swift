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

    // MARK: - Reads: unreadable is not gone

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

    // MARK: - Oversized: never loaded whole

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

}
