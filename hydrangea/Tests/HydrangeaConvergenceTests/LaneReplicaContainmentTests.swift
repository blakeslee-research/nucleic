import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// H3 (lane-replica containment, SF2's follower-side twin): a follower reaches its tree only through `LaneTreeGate`.
/// A path whose directory component is a symbolic link in the replica's tree (a link the agent made and the lane
/// replicated, or one written into the follower's tree directly) is never followed. Its write, delete, rename,
/// directory creation, removal or digest read leaves what the link points at untouched, and the op is held as pending
/// reconcile and consumed, not applied and not retried. Honest trees come out as they did before.
///
/// h3-lane-fix-1 adds: names a folding disk takes for `.git` (S1-1); a root lane's `.nucleic` (S1-2a); a lane whose
/// own folder is reached through a link below its anchor, which blocks the whole lane with a readable reason (S1-2b);
/// reads that only ever read a regular file, bounded (S2-1); and the review's missing tests (S4).
///
/// Each test names the line it protects (`LaneReplica.swift` unless said otherwise) and says whether it would fail
/// without it; three only pin behaviour that already held before the gate, and say so.
@Suite("Lane replica, containment of its tree (H3)", .serialized)
struct LaneReplicaContainmentTests {
    typealias Stream = LaneOpStreamTests
    static let epoch: UInt64 = 7

    /// A follower fed by hand-built frames: a hostile path cannot come out of an honest capturer.
    final class Bench {
        let root: URL
        let tree: URL
        let state: URL
        let outside: URL
        let backup: URL?
        let subject: LaneSubject
        let replica: LaneReplica
        private(set) var epoch: UInt64 = LaneReplicaContainmentTests.epoch
        private var opSeq: UInt64 = 0
        private var frameSeq: UInt64 = 0

        /// `checkout`: the replica is opened as the node opens it (`init(subject:treeRoot:anchor:…)`), its tree at
        /// `<root>/<checkout>/<lane>` and its anchor `LaneReplica.anchor(for:checkout:nodeRoot:)`; nil, the public
        /// init over `<root>/<lane>`. `beforeOpening` runs on `root` before the replica opens (to plant links).
        /// h3-sdk-int-4: `volumeFoldsCase` forces the replica's answer about its volume (nil: the volume is asked); with
        /// a value and no other anchor choice, the package init with no anchor, as the public init calls it.
        init(options: (URL) -> LaneReplicaOptions = { _ in LaneReplicaOptions() },
             fileSystem: any LaneFileSystem = LiveLaneFileSystem(),
             subject: LaneSubject = Stream.subject,
             lane: String = "tree", checkout: String? = nil, reserved: [[String]] = [],
             anchorPath: String? = nil, volumeFoldsCase: Bool? = nil,
             beforeOpening: (URL) throws -> Void = { _ in }) throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("lane-containment-\(UUID().uuidString)")
            tree = root.appendingPathComponent(checkout.map { "\($0)/\(lane)" } ?? lane)
            state = root.appendingPathComponent("state")
            outside = root.appendingPathComponent("outside")
            self.subject = subject
            let fm = FileManager.default
            try fm.createDirectory(at: outside.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try Data("secret\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))
            try Data("inner\n".utf8).write(to: outside.appendingPathComponent("sub/inner.txt"))
            if let checkout {
                try fm.createDirectory(at: root.appendingPathComponent(checkout), withIntermediateDirectories: true)
            }
            try beforeOpening(root)
            let opened = options(root)
            backup = opened.backupRoot
            let cache = LaneChunkCache(directory: root.appendingPathComponent("chunks"))
            if let anchorPath {
                // h3-sdk-fix-4-p1: an anchor given as is (`<root>/<anchorPath>`), as a node site passes one.
                replica = LaneReplica(
                    subject: subject, treeRoot: tree, anchor: root.appendingPathComponent(anchorPath),
                    reservedPrefixes: reserved, stateRoot: state, cache: cache, options: opened,
                    fileSystem: fileSystem)
            } else if let checkout {
                let anchor = LaneReplica.anchor(
                    for: tree, checkout: root.appendingPathComponent(checkout).path,
                    nodeRoot: root.appendingPathComponent("node"))
                replica = LaneReplica(
                    subject: subject, treeRoot: tree, anchor: anchor, reservedPrefixes: reserved,
                    stateRoot: state, cache: cache, options: opened, fileSystem: fileSystem)
            } else if !reserved.isEmpty {
                replica = LaneReplica(
                    subject: subject, treeRoot: tree, anchor: tree, reservedPrefixes: reserved,
                    stateRoot: state, cache: cache, options: opened, fileSystem: fileSystem)
            } else if let volumeFoldsCase {
                replica = LaneReplica(
                    subject: subject, treeRoot: tree, anchor: nil, stateRoot: state, cache: cache,
                    options: opened, fileSystem: fileSystem, volumeFoldsCase: volumeFoldsCase)
            } else {
                replica = LaneReplica(
                    subject: subject, treeRoot: tree, stateRoot: state, cache: cache,
                    options: opened, fileSystem: fileSystem)
            }
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        /// The first reset, into an empty listing: the lane has an epoch and cursor 0.
        func start() throws {
            let receipt = try reset([:], newEpoch: false)
            #expect(receipt.completedReset)
            #expect(replica.cursor?.opSeq == 0)
        }

        /// A reset to `entries` (the bytes of its files carried along) at the current position; a new epoch unless
        /// it is the first.
        @discardableResult
        func reset(_ entries: [String: LaneEntry], bytes: [Data] = [], newEpoch: Bool = true) throws -> LaneReceipt {
            if newEpoch { epoch += 1 }
            let id = LaneEntry.treeID(entries)
            var chunks: [String: Data] = [:]
            for data in bytes { chunks[Stream.key.chunkID(data)] = data }
            frameSeq += 1
            return replica.receive(
                LaneFrame(
                    subject: subject, epoch: epoch, frameSeq: frameSeq,
                    sealedOps: try Stream.sealer.seal(LaneBatch(chunks: chunks, snapshot: LaneSnapshotPart(
                        entries: entries, base: nil, part: 0, last: true, treeID: id))),
                    reset: LaneReset(manifestID: id, writerDeviceID: "owner", opSeq: opSeq)),
                sealer: Stream.sealer)
        }

        /// One frame carrying `ops` (and the bytes of every write among them).
        @discardableResult
        func send(_ ops: [LaneOp], bytes: [Data] = []) throws -> LaneReceipt {
            var records: [LaneOpRecord] = []
            for op in ops {
                opSeq += 1
                records.append(LaneOpRecord(opSeq: opSeq, op: op))
            }
            var chunks: [String: Data] = [:]
            for data in bytes { chunks[Stream.key.chunkID(data)] = data }
            frameSeq += 1
            let batch = LaneBatch(ops: records, chunks: chunks)
            return replica.receive(
                LaneFrame(
                    subject: subject, epoch: epoch, frameSeq: frameSeq,
                    sealedOps: try Stream.sealer.seal(batch), opSeqRange: batch.opSeqRange),
                sealer: Stream.sealer)
        }

        /// A step fence at the current position (opens the undo journal's next segment).
        func fence() {
            frameSeq += 1
            _ = replica.receive(
                LaneFrame(subject: subject, epoch: epoch, frameSeq: frameSeq, checkpointLaneOpSeq: opSeq),
                sealer: Stream.sealer)
        }

        /// A header-only frame: the keepalive, which retries a blocked apply.
        @discardableResult
        func keepalive() -> LaneReceipt {
            frameSeq += 1
            return replica.receive(
                LaneFrame(subject: subject, epoch: epoch, frameSeq: frameSeq), sealer: Stream.sealer)
        }

        var applied: UInt64 { opSeq }

        func path(_ relative: String) -> String { tree.appendingPathComponent(relative).path }

        /// A link the agent made in the lane's tree, replicated here: `name` -> the outside directory.
        func replicateLinkToOutside(_ name: String = "l") throws {
            try send([.symlink(path: name, target: outside.path)])
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path(name)) == outside.path)
        }

        /// The held op for `path`, if any.
        func held(_ path: String) -> PendingReconcile? {
            replica.pendingReconciles.first { $0.path == path }
        }

        /// Every file under the state's `redo-*` directories (a rollback's saved tip), with its bytes.
        func redoFiles() -> [String: Data] {
            let fm = FileManager.default
            var files: [String: Data] = [:]
            for name in (try? fm.contentsOfDirectory(atPath: state.path)) ?? [] where name.hasPrefix("redo-") {
                let directory = state.appendingPathComponent(name)
                for file in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] {
                    files["\(name)/\(file)"] = fm.contents(atPath: directory.appendingPathComponent(file).path)
                }
            }
            return files
        }
    }

    static func write(_ path: String, _ text: String, executable: Bool = false) -> (LaneOp, Data) {
        let data = Data(text.utf8)
        return (
            .write(
                path: path, executable: executable, size: UInt64(data.count),
                digest: HydrangeaLaneKey.digest(data), chunks: [Stream.key.chunkID(data)]),
            data)
    }

    static func linkEntry(_ target: String) -> LaneEntry {
        LaneEntry(
            kind: .symlink, size: UInt64(target.utf8.count), digest: HydrangeaLaneKey.digest(Data(target.utf8)),
            target: target)
    }

    /// Every object under `root`, byte for byte: a file's mode and bytes, a link's text, a directory.
    static func snapshot(_ root: URL) -> [String: String] {
        let fm = FileManager.default
        var result: [String: String] = [:]
        for name in (fm.subpaths(atPath: root.path) ?? []) {
            let full = root.appendingPathComponent(name).path
            let attributes = (try? fm.attributesOfItem(atPath: full)) ?? [:]
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
            switch attributes[.type] as? FileAttributeType {
            case .typeSymbolicLink?:
                result[name] = "link \((try? fm.destinationOfSymbolicLink(atPath: full)) ?? "?")"
            case .typeDirectory?:
                result[name] = "dir \(mode)"
            default:
                let bytes = fm.contents(atPath: full).map { $0.base64EncodedString() } ?? "?"
                result[name] = "file \(mode) \(bytes)"
            }
        }
        return result
    }

    /// The op was consumed (cursor past it), not blocked, and held with a reason naming the refusal.
    static func expectRefused(
        _ bench: Bench, _ path: String, _ operation: PendingReconcile.Operation,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let held = bench.held(path)
        #expect(held?.operation == operation, "\(path)", sourceLocation: sourceLocation)
        #expect(held?.reason.contains("not applied") == true, sourceLocation: sourceLocation)
        #expect(bench.replica.state.blocked == nil, sourceLocation: sourceLocation)
        #expect(bench.replica.cursor?.opSeq == bench.applied, sourceLocation: sourceLocation)
    }

    // MARK: - Through a link: nothing outside is touched

    /// Protects `if let refused = refusal(of: op) { return refused }` at the top of `LaneReplica.apply` and the link
    /// refusal in `LaneTreeGate.openParent` (`if linked { throw LaneTreeRefusal.link(...) }`). Without them the write
    /// renames a file into the outside directory, and the protected replica first copies the outside file into its
    /// backup root (`backUp` → `LaneBackup.preserve`, a read through the link).
    @Test func aWriteThroughALinkedDirectoryTouchesNothingOutsideAndIsHeldNotRetried() throws {
        let bench = try Bench(options: { LaneReplicaOptions(backupRoot: $0.appendingPathComponent("backup")) })
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        try FileManager.default.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bench.path("d/l"), withDestinationPath: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        let (overwrite, one) = Self.write("l/secret.txt", "pwned\n")
        let (fresh, two) = Self.write("l/new.txt", "planted\n")
        let (nested, three) = Self.write("d/l/sub/inner.txt", "deeper\n")
        let receipt = try bench.send([overwrite, fresh, nested], bytes: [one, two, three])

        #expect(Self.snapshot(bench.outside) == before)
        for path in ["l/secret.txt", "l/new.txt", "d/l/sub/inner.txt"] {
            Self.expectRefused(bench, path, .overwrite)
            #expect(bench.replica.state.entries[path] == nil)
            #expect(receipt.reconciles.contains { $0.path == path })
        }
        #expect(receipt.filesWritten == 0)
        // Nothing was read into a backup.
        #expect((FileManager.default.subpaths(atPath: bench.backup!.path) ?? []).isEmpty)
        // Consumed: a keepalive holds nothing new and applies nothing.
        let again = bench.keepalive()
        #expect(again.reconciles.isEmpty && again.blocked == nil && again.opsApplied == 0)
        #expect(Self.snapshot(bench.outside) == before)
    }

    /// Protects `tree.refusal(from)` in `LaneReplica.refusal(of:)` (the rename case). Without it `rename(2)` moves
    /// `outside/x` into the tree. `d` was a real directory when the lane wrote `d/x`, and is a link now (a swap on the
    /// follower's own disk).
    @Test func aRenameWhoseSourceIsBelowALinkMovesNothingOutOfTheOutside() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (op, data) = Self.write("d/x", "lane x\n")
        try bench.send([op], bytes: [data])
        #expect(bench.replica.state.entries["d/x"] != nil)
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createSymbolicLink(atPath: bench.path("d"), withDestinationPath: bench.outside.path)
        try Data("outside x\n".utf8).write(to: bench.outside.appendingPathComponent("x"))
        let before = Self.snapshot(bench.outside)

        try bench.send([.rename(from: "d/x", to: "y")])

        #expect(Self.snapshot(bench.outside) == before)
        #expect(!fm.fileExists(atPath: bench.path("y")))
        Self.expectRefused(bench, "d/x", .renameSource)
        Self.expectRefused(bench, "y", .renameTarget)
    }

    /// Review S4-2 (missing test 1): a link swapped in at a MIDDLE component, a real directory above it, between two
    /// frames of one stream (the bench cannot swap inside one frame: the live walk has no hook). The first write
    /// applied; the second is refused and held; nothing reaches the outside directory. Protects the per-component
    /// `O_DIRECTORY | O_NOFOLLOW` open in `LaneTreeGate.openParent` (`if linked { throw … }` at depth 2). Fails
    /// without the gate: `a/b/c/y` would land in `outside/c/y`.
    @Test func aLinkSwappedInAtAMiddleComponentIsRefusedForTheNextOp() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (first, firstBytes) = Self.write("a/b/c/x", "x\n")
        try bench.send([first], bytes: [firstBytes])
        #expect(bench.replica.state.entries["a/b/c/x"] != nil)
        let fm = FileManager.default
        try fm.createDirectory(at: bench.outside.appendingPathComponent("c"), withIntermediateDirectories: true)
        try fm.removeItem(atPath: bench.path("a/b"))
        try fm.createSymbolicLink(atPath: bench.path("a/b"), withDestinationPath: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        let (second, secondBytes) = Self.write("a/b/c/y", "y\n")
        try bench.send([second], bytes: [secondBytes])

        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, "a/b/c/y", .overwrite)
        #expect(bench.held("a/b/c/y")?.reason.contains("a/b") == true)
    }

    // MARK: - Resets (review S4-3)

    // MARK: - Rollback and undo (review S4-5)

    /// Missing test 6: `undo` after a rollback writes nothing through a link planted meanwhile. Protects the gate's
    /// write in `restore` → `write` → `tree.writeFile` (the creating walk refuses the link `d`). Without it `undo`
    /// wrote `outside/x` (`createDirectory` + `write` by path).
    @Test func undoAfterRollBackWritesNothingThroughAPlantedLink() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        let (op, data) = Self.write("d/x", "tip\n")
        try bench.send([op], bytes: [data])
        let fm = FileManager.default
        let rollback = try #require(bench.replica.rollBack())
        #expect(!fm.fileExists(atPath: bench.path("d/x")))
        try? fm.removeItem(atPath: bench.path("d"))
        try fm.createSymbolicLink(atPath: bench.path("d"), withDestinationPath: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        bench.replica.undo(rollback)

        #expect(Self.snapshot(bench.outside) == before)
        #expect(!fm.fileExists(atPath: bench.outside.appendingPathComponent("x").path))
        #expect(try fm.destinationOfSymbolicLink(atPath: bench.path("d")) == bench.outside.path)
    }

    // MARK: - Reads (review S2-1)

    /// Missing test 7 (FIFO half): a FIFO standing where the lane wrote a file is never read as an empty file.
    /// Protects the `fstat` check in `LaneTreeGate.openRegular` (`S_IFREG` on the opened descriptor): before it, the
    /// rollback's tip read opened the FIFO `O_NONBLOCK`, read 0 bytes and saved an EMPTY blob, which `undo` would write
    /// as the file. Returns at once either way (`O_NONBLOCK`). The device half needs `mknod` (root): not written.
    @Test func aFifoWhereALaneFileWasIsNeverReadAsAnEmptyFile() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        let (op, data) = Self.write("f", "lane f\n")
        try bench.send([op], bytes: [data])
        try FileManager.default.removeItem(atPath: bench.path("f"))
        #expect(mkfifo(bench.path("f"), 0o644) == 0)

        #expect(bench.replica.rollBack() != nil)

        #expect(!bench.redoFiles().keys.contains { $0.contains("blob-") })
    }

    /// Protects `status = try tree.status(path)` in `LaneReplica.diskVersion`. Without it a re-seed's survey reads
    /// `outside/secret.txt` through the link, hashes it, and adopts it as the lane's `l/secret.txt`.
    @Test func aDigestReadThroughALinkIsNeverMadeAndThePathIsNotAdopted() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let secret = Data("secret\n".utf8)
        let listing = [
            "l/secret.txt": LaneEntry(
                kind: .file, size: UInt64(secret.count), digest: HydrangeaLaneKey.digest(secret),
                chunks: [Stream.key.chunkID(secret)]),
            "l": Self.linkEntry(bench.outside.path),
        ]

        let report = bench.replica.survey(listing)

        #expect(!report.adopted.contains("l/secret.txt"))
        #expect(report.parked.contains("l/secret.txt"))
        // The link itself is read as its own text and matches: it is the lane's.
        #expect(report.adopted.contains("l"))
    }

    // MARK: - Names (review S1-1, S5-4)

    /// Missing test 9: every spelling a folding disk (HFS+, NTFS, FAT) takes for `.git` is refused by name and held.
    /// Protects the same line with the ported rule: the first gate's `lowercased() == ".git"` let all of these through
    /// (on an HFS+ follower `.g\u{200C}it` opens the real `.git`).
    @Test func aFoldedDotGitIsRefusedByName() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let paths = [".g\u{200C}it/hooks/pre-commit", ".git./config", "GIT~1/config", ".git /x",
                     "a/.git::$INDEX_ALLOCATION/x", "b/\u{FEFF}.Git"]
        var ops: [LaneOp] = []
        var bytes: [Data] = []
        for path in paths {
            let (op, data) = Self.write(path, "#!/bin/sh\n", executable: true)
            ops.append(op)
            bytes.append(data)
        }
        try bench.send(ops, bytes: bytes)

        for path in paths {
            Self.expectRefused(bench, path, .overwrite)
            #expect(LaneReplica.contained(path, in: bench.tree) == nil, "\(path.debugDescription)")
        }
        #expect(Self.snapshot(bench.tree).isEmpty)
    }

    // MARK: - A root lane's `.nucleic` (review S1-2a)

    /// Missing test 10: a root lane (the follower's own checkout) refuses every op under `.nucleic`, in every folded
    /// spelling, and the configured base of the other lanes when given. Protects `reserved.insert([.nucleic], at: 0)`
    /// in `LaneReplica.init` and the reserved check in `LaneTreeGate.validated`. Without them the link
    /// `.nucleic/worktrees/.lanes -> outside` is made, and the next standby of the project writes into the outside.
    @Test func aRootLaneRefusesDotNucleicInEverySpelling() throws {
        let bench = try Bench(
            subject: .projectRoot(projectUUID: UUID(), writerDeviceID: "owner"), reserved: [["wt", "repo"]])
        defer { bench.cleanup() }
        try bench.start()
        let refused = [".NUCLEIC/x", ".nucleic./y", ".nu\u{200C}cleic/z", ".nucleic", "WT/Repo./x"]
        var ops: [LaneOp] = [.symlink(path: ".nucleic/worktrees/.lanes", target: bench.outside.path)]
        var bytes: [Data] = []
        for path in refused {
            let (op, data) = Self.write(path, "x\n")
            ops.append(op)
            bytes.append(data)
        }
        let (allowed, allowedBytes) = Self.write("wt/other/x", "fine\n")
        ops.append(allowed)
        bytes.append(allowedBytes)
        try bench.send(ops, bytes: bytes)

        for path in [".nucleic/worktrees/.lanes"] + refused {
            Self.expectRefused(bench, path, .overwrite)
            #expect(bench.held(path)?.reason.contains("a root lane never writes there") == true, "\(path)")
        }
        #expect(Set(Self.snapshot(bench.tree).keys) == ["wt", "wt/other", "wt/other/x"])
    }

    // MARK: - The lane's own folder (review S1-2b)

    // MARK: - Descriptors (review S4-6)

    // MARK: - A link at the path itself, and honest trees

    /// A write to a name that is a link replaces the link and leaves its old target as it was. PINS BEHAVIOUR THAT
    /// ALREADY HELD (review S4-1): the path form's `rename(2)` replaced the link too, so this passes before the gate. It
    /// guards the `renameat(parent, temp, parent, …)` of `LaneTreeGate.writeFile` against a regression to opening the
    /// name itself for writing, which would write through the link into `outside/secret.txt`.
    @Test func aWriteToANameThatIsALinkReplacesTheLinkAndNotItsTarget() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let target = bench.outside.appendingPathComponent("secret.txt").path
        try bench.send([.symlink(path: "l", target: target)])
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("l", "mine\n")
        let receipt = try bench.send([op], bytes: [data])

        #expect(Self.snapshot(bench.outside) == before)
        let attributes = try FileManager.default.attributesOfItem(atPath: bench.path("l"))
        #expect(attributes[.type] as? FileAttributeType == .typeRegular)
        #expect(FileManager.default.contents(atPath: bench.path("l")) == data)
        #expect(bench.replica.state.entries["l"]?.kind == .file)
        #expect(receipt.filesWritten == 1 && bench.replica.pendingReconciles.isEmpty)
    }

    // MARK: - h3-sdk-fix-4-p1: reserved names under the follower's folding (review 2, S1-B)

    // MARK: - h3-sdk-fix-4-p1: the root's relation to its anchor (review 2, S2-D)

    // MARK: - h3-sdk-fix-4-p1: keys by bytes (review 2, S2-A), names refused since (S3-A)

    // MARK: - h3-sdk-fix-4-p1: the backup's folders, and an aborted adoption's `.git`

    // MARK: - h3-sdk-fix-5-q1: the anchor's identity search stays above the lane (review sdk-2, B-1, S4)

    // MARK: - h3-sdk-fix-5-q1: the key guard on what frees a name (review sdk-2, B-3, S4)

    // MARK: - h3-sdk-fix-6-r1: the seed's held root (review sdk-3, F-6 and its cost)

    // MARK: - h3-sdk-fix-6-r1: the key guard folds letter case (review sdk-3, F-7)

    // MARK: - h3-sdk-int-4: the key guard folds letter case only where the volume does (assigned correction one)

    #if canImport(Darwin)
    #endif

    // MARK: - h3-sdk-fix-7: the Linux case answer takes only known types for case-sensitive (item 1, H3-D151)

    #if canImport(Glibc)
    #endif

    // MARK: - h3-sdk-fix-6-r1: a tree that is the checkout through the user's own link (review sdk-3, F-8)

    /// The hole h3-sdk-fix-5-q1 closed stays closed beside the F-8 case: a link to the checkout standing where an agent
    /// or the node writes is never taken for the user's spelling of it. (1) In a folder INSIDE the checkout, reached
    /// through the user's own alias of that folder (`<root>/alias -> <checkout>/.nucleic/worktrees`, the agent's link
    /// `<checkout>/.nucleic/worktrees/s -> <checkout>`, the tree `<root>/alias/s`): judged where the kernel finds the
    /// folder, not by its spelling. (2) In a lanes folder (`<root>/base/.lanes/s -> <checkout>`). (3) In a folder inside
    /// the node's directory (`<root>/n2 -> <node>/lanes`, `<node>/lanes/s -> <checkout>`). Each: not anchored at the
    /// checkout and its folder refused; (1) and (2) also, given the checkout as their anchor, "not below its anchor"
    /// ((3) is judged by `anchor(for:)` only, which alone knows the node's directory and alone names the checkout as an
    /// anchor). Protects rules 1 and 3 of `LaneTreeGate.isUsersSpelling` (`laneBase`, `resolvesWithin`). Passes on the
    /// code before this round too (no such acceptance existed): it fails if either rule is dropped, by reading (each
    /// tree resolves to the checkout, which the test checks first).
    @Test func aLinkToTheCheckoutWhereAnAgentOrTheNodeWritesIsStillRefused() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-f8-hole-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let checkout = root.appendingPathComponent("code/proj")
        let node = root.appendingPathComponent("node")
        try fm.createDirectory(at: checkout.appendingPathComponent(".nucleic/worktrees"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("base/.lanes"), withIntermediateDirectories: true)
        try fm.createDirectory(at: node.appendingPathComponent("lanes"), withIntermediateDirectories: true)
        try Data("keep\n".utf8).write(to: checkout.appendingPathComponent("keep.txt"))
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("alias"), withDestinationURL: checkout.appendingPathComponent(".nucleic/worktrees"))
        try fm.createSymbolicLink(at: checkout.appendingPathComponent(".nucleic/worktrees/s"), withDestinationURL: checkout)
        try fm.createSymbolicLink(at: root.appendingPathComponent("base/.lanes/s"), withDestinationURL: checkout)
        try fm.createSymbolicLink(at: root.appendingPathComponent("n2"), withDestinationURL: node.appendingPathComponent("lanes"))
        try fm.createSymbolicLink(at: node.appendingPathComponent("lanes/s"), withDestinationURL: checkout)

        /// `(st_dev, st_ino)` of what `path` resolves to (links followed).
        func resolved(_ path: String) -> [UInt64]? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return [UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino)]
        }
        for (relative, givenTheCheckout) in [("alias/s", true), ("base/.lanes/s", true), ("n2/s", false)] {
            let tree = root.appendingPathComponent(relative)
            #expect(resolved(tree.path) != nil && resolved(tree.path) == resolved(checkout.path), "\(relative)")
            let anchor = LaneReplica.anchor(for: tree, checkout: checkout.path, nodeRoot: node)
            #expect(anchor.standardizedFileURL.path != checkout.standardizedFileURL.path, "\(relative)")
            #expect(LaneFolder(root: tree, checkout: checkout.path, nodeRoot: node).refusal != nil, "\(relative)")
            guard givenTheCheckout else { continue }
            let given = LaneFolder(root: tree, anchor: checkout)
            #expect(given.refusal?.contains("is not below its anchor") == true, "\(relative)")
            #expect(given.heldTree() == nil, "\(relative)")
        }
        #expect(fm.contents(atPath: checkout.appendingPathComponent("keep.txt").path) == Data("keep\n".utf8))
    }

    // MARK: - h3-sdk-fix-8: the rollback's removal walk (review sdk-4, S7-6)

    /// A chain of `depth` nested folders called `name` under the folder `path`, each level holding a link (to `link`,
    /// which the walk must unlink as itself and never follow), built through descriptors: a path of that depth would
    /// exceed `PATH_MAX`.
    static func makeChain(under path: String, name: String, depth: Int, link: String) throws {
        var current = open(path, O_RDONLY | O_DIRECTORY)
        guard current >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        for _ in 0..<depth {
            guard mkdirat(current, name, 0o755) == 0 else {
                let code = errno
                _ = close(current)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            _ = symlinkat(link, current, "l")
            let next = openat(current, name, O_RDONLY | O_DIRECTORY)
            let code = errno
            _ = close(current)
            guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            current = next
        }
        _ = close(current)
    }

    // MARK: - h3-sdk-fix-9: what a rollback and an undo record; the walk's holding folder, fallback and bound (review sdk-5)

    /// Every entry under `root` as a relative path: links not followed, a folder that cannot be read listed but not
    /// entered.
    static func entries(under root: String) -> [String] {
        let fm = FileManager.default
        var result: [String] = []
        var pending = [""]
        while let relative = pending.popLast() {
            let folder = relative.isEmpty ? root : root + "/" + relative
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = relative.isEmpty ? name : relative + "/" + name
                result.append(path)
                let type = (try? fm.attributesOfItem(atPath: root + "/" + path))?[.type] as? FileAttributeType
                if type == .typeDirectory { pending.append(path) }
            }
        }
        return result
    }

    #if canImport(Musl)
    #endif
}
